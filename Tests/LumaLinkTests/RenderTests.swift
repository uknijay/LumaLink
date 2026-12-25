import XCTest
import CoreVideo
@testable import LumaLink

final class RenderTests: XCTestCase {
    private let startCode = Data([0, 0, 0, 1])

    func testHEVCAnnexBConvertsNALLengthsAndSortsParameters() throws {
        let vps = Data([64, 1, 3])
        let sps = Data([66, 1, 2])
        let pps = Data([68, 1, 1])
        let slice = Data([38, 1, 0, 0, 3, 1, 32])
        var packet = Data()
        var expected = Data()
        for nal in [sps, pps, vps, slice] {
            packet.append(startCode)
            packet.append(nal)
            expected.append(contentsOf: [0, 0, 0, UInt8(nal.count)])
            expected.append(nal)
        }
        let access = try RenderAccessUnit(packet)
        XCTAssertEqual(access.parameters, [vps, sps, pps])
        XCTAssertEqual(access.bytes, expected)
    }

    func testHEVCRefusesMissingOrMalformedDataAndWaitsForKeyframe() throws {
        let decoder = RenderDecoder()
        let slice = startCode + Data([38, 1, 2])
        for input in [Data(), Data([0, 0, 1, 38, 1, 2]), startCode + Data([38, 0]),
                      startCode + Data([64, 1]), slice + startCode] {
            XCTAssertThrowsError(try RenderAccessUnit(input))
        }
        XCTAssertThrowsError(try decoder.decode(slice, keyframe: true))
        XCTAssertNil(try decoder.decode(slice, keyframe: false))
    }

    func testLosslessPaddedRowsArePreservedAcrossSizeChanges() throws {
        let decoder = RenderDecoder()
        for (width, height) in [(513, 19), (640, 64), (373, 31)] {
            var source: CVPixelBuffer?
            XCTAssertEqual(CVPixelBufferCreate(nil, width, height, kCVPixelFormatType_32BGRA,
                                               nil, &source), kCVReturnSuccess)
            let image = try XCTUnwrap(source)
            let expected = (0..<(width * height * 4)).map { UInt8(truncatingIfNeeded: $0 * 37) }
            let bytes = width * 4
            XCTAssertEqual(CVPixelBufferLockBaseAddress(image, []), kCVReturnSuccess)
            let base = try XCTUnwrap(CVPixelBufferGetBaseAddress(image))
            expected.withUnsafeBytes { raw in
                for row in 0..<height {
                    memcpy(base + row * CVPixelBufferGetBytesPerRow(image),
                           raw.baseAddress! + row * bytes, bytes)
                }
            }
            CVPixelBufferUnlockBaseAddress(image, [])
            let data = try CaptureLossless(width: width, height: height).encode(image)
            let restored = try XCTUnwrap(decoder.decode(data, keyframe: true))
            XCTAssertEqual(CVPixelBufferGetWidth(restored), width)
            XCTAssertEqual(CVPixelBufferGetHeight(restored), height)
            XCTAssertEqual(CVPixelBufferGetPixelFormatType(restored), kCVPixelFormatType_32BGRA)
            XCTAssertEqual(CVPixelBufferLockBaseAddress(restored, .readOnly), kCVReturnSuccess)
            defer { CVPixelBufferUnlockBaseAddress(restored, .readOnly) }
            let pixels = try XCTUnwrap(CVPixelBufferGetBaseAddress(restored))
            var actual = Data()
            for row in 0..<height {
                actual.append(Data(bytes: pixels + row * CVPixelBufferGetBytesPerRow(restored), count: bytes))
            }
            XCTAssertEqual(actual, Data(expected))
        }
    }

    func testLosslessRequiresExactByteCountAndCompleteStream() throws {
        var packets = [Data]()
        try CaptureEngine.synthetic(width: 128, height: 128, fps: 60, bitrate: 8_000_000,
                                    count: 1, lossless: true) { bytes, _ in packets.append(bytes) }
        let packet = try XCTUnwrap(packets.first)
        let decoder = RenderDecoder()
        XCTAssertThrowsError(try decoder.decode(packet, keyframe: false))
        XCTAssertThrowsError(try decoder.decode(packet.dropLast(), keyframe: true))
        XCTAssertThrowsError(try decoder.decode(packet + Data([0]), keyframe: true))
        for width in [0, 127, 129, 8193, UInt32.max] {
            var invalid = packet
            withUnsafeBytes(of: width.bigEndian) { invalid.replaceSubrange(4..<8, with: $0) }
            XCTAssertThrowsError(try decoder.decode(invalid, keyframe: true))
        }
        XCTAssertNotNil(try decoder.decode(packet, keyframe: true))
    }
}
