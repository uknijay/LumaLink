import AppKit
import Foundation
import Network
import ScreenCaptureKit
import SwiftUI

extension NSScreen {
    var number: CGDirectDisplayID { (deviceDescription[.init("NSScreenNumber")] as? NSNumber)?.uint32Value ?? 0 }
    var pixels: Panel {
        let mode = CGDisplayCopyDisplayMode(number)
        return Panel(
            width: mode?.pixelWidth ?? Int(frame.width * backingScaleFactor),
            height: mode?.pixelHeight ?? Int(frame.height * backingScaleFactor))
    }
}
struct Peer: Identifiable {
    let id: String
    let endpoint: NWEndpoint
    let wiredInterface: NWInterface?
    var wired: Bool { wiredInterface != nil }
    var displayName: String { String(id.split(separator: " ").dropLast().joined(separator: " ")) }
    var receiverID: String? {
        guard let suffix = id.split(separator: " ").last, suffix.count == 12,
              suffix.utf8.allSatisfy({ (48...57).contains($0) || (65...70).contains($0) }) else { return nil }
        return String(suffix)
    }
}
struct Offer: Codable {
    let id: UUID
    let input: Bool
    let sound: Bool
    var feedback: Bool? = nil
}

/// Written and read synchronously on CaptureEngine's serial delivery queue.
private final class CaptureStamp {
    var time = 0.0
    var lost = 0
}
@MainActor
final class Session: ObservableObject {
    @Published var peers = [Peer]()
    @Published var screens = NSScreen.screens
    @Published var receiving = false
    @Published var active = false
    @Published var status = "Ready"
    @Published var detail = ""
    @Published var ports = [UInt32: UInt16]()
    @Published var code = ""
    @Published var manual = ""
    @Published var rememberPairing = false
    @Published private(set) var savedDisplay: SavedDisplay?
    @Published var pairingNotice = ""
    private let persist: Bool
    private var activeCode = ""
    private var pairedPeer: Peer?
    private var prefersWired = true

    func isSaved(_ peer: Peer) -> Bool {
        guard let receiverID = peer.receiverID else { return false }
        return savedDisplay?.receiverID == receiverID
    }

    func forgetSavedDisplay() {
        guard !active, PairingStore.forget(account: "display") else {
            pairingNotice = "Couldn’t remove the saved display from Keychain."
            return
        }
        savedDisplay = nil
        pairingNotice = ""
    }
    @Published var source: UInt32 = 0
    @Published var maximum = 5120 {
        didSet { if persist { UserDefaults.standard.set(maximum, forKey: "maximumWidth") } }
    }
    @Published var fps = 60
    @Published var ceiling = 180
    @Published var brightness: Double?
    @Published var audioStatus = ""
    @Published var sound = false
    private let audio = AudioRelay()
    private var audioAgreed = false
    private var audioDisplayID: UInt32?
    private var audioTask: Task<Void, Never>?
    private var liveAudioControl = false
    @Published private(set) var audioSources = [AudioSource]()
    @Published private(set) var audioSourceID: String?
    @Published private(set) var timing = ""
    private var metrics = FrameMetrics()
    private var captureLoss = 0, sendLoss = 0
    private var receiveNumber: UInt64 = 0

    var audioChoice: String { sound ? audioSourceID ?? ":all" : ":off" }

    func refreshAudioSources() async {
        guard !receiving, CGPreflightScreenCaptureAccess() else { return }
        do { audioSources = try await AudioRelay.availableSources() }
        catch is CancellationError { }
        catch { audioStatus = error.localizedDescription }
    }

    func chooseAudio(_ choice: String) {
        guard !receiving else { return }
        sound = choice != ":off"
        audioSourceID = choice.hasPrefix(":") ? nil : choice
        restartAudio()
    }

    func receiveAudio(_ enabled: Bool) {
        guard receiving else { return }
        sound = enabled
        if persist { UserDefaults.standard.set(enabled, forKey: "playReceivedSound") }
        audioStatus = ""
        if !enabled { audio.stop() }
        if liveAudioControl { link?.send(enabled ? .soundEnabled : .soundDisabled) }
    }

    private func restartAudio() {
        audioTask?.cancel()
        audio.stop()
        audioStatus = ""
        guard sound, let id = audioDisplayID, let c = link else { return }
        guard audioAgreed else {
            audioStatus = "Turn on audio playback on the receiving Mac."
            return
        }
        audio.sourceID = audioSourceID
        audioTask = Task { [weak self, weak c] in
            guard let self, let c, self.link === c, !Task.isCancelled else { return }
            do {
                try await self.audio.start(
                    displayID: id, send: { [weak c] in c?.send(.audio, $0) },
                    onError: { [weak self] in self?.audioStatus = $0 })
            } catch {
                if self.link === c && !Task.isCancelled { self.audioStatus = error.localizedDescription }
            }
        }
    }

    private func resetLinkState() {
        audioTask?.cancel()
        audioTask = nil
        audio.stop()
        audioAgreed = false
        liveAudioControl = false
        audioDisplayID = nil
        audioStatus = ""
        metrics = FrameMetrics()
        timing = ""
        detail = ""
        captureLoss = 0
        sendLoss = 0
        frames = 0
        bytes = 0
        drops = 0
        stable = 0
        metricsAt = nil
    }

    func changeBrightness(_ value: Double) {
        brightness = value
        link?.send(.brightness, Data([UInt8(value * 100)]))
    }
    @Published var lossless = false
    @Published var control = false
    @Published var wiredOnly = false
    @Published var autoRetry = true
    @Published private(set) var secret: String
    private static func newCode() -> String {
        let alphabet = Array("ABCDEFGHJKLMNPQRSTUVWXYZ23456789")
        return String((0..<20).map { _ in alphabet.randomElement()! })
    }
    private let tag: String
    private let browser = NWBrowser(for: .bonjour(type: Wire.service, domain: nil), using: .tcp)
    private var listeners = [UInt32: NWListener]()
    private var candidates = [ObjectIdentifier: Link]()
    private var link: Link?
    private var destination: NWEndpoint?
    private var identity = ""
    private var sessionID: UUID?
    private var selected: NSScreen?
    private var virtual: VirtualScreen?
    private var capture: CaptureEngine?
    private let render = RenderEngine()
    #if DEBUG
        var audioObserver: ((Data) -> Void)?
        var diagnosticPanel: Panel?
        var discoverySuffix: String { tag }
        var decoded = 0
        var decodedSize: Panel?
        var displayID: UInt32? { virtual?.displayID }
        func interrupt() { link?.finish("Simulated interruption") }
    #endif
    private let input = InputRelay()
    private var retry: DispatchWorkItem?
    private var attempts = 0
    private var deadline: Double?
    private var hasStream = false
    private var streaming = false
    private var waitingKey = true
    private var bitrate = 0
    private var metricsAt: Double?
    private var bytes = 0, frames = 0, drops = 0, stable = 0
    private var activity: NSObjectProtocol?
    private var now: Double { ProcessInfo.processInfo.systemUptime }
    init(persist: Bool = false) {
        self.persist = persist
        let defaults = UserDefaults.standard
        if persist, let storedTag = defaults.string(forKey: "receiverID"), storedTag.count == 12 {
            tag = storedTag
        } else {
            tag = String(UUID().uuidString.replacingOccurrences(of: "-", with: "").prefix(12))
            if persist { defaults.set(tag, forKey: "receiverID") }
        }
        if persist {
            let width = defaults.integer(forKey: "maximumWidth")
            if [1920, 2560, 3840, 5120].contains(width) { maximum = width }
            savedDisplay = PairingStore.read(SavedDisplay.self, account: "display")
            if let stored = PairingStore.read(String.self, account: "receiver") {
                secret = stored
            } else {
                secret = Self.newCode()
            }
        } else {
            secret = Self.newCode()
        }
        browser.browseResultsChangedHandler = { [weak self] results, _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.peers = results.compactMap { r -> Peer? in
                    guard case .service(let name, _, _, _) = r.endpoint, !name.hasSuffix(" " + self.tag) else {
                        return nil
                    }
                    return Peer(
                        id: name, endpoint: r.endpoint,
                        wiredInterface: r.interfaces.first { $0.type == .wiredEthernet })
                }.sorted { $0.wired == $1.wired ? $0.id < $1.id : $0.wired }
            }
        }
        browser.stateUpdateHandler = { [weak self] state in
            MainActor.assumeIsolated {
                if case .failed(let error) = state {
                    self?.status = "Discovery failed · " + error.localizedDescription
                }
            }
        }
        browser.start(queue: .main)
        Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.tick() }
        }
        NotificationCenter.default.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification, object: nil, queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                self?.screens = NSScreen.screens
                self?.advertise()
            }
        }
        if persist && defaults.bool(forKey: "receiveOnLaunch") { setRole(true) }
    }
    func setRole(_ receive: Bool) {
        guard !active else { return }
        if receiving != receive && persist {
            sound = receive && UserDefaults.standard.bool(forKey: "playReceivedSound")
            audioSourceID = nil
            audioStatus = ""
        }
        receiving = receive
        if persist {
            UserDefaults.standard.set(receive, forKey: "receiveOnLaunch")
            if receive && !PairingStore.save(secret, account: "receiver") {
                pairingNotice = "Keychain is unavailable. This code may change when you reopen the app."
            }
        }
        status = receive ? "Waiting for a sender" : "Ready"
        advertise()
    }
    func rotate() {
        guard !active else { return }
        setRole(false)
        secret = Self.newCode()
        pairingNotice = ""
        setRole(true)
    }
    private func advertise() {
        let ids = receiving ? Set(screens.map(\.number)) : []
        for (id, l) in listeners where !ids.contains(id) {
            l.cancel()
            listeners[id] = nil
            ports[id] = nil
        }
        if !receiving {
            for c in Array(candidates.values) { c.finish("Stopped") }
            return
        }
        for (index, screen) in screens.enumerated() where listeners[screen.number] == nil {
            let id = screen.number
            do {
                let listener = try NWListener(using: Wire.parameters(code: secret))
                let host = String((Host.current().localizedName ?? "Mac").prefix(18))
                var name = "\(host) · \(screen.localizedName)"
                while name.utf8.count > 43 { name.removeLast() }
                listener.service = .init(name: "\(name) #\(index+1) \(tag)", type: Wire.service)
                listener.newConnectionHandler = { [weak self] c in
                    MainActor.assumeIsolated { self?.accept(c, screenID: id) }
                }
                listener.stateUpdateHandler = { [weak self, weak listener] state in
                    MainActor.assumeIsolated {
                        guard let self, let listener, self.listeners[id] === listener else { return }
                        if case .ready = state { self.ports[id] = listener.port?.rawValue }
                        if case .failed(let e) = state {
                            self.status = e.localizedDescription
                            self.listeners[id] = nil
                        }
                    }
                }
                listeners[id] = listener
                listener.start(queue: .main)
            } catch { status = error.localizedDescription }
        }
    }
    private func accept(_ connection: NWConnection, screenID: UInt32) {
        guard receiving, candidates.count < 6 else {
            connection.cancel()
            return
        }
        let c = Link(connection)
        c.permittedMessages = [.hello]
        let key = ObjectIdentifier(connection)
        candidates[key] = c
        c.lost = { [weak self] _ in self?.candidates[key] = nil }
        c.received = { [weak self, weak c] kind, d in
            guard let self, let c, self.receiving, kind == .hello,
                let offer = try? JSONDecoder().decode(Offer.self, from: d),
                let screen = self.screens.first(where: { $0.number == screenID })
            else {
                c?.finish("Invalid offer")
                return
            }
            guard self.sessionID == nil || (self.sessionID == offer.id && self.selected?.number == screenID)
            else {
                c.send(.busy)
                c.close()
                self.candidates[key] = nil
                return
            }
            self.candidates[key] = nil
            self.input.stop()
            self.streaming = false
            self.resetLinkState()
            let previous = self.link
            self.link = c
            previous?.finish("Connection replaced")
            c.permittedMessages = [.stats, .key, .delta, .ping, .bye, .brightness]
            self.liveAudioControl = offer.sound && offer.feedback == true
            if offer.sound && (self.sound || self.liveAudioControl) { c.permittedMessages?.insert(.audio) }
            let base = self.receiveNumber
            if offer.feedback == true { c.send(.feedback, FrameFeedback(number: 0, playbackMS: nil).data) }
            self.sessionID = offer.id
            self.selected = screen
            self.begin()
            self.bind(c)
            if self.deadline == nil { self.deadline = self.now + 30 }
            self.status = "Connected · waiting for picture"
            var inputSize: Panel?
            var pixels = screen.pixels
            #if DEBUG
                pixels = self.diagnosticPanel ?? pixels
            #endif

            let light = RenderBrightness(displayID: screenID)
            if let value = light?.value { c.send(.brightness, Data([UInt8(value * 100)])) }
            if offer.sound {
                self.audio.onPlaybackError = { [weak self] in self?.audioStatus = $0 }
                if self.sound { c.send(.soundEnabled) }
            }
            var lastConfirmed: UInt64 = 0
            self.render.onPresented = { [weak self, weak c] token in
                guard let self, let c, self.link === c, token > base else { return }
                self.frames += 1
                if offer.feedback == true {
                    lastConfirmed = token - base
                    let ack = FrameFeedback(number: lastConfirmed, playbackMS: self.audio.playbackDelayMS)
                    c.send(.feedback, ack.data)
                }
            }
            c.send(.panel, (try? JSONEncoder().encode(pixels)) ?? Data())
            c.received = { [weak self, weak c] k, d in
                guard let self, let c, self.link === c else { return }
                switch k {
                case .key, .delta:
                    self.receiveNumber += 1
                    if !self.hasStream {
                        guard k == .key else {
                            c.send(.refresh)
                            return
                        }
                        self.render.onNeedKeyframe = { [weak self] in self?.link?.send(.refresh) }
                        self.present(screen)
                        self.hasStream = true
                    }
                    if !self.streaming, let size = inputSize {
                        self.input.start(screen: screen, width: size.width, height: size.height) { [weak c] in
                            c?.send(.input, $0)
                        }
                    }
                    if !self.streaming {
                        self.metricsAt = self.now
                        self.streaming = true
                        self.status = "Receiving · Esc to exit"
                        self.deadline = nil
                    }
                    self.render.push(d, keyframe: k == .key, token: self.receiveNumber)
                    self.bytes += d.count
                case .brightness:
                    if d.count == 1, let v = d.first, v <= 100 { light?.set(Double(v) / 100) }
                case .audio:
                    if offer.sound && self.sound {
                        #if DEBUG
                            self.audioObserver?(d)
                        #endif
                        self.audio.play(d)
                    }
                case .stats:
                    if self.control && offer.input, let size = try? JSONDecoder().decode(Panel.self, from: d),
                        size.valid
                    {
                        inputSize = size
                    }
                case .ping:
                    c.send(.pong)
                    if offer.feedback == true && self.sound {
                        c.send(.feedback, FrameFeedback(number: lastConfirmed, playbackMS: self.audio.playbackDelayMS).data)
                    }
                case .bye: self.stop()
                default: break
                }
            }
        }
        c.start()
    }
    private func present(_ screen: NSScreen) {
        #if DEBUG
            if diagnosticPanel != nil {
                render.startHeadless(
                    onFrame: { [weak self] buffer in
                        self?.decoded += 1
                        self?.decodedSize = Panel(
                            width: CVPixelBufferGetWidth(buffer), height: CVPixelBufferGetHeight(buffer))
                    }, onError: { [weak self] in self?.status = $0 })
                return
            }
        #endif
        render.start(
            screen: screen, onExit: { [weak self] in self?.stop() }, onError: { [weak self] in self?.status = $0 }
        )
    }
    func connect(_ peer: Peer?) {
        guard !active, !receiving else { return }
        let entered = code.uppercased().filter { !$0.isWhitespace && $0 != "-" }
        let credential = entered.isEmpty && peer.map(isSaved) == true ? savedDisplay?.code ?? "" : entered
        guard credential.utf8.count == 20 else {
            status = "Enter the receiver’s 20-character code"
            return
        }
        if control && !AXIsProcessTrusted() {
            status = "Allow Accessibility or disable remote control in settings"
            NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility")!)
            return
        }
        if let peer {
            destination = peer.endpoint
            identity = peer.id
        } else {
            manual = manual.trimmingCharacters(in: .whitespacesAndNewlines)
            let parts = manual.split(separator: ":")
            guard let port = parts.last.flatMap({ UInt16($0) }).flatMap(NWEndpoint.Port.init(rawValue:)),
                parts.count >= 2, port.rawValue != 0, !manual.hasSuffix(":")
            else {
                status = "Enter a host and port"
                return
            }
            identity = String(manual.dropLast(parts.last!.count + 1))
            if identity.hasPrefix("["), identity.hasSuffix("]") { identity = String(identity.dropFirst().dropLast()) }
            destination = .hostPort(host: .init(identity), port: port)
        }
        guard CGPreflightScreenCaptureAccess() || CGRequestScreenCaptureAccess() else {
            status = "Allow Screen Recording, then quit and reopen LumaLink"
            NSWorkspace.shared.open(
                URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture")!)
            return
        }
        activeCode = credential
        pairedPeer = peer
        prefersWired = true
        pairingNotice = ""
        deadline = now + 30
        sessionID = UUID()
        begin()
        dial()
    }
    private func begin() {
        active = true
        if activity == nil {
            activity = ProcessInfo.processInfo.beginActivity(
                options: [.userInitiated, .idleDisplaySleepDisabled], reason: "Remote display")
        }
    }
    private func dial() {
        guard let destination, let sessionID, active else { return }
        status = attempts == 0 ? "Connecting…" : "Reconnecting · attempt \(attempts)"
        let latest = pairedPeer.flatMap { previous in
            peers.first { $0.id == previous.id }
        }
        let parameters = Wire.parameters(code: activeCode, wired: wiredOnly)
        if prefersWired || wiredOnly {
            parameters.requiredInterface = (latest ?? pairedPeer)?.wiredInterface
        }
        let c = Link(NWConnection(to: latest?.endpoint ?? destination, using: parameters))
        c.permittedMessages = [.panel, .brightness, .soundEnabled, .soundDisabled, .feedback, .refresh, .busy, .bye, .pong, .ping]
        if control { c.permittedMessages?.insert(.input) }
        link = c
        #if DEBUG
            c.audioObserver = audioObserver
        #endif
        bind(c)
        c.ready = { [weak c, weak self] in
            guard let self else { return }
            c?.send(
                .hello,
                (try? JSONEncoder().encode(Offer(id: sessionID, input: self.control, sound: true, feedback: true)))
                    ?? Data())
        }
        c.received = { [weak self, weak c] k, d in
            guard let self, let c, self.link === c else { return }
            switch k {
            case .panel:
                guard self.capture == nil, let size = try? JSONDecoder().decode(Panel.self, from: d), size.valid
                else {
                    self.stop("Invalid screen")
                    return
                }
                self.startSender(c, panel: size)
            case .brightness:
                if d.count == 1, let v = d.first, v <= 100 { self.brightness = Double(v) / 100 }
            case .soundEnabled, .soundDisabled:
                let enabled = k == .soundEnabled
                if enabled != self.audioAgreed {
                    self.audioAgreed = enabled
                    self.restartAudio()
                }
            case .feedback:
                if let ack = FrameFeedback(d) { self.metrics.acknowledge(ack, now: self.now) }
            case .pong: self.metrics.pong(self.now)
            case .refresh: self.capture?.requestKeyframe()
            case .input:
                if self.control, self.streaming {
                    self.input.receive(d, displayID: self.virtual?.displayID ?? self.source)
                }
            case .busy: self.stop("Display is already in use")
            case .bye: self.stop("Receiver disconnected")
            case .ping: c.send(.pong)
            default: break
            }
        }
        c.start()
    }
    private func bind(_ c: Link) {
        c.lost = { [weak self, weak c] reason in
            guard let self, let c, self.link === c else { return }
            self.link = nil
            self.capture?.stop()
            self.capture = nil
            self.input.stop()
            self.resetLinkState()
            self.streaming = false
            if !self.receiving, !self.hasStream, !self.wiredOnly, self.prefersWired,
               self.pairedPeer?.wired == true {
                self.prefersWired = false
                self.dial()
                return
            }
            guard self.autoRetry, self.hasStream || self.receiving else {
                self.stop("Check the code and network · " + reason)
                return
            }
            if self.deadline == nil { self.deadline = self.now + 60 }
            self.status = "Link interrupted · holding display"
            if !self.receiving {
                self.attempts += 1
                let work = DispatchWorkItem { [weak self] in self?.dial() }
                self.retry = work
                DispatchQueue.main.asyncAfter(
                    deadline: .now() + .seconds(min(8, 1 << min(3, self.attempts - 1))), execute: work)
            }
        }
    }
    private func startSender(_ c: Link, panel: Panel) {
        status = "Starting display…"
        let engine = CaptureEngine()
        let stamp = CaptureStamp()
        engine.deliveryTiming = { stamp.time = $0; stamp.lost = $1 }
        engine.lossless = lossless
        capture = engine
        Task {
            do {
                guard link === c else { return }
                var size = panel.scaled(to: maximum)
                if source == 0 {
                    if virtual == nil {
                        virtual = try VirtualScreen(
                            name: "LumaLink", identity: identity, width: size.width, height: size.height,
                            refreshRate: Double(fps), hiDPI: size.width >= 3000)
                    }
                } else {
                    guard let s = screens.first(where: { $0.number == source }) else {
                        stop("Source display missing")
                        return
                    }
                    size = s.pixels.scaled(to: maximum)
                }
                let id = virtual?.displayID ?? source
                c.send(.stats, (try? JSONEncoder().encode(size)) ?? Data())
                waitingKey = true
                bitrate = ceiling * 1_000_000
                let label = "\(size.width) × \(size.height) · \(fps) Hz target"
                try await engine.start(
                    displayID: id, width: size.width, height: size.height, fps: fps, bitrate: bitrate,
                    onFrame: { [weak self, weak c] data, key in
                        let (captured, lost) = (stamp.time, stamp.lost)
                        DispatchQueue.main.async {
                            guard let self, let c, self.link === c else { return }
                            self.captureLoss = lost
                            if c.pending >= 3 || c.pendingVideoBytes + data.count > Wire.maxFrame {
                                self.waitingKey = true
                                self.sendLoss += 1
                                self.drops += 1
                                return
                            }
                            if self.waitingKey && !key {
                                self.sendLoss += 1
                                self.capture?.requestKeyframe()
                                return
                            }
                            self.waitingKey = false
                            if !self.streaming {
                                self.metricsAt = self.now
                                self.deadline = nil
                                self.attempts = 0
                                self.hasStream = true
                                self.streaming = true
                                self.status = label
                                self.rememberConnectedDisplay()
                                self.code = ""
                            }
                            self.metrics.record(captured)
                            c.send(key ? .key : .delta, data)
                            self.frames += 1
                            self.bytes += data.count
                        }
                    },
                    onError: { [weak self, weak c] message in
                        DispatchQueue.main.async { if let c, self?.link === c { c.finish(message) } }
                    })
                guard link === c else {
                    engine.stop()
                    return
                }
                audioDisplayID = id
                restartAudio()
            } catch {
                guard link === c else { return }
                if hasStream { c.finish(error.localizedDescription) } else { stop(error.localizedDescription) }
            }
        }
    }
    private func rememberConnectedDisplay() {
        guard persist, rememberPairing, let receiverID = pairedPeer?.receiverID else { return }
        let pairing = SavedDisplay(receiverID: receiverID, code: activeCode)
        if PairingStore.save(pairing, account: "display") {
            savedDisplay = pairing
        } else {
            pairingNotice = "Keychain is unavailable. Enter the code again next time."
        }
    }

    private func tick() {
        for c in Array(candidates.values) where now - c.lastRead > 10 { c.finish("Timeout") }
        if let deadline, now > deadline {
            stop(hasStream ? "Couldn’t restore connection within 60 seconds" : "No picture within 30 seconds")
            return
        }
        guard let c = link else { return }
        if now - c.lastRead > 10 {
            c.finish("Peer timed out")
            return
        }
        if !receiving && c.connection.state == .ready {
            if metrics.ping(now) { c.send(.ping) }
            if waitingKey && c.pending < 3 { capture?.requestKeyframe() }
        }
        guard streaming, let previous = metricsAt else { return }
        let sampleTime = now
        let elapsed = sampleTime - previous
        guard elapsed >= 0.95 else { return }
        metricsAt = sampleTime
        let path = c.connection.currentPath
        let route: String
        if path?.usesInterfaceType(.wifi) == true {
            route = "Wi-Fi"
        } else if path?.usesInterfaceType(.wiredEthernet) == true {
            route = "Wired"
        } else {
            route = "IP"
        }
        let reported = metrics.supported ? metrics.delivered : frames
        let measurement = receiving || metrics.supported ? "received" : "sent"
        detail = String(
            format: "%@   ·   %.0f fps %@   ·   %.1f Mb/s",
            route, Double(reported) / elapsed, measurement, Double(bytes) * 8 / elapsed / 1e6)
        if !receiving {
            let latency = metrics.medianMS.map { String(format: "%.0f ms", $0) } ?? "—"
            let ping = metrics.pingMS.map { String(format: "%.1f ms", $0) } ?? "—"
            let skipped = UInt64(captureLoss + sendLoss) + metrics.skipped
            var summary = "Video delay  \(latency)    ·    Ping  \(ping)    ·    \(skipped) skipped"
            if sound, let delay = metrics.audioMS { summary += "    ·    Audio out  \(delay) ms" }
            timing = summary
            metrics.nextInterval()
        }
        if let capture, !lossless {
            if drops > 0 {
                stable = 0
                bitrate = max(8_000_000, bitrate * 3 / 4)
                capture.setBitrate(bitrate)
            } else if stable >= 5 && bitrate < ceiling * 1_000_000 {
                bitrate = min(ceiling * 1_000_000, bitrate + 5_000_000)
                capture.setBitrate(bitrate)
                stable = 0
            } else {
                stable += 1
            }
        }
        bytes = 0
        frames = 0
        drops = 0
    }
    func stop(_ reason: String = "Disconnected") {
        retry?.cancel()
        retry = nil
        resetLinkState()
        brightness = nil
        input.stop()
        link?.close()
        link = nil
        capture?.stop()
        capture = nil
        render.stop()
        virtual = nil
        selected = nil
        sessionID = nil
        destination = nil
        pairedPeer = nil
        activeCode = ""
        deadline = nil
        attempts = 0
        active = false
        hasStream = false
        streaming = false
        status = reason
        if let activity {
            ProcessInfo.processInfo.endActivity(activity)
            self.activity = nil
        }
    }
}
