import Foundation
import VideoToolbox

struct CaptureFailure: LocalizedError {
    let errorDescription: String?
    init(_ message: String) { errorDescription = message }
    static func check(_ status: OSStatus, _ operation: String) throws {
        if status != noErr { throw CaptureFailure("\(operation) failed (\(status)).") }
    }
}

/// Submit frames and change settings on one queue. VideoToolbox emits samples on its own queue.
final class CaptureEncoder {
    let session: VTCompressionSession
    private let interval: CMTime

    init(width: Int, height: Int, fps: Int, bitrate: Int) throws {
        guard (2...8192).contains(width), (2...8192).contains(height),
              width.isMultiple(of: 2), height.isMultiple(of: 2),
              (1...240).contains(fps), (1...Int(Int32.max)).contains(bitrate) else {
            throw CaptureFailure("Invalid HEVC output size, frame rate or bitrate.")
        }
        interval = CMTime(value: 1, timescale: Int32(fps))
        let options = [kVTVideoEncoderSpecification_EnableHardwareAcceleratedVideoEncoder: true] as CFDictionary
        var created: VTCompressionSession?
        let status = VTCompressionSessionCreate(allocator: nil, width: Int32(width), height: Int32(height),
            codecType: kCMVideoCodecType_HEVC, encoderSpecification: options, imageBufferAttributes: nil,
            compressedDataAllocator: nil, outputCallback: nil, refcon: nil, compressionSessionOut: &created)
        guard status == noErr, let created else {
            throw CaptureFailure("HEVC unavailable at \(width)×\(height) (\(status)). Try a lower resolution.")
        }
        session = created
        try CaptureFailure.check(VTSessionSetProperty(session, key: kVTCompressionPropertyKey_RealTime,
                                                       value: kCFBooleanTrue), "Real-time encoding")
        try CaptureFailure.check(VTSessionSetProperty(session, key: kVTCompressionPropertyKey_AllowFrameReordering,
                                                       value: kCFBooleanFalse), "Disable B frames")
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_ProfileLevel, value: kVTProfileLevel_HEVC_Main_AutoLevel)
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_ExpectedFrameRate, value: fps as NSNumber)
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_MaxKeyFrameInterval, value: (fps * 2) as NSNumber)
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_MaxFrameDelayCount, value: 1 as NSNumber)
        try setBitrate(bitrate)
        try CaptureFailure.check(VTCompressionSessionPrepareToEncodeFrames(session), "Prepare \(width)×\(height) HEVC")
    }

    deinit { VTCompressionSessionInvalidate(session) }

    func setBitrate(_ bps: Int) throws {
        try CaptureFailure.check(VTSessionSetProperty(session, key: kVTCompressionPropertyKey_AverageBitRate,
                                                       value: bps as NSNumber), "Set HEVC bitrate")
    }

    func encode(_ image: CVPixelBuffer, pts: CMTime, keyframe: Bool,
                completion: @escaping (Result<(Data, Bool), Error>) -> Void) throws {
        let options = keyframe ? [kVTEncodeFrameOptionKey_ForceKeyFrame: true] as CFDictionary : nil
        let status = VTCompressionSessionEncodeFrame(session, imageBuffer: image, presentationTimeStamp: pts,
                                                     duration: interval, frameProperties: options, infoFlagsOut: nil) {
            status, flags, sample in
            do {
                try CaptureFailure.check(status, "HEVC output")
                guard let sample, !flags.contains(.frameDropped) else {
                    throw CaptureFailure("Encoder dropped a frame.")
                }
                completion(.success(try Self.annexB(sample)))
            } catch { completion(.failure(error)) }
        }
        try CaptureFailure.check(status, "HEVC input")
    }

    /// VideoToolbox emits length-prefixed NALs. Include the decoder configuration on every random-access frame.
    private static func annexB(_ sample: CMSampleBuffer) throws -> (Data, Bool) {
        let invalid = CaptureFailure("Unexpected HEVC sample format.")
        guard let format = sample.formatDescription, let buffer = sample.dataBuffer else { throw invalid }
        let attachments = CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: false) as? [[CFString: Any]]
        let key = attachments?.first?[kCMSampleAttachmentKey_NotSync] as? Bool != true
        let size = CMBlockBufferGetDataLength(buffer)
        guard size > 4 else { throw invalid }
        var packet = Data(capacity: size + (key ? 512 : 0))
        if key {
            var count = 0
            var header: Int32 = 0
            guard CMVideoFormatDescriptionGetHEVCParameterSetAtIndex(format, parameterSetIndex: 0,
                parameterSetPointerOut: nil, parameterSetSizeOut: nil, parameterSetCountOut: &count,
                nalUnitHeaderLengthOut: &header) == noErr, header == 4, count >= 3 else { throw invalid }
            for index in 0..<count {
                var bytes: UnsafePointer<UInt8>?
                var length = 0
                guard CMVideoFormatDescriptionGetHEVCParameterSetAtIndex(format, parameterSetIndex: index,
                    parameterSetPointerOut: &bytes, parameterSetSizeOut: &length, parameterSetCountOut: nil,
                    nalUnitHeaderLengthOut: nil) == noErr, let bytes, length > 0 else { throw invalid }
                packet.append(contentsOf: [0, 0, 0, 1])
                packet.append(bytes, count: length)
            }
        }
        let prefix = packet.count
        // Append contiguous compressed samples directly instead of zero-filling and then copying.
        var source: UnsafeMutablePointer<Int8>?
        var contiguous = 0
        if CMBlockBufferGetDataPointer(buffer, atOffset: 0, lengthAtOffsetOut: &contiguous,
                                       totalLengthOut: nil, dataPointerOut: &source) == noErr,
           contiguous == size, let source {
            packet.append(UnsafeRawPointer(source).assumingMemoryBound(to: UInt8.self), count: size)
        } else {
            packet.count += size
            try packet.withUnsafeMutableBytes { (raw: UnsafeMutableRawBufferPointer) in
                guard let start = raw.baseAddress?.advanced(by: prefix),
                      CMBlockBufferCopyDataBytes(buffer, atOffset: 0, dataLength: size, destination: start) == noErr
                else { throw invalid }
            }
        }
        try packet.withUnsafeMutableBytes { (raw: UnsafeMutableRawBufferPointer) in
            guard let start = raw.baseAddress?.advanced(by: prefix) else { throw invalid }
            var offset = 0
            while offset < size {
                guard size - offset >= 4 else { throw invalid }
                let length = Int(UInt32(bigEndian: start.loadUnaligned(fromByteOffset: offset, as: UInt32.self)))
                guard length > 0, length <= size - offset - 4 else { throw invalid }
                start.storeBytes(of: UInt32(1).bigEndian, toByteOffset: offset, as: UInt32.self)
                offset += 4 + length
            }
        }
        return (packet, key)
    }
}
