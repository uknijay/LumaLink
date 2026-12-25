import AppKit
import AVFoundation

private final class RenderWindow: NSWindow {
    var exit: (() -> Void)?
    override var canBecomeKey: Bool { true }
    override func keyDown(with event: NSEvent) {
        if event.keyCode == 53 { exit?() }
        else { super.keyDown(with: event) }
    }
    override func cancelOperation(_ sender: Any?) { exit?() }
    override func performClose(_ sender: Any?) { exit?() }
}

/// Bound compressed packets and decoded IOSurfaces separately. Packets can
/// depend on earlier packets, so overflow must resynchronise at a keyframe.
private final class RenderPump: @unchecked Sendable {
    private let lock = NSLock()
    private let worker = DispatchQueue(label: "LumaLink.decode", qos: .userInteractive)
    private let decoder = RenderDecoder()
    private var pending = [(Data, Bool, UInt64)]()
    private var waiting = true
    private var busy = false
    private var latest: (CVPixelBuffer, UInt64)?
    private var stopped = false
    private let deliver: @MainActor (CVPixelBuffer, UInt64) -> Void
    private let recover: @MainActor (String?) -> Void

    init(deliver: @escaping @MainActor (CVPixelBuffer, UInt64) -> Void,
         recover: @escaping @MainActor (String?) -> Void) {
        self.deliver = deliver
        self.recover = recover
    }

    func stop() {
        lock.lock()
        stopped = true
        latest = nil
        pending.removeAll()
        lock.unlock()
    }

    func push(_ data: Data, keyframe: Bool, token: UInt64) {
        lock.lock()
        defer { lock.unlock() }
        guard !stopped else { return }
        if keyframe {
            pending.removeAll()
            waiting = false
        } else if waiting {
            return
        } else if pending.count >= 3 {
            pending.removeAll()
            waiting = true
            requestRecovery(nil)
            return
        }
        pending.append((data, keyframe, token))
        guard !busy else { return }
        busy = true
        worker.async { [weak self] in self?.run() }
    }

    private func requestRecovery(_ reason: String?) {
        DispatchQueue.main.async { [weak self] in self?.recover(reason) }
    }

    private func next() -> (Data, Bool, UInt64)? {
        lock.lock()
        defer { lock.unlock() }
        guard !pending.isEmpty else {
            busy = false
            return nil
        }
        return pending.removeFirst()
    }

    private func run() {
        while let (bytes, key, token) = next() {
            autoreleasepool {
                do {
                    if let frame = try decoder.decode(bytes, keyframe: key) { publish(frame, token: token) }
                } catch {
                    lock.lock()
                    if pending.first?.1 != true {
                        pending.removeAll()
                        waiting = true
                    }
                    lock.unlock()
                    requestRecovery(error.localizedDescription)
                }
            }
        }
    }

    private func publish(_ frame: CVPixelBuffer, token: UInt64) {
        lock.lock()
        defer { lock.unlock() }
        guard !stopped else { return }
        let schedule = latest == nil
        latest = (frame, token)
        if schedule {
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.lock.lock()
                let image = self.latest
                self.latest = nil
                self.lock.unlock()
                if let image { self.deliver(image.0, image.1) }
            }
        }
    }
}

/// Network callbacks may race a main-thread stop or restart.
private final class RenderSlot: @unchecked Sendable {
    private let lock = NSLock()
    private var pump: RenderPump?

    func set(_ next: RenderPump?) {
        lock.lock()
        let old = pump
        pump = next
        lock.unlock()
        old?.stop()
    }

    func push(_ data: Data, keyframe: Bool, token: UInt64) {
        lock.lock()
        let target = pump
        lock.unlock()
        target?.push(data, keyframe: keyframe, token: token)
    }
}

@MainActor
final class RenderEngine {
    private nonisolated let slot = RenderSlot()
    private var window: RenderWindow?
    private var screenObserver: NSObjectProtocol?
    private var activity: NSObjectProtocol?
    private var generation = 0
    /// Acknowledges enqueue or headless delivery, not physical scanout.
    var onPresented: ((UInt64) -> Void)?
    var onNeedKeyframe: (() -> Void)?

    func start(screen: NSScreen, onExit: @escaping () -> Void, onError: @escaping (String) -> Void) {
        let layer = AVSampleBufferDisplayLayer()
        layer.videoGravity = .resizeAspect
        layer.backgroundColor = NSColor.black.cgColor
        layer.contentsScale = screen.backingScaleFactor
        var format: CMVideoFormatDescription?
        begin(onFrame: { image in
            try Self.display(image, on: layer, format: &format)
        }, onError: onError)

        let output = RenderWindow(contentRect: screen.frame, styleMask: .borderless,
                                  backing: .buffered, defer: false)
        output.isReleasedWhenClosed = false
        output.identifier = NSUserInterfaceItemIdentifier("LumaLink.Render")
        output.acceptsMouseMovedEvents = true
        output.backgroundColor = .black
        output.level = NSWindow.Level(rawValue: NSWindow.Level.mainMenu.rawValue + 1)
        output.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        output.hasShadow = false
        output.exit = { [weak self] in
            self?.stop()
            onExit()
        }
        let view = NSView(frame: NSRect(origin: .zero, size: screen.frame.size))
        view.layer = layer
        view.wantsLayer = true
        output.contentView = view
        output.setFrame(screen.frame, display: true)
        window = output
        let number = NSDeviceDescriptionKey("NSScreenNumber")
        if let selected = screen.deviceDescription[number] as? NSNumber {
            screenObserver = NotificationCenter.default.addObserver(
                forName: NSApplication.didChangeScreenParametersNotification, object: nil, queue: .main
            ) { [weak output] _ in
                DispatchQueue.main.async {
                    guard let output, let target = NSScreen.screens.first(where: {
                        $0.deviceDescription[number] as? NSNumber == selected
                    }) else { return }
                    if output.frame != target.frame { output.setFrame(target.frame, display: true) }
                    output.contentView?.layer?.contentsScale = target.backingScaleFactor
                }
            }
        }
        NSApp.activate(ignoringOtherApps: true)
        output.makeKeyAndOrderFront(nil)
        NSCursor.setHiddenUntilMouseMoves(true)
        activity = ProcessInfo.processInfo.beginActivity(
            options: [.idleDisplaySleepDisabled, .userInitiated],
            reason: "Showing a remote display")
    }

    func startHeadless(onFrame: @escaping (CVPixelBuffer) -> Void,
                       onError: @escaping (String) -> Void) {
        begin(onFrame: onFrame, onError: onError)
    }

    private func begin(onFrame: @escaping (CVPixelBuffer) throws -> Void,
                       onError: @escaping (String) -> Void) {
        stop()
        let current = generation
        let next = RenderPump(deliver: { [weak self] frame, token in
            guard let self, self.generation == current else { return }
            do {
                try onFrame(frame)
                if self.generation == current { self.onPresented?(token) }
            } catch { onError(error.localizedDescription) }
        }, recover: { [weak self] reason in
            guard let self, self.generation == current else { return }
            if let reason { onError(reason) }
            self.onNeedKeyframe?()
        })
        slot.set(next)
    }

    nonisolated func push(_ data: Data, keyframe: Bool, token: UInt64 = 0) {
        slot.push(data, keyframe: keyframe, token: token)
    }

    func stop() {
        generation &+= 1
        slot.set(nil)
        if let screenObserver { NotificationCenter.default.removeObserver(screenObserver) }
        screenObserver = nil
        if let activity { ProcessInfo.processInfo.endActivity(activity) }
        activity = nil
        if let window {
            NSCursor.setHiddenUntilMouseMoves(false)
            window.exit = nil
            window.orderOut(nil)
        }
        window = nil
    }

    private static func display(_ image: CVPixelBuffer, on layer: AVSampleBufferDisplayLayer,
                                format: inout CMVideoFormatDescription?) throws {
        if format.map({ CMVideoFormatDescriptionMatchesImageBuffer($0, imageBuffer: image) }) != true {
            try RenderFailure.check(CMVideoFormatDescriptionCreateForImageBuffer(
                allocator: kCFAllocatorDefault, imageBuffer: image, formatDescriptionOut: &format),
                "Preparing display format")
        }
        guard let format else { throw RenderFailure.malformed }
        var sample: CMSampleBuffer?
        var timing = CMSampleTimingInfo(duration: .invalid,
                                        presentationTimeStamp: CMClockGetTime(CMClockGetHostTimeClock()),
                                        decodeTimeStamp: .invalid)
        try RenderFailure.check(CMSampleBufferCreateReadyWithImageBuffer(
            allocator: kCFAllocatorDefault, imageBuffer: image, formatDescription: format,
            sampleTiming: &timing, sampleBufferOut: &sample), "Creating display sample")
        guard let sample else { throw RenderFailure.malformed }
        if let attachments = CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: true),
           let first = CFArrayGetValueAtIndex(attachments, 0) {
            let dictionary = unsafeBitCast(first, to: CFMutableDictionary.self)
            CFDictionarySetValue(dictionary, Unmanaged.passUnretained(kCMSampleAttachmentKey_DisplayImmediately).toOpaque(),
                                 Unmanaged.passUnretained(kCFBooleanTrue).toOpaque())
        }
        if #available(macOS 14, *) {
            let renderer = layer.sampleBufferRenderer
            if renderer.status == .failed || renderer.requiresFlushToResumeDecoding { renderer.flush() }
            renderer.enqueue(sample)
            if renderer.status == .failed { throw renderer.error ?? RenderFailure.malformed }
        } else {
            if layer.status == .failed || layer.requiresFlushToResumeDecoding { layer.flush() }
            layer.enqueue(sample)
            if layer.status == .failed { throw layer.error ?? RenderFailure.malformed }
        }
    }
}
