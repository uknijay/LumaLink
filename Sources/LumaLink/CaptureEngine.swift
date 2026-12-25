import Foundation
import ScreenCaptureKit
import VideoToolbox

/// One instance per stream. All capture state and client callbacks live on the sample queue.
final class CaptureEngine: NSObject, SCStreamOutput, SCStreamDelegate {
    /// Configure before start. A running stream never changes pixel format.
    var lossless = false
    /// Capture uptime and cumulative local frame losses, delivered synchronously before onFrame.
    var deliveryTiming: ((Double, Int) -> Void)?
    private var capturedAt = 0.0
    private var discarded = 0
    private let worker = DispatchQueue(label: "LumaLink.lossless", qos: .userInteractive)
    private var lz4: CaptureLossless?
    private let queue = DispatchQueue(label: "LumaLink.capture", qos: .userInteractive)
    private var stream: SCStream?
    private var encoder: CaptureEncoder?
    private var deliver: ((Data, Bool) -> Void)?
    private var report: ((String) -> Void)?
    private var ended = false
    private var latest: CVPixelBuffer?
    private var dirty = false
    private var needsKey = true
    private var inFlight = 0
    private var consecutiveErrors = 0
    private var flushScheduled = false
    private var completed: UInt64 = 0

    func start(displayID: CGDirectDisplayID, width: Int, height: Int, fps: Int, bitrate: Int,
               onFrame: @escaping (Data, Bool) -> Void, onError: @escaping (String) -> Void) async throws {
        // A newly attached virtual display can take a moment to reach ScreenCaptureKit.
        var source: SCDisplay?
        for attempt in 0..<12 {
            try Task.checkCancellation()
            guard !queue.sync(execute: { ended || stream != nil }) else { throw CancellationError() }
            if attempt > 0 { try await Task.sleep(nanoseconds: 125_000_000) }
            let inventory = try await SCShareableContent.excludingDesktopWindows(true, onScreenWindowsOnly: true)
            source = inventory.displays.first { $0.displayID == displayID }
            if source != nil { break }
        }
        guard let source else { throw CaptureFailure("Display unavailable. Check Screen Recording access and reconnect.") }
        guard (1...240).contains(fps) else { throw CaptureFailure("Invalid display refresh rate.") }
        let raw = lossless ? try CaptureLossless(width: width, height: height) : nil
        let codec = lossless ? nil : try CaptureEncoder(width: width, height: height, fps: fps, bitrate: bitrate)
        let config = SCStreamConfiguration()
        config.width = width
        config.height = height
        config.minimumFrameInterval = CMTime(value: 1, timescale: Int32(fps))
        config.queueDepth = 4
        config.showsCursor = true
        config.capturesAudio = false
        if lossless {
            config.pixelFormat = kCVPixelFormatType_32BGRA
            config.colorSpaceName = CGColorSpace.sRGB
        } else {
            config.pixelFormat = kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
            config.colorSpaceName = CGColorSpace.itur_709
            config.colorMatrix = kCVImageBufferYCbCrMatrix_ITU_R_709_2
        }
        if #available(macOS 14.0, *) {
            config.preservesAspectRatio = true
            config.captureResolution = .best
        }
        let filter = SCContentFilter(display: source, excludingWindows: [])
        let capture = SCStream(filter: filter, configuration: config, delegate: self)
        try capture.addStreamOutput(self, type: .screen, sampleHandlerQueue: queue)
        try queue.sync {
            guard !ended, stream == nil else { throw CancellationError() }
            stream = capture
            encoder = codec
            lz4 = raw
            deliver = onFrame
            report = onError
        }
        do {
            try await capture.startCapture()
            try Task.checkCancellation()
            guard queue.sync(execute: { stream === capture }) else {
                try? await capture.stopCapture()
                throw CancellationError()
            }
        } catch {
            stop()
            throw error
        }
    }

    func stop() { queue.async { self.finish() } }

    private func finish() {
        ended = true
        stream?.stopCapture(completionHandler: nil)
        stream = nil
        encoder = nil
        lz4 = nil
        latest = nil
        report = nil
        deliver = nil
        deliveryTiming = nil
    }

    func requestKeyframe() {
        queue.async {
            self.needsKey = true
            // Static desktops may produce only idle events. Replay the last surface immediately.
            self.submit()
        }
    }

    func setBitrate(_ bps: Int) {
        queue.async {
            guard bps > 0, bps <= Int32.max else { return }
            do { try self.encoder?.setBitrate(bps) }
            catch { self.report?(error.localizedDescription) }
        }
    }

    func stream(_ stream: SCStream, didStopWithError error: Error) {
        queue.async {
            guard self.stream === stream else { return }
            self.report?(error.localizedDescription)
            self.finish()
        }
    }

    func stream(_ stream: SCStream, didOutputSampleBuffer sample: CMSampleBuffer, of type: SCStreamOutputType) {
        guard stream === self.stream, type == .screen, sample.isValid,
              let info = CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: false)
                as? [[SCStreamFrameInfo: Any]], let raw = info.first?[.status] as? Int,
              let status = SCFrameStatus(rawValue: raw) else { return }
        switch status {
        case .complete, .started:
            guard let image = sample.imageBuffer else { return }
            if dirty { discarded += 1 }
            // ScreenCaptureKit's displayTime is the WindowServer event in mach absolute ticks.
            // Frame PTS may be on a different timeline. Fall back to sample arrival if needed.
            let arrival = ProcessInfo.processInfo.systemUptime
            capturedAt = arrival
            if let ticks = info.first?[.displayTime] as? UInt64, ticks > 0 {
                let displayTime = CMClockMakeHostTimeFromSystemUnits(ticks).seconds
                if displayTime <= arrival, arrival - displayTime < 5 { capturedAt = displayTime }
            }
            latest = image
            dirty = true
            submit()
        case .idle: break
        default:
            if dirty { discarded += 1 }
            dirty = false
            latest = nil
            needsKey = true
        }
    }

    /// Drop stale input, never an encoded dependency. Retain only one waiting surface.
    private func submit() {
        guard let latest, dirty || needsKey else { return }
        let timestamp = capturedAt
        if let lz4 {
            guard inFlight == 0 else { return }
            dirty = false
            needsKey = false
            inFlight += 1
            worker.async {
                let result = Result { (try lz4.encode(latest), true) }
                self.queue.async { self.complete(result, timestamp: timestamp) }
            }
            return
        }
        // Two inputs keep the encoder busy without an extra queued frame on saturated hardware.
        guard let encoder, inFlight < 2 else { return }
        let force = needsKey
        dirty = false
        needsKey = false
        inFlight += 1
        do {
            try encoder.encode(latest, pts: CMClockGetTime(CMClockGetHostTimeClock()), keyframe: force) {
                [weak self] result in
                self?.queue.async { [weak self] in self?.complete(result, timestamp: timestamp) }
            }
            scheduleIdleFlush()
        } catch {
            complete(.failure(error), timestamp: timestamp)
        }
    }

    // Some software encoders may buffer until another frame arrives, even in real-time mode.
    // Flush only after a quiet interval with outstanding work, never on every input.
    private func scheduleIdleFlush() {
        guard !flushScheduled else { return }
        flushScheduled = true
        let previous = completed
        queue.asyncAfter(deadline: .now() + .milliseconds(100)) { [weak self] in
            guard let self else { return }
            self.flushScheduled = false
            guard let encoder = self.encoder, self.inFlight > 0 else { return }
            guard previous == self.completed else { self.scheduleIdleFlush(); return }
            let status = VTCompressionSessionCompleteFrames(encoder.session, untilPresentationTimeStamp: .invalid)
            if status != noErr {
                self.report?("HEVC flush failed (\(status)).")
                self.finish()
            }
        }
    }

    private func complete(_ result: Result<(Data, Bool), Error>, timestamp: Double) {
        guard !ended else { return }
        inFlight -= 1
        completed &+= 1
        switch result {
        case let .success((data, key)):
            consecutiveErrors = 0
            deliveryTiming?(timestamp, discarded)
            deliver?(data, key)
        case let .failure(error):
            discarded += 1
            consecutiveErrors += 1
            guard consecutiveErrors < 4 else {
                report?(error.localizedDescription)
                finish()
                return
            }
            needsKey = true
        }
        submit()
    }
}
