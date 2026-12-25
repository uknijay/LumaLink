# Session architecture

SwiftUI exposes Send desktop and Use as display. Session is the main-actor coordinator. AppKit manages the presentation window. VirtualKit isolates the private Objective-C display ABI. ScreenCaptureKit, VideoToolbox and Compression provide media processing. The code has no application server.

## Discovery and trust

Each offered screen receives a Network.framework TCP listener with a dynamic port and a Bonjour service of type `_lumalink._tcp`. The sender browses and removes its own advertisements. Discovery results are untrusted. An advertisement does not grant access. The user chooses a destination and supplies the receiver's 20-character random code. The sender must explicitly select a mirror or create an extended desktop. No automatic fallback to a private screen is allowed.

Both peers use Network.framework TLS 1.2 PSK with AES-128-GCM and a domain-separated SHA-256 digest of the code. The PSK identity is a constant protocol label. This mode lacks forward secrecy. Anyone with the code can impersonate either peer for that code. Rotation cancels existing listeners while idle. A receiver keeps its code in Keychain and advertises a stable random ID. A sender may explicitly save one discovered receiver’s ID and code in Keychain after a successful connection. Discovery cannot bypass TLS. Forgetting the receiver removes the local copy. Rotating the code on the receiver revokes all copies. Use only on a trusted network. The protocol awaits independent review.

## Wire format, version 1

Every message has a one-byte tag and a four-byte big-endian payload length. Wire.swift is the authoritative map. Bound lengths before reading. Video is capped at 64 MiB, stereo audio at 65,528 bytes and structured control payloads at 512 bytes. A connection checks message direction and size before reading each body. Receivers limit pending session offers to six. One connection owns the presentation at a time.

1. After TLS readiness the sender transmits a hello with a random session UUID and feature preferences. The receiver rejects an occupied screen with busy. A reconnect must match the reserved UUID and screen.
2. The receiver reports optional brightness and sound capabilities, then pixel dimensions. The sender chooses even dimensions within the cap. It returns encoded dimensions for input mapping. The sender starts capture on the selected CoreGraphics ID.
3. The first sync frame opens a borderless window and starts the decoder. Video uses HEVC sync and delta messages or independent lossless sync frames. The receiver requests refresh after malformed or dropped dependencies. The sender replays its latest captured surface when possible.
4. Input, brightness, audio, ping and pong share the ordered TCP stream. Under loss, head-of-line blocking can add latency. Three outstanding video sends or 64 MiB of pending video trigger frame suppression until a fresh sync frame. HEVC reduces its target by 25% after drops and raises it by 5 Mb/s after stable intervals. The bounds apply to application queues, not all OS buffers.
5. Explicit disconnect sends bye and releases resources. Peer silence over ten seconds causes a failed link even on a static desktop. A first picture has a 30-second deadline. During a short outage input and audio stop, capture restarts, the virtual screen is retained and the receiver holds the previous image. Retry intervals are 1, 2, 4 and then 8 seconds, within a 60-second recovery window. Either user can disable recovery. A process exit, long outage, sleep, missing display or changed route can still end a session.

## Development workflow

For a protocol change update both endpoints, protocol notes, malformed-input coverage and the loopback probe in the same change. Keep SwiftPM deployment at 13.0. Run the tests in the README before packaging. The GitHub Actions workflow runs XCTest and builds the universal ZIP on macOS. It does not publish releases or access signing secrets. Run device validation separately before promoting a build. Retain the last working app and record the build hash, hardware, display settings, route, test duration and measurements for regressions.

## Optional feedback

A hello with feedback enabled advertises live audio control and frame reporting. Sound in the offer advertises capability. Capture requires both a local source choice and receiver consent. Tag 16 disables sound with an empty body. Older receivers can still enable playback during setup.

Tag 15 contains a big-endian 64-bit frame number and a big-endian 16-bit audio delay in ms (65535 means unavailable). Zero initially confirms support. Each direction counts video packets from one per connection. The receiver acknowledges successful display enqueue or headless delivery. A heartbeat may repeat the last number to update audio. The sender retains 128 local timestamps and reports median capture-to-acknowledgement time per interval including the return trip. Skips include overwritten capture frames, suppressed sends and gaps in acknowledged sequences since the latest connection. Missing capture events and physical panel drops are outside this count. Legacy peers show sent fps.
