import AppKit

/// Reads and sets a display's brightness, as the brightness keys do. macOS has no public API for
/// it, so this goes through DisplayServices, the private framework behind those keys, loaded at
/// run time. It works on the built-in display and Apple's own external displays; elsewhere, or
/// should a later macOS drop the framework, it does nothing.
enum Brightness {
    private typealias GetFunction = @convention(c) (CGDirectDisplayID, UnsafeMutablePointer<Float>) -> Int32
    private typealias SetFunction = @convention(c) (CGDirectDisplayID, Float) -> Int32
    private typealias CanChangeFunction = @convention(c) (CGDirectDisplayID) -> Bool

    private static let framework = dlopen("/System/Library/PrivateFrameworks/DisplayServices.framework/DisplayServices", RTLD_LAZY)

    private static func function<T>(_ name: String, as type: T.Type) -> T? {
        guard let framework, let symbol = dlsym(framework, name) else { return nil }
        return unsafeBitCast(symbol, to: type)
    }

    private static let getBrightness = function("DisplayServicesGetBrightness", as: GetFunction.self)
    private static let setBrightness = function("DisplayServicesSetBrightness", as: SetFunction.self)
    private static let canChangeBrightness = function("DisplayServicesCanChangeBrightness", as: CanChangeFunction.self)

    /// 0…1, or nil if this display's brightness can't be read or changed.
    static func get(_ display: CGDirectDisplayID) -> Float? {
        guard let getBrightness, canChangeBrightness?(display) ?? false else { return nil }
        var value: Float = 0
        return getBrightness(display, &value) == 0 ? value : nil
    }

    @discardableResult
    static func set(_ display: CGDirectDisplayID, to value: Float) -> Bool {
        setBrightness?(display, min(max(value, 0), 1)) == 0
    }
}

/// Turns a display up to full brightness while the viewer is open, and back to where it was afterwards.
@MainActor
final class BrightnessBoost {
    private let display: CGDirectDisplayID
    private let previous: Float

    /// nil if the display is already at full brightness or its brightness can't be changed.
    init?(screen: NSScreen) {
        guard let number = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber else { return nil }
        display = number.uint32Value
        guard let current = Brightness.get(display), current < 1, Brightness.set(display, to: 1) else { return nil }
        previous = current
        logger.debug("brightness \(current, format: .fixed(precision: 2)) → 1")
    }

    func end() {
        // If you turned it down yourself meanwhile (one press of the brightness key is 1/16), keep yours.
        guard let current = Brightness.get(display), current > 0.97 else { return }
        Brightness.set(display, to: previous)
        logger.debug("brightness back to \(self.previous, format: .fixed(precision: 2))")
    }
}
