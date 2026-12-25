import AppKit
import Network
import XCTest

@testable import LumaLink

final class LinkTests: XCTestCase {
    func testLimits() {
        XCTAssertNil(Wire.header(Data([1, 2])))
        XCTAssertNil(Wire.header(Data([0, 0, 0, 0, 0])))
        XCTAssertNil(Wire.header(Data([Message.delta.rawValue, 255, 255, 255, 255])))
        XCTAssertNil(Wire.header(Data([Message.hello.rawValue, 0, 0, 16, 1])))
        XCTAssertNil(Wire.header(Wire.packet(.key)))
        let payload = Wire.packet(.delta, Data(count: 187459))
        XCTAssertEqual(Wire.header(payload.prefix(5))?.1, 187459)
        XCTAssertFalse(Panel(width: Int.max, height: 2880).valid)
        XCTAssertEqual(Panel(width: 5120, height: 2880).scaled(to: 3840), Panel(width: 3840, height: 2160))
        XCTAssertFalse(InputPacket(action: .keyDown, key: 53).valid)
        XCTAssertNil(
            InputPacket.normalized(
                CGPoint(x: 500, y: 10), in: CGSize(width: 1000, height: 1000),
                source: CGSize(width: 5120, height: 2880), clamp: false))
    }
    @MainActor func testPairing() async throws {
        for match in [true, false] {
            let listener = try NWListener(using: Wire.parameters(code: "good"))
            var receiver: Link?
            var sender: Link?
            var delivered = false
            var failed = false
            listener.newConnectionHandler = { connection in
                DispatchQueue.main.async {
                    receiver = Link(connection)
                    receiver?.received = { kind, d in
                        delivered = kind == .key && d == Data(repeating: 21, count: 1_500_000)
                    }
                    receiver?.lost = { _ in failed = true }
                    receiver?.start()
                }
            }
            listener.start(queue: .main)
            for _ in 0..<100 where listener.port?.rawValue ?? 0 == 0 {
                try await Task.sleep(nanoseconds: 20_000_000)
            }
            let port = try XCTUnwrap(listener.port)
            sender = Link(
                NWConnection(host: "::1", port: port, using: Wire.parameters(code: match ? "good" : "wrong")))
            sender?.ready = { [weak sender] in sender?.send(.key, Data(repeating: 21, count: 1_500_000)) }
            sender?.lost = { _ in failed = true }
            sender?.start()
            for _ in 0..<250 where !delivered && !failed { try await Task.sleep(nanoseconds: 20_000_000) }
            XCTAssertEqual(delivered, match)
            XCTAssertEqual(failed, !match)
            receiver?.close()
            sender?.close()
            listener.cancel()
        }
    }
    #if DEBUG
        @MainActor func testLiveDesktop() async throws {
            try XCTSkipUnless(
                ProcessInfo.processInfo.environment["LUMA_LIVE"] == "1", "Requires a logged-in desktop")
            _ = NSApplication.shared
            try XCTSkipUnless(CGPreflightScreenCaptureAccess(), "Screen Recording unavailable")
            let sender = Session()
            let receiver = Session()
            defer {
                sender.stop()
                receiver.stop()
                receiver.setRole(false)
            }
            receiver.diagnosticPanel = Panel(width: 5120, height: 2880)
            receiver.setRole(true)
            for _ in 0..<100 where receiver.ports.isEmpty { try await Task.sleep(nanoseconds: 50_000_000) }
            sender.manual = "::1:\(try XCTUnwrap(receiver.ports.values.first))"
            sender.code = receiver.secret
            sender.connect(nil)
            for _ in 0..<200 where receiver.decoded == 0 && sender.active {
                try await Task.sleep(nanoseconds: 50_000_000)
            }
            let id = try XCTUnwrap(sender.displayID, sender.status)
            XCTAssertEqual(receiver.decodedSize, receiver.diagnosticPanel)
            if let mode = CGDisplayCopyDisplayMode(id) {
                XCTAssertEqual(mode.pixelWidth, 5120)
                XCTAssertEqual(mode.pixelHeight, 2880)
            }
            XCTAssertGreaterThan(receiver.decoded, 0, receiver.status)
            sender.interrupt()
            try await Task.sleep(nanoseconds: 500_000_000)
            let count = receiver.decoded
            for _ in 0..<200 where receiver.decoded == count { try await Task.sleep(nanoseconds: 50_000_000) }
            XCTAssertEqual(id, sender.displayID)
            XCTAssertGreaterThan(receiver.decoded, count, "\(sender.status) / \(receiver.status)")
            sender.stop()
            for _ in 0..<40 where receiver.active { try await Task.sleep(nanoseconds: 50_000_000) }
            XCTAssertFalse(receiver.active)
        }
    #endif
}
