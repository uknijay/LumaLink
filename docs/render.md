# Receiving a display

The receiver creates one borderless window on the selected panel. Press **Esc** while it has focus to end the session. The window follows layout and scale changes on the same display ID. Streaming disables idle display sleep during presentation. Stopping a session releases this assertion and removes the screen observer.

## Decode and presentation

- Feed one ordered access unit at a time to `RenderEngine.push`. The initial packet must be a keyframe. On reconnection keep the same engine and send another keyframe. Starting the engine again replaces the window and clears the picture.
- HEVC uses four-byte Annex B prefixes. Each keyframe includes VPS, SPS and PPS. The decoder validates NAL boundaries, rebuilds length-prefixed samples, and reuses its VideoToolbox session until parameters change or decoding fails. Hardware acceleration is preferred. Availability and throughput depend on the Mac. B-frame reordering is unsupported.
- Lossless packets begin with ASCII `LZ4B`, followed by big-endian UInt32 width and height, then a Compression.framework LZ4 stream. The uncompressed image consists of tightly packed BGRA8 rows tagged sRGB. Both packet and pixel data have a 64 MiB cap. The decoder validates the final stream marker and exact output length, accounting for padded IOSurface rows. Each packet is independent and must be marked as a keyframe. Losslessness applies to the transmitted pixel bytes. Capture scaling, color management, the panel and macOS compositing can affect the result.
- A serial worker processes at most three queued dependent packets plus one in flight. A newer keyframe supersedes any waiting packets. If the queue overflows, the receiver discards the dependent chain and requests a keyframe. This trades a short freeze for a bounded backlog. A new keyframe also recovers from decode errors.
- Only the latest completed image waits for the main thread. An AVSampleBufferDisplayLayer presents it immediately with aspect-fit scaling, using the sample buffer renderer on macOS 14 and later. Network pauses alone never flush or remove the last frame. For privacy, this means the last image can remain visible until the session timeout or manual exit.
- `RenderBrightness` is an optional adapter for built-in panels. It loads the private DisplayServices framework dynamically and is unavailable if the display, symbols or initial reading are unsupported. Private APIs may change across OS releases and require separate distribution review.

## Checks

A local Swift 5 build targeting macOS 13 typechecked for arm64 and x86_64. Standalone development probes on Apple silicon running macOS 26.2 exercised these paths.

| Probe | Result |
| --- | --- |
| Synthetic HEVC at 640×360, 5120×2880 and 1920×1080 | 12, 20 and 12 frames respectively, with matching dimensions and alternating sampled luminance |
| Malformed HEVC and subsequent delta | Rejected malformed input, skipped delta, resumed at next keyframe |
| Offscreen AVSampleBufferDisplayLayer | Reported rendering without an error after six 640×360 frames |
| Headless receiver with 50 ms between pushes | Six callbacks for six synthetic frames |
| LZ4 round trip for patterned 513×123, 1920×1080 and 5120×2880 images | All visible BGRA rows matched byte for byte. Truncation, trailing bytes and mismatched dimensions were rejected |
| Built-in brightness | Read succeeded. No brightness change performed |

These tests do not measure glass-to-glass latency, sustained refresh, color accuracy on an actual 5K display, or Intel performance. For hardware qualification use a second Mac and a moving counter. Check the negotiated pixel dimensions and count distinct presented frames over at least 60 seconds. Interrupt the link briefly, restore it within the reconnect timeout and verify the picture stays mounted. Repeat on each transport, then confirm Esc releases the window and sleep assertion. Test screen rearrangement, sleep/wake, HiDPI and decoder overload independently.

The HEVC parser requires a complete set of three distinct parameter types before picture slices on sync samples. Delta packets cannot change configuration.
