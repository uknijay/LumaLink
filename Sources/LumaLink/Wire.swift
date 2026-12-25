import CryptoKit
import Foundation
import Network
import Security

enum Message: UInt8 {
    case hello = 1
    case panel, key, delta, ping, pong, refresh, bye, busy, stats, input, audio, soundEnabled, brightness, feedback, soundDisabled
}
struct Panel: Codable, Equatable {
    let width, height: Int
    var valid: Bool {
        (320...8192).contains(width) && (200...8192).contains(height) && width * height <= 33_177_600
    }
    func scaled(to maxWidth: Int) -> Panel {
        let ratio = min(1, Double(maxWidth) / Double(width), 2880 / Double(height))
        func even(_ n: Int) -> Int { Int(Double(n) * ratio) / 2 * 2 }
        return Panel(width: even(width), height: even(height))
    }
}
enum Wire {
    static let service = "_lumalink._tcp"
    static let maxFrame = 64 * 1024 * 1024
    static func parameters(code: String, wired: Bool = false) -> NWParameters {
        let tcp = NWProtocolTCP.Options()
        tcp.noDelay = true
        tcp.connectionTimeout = 6
        let tls = NWProtocolTLS.Options()
        let options = tls.securityProtocolOptions
        let key = Data(SHA256.hash(data: Data(("LumaLink-v1/" + code).utf8)))
        let identity = Data("LumaLink-v1".utf8)
        sec_protocol_options_add_pre_shared_key(
            options, key.withUnsafeBytes { DispatchData(bytes: $0) } as __DispatchData,
            identity.withUnsafeBytes { DispatchData(bytes: $0) } as __DispatchData)
        sec_protocol_options_set_min_tls_protocol_version(options, .TLSv12)
        sec_protocol_options_set_max_tls_protocol_version(options, .TLSv12)
        sec_protocol_options_append_tls_ciphersuite(options, tls_ciphersuite_t(rawValue: 0x00A8)!)
        let p = NWParameters(tls: tls, tcp: tcp)
        if wired { p.requiredInterfaceType = .wiredEthernet }
        p.serviceClass = .interactiveVideo
        return p
    }
    static func packet(_ kind: Message, _ data: Data = Data()) -> Data {
        var size = UInt32(data.count).bigEndian
        var bytes = Data([kind.rawValue])
        withUnsafeBytes(of: &size) { bytes.append(contentsOf: $0) }
        bytes.append(data)
        return bytes
    }
    static func header(_ d: Data) -> (Message, Int)? {
        guard d.count == 5, let type = Message(rawValue: d[d.startIndex]) else { return nil }
        let n = d.dropFirst().reduce(0) { ($0 << 8) | Int($1) }
        let valid: Bool
        switch type {
        case .key, .delta: valid = (1...maxFrame).contains(n)
        case .audio: valid = (8...65_528).contains(n) && n.isMultiple(of: 8)
        case .hello, .panel, .stats, .input: valid = (1...512).contains(n)
        case .feedback: valid = n == 10
        case .brightness: valid = n == 1
        case .ping, .pong, .refresh, .bye, .busy, .soundEnabled, .soundDisabled: valid = n == 0
        }
        guard valid else { return nil }
        return (type, n)
    }
}

// All state and callbacks are serialized on main. Network.framework performs I/O.
final class Link {
    let connection: NWConnection
    var permittedMessages: Set<Message>?
    var ready: () -> Void = {}
    var received: (Message, Data) -> Void = { _, _ in }
    var lost: (String) -> Void = { _ in }
    private(set) var ended = false
    #if DEBUG
        var audioObserver: ((Data) -> Void)?
    #endif
    private var audioQueue = 0
    private(set) var pending = 0
    private(set) var pendingVideoBytes = 0
    private(set) var lastRead = ProcessInfo.processInfo.systemUptime
    init(_ connection: NWConnection) { self.connection = connection }
    func start() {
        connection.stateUpdateHandler = { [weak self] state in
            guard let self, !self.ended else { return }
            switch state {
            case .ready:
                self.ready()
                self.readHeader()
            case .failed(let error): self.finish(error.localizedDescription)
            case .cancelled: self.finish("Closed")
            default: break
            }
        }
        connection.start(queue: .main)
    }
    func finish(_ reason: String) {
        guard !ended else { return }
        ended = true
        connection.cancel()
        lost(reason)
    }
    func close() {
        guard !ended else { return }
        ended = true
        connection.send(
            content: Wire.packet(.bye), completion: .contentProcessed { [connection] _ in connection.cancel() })
        DispatchQueue.main.asyncAfter(deadline: .now() + 1) { [connection] in connection.cancel() }
    }
    func send(_ kind: Message, _ data: Data = Data()) {
        guard !ended else { return }
        if kind == .audio {
            guard audioQueue < 3 else { return }
            audioQueue += 1
        }
        let frame = kind == .delta || kind == .key
        if frame {
            pending += 1
            pendingVideoBytes += data.count
        }
        #if DEBUG
            let audioData = kind == .audio ? data : nil
        #endif
        connection.send(
            content: Wire.packet(kind, data),
            completion: .contentProcessed { [weak self] error in
                if kind == .audio { self?.audioQueue -= 1 }
                #if DEBUG
                    if error == nil, let audioData { self?.audioObserver?(audioData) }
                #endif
                if frame {
                    self?.pending -= 1
                    self?.pendingVideoBytes -= data.count
                }
                if let error { self?.finish(error.localizedDescription) }
            })
    }
    private func readHeader() {
        read(5) { [weak self] bytes in
            guard let self, let (kind, n) = Wire.header(bytes),
                  self.permittedMessages?.contains(kind) ?? true else {
                self?.finish("Invalid header")
                return
            }
            if n == 0 {
                self.deliver(kind, Data())
            } else {
                self.read(n) { [weak self] in self?.deliver(kind, $0) }
            }
        }
    }
    private func deliver(_ kind: Message, _ data: Data) {
        lastRead = ProcessInfo.processInfo.systemUptime
        received(kind, data)
        if !ended { readHeader() }
    }
    private func read(_ n: Int, completion: @escaping (Data) -> Void) {
        connection.receive(minimumIncompleteLength: n, maximumLength: n) { [weak self] data, _, _, error in
            guard let self, !self.ended else { return }
            guard let data, data.count == n else {
                self.finish(error?.localizedDescription ?? "Stream ended")
                return
            }
            completion(data)
        }
    }
}
