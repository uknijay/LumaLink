# Capture and encoding

Each sending session owns a single-use `CaptureEngine`. Choose its `lossless` option before starting. Start resolves the selected Core Graphics display ID against ScreenCaptureKit, including a short discovery retry for newly attached virtual screens. The engine never substitutes a different display. Grant Screen Recording access to the sending application in macOS. The screen stream includes the pointer and omits audio.

ScreenCaptureKit produces changed frames. A static desktop can legitimately send zero new frames per second. Connection liveness therefore needs a separate transport heartbeat. The serial sample queue retains the latest surface and can replay it on a keyframe request, including while the desktop is idle. At most two HEVC inputs or one LZ4 input are in progress. When the encoder is busy, a newer unsubmitted surface supersedes the previous pending one. A stopped engine discards delayed callbacks.

## Codec choices

- **HEVC** uses VideoToolbox with hardware acceleration preferred, real-time operation, frame reordering disabled, a two-second keyframe interval by frame count, and a requested average bitrate in bits per second. The sender can change this target during a session. The codec can overshoot it. The input is SDR Rec. 709, 8-bit 4:2:0 video range. Some fine coloured text can lose detail. Every sync sample includes VPS, SPS and PPS before the picture. All Annex B prefixes are four bytes. If the network drops encoded frames, request a new sync sample before resuming playback.
- **Lossless** preserves exactly the captured 8-bit sRGB BGRA pixels after any OS colour conversion and scaling. Each independent frame carries four ASCII bytes `LZ4B`, width and height as two unsigned big-endian 32-bit integers, then an Apple Compression `COMPRESSION_LZ4` stream of packed rows. Wire payload and uncompressed pixels each have a 64 MiB limit. Display stride padding never crosses the wire. There is no bitrate target in this mode.

A 5120 × 2880 BGRA frame contains 58,982,400 bytes. At 60 changed frames per second that is 28.31 Gbit/s before compression or protocol overhead. Even 4.73 MB per compressed frame would need about 2.27 Gbit/s at 60 fps. Use HEVC on gigabit Ethernet or Wi-Fi. Check measured throughput before choosing lossless on Thunderbolt. These modes do not promise HDR, 10-bit precision or a fixed frame rate.

## Reproduce the local encoder check

From the repository root on a Mac with Swift 5.9 or newer, run the following in a shell. This exercises synthetic pixel buffers only and does not capture desktop data.

```sh
(
set -eu
work=$(mktemp -d)
trap 'rm -f "$work/main.swift" "$work/check" && rmdir "$work"' EXIT
cat > "$work/main.swift" <<'SWIFT'
import Foundation
for (w, h) in [(1280,720), (3840,2160), (5120,2880)] {
    var frames = 0
    var keys = [Int]()
    let start = ProcessInfo.processInfo.systemUptime
    try CaptureEngine.synthetic(width:w, height:h, fps:60, bitrate:180_000_000, count:120) { data, key in
        precondition(data.starts(with:[0,0,0,1]))
        if key {
            precondition(data[4] >> 1 == 32)
            keys.append(frames)
        }
        frames += 1
    }
    print(w, h, frames, keys, ProcessInfo.processInfo.systemUptime - start)
    precondition(frames == 120 && keys.contains(0) && keys.contains(60))
}
SWIFT
swiftc -O Sources/LumaLink/Capture*.swift "$work/main.swift" -o "$work/check"
"$work/check"
)
```

## Local observations

On an Apple M1 running macOS 26.2, 120 alternating synthetic HEVC frames took 0.76 s at 720p, 1.48 s at 4K and 2.56 s at 5K, including setup and flush. All 120 arrived with forced keyframes at indices 0 and 60. VideoToolbox reported hardware encoding enabled during a separate single-frame probe at each size. The synthetic 5K result was about 47 fps. A 60 Hz target does not guarantee 60 delivered frames per second.

A command-line smoke check captured the active 3360 × 2100 display locally with a 5120 × 2880 output configured. Over approximately four seconds per run it produced 165 HEVC packets and 143 lossless packets. The HEVC check changed the bitrate target from 180 to 120 Mbit/s and requested a new keyframe midway, which arrived. These runs counted packets in memory. They did not measure native 5K detail, network throughput or end-to-end latency.

An independent byte comparison of random BGRA pixels through `CaptureLossless` and `RenderDecoder` passed at 321 × 211, 1920 × 1080 and 5120 × 2880, including padded input rows. The random 5K payload was 58,989,616 bytes. A separate synthetic test decoded four frames at each of 770 × 512, 1280 × 720 and 5120 × 2880. Both ARM64 and x86_64 capture files type-checked with a macOS 13 deployment target. Intel hardware, macOS 13 runtime behaviour and sustained two-Mac performance still require verification.
