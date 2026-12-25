import Compression
import CoreVideo
import Foundation

/// One reusable compression workspace per stream. Only access from the lossless worker queue.
final class CaptureLossless {
    private let width: Int
    private let height: Int
    private let packedSize: Int
    private let capacity: Int
    private let workspace: UnsafeMutableRawPointer
    private let output: UnsafeMutablePointer<UInt8>
    private var packed: UnsafeMutablePointer<UInt8>?

    init(width: Int, height: Int) throws {
        let maximum = 64 * 1024 * 1024
        guard (1...8192).contains(width), (1...8192).contains(height), width * height * 4 <= maximum else {
            throw CaptureFailure("Lossless frames must fit in 64 MiB. Try a lower resolution.")
        }
        self.width = width
        self.height = height
        packedSize = width * height * 4
        // Leave space for LZ4 block headers and literals even on incompressible input.
        capacity = min(maximum, packedSize + packedSize / 100 + 1024)
        workspace = .allocate(byteCount: compression_encode_scratch_buffer_size(COMPRESSION_LZ4), alignment: 64)
        output = .allocate(capacity: capacity)
        let header = Array("LZ4B".utf8) + [width, height].flatMap { value in
            withUnsafeBytes(of: UInt32(value).bigEndian) { Array($0) }
        }
        header.withUnsafeBufferPointer { output.initialize(from: $0.baseAddress!, count: $0.count) }
    }

    deinit {
        workspace.deallocate()
        output.deallocate()
        packed?.deallocate()
    }

    func encode(_ image: CVPixelBuffer) throws -> Data {
        guard CVPixelBufferGetWidth(image) == width, CVPixelBufferGetHeight(image) == height,
              CVPixelBufferGetPixelFormatType(image) == kCVPixelFormatType_32BGRA,
              CVPixelBufferLockBaseAddress(image, .readOnly) == kCVReturnSuccess else {
            throw CaptureFailure("Expected a BGRA display surface.")
        }
        defer { CVPixelBufferUnlockBaseAddress(image, .readOnly) }
        let stride = CVPixelBufferGetBytesPerRow(image)
        let rowSize = width * 4
        guard let base = CVPixelBufferGetBaseAddress(image)?.assumingMemoryBound(to: UInt8.self),
              stride >= rowSize else { throw CaptureFailure("Invalid BGRA row layout.") }
        let source: UnsafeMutablePointer<UInt8>
        if stride == rowSize {
            source = base
        } else {
            let buffer = packed ?? .allocate(capacity: packedSize)
            packed = buffer
            for row in 0..<height { memcpy(buffer + row * rowSize, base + row * stride, rowSize) }
            source = buffer
        }
        let length = compression_encode_buffer(output + 12, capacity - 12, source, packedSize, workspace, COMPRESSION_LZ4)
        guard length > 0 else { throw CaptureFailure("LZ4 frame exceeds the wire limit.") }
        return Data(bytes: output, count: length + 12)
    }
}
