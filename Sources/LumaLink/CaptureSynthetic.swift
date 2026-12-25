import Foundation
import VideoToolbox

extension CaptureEngine {
    /// A deterministic test source. Uses no Screen Recording permission or desktop data.
    static func synthetic(width: Int, height: Int, fps: Int, bitrate: Int, count: Int, lossless: Bool = false,
                          onFrame: @escaping (Data, Bool) -> Void) throws {
        guard count > 0 else { throw CaptureFailure("Expected a positive frame count.") }
        if lossless {
            let lz4 = try CaptureLossless(width: width, height: height)
            var pixelBuffer: CVPixelBuffer?
            guard CVPixelBufferCreate(nil, width, height, kCVPixelFormatType_32BGRA, nil, &pixelBuffer) == 0,
                  let image = pixelBuffer else { throw CaptureFailure("Could not create a test surface.") }
            for index in 0..<count {
                guard CVPixelBufferLockBaseAddress(image, []) == 0 else { throw CaptureFailure("Failed to lock test surface.") }
                let stride = CVPixelBufferGetBytesPerRow(image)
                memset(CVPixelBufferGetBaseAddress(image)!, Int32(index % 256), stride * height)
                CVPixelBufferUnlockBaseAddress(image, [])
                onFrame(try lz4.encode(image), true)
            }
            return
        }
        let encoder = try CaptureEncoder(width: width, height: height, fps: fps, bitrate: bitrate)
        let images = try [UInt8(52), 198].map { level -> CVPixelBuffer in
            var pixelBuffer: CVPixelBuffer?
            let attributes = [kCVPixelBufferIOSurfacePropertiesKey: [:]] as CFDictionary
            let status = CVPixelBufferCreate(nil, width, height, kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
                                             attributes, &pixelBuffer)
            guard status == 0, let image = pixelBuffer, CVPixelBufferLockBaseAddress(image, []) == 0 else {
                throw CaptureFailure("Could not prepare synthetic frame.")
            }
            defer { CVPixelBufferUnlockBaseAddress(image, []) }
            for plane in 0...1 {
                guard let base = CVPixelBufferGetBaseAddressOfPlane(image, plane) else {
                    throw CaptureFailure("Could not map test pixel buffer.")
                }
                let stride = CVPixelBufferGetBytesPerRowOfPlane(image, plane)
                let rows = CVPixelBufferGetHeightOfPlane(image, plane)
                memset(base, plane == 0 ? Int32(level) : 128, stride * rows)
                if plane == 0 { memset(base, 126, stride * (rows / 3)) }
            }
            return image
        }
        var failure: Error?
        for frame in 0..<count {
            try encoder.encode(images[frame % 2], pts: CMTime(value: Int64(frame), timescale: Int32(fps)),
                               keyframe: frame == 0 || frame == count / 2) { result in
                switch result {
                case let .success((data, key)): onFrame(data, key)
                case let .failure(error): failure = error
                }
            }
        }
        try CaptureFailure.check(VTCompressionSessionCompleteFrames(encoder.session, untilPresentationTimeStamp: .invalid),
                                 "Finish synthetic sequence")
        if let failure { throw failure }
    }
}
