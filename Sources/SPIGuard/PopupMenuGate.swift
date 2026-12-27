import AppKit
import ObjectiveC
import Synchronization

/// Keeps WebKit's native `<select>` menus off the screen for the views a caller names.
///
/// WebKit shows a select popup in the app process: `WebPopupMenuProxyMac` hands the menu to
/// AppKit's menu implementation object with a temporary anchor view inside the web view, and
/// AppKit places it on the real screen even when the web view's window is offscreen or absent
/// (bug ofs-vhe.24). The gate replaces that one AppKit method. For an anchor the predicate
/// claims, it returns at once, as if the user dismissed the menu: WebKit reports the unchanged
/// selection and the page sees no change. Every other menu goes through untouched.
///
/// Private API (`popups.menu-gate`). The public fallback, cancelling menu tracking from
/// `NSMenu.didBeginTrackingNotification`, lives with the caller (`WebKitEngine`).
/// See harness/fixtures/notes/native-popups.md.
@MainActor
public enum PopupMenuGate {
    /// Decides, for the view a popup menu is about to be shown for, whether to swallow it.
    public typealias Predicate = @MainActor (NSView) -> Bool

    /// Installs the gate once per process. Later calls replace the predicate and do not
    /// patch again.
    ///
    /// - Throws: `SPIError.unavailable` when the menu implementation or its method is missing
    ///   or disabled; `SPIError.webKitFailure` if the method cannot be found to replace.
    public static func install(suppressingMenusFor predicate: @escaping Predicate) throws(SPIError) {
        try SPIRegistry.require(.popupMenuGate)
        currentPredicate = predicate
        guard !isInstalled else { return }
        try replacePopUpMethod()
        isInstalled = true
    }

    /// True once the replacement is in place.
    public private(set) static var isInstalled = false

    /// How many menus the gate has swallowed since launch. Readable from any thread.
    public nonisolated static var suppressedMenuCount: Int {
        suppressedTally.withLock { $0 }
    }

    private nonisolated static let suppressedTally = Mutex(0)
    private static var currentPredicate: Predicate = { _ in false }

    private static let implementationClassName = "NSCocoaMenuImpl"
    private static let popUpSelector = NSSelectorFromString(
        "popUpMenu:atLocation:width:forView:withSelectedItem:withFont:withFlags:withOptions:")

    private typealias PopUpFunction = @convention(c) (
        AnyObject, Selector, NSMenu, NSPoint, CGFloat, NSView?, Int, NSFont?, UInt, NSDictionary?
    ) -> Void
    private typealias PopUpBlock = @convention(block) (
        AnyObject, NSMenu, NSPoint, CGFloat, NSView?, Int, NSFont?, UInt, NSDictionary?
    ) -> Void

    private static func replacePopUpMethod() throws(SPIError) {
        guard let owner = declaringClass(), let method = class_getInstanceMethod(owner, popUpSelector) else {
            throw .webKitFailure(operation: "popup menu gate", message: "the menu implementation method was not found")
        }
        let original = unsafeBitCast(method_getImplementation(method), to: PopUpFunction.self)
        let selector = popUpSelector
        let replacement: PopUpBlock = { impl, menu, location, width, view, selected, font, flags, options in
            if let view, MainActor.assumeIsolated({ currentPredicate(view) }) {
                suppressedTally.withLock { $0 += 1 }
                return
            }
            original(impl, selector, menu, location, width, view, selected, font, flags, options)
        }
        method_setImplementation(method, imp_implementationWithBlock(replacement))
    }

    /// The class that defines the method itself, so the replacement never lands on a
    /// superclass by accident.
    private static func declaringClass() -> AnyClass? {
        var candidate: AnyClass? = NSClassFromString(implementationClassName)
        while let cls = candidate {
            if definesOwnMethod(cls, popUpSelector) { return cls }
            candidate = class_getSuperclass(cls)
        }
        return nil
    }

    private static func definesOwnMethod(_ cls: AnyClass, _ selector: Selector) -> Bool {
        var count: UInt32 = 0
        guard let methods = class_copyMethodList(cls, &count) else { return false }
        defer { free(methods) }
        return (0..<Int(count)).contains { method_getName(methods[$0]) == selector }
    }
}
