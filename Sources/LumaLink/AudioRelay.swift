import AVFoundation
import ScreenCaptureKit

/// One wire packet is two equal planes of little-endian Float32 samples.
/// Supported Macs are little-endian. There is no microphone stream.
enum AudioPCM {
    static let rate = 48_000
    static let maxFrames = 8_191
    static let format = AVAudioFormat(standardFormatWithSampleRate: Double(rate), channels: 2)!

    static func encode(_ pcm: AVAudioPCMBuffer) -> Data? {
        let n = Int(pcm.frameLength)
        guard (1...maxFrames).contains(n), pcm.format.sampleRate == Double(rate),
              pcm.format.channelCount == 2, let planes = pcm.floatChannelData else { return nil }
        let planeBytes = n * MemoryLayout<Float>.size
        var packet = Data(capacity: 2 * planeBytes)
        for channel in 0..<2 {
            if pcm.stride == 1 {
                packet.append(UnsafeRawPointer(planes[channel]).assumingMemoryBound(to: UInt8.self), count: planeBytes)
            } else {
                for i in 0..<n {
                    withUnsafeBytes(of: planes[channel][i * pcm.stride]) { packet.append(contentsOf: $0) }
                }
            }
        }
        return packet
    }

    static func decode(_ packet: Data) -> AVAudioPCMBuffer? {
        let frames = packet.count / 8
        guard (1...maxFrames).contains(frames), packet.count % 8 == 0,
              let pcm = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(frames)),
              let planes = pcm.floatChannelData else { return nil }
        pcm.frameLength = AVAudioFrameCount(frames)
        let planeBytes = frames * MemoryLayout<Float>.size
        for channel in 0..<2 {
            let start = packet.startIndex + channel * planeBytes
            packet.copyBytes(to: UnsafeMutableRawPointer(planes[channel]).assumingMemoryBound(to: UInt8.self),
                             from: start..<(start + planeBytes))
            for i in 0..<frames {
                let value = planes[channel][i]
                guard value.isFinite else { return nil }
                planes[channel][i] = max(-1, min(1, value))
            }
        }
        return pcm
    }
}

private struct AudioFailure: LocalizedError {
    let errorDescription: String?
    init(_ reason: String) { errorDescription = reason }
}

private final class AudioOutput: NSObject, SCStreamOutput, SCStreamDelegate {
    let callback: (Result<Data, Error>) -> Void
    init(callback: @escaping (Result<Data, Error>) -> Void) { self.callback = callback }

    func stream(_ stream: SCStream, didStopWithError error: Error) { callback(.failure(error)) }

    func stream(_ stream: SCStream, didOutputSampleBuffer sample: CMSampleBuffer, of type: SCStreamOutputType) {
        if type == .audio { process(sample) }
    }

    func process(_ sample: CMSampleBuffer) {
        guard sample.isValid, sample.dataReadiness == .ready, sample.numSamples > 0 else { return }
        guard let description = sample.formatDescription,
              let asbd = CMAudioFormatDescriptionGetStreamBasicDescription(description),
              let format = AVAudioFormat(streamDescription: asbd),
              format.commonFormat == .pcmFormatFloat32, format.sampleRate == Double(AudioPCM.rate),
              format.channelCount == 2, sample.numSamples <= Int(Int32.max) else {
            callback(.failure(AudioFailure("Unsupported system audio format.")))
            return
        }
        let chunk = AudioPCM.rate / 50 // At most 20 ms per outgoing packet.
        for offset in stride(from: 0, to: sample.numSamples, by: chunk) {
            let n = min(chunk, sample.numSamples - offset)
            guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(n)) else { return }
            buffer.frameLength = AVAudioFrameCount(n)
            guard CMSampleBufferCopyPCMDataIntoAudioBufferList(sample, at: Int32(offset), frameCount: Int32(n),
                                                                into: buffer.mutableAudioBufferList) == noErr,
                  let packet = AudioPCM.encode(buffer) else {
                callback(.failure(AudioFailure("Could not read system audio.")))
                return
            }
            callback(.success(packet))
        }
    }
}

@MainActor
final class AudioRelay {
    var onPlaybackError: ((String) -> Void)?
    var sourceID: String? {
        didSet {
            if oldValue != sourceID { stop() }
        }
    }

    private var playback: AudioPlayback?
    var playbackDelayMS: Double? { playback?.delayMS }
    private var generation = 0
    private var stream: SCStream?
    private var output: AudioOutput?
    private let queue = DispatchQueue(label: "LumaLink.audio", qos: .userInitiated)
    func start(displayID: CGDirectDisplayID, send: @escaping (Data) -> Void,
               onError: @escaping (String) -> Void) async throws {
        stop()
        let current = generation
        let content = try await SCShareableContent.excludingDesktopWindows(true, onScreenWindowsOnly: false)
        try Task.checkCancellation()
        guard generation == current else { throw CancellationError() }
        guard let display = content.displays.first(where: { $0.displayID == displayID }) else {
            throw AudioFailure("The display selected for system audio is unavailable.")
        }
        let config = SCStreamConfiguration()
        config.capturesAudio = true
        config.sampleRate = AudioPCM.rate
        config.channelCount = 2
        config.excludesCurrentProcessAudio = true
        config.width = 16
        config.height = 16
        config.minimumFrameInterval = CMTime(value: 1, timescale: 1)
        // Avoid accumulating stale audio if the UI thread is blocked.
        let pending = DispatchSemaphore(value: 5)
        let sink = AudioOutput { [weak self] result in
            if case .success = result, pending.wait(timeout: .now()) != .success { return }
            let captured = DispatchTime.now()
            DispatchQueue.main.async {
                defer { if case .success = result { pending.signal() } }
                guard let self, self.generation == current else { return }
                switch result {
                case .success(let packet):
                    guard DispatchTime.now() < captured + .milliseconds(60) else { return }
                    send(packet)
                case .failure(let error):
                    self.stop()
                    onError(error.localizedDescription)
                }
            }
        }
        let filter: SCContentFilter
        if let sourceID {
            // Refresh the process list each time. Never add shared WebKit helper
            // bundle IDs, which can carry audio from unrelated applications.
            guard let apps = AudioSource.grouped(content.applications)[sourceID], !apps.isEmpty else {
                throw AudioFailure("Selected audio app is unavailable. Reopen it and select it again.")
            }
            filter = SCContentFilter(display: display, including: apps, exceptingWindows: [])
        } else {
            filter = SCContentFilter(display: display, excludingWindows: [])
        }
        let capture = SCStream(filter: filter, configuration: config, delegate: sink)
        try capture.addStreamOutput(sink, type: .audio, sampleHandlerQueue: queue)
        stream = capture
        output = sink
        do {
            try await capture.startCapture()
            try Task.checkCancellation()
            guard generation == current else {
                try? await capture.stopCapture()
                throw CancellationError()
            }
        } catch {
            if generation == current { stop() }
            throw error
        }
    }

    func play(_ data: Data) {
        if playback == nil {
            let token = generation
            playback = AudioPlayback { [weak self] message in
                DispatchQueue.main.async {
                    guard let self, self.generation == token else { return }
                    self.onPlaybackError?(message)
                }
            }
        }
        playback?.enqueue(data)
    }

    func stop() {
        generation &+= 1
        stream?.stopCapture(completionHandler: nil)
        stream = nil
        output = nil
        playback?.stop()
        playback = nil
    }
}

/// Creating an output device can block for hundreds of milliseconds. All AVAudioEngine
/// work belongs on this serial queue so video and the heartbeat can keep flowing.
private final class AudioPlayback: @unchecked Sendable {
    private let worker = DispatchQueue(label: "LumaLink.playback", qos: .userInteractive)
    private let pending = DispatchSemaphore(value: 3)
    private let report: (String) -> Void
    private let lock = NSLock()
    private var delay: Double?
    private var stopped = false

    init(report: @escaping (String) -> Void) { self.report = report }

    var delayMS: Double? { lock.withLock { delay } }

    private func publishDelay() {
        let value = estimate
        lock.withLock { delay = value }
    }

    func enqueue(_ data: Data) {
        guard pending.wait(timeout: .now()) == .success else { return }
        let expiry = DispatchTime.now() + .milliseconds(60)
        worker.async { [self] in
            defer { pending.signal() }
            guard DispatchTime.now() < expiry, !lock.withLock({ stopped }) else { return }
            schedule(data, expiry: expiry)
            publishDelay()
        }
    }

    func stop() {
        lock.withLock { stopped = true }
        worker.async { [self] in resetPlayer() }
    }

    /// Includes queued buffers and estimated downstream device latency only.
    private var estimate: Double? {
        guard let engine, engine.isRunning, let player else { return nil }
        let rate = Double(speed?.rate ?? 1)
        return 1000 * (Double(scheduled) / (Double(AudioPCM.rate) * rate)
            + max(player.outputPresentationLatency, engine.outputNode.presentationLatency))
    }

    private var speed: AVAudioUnitVarispeed?
    private var smoothedLead = 0.015
    private var engine: AVAudioEngine?
    private var player: AVAudioPlayerNode?
    private var scheduled = 0
    private var scheduledBuffers = 0
    private var playbackGeneration = 0
    private var playbackFailed = false

    private func schedule(_ data: Data, expiry: DispatchTime) {
        guard !playbackFailed else { return }
        if let engine, !engine.isRunning { resetPlayer() }
        // Cap duration including the incoming payload, and bound tiny packets.
        let limit = AudioPCM.rate * 60 / 1000
        guard scheduledBuffers < 32, data.count / 8 <= limit - scheduled,
              let pcm = AudioPCM.decode(data) else { return }
        do {
            if engine?.isRunning != true {
                resetPlayer()
                let engine = AVAudioEngine()
                let player = AVAudioPlayerNode()
                let device = engine.outputNode.outputFormat(forBus: 0)
                guard device.sampleRate > 0, device.channelCount > 0 else {
                    throw AudioFailure("No audio output device is available.")
                }
                engine.attach(player)
                let speed = AVAudioUnitVarispeed()
                engine.attach(speed)
                engine.connect(player, to: speed, format: AudioPCM.format)
                engine.connect(speed, to: engine.mainMixerNode, format: AudioPCM.format)
                self.speed = speed
                try engine.start()
                self.engine = engine
                self.player = player
            }
            guard let player, DispatchTime.now() < expiry, !lock.withLock({ stopped }) else { return }
            let frames = Int(pcm.frameLength)
            // Smooth jitter before nudging the receiver clock by at most 0.3%.
            // Account for packet duration so tiny packets cannot drive rapid changes.
            let lead = Double(scheduled) / Double(AudioPCM.rate)
            let alpha = min(1, Double(frames) / Double(AudioPCM.rate))
            smoothedLead += alpha * (lead - smoothedLead)
            let correction = min(0.003, max(-0.003, (smoothedLead - 0.015) * 0.2))
            if let speed, abs(Double(speed.rate) - 1 - correction) > 0.0001 {
                speed.rate = Float(1 + correction)
            }
            scheduled += frames
            scheduledBuffers += 1
            let token = playbackGeneration
            player.scheduleBuffer(pcm, completionCallbackType: .dataConsumed) { [weak self] _ in
                self?.worker.async { [weak self] in
                    guard let self, self.playbackGeneration == token else { return }
                    self.scheduled -= frames
                    self.scheduledBuffers -= 1
                    self.publishDelay()
                }
            }
            if !player.isPlaying { player.play() }
        } catch {
            playbackFailed = true
            report(error.localizedDescription)
        }
    }

    private func resetPlayer() {
        playbackGeneration &+= 1
        player?.stop()
        engine?.stop()
        player = nil
        speed = nil
        smoothedLead = 0.015
        engine = nil
        scheduled = 0
        scheduledBuffers = 0
    }

}
