import Foundation
import VideoToolbox
import Compression
import CoreGraphics

enum RenderFailure: LocalizedError {
    case malformed
    case codec(String, OSStatus)
    case size

    var errorDescription: String? {
        switch self {
        case .malformed: return "Incomplete video frame. Waiting for a keyframe."
        case .size: return "Video dimensions exceed the receiver limit."
        case let .codec(operation, status): return "\(operation) failed (\(status)). Try a smaller display mode."
        }
    }

    static func check(_ status: OSStatus, _ operation: String) throws {
        if status != noErr { throw Self.codec(operation, status) }
    }
}

/// One access unit per packet. Every random-access packet carries VPS, SPS and PPS.
/// LumaLink sends exactly four bytes per Annex B prefix, so the buffer can be
/// converted to Apple's length-prefixed representation without moving NAL payloads.
struct RenderAccessUnit {
    let parameters: [Data]
    let block: CMBlockBuffer

    // Snapshot for diagnostics. The decoder consumes the owned block directly.
    var bytes: Data {
        var pointer: UnsafeMutablePointer<Int8>?
        var length = 0
        guard CMBlockBufferGetDataPointer(block, atOffset: 0, lengthAtOffsetOut: &length,
                                          totalLengthOut: nil, dataPointerOut: &pointer) == noErr,
              let pointer else { return Data() }
        return Data(bytes: pointer, count: length)
    }

    init(_ input: Data) throws {
        guard (6...32 * 1024 * 1024).contains(input.count) else { throw RenderFailure.malformed }
        // Convert in CoreMedia's own storage, avoiding an intermediate mutable
        // Data copy and the second copy into a separate sample buffer.
        var storage: CMBlockBuffer?
        try RenderFailure.check(CMBlockBufferCreateWithMemoryBlock(
            allocator: kCFAllocatorDefault, memoryBlock: nil, blockLength: input.count,
            blockAllocator: kCFAllocatorDefault, customBlockSource: nil, offsetToData: 0,
            dataLength: input.count, flags: kCMBlockBufferAssureMemoryNowFlag,
            blockBufferOut: &storage), "Allocating HEVC buffer")
        guard let storage else { throw RenderFailure.malformed }
        block = storage
        parameters = try Self.convert(input, in: storage)
    }

    private static func convert(_ input: Data, in storage: CMBlockBuffer) throws -> [Data] {
        var pointer: UnsafeMutablePointer<Int8>?
        var length = 0
        try RenderFailure.check(CMBlockBufferGetDataPointer(
            storage, atOffset: 0, lengthAtOffsetOut: &length, totalLengthOut: nil,
            dataPointerOut: &pointer), "Mapping HEVC buffer")
        guard let pointer, length == input.count else { throw RenderFailure.malformed }
        let raw = UnsafeMutableRawBufferPointer(start: pointer, count: length)
        input.copyBytes(to: raw)
        var sets = [Int: Data]()
        guard let p = raw.baseAddress?.assumingMemoryBound(to: UInt8.self),
              p[0] == 0, p[1] == 0, p[2] == 0, p[3] == 1 else { throw RenderFailure.malformed }
        var start = 0
        var hasSlice = false
        var count = 0
        while start < raw.count {
            guard start + 6 <= raw.count, count < 4096 else { throw RenderFailure.malformed }
            count += 1
            let payload = start + 4
            var position = payload + 3
            var end = raw.count
            while position < raw.count, let one = memchr(p + position, 1, raw.count - position) {
                let i = one - UnsafeMutableRawPointer(p)
                if p[i - 1] == 0, p[i - 2] == 0, p[i - 3] == 0 {
                    end = i - 3
                    break
                }
                position = i + 1
            }
            let size = end - payload
            guard size >= 2, p[payload] & 128 == 0, p[payload + 1] & 7 != 0 else {
                throw RenderFailure.malformed
            }
            let kind = Int(p[payload] >> 1)
            if (32...34).contains(kind) {
                guard !hasSlice, sets[kind] == nil, size <= 65535 else { throw RenderFailure.malformed }
                sets[kind] = Data(bytes: p + payload, count: size)
            }
            if kind < 32 { hasSlice = true }
            var length = UInt32(size).bigEndian
            memcpy(p + start, &length, 4)
            start = end
        }
        guard hasSlice, sets.isEmpty || sets.count == 3 else { throw RenderFailure.malformed }
        return sets.isEmpty ? [] : (32...34).compactMap { sets[$0] }
    }
}

/// Synchronous API for a single serial worker. Do not share a decoder between streams.
final class RenderDecoder {
    private var parameters = [Data]()
    private var session: VTDecompressionSession?
    private var format: CMVideoFormatDescription?
    private var index: Int64 = 0
    private let lossless = RenderLossless()

    deinit { reset() }

    private func reset() {
        if let session { VTDecompressionSessionInvalidate(session) }
        session = nil
        format = nil
        parameters = []
    }

    private func configure(_ sets: [Data]) throws {
        guard sets.count == 3 else { throw RenderFailure.malformed }
        guard sets != parameters || session == nil else { return }
        reset()
        // Retain the storage explicitly until CoreMedia has copied the parameter sets.
        let storage = sets.map { $0 as NSData }
        var description: CMVideoFormatDescription?
        let status = withExtendedLifetime(storage) {
            CMVideoFormatDescriptionCreateFromHEVCParameterSets(
                allocator: kCFAllocatorDefault, parameterSetCount: storage.count,
                parameterSetPointers: storage.map { $0.bytes.assumingMemoryBound(to: UInt8.self) },
                parameterSetSizes: storage.map(\.length), nalUnitHeaderLength: 4,
                extensions: nil, formatDescriptionOut: &description)
        }
        try RenderFailure.check(status, "Reading display format")
        guard let description else { throw RenderFailure.malformed }
        let size = CMVideoFormatDescriptionGetDimensions(description)
        guard (1...8192).contains(size.width), (1...8192).contains(size.height),
              size.width * size.height <= 8192 * 4320 else { throw RenderFailure.size }
        let options: [CFString: Any] = [kVTVideoDecoderSpecification_EnableHardwareAcceleratedVideoDecoder: true]
        let attributes: [CFString: Any] = [kCVPixelBufferIOSurfacePropertiesKey: [:] as [String: Any]]
        var next: VTDecompressionSession?
        try RenderFailure.check(VTDecompressionSessionCreate(
            allocator: kCFAllocatorDefault, formatDescription: description,
            decoderSpecification: options as CFDictionary,
            imageBufferAttributes: attributes as CFDictionary,
            outputCallback: nil, decompressionSessionOut: &next), "Starting HEVC decoder")
        guard let next else { throw RenderFailure.malformed }
        VTSessionSetProperty(next, key: kVTDecompressionPropertyKey_RealTime, value: kCFBooleanTrue)
        session = next
        format = description
        parameters = sets
    }

    func decode(_ data: Data, keyframe: Bool) throws -> CVPixelBuffer? {
        do {
            if data.starts(with: [0x4c, 0x5a, 0x34, 0x42]) {
                guard keyframe else { throw RenderFailure.malformed }
                if session != nil { reset() }
                return try lossless.decode(data)
            }
            guard keyframe || session != nil else { return nil }
            let frame = try RenderAccessUnit(data)
            guard keyframe || frame.parameters.isEmpty else { throw RenderFailure.malformed }
            if keyframe { try configure(frame.parameters) }
            guard let session, let format else { throw RenderFailure.malformed }
            let length = data.count
            var sample: CMSampleBuffer?
            var timing = CMSampleTimingInfo(duration: .invalid,
                                            presentationTimeStamp: CMTime(value: index, timescale: 60),
                                            decodeTimeStamp: .invalid)
            index &+= 1
            try RenderFailure.check(CMSampleBufferCreateReady(
                allocator: kCFAllocatorDefault, dataBuffer: frame.block, formatDescription: format,
                sampleCount: 1, sampleTimingEntryCount: 1, sampleTimingArray: &timing,
                sampleSizeEntryCount: 1, sampleSizeArray: [length], sampleBufferOut: &sample),
                "Preparing HEVC sample")
            guard let sample else { throw RenderFailure.malformed }
            var image: CVPixelBuffer?
            var result = noErr
            // Neither asynchronous nor temporal processing is allowed. Apple's API
            // guarantees that the handler finishes before this call returns.
            try RenderFailure.check(VTDecompressionSessionDecodeFrame(
                session, sampleBuffer: sample, flags: [], infoFlagsOut: nil
            ) { status, _, buffer, _, _ in
                result = status
                image = buffer
            }, "Submitting HEVC frame")
            try RenderFailure.check(result, "Decoding HEVC frame")
            guard let image else { throw RenderFailure.malformed }
            return image
        } catch {
            reset()
            throw error
        }
    }
}

/// Each LZ4B packet is independent. Decode directly to a pooled IOSurface on
/// standard display modes. Only padded display modes need a row-by-row copy.
private final class RenderLossless {
    private var pool: CVPixelBufferPool?
    private var width = 0
    private var height = 0
    private let color = CGColorSpace(name: CGColorSpace.sRGB)

    func decode(_ data: Data) throws -> CVPixelBuffer {
        let limit = 64 * 1024 * 1024
        guard (13...limit).contains(data.count) else { throw RenderFailure.malformed }
        return try data.withUnsafeBytes { (raw: UnsafeRawBufferPointer) in
            let w = Int(UInt32(bigEndian: raw.loadUnaligned(fromByteOffset: 4, as: UInt32.self)))
            let h = Int(UInt32(bigEndian: raw.loadUnaligned(fromByteOffset: 8, as: UInt32.self)))
            guard (1...8192).contains(w), (1...8192).contains(h), w * h * 4 <= limit else {
                throw RenderFailure.size
            }
            if pool == nil || width != w || height != h {
                let attributes: [CFString: Any] = [
                    kCVPixelBufferWidthKey: w, kCVPixelBufferHeightKey: h,
                    kCVPixelBufferPixelFormatTypeKey: kCVPixelFormatType_32BGRA,
                    kCVPixelBufferIOSurfacePropertiesKey: [:] as [String: Any]
                ]
                var newPool: CVPixelBufferPool?
                try RenderFailure.check(CVPixelBufferPoolCreate(nil, nil, attributes as CFDictionary, &newPool),
                                        "Creating lossless buffer pool")
                pool = newPool
                width = w
                height = h
            }
            guard let pool else { throw RenderFailure.malformed }
            var image: CVPixelBuffer?
            try RenderFailure.check(CVPixelBufferPoolCreatePixelBuffer(nil, pool, &image),
                                    "Allocating lossless frame")
            guard let image else { throw RenderFailure.malformed }
            try RenderFailure.check(CVPixelBufferLockBaseAddress(image, []), "Mapping lossless frame")
            defer { CVPixelBufferUnlockBaseAddress(image, []) }
            guard let base = CVPixelBufferGetBaseAddress(image)?.assumingMemoryBound(to: UInt8.self),
                  let source = raw.baseAddress?.advanced(by: 12).assumingMemoryBound(to: UInt8.self) else {
                throw RenderFailure.malformed
            }
            let rowBytes = w * 4
            let stride = CVPixelBufferGetBytesPerRow(image)
            let count = rowBytes * h
            let destination = stride == rowBytes ? base : UnsafeMutablePointer<UInt8>.allocate(capacity: count)
            defer { if stride != rowBytes { destination.deallocate() } }
            var stream = compression_stream(dst_ptr: destination, dst_size: count,
                                            src_ptr: source, src_size: data.count - 12, state: nil)
            guard compression_stream_init(&stream, COMPRESSION_STREAM_DECODE, COMPRESSION_LZ4)
                    == COMPRESSION_STATUS_OK else { throw RenderFailure.malformed }
            defer { compression_stream_destroy(&stream) }
            stream.src_ptr = source
            stream.src_size = data.count - 12
            stream.dst_ptr = destination
            stream.dst_size = count
            let flags = Int32(COMPRESSION_STREAM_FINALIZE.rawValue)
            var status = compression_stream_process(&stream, flags)
            guard stream.dst_size == 0 else { throw RenderFailure.malformed }
            if status == COMPRESSION_STATUS_OK {
                // The last output byte may fill the destination before the
                // decoder has consumed the end marker. Reject surplus pixels.
                var extra = UInt8(0)
                status = withUnsafeMutablePointer(to: &extra) { pointer in
                    stream.dst_ptr = pointer
                    stream.dst_size = 1
                    return compression_stream_process(&stream, flags)
                }
                guard stream.dst_size == 1 else { throw RenderFailure.malformed }
            }
            guard status == COMPRESSION_STATUS_END, stream.src_size == 0 else {
                throw RenderFailure.malformed
            }
            if stride != rowBytes {
                for y in 0..<h { memcpy(base + y * stride, destination + y * rowBytes, rowBytes) }
            }
            if let color { CVBufferSetAttachment(image, kCVImageBufferCGColorSpaceKey, color, .shouldPropagate) }
            return image
        }
    }
}
