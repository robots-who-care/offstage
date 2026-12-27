import AppKit
import ObjectiveC

/// Keeps popovers off the screen for the positioning views a caller names. WebKit shows the
/// `<input type=color>` picker as an NSPopover anchored to an invisible color well it adds to
/// the web view's window; a page can open it with `showPicker()`, which no page-level guard can
/// cancel (bug ofs-vhe.24, harness/fixtures/notes/native-popups.md).
///
/// Replaces the public `-[NSPopover showRelativeToRect:ofView:preferredEdge:]` once per process.
/// For a view the predicate claims, the popover is not shown and its delegate is told it
/// closed, so WebKit ends the picker as if the user dismissed it. Every other popover goes
/// through untouched. Public API, so no feature guard; the replacement lives here because only
/// SPIGuard may change method implementations.
@MainActor
public enum PopoverGate {
    /// Decides, for a popover's positioning view, whether to swallow the popover.
    public typealias Predicate = @MainActor (NSView) -> Bool

    /// Installs the gate once per process; later calls replace the predicate.
    public static func install(suppressingPopoversFor predicate: @escaping Predicate) {
        currentPredicate = predicate
        guard !isInstalled else { return }
        replaceShowMethod()
        isInstalled = true
    }

    /// True once the replacement is in place.
    public private(set) static var isInstalled = false

    /// How many popovers the gate has swallowed since launch.
    public private(set) static var suppressedPopoverCount = 0

    private static var currentPredicate: Predicate = { _ in false }

    private typealias ShowFunction = @convention(c) (NSPopover, Selector, NSRect, NSView, UInt) -> Void
    private typealias ShowBlock = @convention(block) (NSPopover, NSRect, NSView, UInt) -> Void

    private static func replaceShowMethod() {
        let selector = #selector(NSPopover.show(relativeTo:of:preferredEdge:))
        guard let method = class_getInstanceMethod(NSPopover.self, selector) else { return }
        let original = unsafeBitCast(method_getImplementation(method), to: ShowFunction.self)
        let replacement: ShowBlock = { popover, rect, view, edge in
            let swallowed = MainActor.assumeIsolated { swallowIfClaimed(popover, positioningView: view) }
            if !swallowed { original(popover, selector, rect, view, edge) }
        }
        method_setImplementation(method, imp_implementationWithBlock(replacement))
    }

    private static func swallowIfClaimed(_ popover: NSPopover, positioningView: NSView) -> Bool {
        guard currentPredicate(positioningView) else { return false }
        suppressedPopoverCount += 1
        popover.delegate?.popoverDidClose?(Notification(name: NSPopover.didCloseNotification, object: popover))
        return true
    }
}
