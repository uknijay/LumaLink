# Receiver input

Enable control on both Macs before connecting. The sender needs Accessibility access in System Settings → Privacy & Security. The receiving app only observes local events while the presentation window is active and key. Switching away releases held keys and mouse buttons. Escape stays on the receiver to end the session. Command-Q, Command-W and Command-Tab also stay local on a standard US keyboard.

Only enable this for a trusted receiver. Keyboard events affect the sender’s focused app, even when its window is on another display. Pointer events map to the chosen display, including negative offsets, using the aspect-fit picture rectangle. Dragging past a bar clamps to the picture edge. Supported controls include left, right and middle clicks, dragging, scrolling, physical key codes, auto-repeat and per-event modifier flags. Keyboard layout follows the sender. Standalone modifier gestures, pressure, trackpad gestures and system-reserved shortcuts are outside this protocol.

## Lifecycle and validation

- Start the event monitor after the presentation window is visible and the dimensions are known. Never install a global keyboard monitor.
- Send bounded JSON packets inside the paired session. Do not log payloads. Reject unsupported modifier flags, buttons, coordinates, click counts, key codes, scroll values and payloads over 512 bytes.
- On the sender, check the control preference and active stream before calling `receive`. The relay rejects remote key-downs for Escape, Command-Q, Command-W and Command-Tab on the US layout. It also checks Accessibility trust and online display state. Call `stop` before releasing the display on any shutdown or network loss.
- Release on focus loss, replacement, disconnect and explicit stop. A crash or revoked Accessibility permission can prevent cleanup.

## Verification

Standalone probes compiled with warnings as errors for macOS 13 arm64 and x86_64. On arm64, checks passed for normalized 5K geometry, letterbox rejection, drag clamping, negative monitor offsets, packet round trips and invalid inputs including Escape. These checks did not inject events.

For two-Mac validation use a blank TextEdit document on the sender. Confirm neither side alone can enable control. With both enabled, test a shifted character, a drag across each picture edge, a double-click and scrolling. Switch applications on the receiver while dragging, then interrupt the link while holding a key. Check that no remote inputs remain held and that Escape closes presentation locally.
