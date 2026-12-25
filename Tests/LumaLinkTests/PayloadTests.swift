import XCTest
import CoreGraphics
import AVFoundation
@testable import LumaLink

final class PayloadTests: XCTestCase {
    func testRemoteKeyPolicy() {
        let command = CGEventFlags.maskCommand.rawValue
        for key: UInt16 in [12, 13, 48] {
            XCTAssertFalse(InputPacket(action: .keyDown, key: key, flags: command).valid)
            XCTAssertTrue(InputPacket(action: .keyDown, key: key).valid)
        }
        XCTAssertTrue(InputPacket(action: .keyDown, key: 8, flags: command).valid)
        XCTAssertFalse(InputPacket(action: .move, flags: UInt64.max).valid)
    }

    func testAudioBoundaries() throws {
        func packet(_ value: Float) -> Data { withUnsafeBytes(of: value) { Data($0) + Data($0) } }
        XCTAssertNil(AudioPCM.decode(packet(.nan)))
        XCTAssertNil(AudioPCM.decode(packet(.infinity)))
        XCTAssertNil(AudioPCM.decode(Data(count: (AudioPCM.maxFrames + 1) * 8)))
        XCTAssertNil(AudioPCM.decode(Data(count: 9)))
        let result = try XCTUnwrap(AudioPCM.decode(packet(2)))
        withExtendedLifetime(result) { XCTAssertEqual(result.floatChannelData?[0][0], 1) }
    }

    func testHEVCConfigurationBoundaries() {
        let vps = Data([0,0,0,1,64,1,3])
        let slice = Data([0,0,0,1,38,1,2])
        for packet in [vps + slice, vps + vps + slice, slice + vps] {
            XCTAssertThrowsError(try RenderAccessUnit(packet))
        }
    }
}
