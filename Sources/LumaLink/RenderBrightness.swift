import CoreGraphics
import Darwin

/// Optional and intentionally limited to built-in panels. DisplayServices is
/// private and can disappear, so never let it gate normal display streaming.
@MainActor
final class RenderBrightness {
    private typealias Reader = @convention(c) (CGDirectDisplayID, UnsafeMutablePointer<Float>) -> Int32
    private typealias Writer = @convention(c) (CGDirectDisplayID, Float) -> Int32
    private static let framework = dlopen(
        "/System/Library/PrivateFrameworks/DisplayServices.framework/DisplayServices",
        RTLD_LOCAL | RTLD_LAZY)
    private let read: Reader
    private let write: Writer
    private let display: CGDirectDisplayID

    init?(displayID: CGDirectDisplayID) {
        guard CGDisplayIsBuiltin(displayID) != 0, let framework = Self.framework,
              let getter = dlsym(framework, "DisplayServicesGetBrightness"),
              let setter = dlsym(framework, "DisplayServicesSetBrightness") else { return nil }
        read = unsafeBitCast(getter, to: Reader.self)
        write = unsafeBitCast(setter, to: Writer.self)
        display = displayID
        guard value != nil else { return nil }
    }

    var value: Double? {
        var current: Float = 0
        guard CGDisplayIsBuiltin(display) != 0, read(display, &current) == 0,
              (0...1).contains(current) else { return nil }
        return Double(current)
    }

    @discardableResult
    func set(_ brightness: Double) -> Bool {
        guard CGDisplayIsBuiltin(display) != 0, (0...1).contains(brightness) else { return false }
        return write(display, Float(brightness)) == 0
    }
}
