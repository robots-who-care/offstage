import AppKit
import ObjectiveC
import os
import WebKit

/// Refuses a paste command sent to a web view the person is not using while their clipboard is lent to a revealed page
/// (ofs-ml8.14; `PasteboardGate.lendPersonClipboard(allowingPastesInto:count:)`).
///
/// WebKit grants a page's process access to the general pasteboard's contents when the app sends its view a paste
/// command (`WebPageProxy::willPerformPasteCommand`, inside `-[WKWebView paste:]` and the other paste actions), whichever
/// view it is. During a loan the general name gives the loan board, so a paste command sent to any other view then would
/// hand that view the person's clipboard. Nothing in Offstage sends one (no main menu, keys for another window are never
/// answered, a hidden view's context menu is refused), and this makes it so whatever the sender: each paste action WebKit
/// implements on `WKWebView` is replaced once per process, and while a loan is open a command into a view the loan does
/// not admit does nothing and is counted (`PasteboardGate.refusedPasteCommandCount`). Outside a loan every command goes
/// through untouched.
///
/// The actions are public responder actions (`paste:`, `pasteAsPlainText:`, `pasteAsRichText:`, `pasteFont:`,
/// `readSelectionFromPasteboard:`) and the two private paste variants WebKit adds (`_pasteAsQuotation:`,
/// `_pasteAndMatchStyle:`), plus `_executeEditCommand:argument:completion:` for a paste command named in it and
/// `doCommandBySelector:` for a paste action a key binding names. Each is replaced only when `WKWebView` implements it, so
/// none is ever called that does not exist. Only the replacement is unusual, and only SPIGuard may change method
/// implementations.
@MainActor
public enum PasteCommandGuard {
    /// The paste actions replaced on `WKWebView` when it implements them.
    nonisolated static let actionSelectors = ["paste:", "pasteAsPlainText:", "pasteAsRichText:", "pasteFont:", "_pasteAsQuotation:", "_pasteAndMatchStyle:",
                                  "readSelectionFromPasteboard:"]
    /// The edit command entry point, replaced for the paste commands named in it.
    static let commandSelector = "_executeEditCommand:argument:completion:"
    /// The key binding entry point, replaced for the paste actions named in it.
    static let keyBindingSelector = "doCommandBySelector:"
    /// WebKit's names for the commands that read the pasteboard (`pasteAccessCategoryForCommand`), compared ignoring case.
    nonisolated static let pasteCommandNames: Set<String> = ["paste", "pasteandmatchstyle", "pasteasquotation", "pasteasplaintext", "pastefont"]

    /// Replaces the paste actions once per process; returns the selectors replaced (empty when `paste:` itself was not
    /// found, and then no loan is made).
    @discardableResult
    static func install() -> [String] {
        if let installed { return installed }
        let replaced = replaceActions() + replaceEditCommand() + replaceKeyBinding()
        installed = replaced.contains("paste:") ? replaced : []
        return installed ?? []
    }

    /// True once `paste:` and the other actions WebKit implements are guarded.
    public static var isInstalled: Bool { installed?.isEmpty == false }

    /// The selectors replaced, for the capability report and tests.
    public static var guardedSelectors: [String] { installed ?? [] }

    private static var installed: [String]?

    private static func ownMethod(_ name: String) -> (Selector, Method)? {
        let selector = NSSelectorFromString(name)
        guard AppKitPatches.definesOwnMethod(WKWebView.self, selector),
              let method = class_getInstanceMethod(WKWebView.self, selector) else { return nil }
        return (selector, method)
    }

    private static func replaceActions() -> [String] {
        typealias Action = @convention(c) (AnyObject, Selector, AnyObject?) -> Void
        var replaced: [String] = []
        for name in actionSelectors {
            guard let (selector, method) = ownMethod(name) else { continue }
            let original = unsafeBitCast(method_getImplementation(method), to: Action.self)
            let replacement: @convention(block) (AnyObject, AnyObject?) -> Void = { receiver, sender in
                if refuses(receiver) { return }
                original(receiver, selector, sender)
            }
            method_setImplementation(method, imp_implementationWithBlock(replacement))
            replaced.append(name)
        }
        return replaced
    }

    private static func replaceEditCommand() -> [String] {
        typealias Command = @convention(c) (AnyObject, Selector, NSString?, NSString?, AnyObject?) -> Void
        typealias Completion = @convention(block) (Bool) -> Void
        guard let (selector, method) = ownMethod(commandSelector) else { return [] }
        let original = unsafeBitCast(method_getImplementation(method), to: Command.self)
        let replacement: @convention(block) (AnyObject, NSString?, NSString?, AnyObject?) -> Void = { receiver, command, argument, completion in
            if let command, pasteCommandNames.contains((command as String).lowercased()), refuses(receiver) {
                if let completion { unsafeBitCast(completion, to: Completion.self)(false) }
                return
            }
            original(receiver, selector, command, argument, completion)
        }
        method_setImplementation(method, imp_implementationWithBlock(replacement))
        return [commandSelector]
    }

    /// True for an action that reads the pasteboard into the page: one of `actionSelectors`, or any other whose name starts
    /// with "paste" or "_paste" but is not about the pasteboard object itself.
    nonisolated static func isPasteAction(_ selector: Selector) -> Bool {
        let name = NSStringFromSelector(selector)
        if actionSelectors.contains(name) { return true }
        let lowered = name.lowercased()
        return (lowered.hasPrefix("paste") || lowered.hasPrefix("_paste")) && !lowered.hasPrefix("pasteboard")
    }

    private static func replaceKeyBinding() -> [String] {
        typealias Command = @convention(c) (AnyObject, Selector, Selector) -> Void
        guard let (selector, method) = ownMethod(keyBindingSelector) else { return [] }
        let original = unsafeBitCast(method_getImplementation(method), to: Command.self)
        let replacement: @convention(block) (AnyObject, Selector) -> Void = { receiver, command in
            if isPasteAction(command), refuses(receiver) { return }
            original(receiver, selector, command)
        }
        method_setImplementation(method, imp_implementationWithBlock(replacement))
        return [keyBindingSelector]
    }

    /// AppKit sends responder actions on the main thread; one from elsewhere is passed on untouched.
    private nonisolated static func refuses(_ receiver: AnyObject) -> Bool {
        guard Thread.isMainThread else { return false }
        let view = receiver as? NSView
        return MainActor.assumeIsolated { PasteboardGate.refusesPasteCommand(into: view) }
    }
}
