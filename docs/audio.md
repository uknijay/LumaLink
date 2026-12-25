# Optional system audio

The sender runs an independent ScreenCaptureKit stream with only an audio output. Select the same display as video, request 48 kHz stereo, and exclude LumaLink's own audio. The stream ignores the microphone. Screen Recording access is required. The receiver plays samples with AVAudioEngine on its default device. No additional audio driver is needed. The sender's audio output remains unchanged, so playback in the same room may sound doubled.

Select Off, All Mac audio or a running application before or during the session. Application capture uses an exact bundle ID and never falls back to all audio. Receiver playback is an independent remembered preference. System audio can include notifications and sound from apps outside the visible picture. Enable it only for a trusted session. Protected media and unusual audio configurations may fail to produce usable audio. A failed audio stream should leave video running.

## Protocol and latency

Each payload has two equal planes of little-endian Float32 PCM, left then right. The sample rate is fixed. A frame consists of one sample from each channel. A packet contains 1–8191 frames and consumes 8–65,528 bytes. The full-rate payload is 3.072 Mb/s before framing and transport overhead. Reject malformed lengths and nonfinite samples. Clamp out-of-range amplitudes before playback.

Capture emits at most 20 ms per packet. Five packets may await main and three sends may be outstanding. Playback runs on a dedicated serial queue with up to three pending packets. Both endpoints discard pending work older than 60 ms. Scheduled playback is capped at 60 ms and 32 buffers. A varispeed unit adjusts by up to 0.3% around a 15 ms target lead. Audio out estimates scheduled frames plus downstream device latency. Capture, transport and actual acoustic delay are outside that estimate. Jitter and gaps remain possible.

## Tests

Both architectures compiled for macOS 13. On arm64, synthetic tests checked interleaved and planar input, stereo channel order, one-frame and 8191-frame boundaries, malformed lengths and nonfinite samples. Previous packet splitting tests predate the 20 ms cap.

See verification.md for two-Mac tone checks. Verify opt-in behavior, separate left and right channels, playback with a 44.1 kHz output device, unplugging headphones, a network interruption, recovery and immediate stop when disconnected. Compare a simultaneous flash and click over an extended session to measure audiovisual drift.
