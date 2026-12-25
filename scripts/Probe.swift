import AppKit
import CoreVideo
import Network

@main
struct Probe {
    @MainActor static func main() async {
        do { try await run() } catch {
            print(error)
            exit(1)
        }
    }
    @MainActor static func run() async throws {
        if CommandLine.arguments.contains("--pulse"), let token = CommandLine.arguments.last,
            let id = UInt32(token) {
            _ = NSApplication.shared
            guard let target = NSScreen.screens.first(where: { $0.number == id }) else {
                throw CaptureFailure("Test screen missing")
            }
            let win = NSWindow(contentRect: target.frame, styleMask: .borderless, backing: .buffered, defer: false)
            win.isReleasedWhenClosed = false
            win.setFrame(target.frame, display: true)
            win.orderFrontRegardless()
            for i in 0..<300 {
                win.backgroundColor = NSColor(hue: Double(i % 100) / 100, saturation: 0.7, brightness: 0.8, alpha: 1)
                win.display()
                try await Task.sleep(nanoseconds: 15_000_000)
            }
            win.close()
            return
        }
        for raw in [false, true] {
            var packets = [(Data, Bool)]()
            try CaptureEngine.synthetic(
                width: 5120, height: 2880, fps: 60, bitrate: 180_000_000, count: 12, lossless: raw
            ) { packets.append(($0, $1)) }
            precondition(packets.count == 12)
            let decoder = RenderDecoder()
            for (data, key) in packets {
                let decoded = try decoder.decode(data, keyframe: key)
                precondition(
                    decoded.map(CVPixelBufferGetWidth) == 5120 && decoded.map(CVPixelBufferGetHeight) == 2880)
            }
            print(raw ? "LZ4" : "HEVC", "12/12 decoded at 5K")
        }
        precondition(Wire.header(Data([Message.delta.rawValue, 255, 255, 255, 255])) == nil)
        for match in [true, false] {
            let listener = try NWListener(using: Wire.parameters(code: "good"))
            var receiver: Link?
            var delivered = false
            var failed = false
            listener.newConnectionHandler = { connection in
                MainActor.assumeIsolated {
                    print("accepted")
                    receiver = Link(connection)
                    receiver?.received = { kind, d in
                        print(kind, d.count)
                        delivered = kind == .key && d == Data(repeating: 21, count: 1_500_000)
                    }
                    receiver?.lost = {
                        print("receiver", $0)
                        failed = true
                    }
                    receiver?.start()
                }
            }
            listener.start(queue: .main)
            for _ in 0..<100 where listener.port?.rawValue ?? 0 == 0 {
                try await Task.sleep(nanoseconds: 20_000_000)
            }
            print("Port", listener.port as Any)
            let sender = Link(
                NWConnection(
                    host: "127.0.0.1", port: listener.port!,
                    using: Wire.parameters(code: match ? "good" : "wrong")))
            sender.ready = { [weak sender] in
                print("ready")
                sender?.send(.key, Data(repeating: 21, count: 1_500_000))
            }
            sender.lost = {
                print("sender", $0)
                failed = true
            }
            sender.start()
            for _ in 0..<250 where !delivered && !failed { try await Task.sleep(nanoseconds: 20_000_000) }
            print(
                "pair", match, delivered, failed, sender.connection.state, receiver?.connection.state as Any,
                sender.pending)
            guard delivered == match, failed != match else { throw CaptureFailure("Pairing result unexpected") }
            receiver?.close()
            sender.close()
            listener.cancel()
        }
        print("Matching pairing code accepted, wrong code rejected")
        guard CommandLine.arguments.contains("--live") else { return }
        _ = NSApplication.shared
        guard CGPreflightScreenCaptureAccess() else { throw CaptureFailure("Screen Recording required") }
        let sender = Session()
        let receiver = Session()
        defer {
            sender.stop()
            receiver.stop()
            receiver.setRole(false)
        }
        let target = CommandLine.arguments.contains("--4k") ? Panel(width: 3840, height: 2160) : Panel(width: 5120, height: 2880)
        receiver.diagnosticPanel = target
        receiver.setRole(true)
        for _ in 0..<100 where receiver.ports.isEmpty { try await Task.sleep(nanoseconds: 50_000_000) }
        guard let port = receiver.ports.values.first else { throw CaptureFailure(receiver.status) }
        sender.manual = "127.0.0.1:\(port)"
        sender.code = receiver.secret
        if CommandLine.arguments.contains("--bonjour") {
            for _ in 0..<100 where sender.peers.isEmpty { try await Task.sleep(nanoseconds: 50_000_000) }
            guard let peer = sender.peers.first(where: { $0.id.hasSuffix(receiver.discoverySuffix) }) else {
                throw CaptureFailure("Local Bonjour service did not appear")
            }
            print("Discovered receiver")
            sender.connect(peer)
        } else {
            sender.connect(nil)
        }
        for _ in 0..<200 where receiver.decoded == 0 && sender.active {
            try await Task.sleep(nanoseconds: 50_000_000)
        }
        guard let id = sender.displayID, receiver.decodedSize == receiver.diagnosticPanel else {
            throw CaptureFailure(sender.status + " / " + receiver.status)
        }
        try await Task.sleep(nanoseconds: 800_000_000)
        print(
            "Virtual screen", id, "mode", CGDisplayCopyDisplayMode(id) as Any, "decoded", receiver.decoded,
            receiver.decodedSize as Any)
        let inspector = Process()
        inspector.executableURL = URL(fileURLWithPath: "/usr/sbin/system_profiler")
        inspector.arguments = ["SPDisplaysDataType"]
        try inspector.run()
        while inspector.isRunning { try await Task.sleep(nanoseconds: 200_000_000) }
        if CommandLine.arguments.contains("--motion") {
            let pulse = Process()
            pulse.executableURL = Bundle.main.executableURL
            pulse.arguments = ["--pulse", String(id)]
            let start = ProcessInfo.processInfo.systemUptime
            let before = receiver.decoded
            try pulse.run()
            while pulse.isRunning { try await Task.sleep(nanoseconds: 20_000_000) }
            guard pulse.terminationStatus == 0 else { throw CaptureFailure("Motion test failed") }
            let elapsed = ProcessInfo.processInfo.systemUptime - start
            print("Colour pulse", receiver.decoded - before, "decoded over", elapsed, "seconds")
        }
        sender.interrupt()
        try await Task.sleep(nanoseconds: 500_000_000)
        let count = receiver.decoded
        for _ in 0..<200 where receiver.decoded == count { try await Task.sleep(nanoseconds: 50_000_000) }
        guard id == sender.displayID, receiver.decoded > count else {
            throw CaptureFailure(sender.status + " / " + receiver.status)
        }
        print("Reconnected with unchanged ID and new frames")
        sender.stop()
        for _ in 0..<40 where receiver.active { try await Task.sleep(nanoseconds: 50_000_000) }
        precondition(!receiver.active)
        print("Disconnected cleanly")
    }
}
