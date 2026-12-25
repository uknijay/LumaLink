import Foundation

/// Frame numbering is implicit on the reliable ordered stream. Reset on every new link.
struct FrameFeedback {
    let number: UInt64
    let audioMS: Int?

    init(number: UInt64, playbackMS: Double?) {
        self.number = number
        audioMS = playbackMS.flatMap { $0.isFinite ? Int(min(65534, max(0, $0.rounded()))) : nil }
    }

    var data: Data {
        var bytes = withUnsafeBytes(of: number.bigEndian) { Data($0) }
        let delay = UInt16(audioMS ?? 65535)
        bytes.append(UInt8(delay >> 8))
        bytes.append(UInt8(truncatingIfNeeded: delay))
        return bytes
    }

    init?(_ data: Data) {
        guard data.count == 10 else { return nil }
        number = data.prefix(8).reduce(UInt64(0)) { $0 << 8 | UInt64($1) }
        let delay = data.suffix(2).reduce(0) { $0 << 8 | Int($1) }
        audioMS = delay == 65535 ? nil : delay
    }
}

struct FrameMetrics {
    private var timestamps = [Double](repeating: 0, count: 128)
    private var sent: UInt64 = 0
    private var confirmed: UInt64 = 0
    private var samples = [Double]()
    private var pingStart: Double?
    private(set) var pingMS: Double?
    private(set) var audioMS: Int?
    private(set) var delivered = 0
    private(set) var skipped: UInt64 = 0
    private(set) var supported = false

    mutating func ping(_ now: Double) -> Bool {
        guard pingStart == nil else { return false }
        pingStart = now
        return true
    }

    mutating func pong(_ now: Double) {
        guard let start = pingStart else { return }
        pingMS = (now - start) * 1000
        pingStart = nil
    }

    mutating func record(_ capture: Double) {
        sent += 1
        timestamps[Int(sent % 128)] = capture
    }

    mutating func acknowledge(_ feedback: FrameFeedback, now: Double) {
        let id = feedback.number
        guard id <= sent else { return }
        supported = true
        if id == confirmed { audioMS = feedback.audioMS }
        guard id > confirmed else { return }
        skipped += id - confirmed - 1
        confirmed = id
        delivered += 1
        audioMS = feedback.audioMS
        guard sent - id < 128 else { return }
        let t = timestamps[Int(id % 128)]
        if t > 0 && now >= t { samples.append((now - t) * 1000) }
    }

    var medianMS: Double? {
        samples.isEmpty ? nil : samples.sorted()[samples.count / 2]
    }

    mutating func nextInterval() {
        samples.removeAll(keepingCapacity: true)
        delivered = 0
        audioMS = nil
    }
}
