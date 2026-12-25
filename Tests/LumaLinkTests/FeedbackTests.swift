import XCTest
@testable import LumaLink

final class FeedbackTests: XCTestCase {
    func testFeedbackBounds() {
        for n in [0, 9, 11, 512] {
            XCTAssertNil(FrameFeedback(Data(count: n)))
            XCTAssertNil(Wire.header(Wire.packet(.feedback, Data(count: n)).prefix(5)))
        }
        let bytes = FrameFeedback(number: 256, playbackMS: 41.8).data
        XCTAssertEqual(Wire.header(Wire.packet(.feedback, bytes).prefix(5))?.1, 10)
        XCTAssertEqual(FrameFeedback(bytes)?.number, 256)
        XCTAssertEqual(FrameFeedback(bytes)?.audioMS, 42)
        XCTAssertNil(FrameFeedback(number: 1, playbackMS: .nan).audioMS)
    }

    func testReplayAndGaps() throws {
        var stats = FrameMetrics()
        for _ in 0..<3 { stats.record(1) }
        for id: UInt64 in [0, 4, 1, 3, 3, 2] {
            stats.acknowledge(FrameFeedback(number: id, playbackMS: nil), now: 1.05)
        }
        XCTAssertEqual(stats.delivered, 2)
        XCTAssertEqual(stats.skipped, 1)
        XCTAssertEqual(try XCTUnwrap(stats.medianMS), 50, accuracy: 0.01)
        stats.nextInterval()
        XCTAssertNil(stats.medianMS)
        XCTAssertEqual(stats.delivered, 0)
        XCTAssertEqual(stats.skipped, 1)
    }
}
