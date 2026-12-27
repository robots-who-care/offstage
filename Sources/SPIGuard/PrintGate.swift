import AppKit
import ObjectiveC
import os
import Synchronization

/// Backstop that keeps every print operation and print panel off the screen, for the whole process (ofs-5uz.15;
/// docs/architecture.md, "Native UI surfaces").
///
/// `window.print()` reaches the UI delegate's private print callback (`HiddenUIDelegate`, `dialogs.print`), which prints
/// nothing. The SDK's only print entry point is `-[WKWebView printOperationWithPrintInfo:]`, which hands the app an
/// operation to run, and Offstage never runs one; with the callback withheld, WebKit completes the request itself and runs
/// no print operation through any public entry point (measured: NativeSurfaceTests.printWithCallbackWithheld, this gate
/// refusing nothing). This gate is for whatever that missed, such as a later WebKit or a private path: an app-modal print
/// panel would appear on the user's screen and block the main thread, and so every session. It replaces the public methods that run an operation or show a print panel and
/// refuses each call as if the person had pressed Cancel. Offstage's own UI never prints, so nothing is exempt.
///
/// Public API only, replaced once per process here because only SPIGuard may change method implementations. Every
/// refusal is counted and logged; in a correct run the count stays 0.
@MainActor
public enum PrintGate {
    /// Installs the backstop once per process. Call it before any web view exists (the engine's factory does).
    public static func install() {
        guard !isInstalled else { return }
        isInstalled = true
        replaceRunOperation()
        replaceRunOperationModal()
        replacePanelRunModal()
        replacePanelRunModalWithInfo()
        replacePanelBeginSheet()
        replacePanelBeginSheetWithSelector()
    }

    /// True once the replacements are in place.
    public private(set) static var isInstalled = false

    /// The methods replaced, by their Objective-C names; a method this macOS lacks is skipped (and not listed).
    public private(set) static var replacedMethods: [String] = []

    /// Print operations and panels refused since launch. Readable from any thread.
    public nonisolated static var refusedCount: Int { refusals.withLock { $0 } }

    private nonisolated static let refusals = Mutex(0)
    private nonisolated static let log = Logger(subsystem: Bundle.main.bundleIdentifier ?? "SPIGuard", category: "print")

    private nonisolated static func refuse(_ what: String) {
        refusals.withLock { $0 += 1 }
        log.error("print gate refused \(what, privacy: .public): Offstage never prints or shows a print panel")
    }

    private static func method(_ cls: AnyClass, _ name: String) -> Method? {
        let selector = NSSelectorFromString(name)
        guard let method = class_getInstanceMethod(cls, selector) else { return nil }
        replacedMethods.append("-[\(NSStringFromClass(cls)) \(name)]")
        return method
    }

    // MARK: NSPrintOperation

    private typealias RunBlock = @convention(block) (NSPrintOperation) -> Bool

    /// `-runOperation`: answered NO, as a cancelled operation returns.
    private static func replaceRunOperation() {
        guard let method = method(NSPrintOperation.self, "runOperation") else { return }
        let replacement: RunBlock = { _ in
            refuse("-[NSPrintOperation runOperation]")
            return false
        }
        method_setImplementation(method, imp_implementationWithBlock(replacement))
    }

    private typealias RunModalBlock = @convention(block) (NSPrintOperation, NSWindow?, AnyObject?, OpaquePointer?, UnsafeMutableRawPointer?) -> Void

    /// `-runOperationModalForWindow:delegate:didRunSelector:contextInfo:`: returns without running. The delegate's
    /// selector is not called (its signature carries a BOOL and a context pointer); nothing in Offstage runs one.
    private static func replaceRunOperationModal() {
        guard let method = method(NSPrintOperation.self, "runOperationModalForWindow:delegate:didRunSelector:contextInfo:") else { return }
        let replacement: RunModalBlock = { _, _, _, _, _ in
            refuse("-[NSPrintOperation runOperationModalForWindow:...]")
        }
        method_setImplementation(method, imp_implementationWithBlock(replacement))
    }

    // MARK: NSPrintPanel

    private typealias PanelRunBlock = @convention(block) (NSPrintPanel) -> Int
    private typealias PanelRunWithInfoBlock = @convention(block) (NSPrintPanel, NSPrintInfo?) -> Int
    private typealias PanelSheetBlock = @convention(block) (NSPrintPanel, NSPrintInfo?, NSWindow?, AnyObject?) -> Void
    private typealias PanelSheetSelectorBlock = @convention(block) (NSPrintPanel, NSPrintInfo?, NSWindow?, AnyObject?, OpaquePointer?, UnsafeMutableRawPointer?) -> Void
    private typealias PanelResultHandler = @convention(block) (Int) -> Void

    /// `NSPrintPanel`'s cancel result (`NSPrintPanelResultCancelled`, `NSModalResponseCancel`).
    private static let cancelled = NSApplication.ModalResponse.cancel.rawValue

    private static func replacePanelRunModal() {
        guard let method = method(NSPrintPanel.self, "runModal") else { return }
        let replacement: PanelRunBlock = { _ in
            refuse("-[NSPrintPanel runModal]")
            return cancelled
        }
        method_setImplementation(method, imp_implementationWithBlock(replacement))
    }

    private static func replacePanelRunModalWithInfo() {
        guard let method = method(NSPrintPanel.self, "runModalWithPrintInfo:") else { return }
        let replacement: PanelRunWithInfoBlock = { _, _ in
            refuse("-[NSPrintPanel runModalWithPrintInfo:]")
            return cancelled
        }
        method_setImplementation(method, imp_implementationWithBlock(replacement))
    }

    /// `-beginSheetUsingPrintInfo:onWindow:completionHandler:`: the handler hears Cancel at once.
    private static func replacePanelBeginSheet() {
        guard let method = method(NSPrintPanel.self, "beginSheetUsingPrintInfo:onWindow:completionHandler:") else { return }
        let replacement: PanelSheetBlock = { _, _, _, handler in
            refuse("-[NSPrintPanel beginSheetUsingPrintInfo:onWindow:completionHandler:]")
            guard let handler else { return }
            unsafeBitCast(handler, to: PanelResultHandler.self)(cancelled)
        }
        method_setImplementation(method, imp_implementationWithBlock(replacement))
    }

    /// `-beginSheetWithPrintInfo:modalForWindow:delegate:didEndSelector:contextInfo:`: returns without a sheet; the
    /// delegate's selector is not called.
    private static func replacePanelBeginSheetWithSelector() {
        guard let method = method(NSPrintPanel.self, "beginSheetWithPrintInfo:modalForWindow:delegate:didEndSelector:contextInfo:") else { return }
        let replacement: PanelSheetSelectorBlock = { _, _, _, _, _, _ in
            refuse("-[NSPrintPanel beginSheetWithPrintInfo:modalForWindow:...]")
        }
        method_setImplementation(method, imp_implementationWithBlock(replacement))
    }
}
