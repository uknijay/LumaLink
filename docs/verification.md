# Engineering preview 0.1.0

Local host was an M1 MacBook Air with 8 GB RAM on macOS 26.2. There was no second physical Mac in these tests. Generated traffic stayed local. A short test can show a regression but cannot establish long-term reliability.

## Results

| Check | Observation |
| --- | --- |
| Codec probe | 12/12 HEVC and 12/12 lossless synthetic 5K frames decoded at requested dimensions. Pixel and malformed-data checks are described in the component notes. |
| Transport | Matching code delivered a 1,500,000-byte frame. Wrong code was rejected during TLS negotiation. Waiting for a nonzero listener port fixed an early harness race. IPv4 and IPv6 loopback exercised. |
| Bonjour | The sending session found the local receiving session and connected via the advertised service. The manual IPv4 endpoint also worked. |
| Live virtual monitor | System Profiler showed a separate online LumaLink display at 5120 × 2880, logical 2560 × 1440 at 60 Hz, with mirroring off. The receiver decoded 5120 × 2880 frames. In-process CGDisplayCopyDisplayMode returned nil in the command-line probe, so the mode check used an independent System Profiler process. |
| Reconnect | Simulated link cancellation after live capture. The same virtual display ID persisted and new frames decoded after reconnect. Explicit disconnect ended the receiver session. Repeated with 4K, 5K and Bonjour. |
| Motion sample, optimized probe | 254 decoded callbacks in 6.756 s at 5K (37.6/s) and 270 in 6.326 s at 4K (42.7/s). Both used HEVC. |
| Test infrastructure | Local Command Line Tools lacked XCTest. The standalone probe passed. XCTest and the hosted CI workflow require a separate Xcode run. |

The motion workload issued 300 changes to a full-screen colour window with a requested 15 ms delay between changes. Process startup and scheduling are included. The source did not deliver a calibrated 60 Hz pattern. Capture, encoding, TLS, decoding and an unrelated compilation ran on the same machine. The headless callback keeps the newest image. These counts are neither a codec ceiling nor physical presentations. There is no verified 5K60 throughput claim.

## Release gates and task queue

| Priority | Work remaining | Acceptance evidence |
| --- | --- | --- |
| P0 | Two-Mac sustained display | Run a continuously changing numbered pattern at native 5K. Count unique presentations, late frames and gaps over 10 minutes. Demonstrate 60 unique frames each second before claiming sustained 5K60. Measure latency using a high-speed camera. |
| P0 | Network resilience | Test direct gigabit, switched gigabit, Thunderbolt Bridge and Wi-Fi separately. Record actual interface and throughput. Unplug for 5, 20 and 70 seconds, test sleep/wake and run an 8-hour soak. Verify no display churn during short interruptions and deliberate cleanup after expiry. |
| P0 | Compatibility | Test both roles on Intel and Apple silicon iMacs, including macOS 13 and current OS releases. Record HEVC capability, HiDPI scale, native panel resolution and private API availability. Repeat mirror, extension and physical display removal. |
| P0 | Distribution | Verify Gatekeeper on a fresh Mac after Developer ID signing and notarization. Review private API compatibility and pairing threat model before public release. |
| P1 | Controls and sound | Test keyboard focus, release after loss, edge coordinates, stereo drift, permission denial and brightness on real paired Macs. |
| P1 | Performance | Profile capture and decode queues, main-thread copies, stalls and Wi-Fi congestion. Compare HEVC text fidelity and LZ4 bandwidth on the same scene. |
| P2 | Feature completion | Follow the open entries in the reference ledger. Scope camera, microphone and virtual devices separately from display permission. |

Store logs without screen pixels, audio, pairing codes or keystrokes. Record OS build, hardware model, app hash, route, negotiated settings, elapsed time, unique frame count, reconnect count and any blank interval.

## Two-Mac preview test

An M1 MacBook Air on macOS 26.2 sent to an Intel iMac with a Radeon Pro 570 and native 5K panel on macOS 13.7.8. The locally signed universal preview launched on the iMac. SSH used the Wi-Fi route for administration. The color-sweep probe ran temporarily on a 5120 × 2880 virtual desktop.

| Path | Result |
| --- | --- |
| Direct gigabit Ethernet, HEVC | Observed the displayed test pattern through Screen Sharing. Verified the connection’s Ethernet endpoints on the iMac. A simulated link cancellation restored video with the same virtual display ID. Sampled sender readings during motion reached about 40 frames/s. |
| Wi-Fi, HEVC | Confirmed the Wi-Fi route, sent 5K frames and resumed after simulated cancellation with the same display ID. Sampled sender readings reached about 47 frames/s. |
| Direct gigabit Ethernet, lossless BGRA | Sent 5K lossless frames and resumed with the same virtual display ID. Motion samples reached roughly 50 frames/s and 300 Mb/s. Reconnect bursts can inflate the old probe’s one-second counters. |
| Thunderbolt Bridge | Both Macs reported no active bridge link. No Thunderbolt throughput measurement. |

These runs used sender counters with a short color sweep. They do not establish receiver presentation rate, Ethernet unplug behavior, or sustained 5K60. The first Ethernet test also used Screen Sharing for visual inspection. Dedicated tests are still needed for physical keyboard and mouse forwarding, sound from the iMac speakers, and long-running recovery.

The hardened build completed for arm64 and x86_64, its signature verified, and the archive passed an integrity check. It was installed on both test Macs. The installed iMac app relaunched in receiver mode and opened a listener. The previous build was kept on each Mac for rollback.

An updated sender probe over direct Ethernet produced up to 47 HEVC frames/s and 53 lossless frames/s in the sampled intervals. It switched from HEVC to lossless during a simulated interruption, retained the virtual display ID and resumed. These are sender rates per measured interval. They do not establish sustained receiver presentation at 60 fps.

The local stereo loopback delivered 125 packets and identified both test tones in their expected channels. An Intel receiver probe initially timed out over a direct connection to its temporary listener. Over an SSH tunnel on Ethernet, it accepted 56 packets, identified both channel-specific tones and reported no playback initialization error. The probe did not verify sound coming from the iMac speakers. Live keyboard and mouse forwarding still needs a session with Accessibility enabled on the sender and both ends opted in.

## Motion and stereo follow-up

On an M1 sender and Ventura Intel iMac, run peer-probe with --motion --audio and repeat with --4k. Each run used two nine-second compositor animations separated by a forced reconnect. The temporary headless receiver used an SSH tunnel over gigabit Ethernet because its direct connection timed out. Direct ICMP averaged 1.08 ms over three packets. The SSH tunnel adds overhead.

| HEVC at 180 Mb/s target | Total decoded including setup | Last three complete fps readings | Capture to acknowledgement |
| --- | --- | --- | --- |
| 5120 × 2880 | 825 | 40, 41, 42 | 77, 76, 74 ms |
| 3840 × 2160 | 1130 | 57, 56, 57 | 30, 31, 30 ms |

Both runs kept the virtual display ID and detected 36 packets of each channel’s calibration tone. Counts reflect received PCM. Physical playback, application isolation in Safari, panel refresh and long-term lip sync still need verification. These short runs cannot establish sustained 5K60.
