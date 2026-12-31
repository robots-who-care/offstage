import Foundation
import OffstageEngine

/// One tab's held file chooser (ofs-xqd.6).
///
/// A page's file chooser (a file input's click or `showPicker()`) is not shown: WebKit's completion handler is kept and the
/// chooser is reported to the agent, which answers with files (`answer`, the upload tool) or leaves it. It ends, whichever
/// comes first, by the agent's answer, by `dismissAll` (tab closed, session unloaded, web content process ended, the page
/// committed a new document, the view replaced) or by the hold limit (5 minutes). A page has one chooser open at a time, as
/// WebKit's own panel allows (WebKit's web process ignores a second request while one is open, so a page cannot normally
/// reach the delegate with another; if it does, the new one cancels the one held). Unlike a dialog it pauses nothing; the page and every call on
/// it run on while a chooser is held.
///
/// The completion handler is called exactly once on every path: `Reply` forgets it the first time it is called and calls it
/// with Cancel when it is released uncalled. WebKit raises an exception for a handler released without a call, and for a
/// second call.
@MainActor
final class TabFileChoosers {
    /// WebKit's completion handler for one chooser, called exactly once.
    @MainActor
    final class Reply {
        private var deliver: (@MainActor ([URL]?) -> Void)?

        init(_ deliver: @escaping @MainActor ([URL]?) -> Void) {
            self.deliver = deliver
        }

        /// Calls the handler with `files` (nil: Cancel) if it has not been called yet. Returns whether it did.
        @discardableResult
        func send(_ files: [URL]?) -> Bool {
            guard let deliver else { return false }
            self.deliver = nil
            deliver(files)
            return true
        }

        var isSent: Bool { deliver == nil }

        isolated deinit {
            send(nil)
        }
    }

    private struct Held {
        let chooser: HeldFileChooser
        let reply: Reply
        let expiry: Task<Void, Never>
    }

    private let tab: TabID
    private let holdLimit: Duration
    private weak var reporter: (any TabPolicyReporting)?
    private var held: Held?
    /// The id source when no session reports for this tab (tests).
    private var lastLocalID = 0

    /// Choosers canceled without files: dismissed, replaced or timed out. Answered ones are not counted.
    private(set) var canceledCount = 0

    init(tab: TabID, holdLimit: Duration = HeldFileChooser.holdLimit,
         reporter: (any TabPolicyReporting)?) {
        self.tab = tab
        self.holdLimit = holdLimit
        self.reporter = reporter
    }

    /// The chooser held now: zero or one.
    var openChoosers: [HeldFileChooser] { held.map { [$0.chooser] } ?? [] }

    // MARK: Arrival

    /// A chooser from the delegate. Held; one already held is canceled and reported as replaced.
    @discardableResult
    func receive(_ request: FileChooserRequest, frame: TabDialogs.Frame?, reply: Reply) -> HeldFileChooser {
        if held != nil { dismissAll(because: .replaced) }
        let chooser = HeldFileChooser(id: newID(), tab: tab, request: request, origin: frame?.origin,
                                      isMainFrame: frame?.isMainFrame ?? true)
        let limit = holdLimit
        let id = chooser.id
        let expiry = Task { @MainActor [weak self] in
            try? await Task.sleep(for: limit)
            guard !Task.isCancelled else { return }
            self?.dismiss(id: id, because: .timedOut)
        }
        held = Held(chooser: chooser, reply: reply, expiry: expiry)
        return chooser
    }

    private func newID() -> Int {
        if let reporter { return reporter.newDialogID() }
        lastLocalID += 1
        return lastLocalID
    }

    // MARK: Answers

    /// Gives the held chooser `files` and returns it; no files cancels it (the page sees Cancel, and nothing is reported:
    /// the agent asked). Nil when none is held.
    func answer(_ files: [URL]) -> HeldFileChooser? {
        guard let entry = held else { return nil }
        held = nil
        entry.expiry.cancel()
        reporter?.pageResumed()
        if files.isEmpty { canceledCount += 1 }
        entry.reply.send(files.isEmpty ? nil : files)
        return entry.chooser
    }

    /// Cancels the held chooser, if any, and reports why.
    func dismissAll(because reason: FileChooserDismissal) {
        guard let entry = held else { return }
        dismiss(id: entry.chooser.id, because: reason)
    }

    private func dismiss(id: Int, because reason: FileChooserDismissal) {
        guard let entry = held, entry.chooser.id == id else { return }
        held = nil
        entry.expiry.cancel()
        canceledCount += 1
        reporter?.pageResumed()
        entry.reply.send(nil)
        reporter?.record(.fileChooserDismissed(entry.chooser, reason))
    }

    isolated deinit {
        held?.expiry.cancel()
    }
}
