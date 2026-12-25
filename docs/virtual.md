# Extended desktop

The sender holds one `VirtualScreen` for the lifetime of an extended desktop. Its Objective-C lease creates a WindowServer display through the private CoreGraphics virtual display classes. SwiftPM links the public frameworks and resolves the private classes at runtime. A missing class, rejected mode, or unsupported selector should produce a recoverable error. A private ABI can change without warning and remains a compatibility and distribution risk.

The requested dimensions are physical pixels. At 5120 × 2880 and 60 Hz, the HiDPI mode uses 2560 × 1440 logical points. The descriptor uses SDR sRGB primaries and a nominal 218 ppi for Retina, 109 ppi for standard density. These values describe the virtual panel. They cannot guarantee the receiver's color accuracy or measured frame rate.

Use a stable identity per receiver and display. FNV-1a maps that string to a nonzero 32-bit serial for macOS placement preferences. Collisions are possible. The serial provides no authentication. The system assigns the actual display ID. Hold the lease while reconnecting and only capture the matching ID after ScreenCaptureKit lists it. Never silently substitute the main screen. Releasing the lease removes the virtual panel and may move its windows.

## Verification

The macOS 26.2 arm64 runtime exposed the expected selectors and argument types. A standalone probe compiled and linked for macOS 13 on arm64 and x86_64. On arm64 it checked availability, a fixed serial test vector and six invalid modes without altering the desktop. The SwiftPM VirtualKit target also built with ARC. The HiDPI and descriptor conventions were cross-checked against [Chromium's virtual display test implementation](https://chromium.googlesource.com/chromium/src/+/5960a0c6841d5ec6de00978177beb00a93d92a7e/ui/display/mac/test/virtual_display_mac_util.mm#131).

For live validation on both architectures, extend to a 5K receiver. Check pixel dimensions with CGDisplayCopyDisplayMode, arrange it in System Settings, and move a test window across the edge. Interrupt and restore the network. Confirm the same display ID stays online throughout the grace period, then disconnect and confirm removal. Repeat after sleep and with a second receiver. Test rejection by an unsupported host and confirm no private desktop is captured. These live checks remain separate from the non-disruptive probe.
