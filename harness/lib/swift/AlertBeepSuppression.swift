import AppKit
import ObjectiveC

/// Hidden test views must make no sound. A key or command event that nothing handles runs
/// off the end of the responder chain, and -[NSResponder noResponderFor:] then plays the
/// system alert beep. A typed string can produce dozens of beeps in a burst, which the user
/// heard on 2026-12-17 (bug: hidden sessions must never beep).
///
/// Replaces noResponderFor: process-wide with a counter, so nothing beeps and the count of
/// swallowed beeps can be reported. Call once at startup, before any window exists.
enum AlertBeepSuppression {
    nonisolated(unsafe) private(set) static var suppressedCount = 0
    nonisolated(unsafe) private static var isInstalled = false

    @discardableResult
    static func install() -> Bool {
        if isInstalled { return true }
        let selector = NSSelectorFromString("noResponderFor:")
        guard let method = class_getInstanceMethod(NSResponder.self, selector) else { return false }
        let silent: @convention(block) (AnyObject, Selector) -> Void = { _, _ in suppressedCount += 1 }
        method_setImplementation(method, imp_implementationWithBlock(silent))
        isInstalled = true
        return true
    }
}
