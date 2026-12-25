import AVFoundation
import AppKit
import Combine
import CoreVideo
import Network

@main
struct PeerProbe {
    @MainActor static func main() {
        _ = NSApplication.shared
        Task { @MainActor in
            do {
                try await run()
                exit(0)
            } catch {
                print(error)
                exit(1)
            }
        }
        NSApp.run()
    }
    @MainActor static func run() async throws {
        if CommandLine.arguments.contains("--pulse"), let token = CommandLine.arguments.last,
            let id = UInt32(token)
        {
            _ = NSApplication.shared
            guard let target = NSScreen.screens.first(where: { $0.number == id }) else {
                throw CaptureFailure("Test screen missing")
            }
            let win = NSWindow(
                contentRect: target.frame, styleMask: .borderless, backing: .buffered, defer: false)
            win.isReleasedWhenClosed = false
            win.setFrame(target.frame, display: true)
            win.orderFrontRegardless()
            if CommandLine.arguments.contains("--motion") {
                // Moving fine detail generated once. Let the compositor drive the animation.
                guard let view = win.contentView else { throw CaptureFailure("No test view") }
                view.wantsLayer = true
                let layer = CALayer()
                layer.frame = view.bounds.insetBy(dx: -200, dy: -100)
                let image = NSImage(size: layer.bounds.size, flipped: false) { bounds in
                    for i in 0..<8000 {
                        let x = CGFloat((i * 97) % 3011) / 3011 * bounds.width
                        let y = CGFloat((i * 191) % 1601) / 1601 * bounds.height
                        NSColor(hue: Double(i % 137) / 137, saturation: 0.55, brightness: 0.8, alpha: 1).setFill()
                        NSBezierPath(ovalIn: CGRect(x: x, y: y, width: 34, height: 33)).fill()
                    }
                    return true
                }
                layer.contents = image.cgImage(forProposedRect: nil, context: nil, hints: nil)
                view.layer?.addSublayer(layer)
                let motion = CABasicAnimation(keyPath: "transform.translation.x")
                motion.fromValue = -195
                motion.toValue = 195
                motion.duration = 1.3
                motion.autoreverses = true
                motion.repeatCount = .infinity
                layer.add(motion, forKey: "motion")
                try await Task.sleep(nanoseconds: 9_000_000_000)
                win.close()
                return
            }
            for i in 0..<300 {
                win.backgroundColor = NSColor(
                    hue: Double(i % 100) / 100, saturation: 0.7, brightness: 0.8, alpha: 1)
                win.display()
                try await Task.sleep(nanoseconds: 15_000_000)
            }
            win.close()
            return
        }
        let args = CommandLine.arguments
        let loopback = args.contains("--loopback-audio")
        guard loopback || (args.count > 1 && args[1].contains(":")) else {
            throw CaptureFailure(
                "Usage: peer-probe host:port [--4k] [--lossless | --compare] [--audio] [--motion] [--input] [--hold]")
        }
        guard CGPreflightScreenCaptureAccess() else {
            throw CaptureFailure("Screen Recording access required on sender")
        }
        let s = Session()
        defer { s.stop() }
        let receiver = loopback ? Session() : nil
        defer {
            receiver?.stop()
            receiver?.setRole(false)
        }
        let incoming = AudioMeter()
        if let receiver {
            receiver.sound = true
            receiver.diagnosticPanel = Panel(width: 1920, height: 1080)
            receiver.audioObserver = { incoming.add($0) }
            receiver.setRole(true)
            for _ in 0..<100 where receiver.ports.isEmpty { try await Task.sleep(nanoseconds: 50_000_000) }
            guard let port = receiver.ports.values.first else { throw CaptureFailure(receiver.status) }
            s.manual = "127.0.0.1:\(port)"
            s.code = receiver.secret
        } else {
            s.manual = args[1]
            if isatty(STDIN_FILENO) != 0 {
                guard let secret = getpass("Receiver code: ") else { throw CaptureFailure("Missing code") }
                s.code = String(cString: secret)
            } else {
                s.code = readLine() ?? ""
            }
        }
        s.maximum = args.contains("--4k") ? 3840 : 5120
        let compare = args.contains("--compare")
        guard !compare || (!args.contains("--lossless") && !args.contains("--hold")) else {
            throw CaptureFailure("--compare runs HEVC followed by LZ4; omit --lossless and --hold")
        }
        s.lossless = args.contains("--lossless")
        s.control = args.contains("--input")
        s.sound = loopback || args.contains("--audio")
        let meter = AudioMeter()
        s.audioObserver = { meter.add($0) }
        s.connect(nil)
        defer { fflush(stdout) }
        let updates = s.$detail.sink { value in
            guard !value.isEmpty else { return }
            print("Sender", value)
            fflush(stdout)
        }
        defer { updates.cancel() }
        let delays = s.$timing.sink { if !$0.isEmpty { print($0) } }
        defer { delays.cancel() }
        let status = s.$status.sink {
            print($0)
            fflush(stdout)
        }
        defer { status.cancel() }
        let audio = s.$audioStatus.sink { if !$0.isEmpty { print("Audio", $0) } }
        defer { audio.cancel() }
        let id = try await connected(s)
        print("Virtual display", id)
        if let receiver {
            try await testAudio(meter)
            print(
                "Receiver packets", incoming.packets, "PCM bytes", incoming.bytes,
                "tone packets L997/R1573", incoming.matches, "playback error", receiver.audioStatus)
        } else if args.contains("--hold") {
            if s.sound { try await testAudio(meter) }
            for _ in 0..<120 where s.active { try await Task.sleep(nanoseconds: 1_000_000_000) }
        } else {
            for pass in 1...2 {
                print("Pass", pass, s.lossless ? "LZ4" : "HEVC")
                if s.sound { try await testAudio(meter) }
                let pulse = Process()
                pulse.executableURL = Bundle.main.executableURL
                pulse.arguments = ["--pulse"] + (args.contains("--motion") ? ["--motion"] : []) + [String(id)]
                try pulse.run()
                while pulse.isRunning { try await Task.sleep(nanoseconds: 100_000_000) }
                guard pulse.terminationStatus == 0, s.active else {
                    throw CaptureFailure("Pulse failed or session lost")
                }
                if pass == 1 {
                    if compare { s.lossless = true }
                    s.interrupt()
                    guard try await connected(s) == id else { throw CaptureFailure("Display ID changed") }
                    print("Sender resumed with unchanged display ID")
                }
            }
        }
        s.stop()
        try await Task.sleep(nanoseconds: 1_100_000_000)
    }

    @MainActor static func connected(_ session: Session) async throws -> UInt32 {
        for _ in 0..<350 where session.active {
            if let id = session.displayID, session.status.hasSuffix("Hz target") { return id }
            try await Task.sleep(nanoseconds: 100_000_000)
        }
        throw CaptureFailure("No sender stream: " + session.status)
    }
}

extension PeerProbe {
    // A successful send completion means the local network stack accepted the payload.
    // It cannot establish remote speaker playback.
    final class AudioMeter {
        var packets = 0
        var bytes = 0
        var matches = [0, 0]
        static let frequencies = [997.0, 1573.0]

        func add(_ data: Data) {
            packets += 1
            bytes += data.count
            let count = data.count / 8
            guard count >= 128 else { return }
            data.withUnsafeBytes { buffer in
                for channel in 0..<2 {
                    let step = 2 * Double.pi * Self.frequencies[channel] / 48000
                    var real = 0.0
                    var imag = 0.0
                    var energy = 0.0
                    for i in 0..<count {
                        let offset = 4 * (i + channel * count)
                        let x = Double(buffer.loadUnaligned(fromByteOffset: offset, as: Float.self))
                        real += x * cos(step * Double(i))
                        imag += x * sin(step * Double(i))
                        energy += x * x
                    }
                    let power = 2 * (real * real + imag * imag) / Double(count)
                    if power > energy * 0.65 && power > 1e-8 * Double(count) { matches[channel] += 1 }
                }
            }
        }
    }

    // Two gated calibration bursts with a silent gap. Don't change either system's volume.
    static func makeTone(_ path: URL) throws {
        let fmt = AudioPCM.format
        let audio = try AVAudioFile(forWriting: path, settings: fmt.settings)
        guard let buffer = AVAudioPCMBuffer(pcmFormat: fmt, frameCapacity: 48000),
            let samples = buffer.floatChannelData
        else { throw CaptureFailure("No audio buffer") }
        buffer.frameLength = 48000
        for channel in 0..<2 {
            let step = 2 * Double.pi * AudioMeter.frequencies[channel] / 48000
            for i in 0..<48000 {
                let t = i - 24000 * channel
                let ramp = min(1.0, Double(max(0, min(t, 18000 - t))) / 500.0)
                samples[channel][i] = Float(0.04 * ramp * sin(step * Double(t)))
            }
        }
        try audio.write(from: buffer)
    }

    @MainActor static func testAudio(_ meter: AudioMeter) async throws {
        for _ in 0..<30 where meter.packets == 0 { try await Task.sleep(nanoseconds: 100_000_000) }
        if meter.packets == 0 {
            print("No completed audio sends yet. Checking whether a tone starts capture.")
        }
        try await playTone(meter)
    }

    @MainActor static func playTone(_ meter: AudioMeter) async throws {
        let path = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".caf")
        defer { try? FileManager.default.removeItem(at: path) }
        try makeTone(path)
        let start = meter.packets
        let bytes = meter.bytes
        let hits = meter.matches
        let player = Process()
        player.executableURL = URL(fileURLWithPath: "/usr/bin/afplay")
        player.arguments = [path.path]
        try player.run()
        while player.isRunning { try await Task.sleep(nanoseconds: 50_000_000) }
        try await Task.sleep(nanoseconds: 500_000_000)
        print(
            "afplay exit", player.terminationStatus, "audio sends", meter.packets - start,
            "PCM bytes", meter.bytes - bytes, "tone packets L997/R1573",
            meter.matches[0] - hits[0], meter.matches[1] - hits[1])
        fflush(stdout)
    }
}
