import AppKit
import ApplicationServices

/// Small, validated messages travel inside the authenticated stream.
/// Only local events targeted at the active presentation window are eligible.
struct InputPacket: Codable {
    enum Action: String, Codable {
        case move, down, up, scroll, keyDown, keyUp, release
    }
    var action: Action
    var x = 0.0, y = 0.0
    var button: UInt32 = 0
    var clicks: Int64 = 1
    var dx: Int32 = 0, dy: Int32 = 0
    var key: UInt16 = 0
    var repeated = false
    var flags: UInt64 = 0

    static let allowedModifiers: CGEventFlags = [.maskShift, .maskControl, .maskAlternate, .maskCommand,
                                                  .maskAlphaShift, .maskSecondaryFn, .maskNumericPad]

    var valid: Bool {
        // Enforce local-only shortcuts here too, even if the peer skipped its UI filter.
        if action == .keyDown && flags & CGEventFlags.maskCommand.rawValue != 0 &&
            [12, 13, 48].contains(key) { return false }
        return flags & ~Self.allowedModifiers.rawValue == 0 &&
        (0...1).contains(x) && (0...1).contains(y) && button <= 2 &&
        (1...4).contains(clicks) && (-4096...4096).contains(dx) && (-4096...4096).contains(dy) &&
        key < 128 && key != 53
    }

    // NSWindow points have a bottom-left origin. Quartz display coordinates
    // start at the top-left and may include a negative screen offset.
    static func normalized(_ point: CGPoint, in size: CGSize, source: CGSize, clamp: Bool) -> CGPoint? {
        guard size.width > 0, size.height > 0, source.width > 0, source.height > 0 else { return nil }
        let scale = min(size.width / source.width, size.height / source.height)
        let x = 0.5 + (point.x - size.width / 2) / (source.width * scale)
        let y = 0.5 - (point.y - size.height / 2) / (source.height * scale)
        guard clamp || ((0...1).contains(x) && (0...1).contains(y)) else { return nil }
        return CGPoint(x: min(1, max(0, x)), y: min(1, max(0, y)))
    }

    func location(in bounds: CGRect) -> CGPoint {
        CGPoint(x: bounds.minX + min(x * bounds.width, bounds.width - 1),
                y: bounds.minY + min(y * bounds.height, bounds.height - 1))
    }
}

@MainActor
final class InputRelay {
    private var monitor: Any?
    private var focusObserver: NSObjectProtocol?
    private var heldKeys = Set<UInt16>()
    private var heldButtons = Set<UInt32>()
    private var lastPoint = CGPoint.zero
    private var activeDisplay: CGDirectDisplayID?
    private var releaseReceiver: (() -> Void)?

    func start(screen: NSScreen, width: Int, height: Int, send: @escaping (Data) -> Void) {
        stop()
        guard width > 0, height > 0, let target = NSApp.windows.first(where: {
            $0.identifier?.rawValue == "LumaLink.Render" && $0.screen == screen && $0.isVisible
        }) else { return }
        let source = CGSize(width: width, height: height)
        let encoder = JSONEncoder()
        func transmit(_ packet: InputPacket) {
            if let data = try? encoder.encode(packet) { send(data) }
        }
        releaseReceiver = { transmit(InputPacket(action: .release)) }
        focusObserver = NotificationCenter.default.addObserver(
            forName: NSWindow.didResignKeyNotification, object: target, queue: .main
        ) { _ in MainActor.assumeIsolated { transmit(InputPacket(action: .release)) } }
        let mask: NSEvent.EventTypeMask = [
            .mouseMoved, .leftMouseDown, .leftMouseDragged, .leftMouseUp,
            .rightMouseDown, .rightMouseDragged, .rightMouseUp,
            .otherMouseDown, .otherMouseDragged, .otherMouseUp, .scrollWheel, .keyDown, .keyUp
        ]
        monitor = NSEvent.addLocalMonitorForEvents(matching: mask) { [weak target] event in
            guard let target, target.isKeyWindow, NSApp.isActive, event.window === target,
                  let view = target.contentView else { return event }
            var packet = InputPacket(action: .move)
            packet.flags = UInt64(event.modifierFlags.rawValue) & InputPacket.allowedModifiers.rawValue
            if event.type == .keyDown || event.type == .keyUp {
                // Escape always exits locally. Keep app switching, close and quit local as well.
                guard event.keyCode != 53,
                      !(event.modifierFlags.contains(.command) && [12, 13, 48].contains(event.keyCode))
                else { return event }
                packet.action = event.type == .keyDown ? .keyDown : .keyUp
                packet.key = event.keyCode
                packet.repeated = event.isARepeat
            } else {
                switch event.type {
                case .leftMouseDown, .rightMouseDown, .otherMouseDown: packet.action = .down
                case .leftMouseUp, .rightMouseUp, .otherMouseUp: packet.action = .up
                case .scrollWheel:
                    packet.action = .scroll
                    let scale: CGFloat = event.hasPreciseScrollingDeltas ? 1 : 14
                    packet.dx = Int32(min(4096, max(-4096, event.scrollingDeltaX * scale)))
                    packet.dy = Int32(min(4096, max(-4096, event.scrollingDeltaY * scale)))
                default: break
                }
                if packet.action == .down || packet.action == .up {
                    guard (0...2).contains(event.buttonNumber) else { return event }
                    packet.button = UInt32(event.buttonNumber)
                    packet.clicks = Int64(min(4, max(1, event.clickCount)))
                }
                let point = view.convert(event.locationInWindow, from: nil)
                guard let p = InputPacket.normalized(point, in: view.bounds.size, source: source,
                                                    clamp: packet.action == .up || (packet.action == .move && NSEvent.pressedMouseButtons != 0))
                else { return event }
                packet.x = p.x
                packet.y = p.y
            }
            transmit(packet)
            return nil
        }
    }

    func receive(_ data: Data, displayID: CGDirectDisplayID) {
        guard data.count <= 512, let packet = try? JSONDecoder().decode(InputPacket.self, from: data),
              packet.valid, AXIsProcessTrusted() else { return }
        if activeDisplay != displayID || packet.action == .release || CGDisplayIsOnline(displayID) == 0 {
            releaseHeld()
        }
        let bounds = CGDisplayBounds(displayID)
        guard packet.action != .release, !bounds.isEmpty, CGDisplayIsOnline(displayID) != 0 else { return }
        activeDisplay = displayID
        let event: CGEvent?
        switch packet.action {
        case .release: return
        case .keyDown, .keyUp:
            let down = packet.action == .keyDown
            if down { heldKeys.insert(packet.key) }
            else if heldKeys.remove(packet.key) == nil { return }
            event = CGEvent(keyboardEventSource: nil, virtualKey: packet.key, keyDown: down)
            event?.setIntegerValueField(.keyboardEventAutorepeat, value: packet.repeated ? 1 : 0)
        case .scroll:
            event = CGEvent(scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 2,
                            wheel1: packet.dy, wheel2: packet.dx, wheel3: 0)
            event?.location = packet.location(in: bounds)
        case .move, .down, .up:
            lastPoint = packet.location(in: bounds)
            let button = packet.action == .move ? heldButtons.min() : packet.button
            if packet.action == .down { heldButtons.insert(packet.button) }
            if packet.action == .up && heldButtons.remove(packet.button) == nil { return }
            event = mouse(packet.action, button: button)
            if packet.action != .move { event?.setIntegerValueField(.mouseEventClickState, value: packet.clicks) }
        }
        event?.flags = CGEventFlags(rawValue: packet.flags).intersection(InputPacket.allowedModifiers)
        event?.post(tap: .cghidEventTap)
    }

    private func mouse(_ action: InputPacket.Action, button: UInt32?) -> CGEvent? {
        let type: CGEventType
        switch (button, action) {
        case (nil, _): type = .mouseMoved
        case (0, .down): type = .leftMouseDown
        case (0, .up): type = .leftMouseUp
        case (0, _): type = .leftMouseDragged
        case (1, .down): type = .rightMouseDown
        case (1, .up): type = .rightMouseUp
        case (1, _): type = .rightMouseDragged
        case (_, .down): type = .otherMouseDown
        case (_, .up): type = .otherMouseUp
        default: type = .otherMouseDragged
        }
        return CGEvent(mouseEventSource: nil, mouseType: type, mouseCursorPosition: lastPoint,
                       mouseButton: CGMouseButton(rawValue: button ?? 0) ?? .left)
    }

    private func releaseHeld() {
        for key in heldKeys {
            let event = CGEvent(keyboardEventSource: nil, virtualKey: key, keyDown: false)
            event?.flags = []
            event?.post(tap: .cghidEventTap)
        }
        for button in heldButtons {
            let event = mouse(.up, button: button)
            event?.flags = []
            event?.post(tap: .cghidEventTap)
        }
        heldKeys.removeAll()
        heldButtons.removeAll()
        activeDisplay = nil
    }

    func stop() {
        if let monitor { NSEvent.removeMonitor(monitor) }
        if let focusObserver { NotificationCenter.default.removeObserver(focusObserver) }
        monitor = nil
        focusObserver = nil
        releaseReceiver?()
        releaseReceiver = nil
        releaseHeld()
    }
}
