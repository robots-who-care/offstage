import AppKit
import OffstageEngine
import os
import SPIGuard
import WebKit

/// The Edit menu's commands a person gives in a page they see in a reveal window (ofs-ml8.14): what the reveal window
/// sends `WebKitEngine.performRevealedEdit(_:in:)` for ⌘Z, ⇧⌘Z, ⌘X, ⌘C, ⌘V and ⌘A once the page has left the key unhandled.
public enum RevealedEdit: String, Sendable, Equatable, CaseIterable {
    case undo, redo, cut, copy, paste, selectAll
}

/// The person's editing in a revealed page and their clipboard there (ofs-ml8.14; docs/architecture.md, "Reveal and hide"
/// and "Clipboard").
///
/// **Commands.** Each goes to the revealed session's view that holds the window's first responder (else the view in front)
/// as the Edit menu's item would send it: `cut:`, `copy:`, `paste:` and `selectAll:` to the web view, `undo:` and `redo:`
/// up its responder chain to the window, whose undo manager holds the page's editing steps, when there is something to
/// undo or redo.
///
/// **Paste.** The page reads the person's clipboard only through the person's own paste: the key here, WebKit's context
/// menu Paste, or the Paste menu WebKit shows for a revealed page's `navigator.clipboard.read` (`ClipboardReadPolicy`).
/// For each, the clipboard is lent (`PasteboardGate.lendPersonClipboard(allowingPastesInto:count:)`, admitting revealed views
/// only) just before the paste is sent, and the loan ends once the page's process has handled it: a script call in a
/// world of Offstage's own (`barrierWorld`) is sent after the paste, and WebKit handles a page's messages in order, so its
/// answer means the paste, with every read it made, is over. The loan ends after `loanLimit` at the latest, at once when
/// any page writes the clipboard meanwhile, and when the reveal ends. For a paste command a write in progress is finished
/// first, so the capture board is empty; a DOM paste read's loan stands in at the capture board's change count instead
/// (`PasteboardGate.LoanCount`).
///
/// **Copy and cut.** The page writes as it always does, onto the capture board; the capture gives the write to the system
/// clipboard when the revealed session is its only possible writer (`ClipboardPolicy.personClipboard`). After the key's
/// command the write is finished at once, so it is on the clipboard without waiting for the capture's quiet period.
@MainActor
enum RevealedEditing {
    /// The longest a loan of the person's clipboard lasts.
    static let loanLimit: Duration = .seconds(2)

    /// The world of the script call that marks the end of a paste: Offstage's own, so no page code runs in it.
    static let barrierWorld = WKContentWorld.world(name: "offstage-edit-barrier")

    private static let log = Logger(subsystem: Bundle.main.bundleIdentifier ?? "WebKitEngine", category: "reveal-edit")

    /// The view an edit goes to: the one holding its window's first responder, else the one in front.
    static func target(in views: [WKWebView]) -> WKWebView? {
        var responder = views.last?.window?.firstResponder as? NSView
        while let current = responder {
            if let webView = current as? WKWebView, views.contains(webView) { return webView }
            responder = current.superview
        }
        return views.last
    }

    /// Sends `edit` to `view`, a revealed page. Returns whether something took it.
    @discardableResult
    static func perform(_ edit: RevealedEdit, on view: WKWebView) -> Bool {
        guard NativePopupSuppression.isRevealed(view) else { return false }
        switch edit {
        case .paste:
            return paste(into: view)
        case .copy, .cut:
            let sent = view.tryToPerform(edit == .copy ? #selector(NSText.copy(_:)) : #selector(NSText.cut(_:)), with: nil)
            Task { @MainActor [weak view] in
                if let view { await barrier([view], limit: loanLimit) }
                ClipboardCapture.shared.finishPending(.general)
            }
            return sent
        case .selectAll:
            return view.tryToPerform(#selector(NSText.selectAll(_:)), with: nil)
        case .undo, .redo:
            return undoOrRedo(edit == .undo ? Selector(("undo:")) : Selector(("redo:")), from: view)
        }
    }

    /// The person's paste into `view`: the clipboard lent, the paste sent, the loan ended once the page handled it.
    @discardableResult
    static func paste(into view: WKWebView) -> Bool {
        guard let loan = lend(for: [view]) else { return false }
        let sent = view.tryToPerform(#selector(NSText.paste(_:)), with: nil)
        endAfterBarrier(loan, views: [view])
        return sent
    }

    /// Lends the person's clipboard for a paste into one of `views`, admitting revealed views only, after finishing any
    /// write in progress (so the capture board is empty whether or not a loan is made: a menu's Paste goes ahead without
    /// one, and then reads nothing). Nil, with the reason logged, when the gate cannot lend it, or when a hidden view
    /// shares a web process with one of `views`: WebKit grants a paste's access to the page's process, so such a view
    /// could read the loan too. Views of one opener group share a process, and all of them move into the reveal window
    /// together, so this is not expected.
    ///
    /// `count` is `.matchingCapture` for the Paste of WebKit's menu for `navigator.clipboard.read`, whose page noted the
    /// general pasteboard's change count when it asked: no write in progress is finished then (that would change the
    /// count the read is checked against), and if no loan is made the write is finished after all, so the read is
    /// rejected rather than answered from the capture board.
    static func lend(for views: [WKWebView], count: PasteboardGate.LoanCount = .fresh) -> PasteboardGate.PersonClipboardLoan? {
        if case .fresh = count { ClipboardCapture.shared.finishPending(.general) }
        let loan = makeLoan(for: views, count: count)
        if loan == nil, case .matchingCapture = count { ClipboardCapture.shared.finishPending(.general) }
        return loan
    }

    private static func makeLoan(for views: [WKWebView], count: PasteboardGate.LoanCount) -> PasteboardGate.PersonClipboardLoan? {
        if case .matchingCapture = count, ClipboardCapture.shared.hasWriteInProgress(.general) {
            log.error("the person's paste in a revealed page was refused: a page's write to the clipboard has not settled")
            return nil
        }
        if let shared = sharedProcess(of: views) {
            log.error("the person's paste in a revealed page was refused: a hidden page shares its web process (\(shared, privacy: .public))")
            return nil
        }
        guard let loan = PasteboardGate.lendPersonClipboard(allowingPastesInto: admits, count: count) else {
            log.error("the person's paste in a revealed page was refused: the clipboard gate cannot lend their clipboard")
            return nil
        }
        return loan
    }

    /// The web process one of `views` shares with a hidden view, if any. Fails closed: when a hidden view exists and the
    /// process of one of `views` cannot be read, the process is unknown and counts as shared (pid 0).
    static func sharedProcess(of views: [WKWebView]) -> pid_t? {
        let hidden = Array(NativePopupSuppression.hiddenViews)
        guard !hidden.isEmpty else { return nil }
        let pids = views.map(processIdentifier)
        if pids.contains(where: { $0 == nil }) { return 0 }
        let revealed = Set(pids.compactMap { $0 })
        return hidden.lazy.compactMap(processIdentifier).first { revealed.contains($0) }
    }

    private static func processIdentifier(_ view: WKWebView) -> pid_t? {
        guard let pid = try? SPIWebView(view).webContentProcessIdentifier(), pid > 0 else { return nil }
        return pid
    }

    /// What a loan admits: a web view the person sees now.
    static func admits(_ view: NSView) -> Bool {
        guard let webView = view as? WKWebView else { return false }
        return NativePopupSuppression.isRevealed(webView)
    }

    /// Sends `action` up `view`'s responder chain to the first responder that implements it, if that responder says it
    /// is possible now (as a menu validates its item), so an empty undo stack is never asked to undo.
    private static func undoOrRedo(_ action: Selector, from view: WKWebView) -> Bool {
        var responder: NSResponder? = view
        while let current = responder, !current.responds(to: action) { responder = current.nextResponder }
        guard let target = responder else { return false }
        let item = NSMenuItem(title: "", action: action, keyEquivalent: "")
        if let validating = target as? NSMenuItemValidation, !validating.validateMenuItem(item) { return false }
        if !(target is NSMenuItemValidation), let validating = target as? NSUserInterfaceValidations,
           !validating.validateUserInterfaceItem(item) { return false }
        return target.tryToPerform(action, with: nil)
    }

    /// Ends `loan` once every one of `views` has handled what was sent to it before now, or after `loanLimit`.
    private static func endAfterBarrier(_ loan: PasteboardGate.PersonClipboardLoan, views: [WKWebView]) {
        Task { @MainActor in
            await barrier(views, limit: loanLimit)
            loan.end()
        }
    }

    /// Waits until each view's page has answered a script call sent now, in `barrierWorld`, or until `limit`. WebKit sends
    /// a page's messages in order and its process handles them in order, so the answer comes after everything sent before
    /// it (an edit command, the reply to a Paste menu) has been handled.
    static func barrier(_ views: [WKWebView], limit: Duration) async {
        guard !views.isEmpty else { return }
        let pending = Pending(count: views.count)
        for view in views {
            view.evaluateJavaScript(ScriptSourceTap.sent("void 0"), in: nil, in: barrierWorld) { _ in pending.count -= 1 }
        }
        let deadline = ContinuousClock.now + limit
        while pending.count > 0, ContinuousClock.now < deadline { try? await Task.sleep(for: .milliseconds(5)) }
    }

    @MainActor
    private final class Pending {
        var count: Int
        init(count: Int) { self.count = count }
    }

    // MARK: Menus

    private static var menuObserver: NSObjectProtocol?

    /// Starts watching the menu items AppKit sends (`NSMenu.willSendActionNotification`), so a Paste the person chooses in
    /// a revealed page's menu lends their clipboard for it; idempotent. Public API: no method is replaced.
    static func installMenuObserver() {
        guard menuObserver == nil else { return }
        menuObserver = NotificationCenter.default.addObserver(forName: NSMenu.willSendActionNotification, object: nil, queue: nil) { note in
            // AppKit sends menu actions on the main thread, where it posts this.
            nonisolated(unsafe) let item = note.userInfo?["MenuItem"] as? NSMenuItem
            MainActor.assumeIsolated {
                if let item { menuWillSend(item) }
            }
        }
    }

    /// The person chose `item`, and AppKit is about to send its action. For WebKit's Paste (`DOMPasteGate.pasteMenuItem`:
    /// a context menu's Paste items, and the DOM paste menu's one item) while a page is revealed, the
    /// clipboard is lent first, admitting revealed views only (WebKit grants the page access as the action runs), and
    /// the loan ends once every revealed page has handled what the action sent it. With no page revealed nothing is lent:
    /// a hidden page's menus are refused before they are shown.
    static func menuWillSend(_ item: NSMenuItem) {
        guard let kind = DOMPasteGate.pasteMenuItem(item) else { return }
        let views = NativePopupSuppression.revealedViews
        guard !views.isEmpty, let loan = lend(for: views, count: kind == .domPasteRead ? .matchingCapture : .fresh) else { return }
        // Runs after the action has been sent, so the barrier follows what the action sent.
        endAfterBarrier(loan, views: views)
    }
}

// MARK: The engine's revealed edit (ofs-ml8.14)

extension WebKitSession {
    /// Sends `edit` to the session's revealed page (`RevealedEditing`). False when the session is not revealed.
    func performRevealedEdit(_ edit: RevealedEdit) -> Bool {
        guard isRevealed, let view = RevealedEditing.target(in: sessionWindow.views) else { return false }
        return RevealedEditing.perform(edit, on: view)
    }
}

extension WebKitEngine {
    /// The person's ⌘Z, ⇧⌘Z, ⌘X, ⌘C, ⌘V or ⌘A in the session's reveal window, which the page saw first and left unhandled:
    /// sent to the revealed page that holds the window's first responder, with the person's clipboard lent for a paste
    /// (`RevealedEditing`). Only the reveal window calls it: no tool and no host command reaches it. Returns false when the
    /// session is not revealed, or nothing took the command.
    @discardableResult
    public func performRevealedEdit(_ edit: RevealedEdit, in session: SessionID) -> Bool {
        (try? self.session(session))?.performRevealedEdit(edit) ?? false
    }
}
