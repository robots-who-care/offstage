import Foundation
import OffstageEngine

/// What a tab's page policies tell the session: notices for the next reply, and dialogs that now
/// pause a page. The session implements it (docs/architecture.md, "Page policies").
@MainActor
protocol TabPolicyReporting: AnyObject {
    /// Queues a notice for the next tool reply on the session.
    func record(_ notice: PageNotice)

    /// A confirm or prompt is now held: calls waiting on a page it pauses must end.
    func dialogHeld(_ dialog: PageDialog)

    /// The next dialog id. Ids count per session, so one session's ids say nothing about another's.
    func newDialogID() -> Int

    /// A held dialog was answered or dismissed, so its page runs on, perhaps still inside the gesture that opened it:
    /// the clipboard capture counts that as a page call (ofs-vhe.32).
    func pageResumed()

    /// The folder this session's downloads are saved in (ofs-xqd.7); nil when the engine has none, and downloads are
    /// refused.
    var downloadsFolder: URL? { get }

    /// The most bytes one download may be.
    var downloadByteLimit: Int64 { get }
}

extension TabPolicyReporting {
    func pageResumed() {}
    var downloadsFolder: URL? { nil }
    var downloadByteLimit: Int64 { DownloadPolicy.maximumBytes }
}

/// One tab's JavaScript dialogs (ofs-vhe.17).
///
/// An alert is accepted the moment it opens and reported. A confirm or prompt is answered at once
/// when the innermost pre-answer scope covers its kind; otherwise WebKit's completion handler is
/// kept, the dialog is held and reported, and the page stays paused until one of these, whichever
/// comes first: `answer` (the dialog tool), `dismissAll` (tab closed, session unloaded, web content
/// process ended) or the hold limit (10 minutes). A dialog that opens while another is held queues
/// behind it; `answer` takes the oldest.
///
/// Every completion handler is called exactly once on every path: `Reply` forgets its handler the
/// first time it is called, and calls it with Cancel when it is released uncalled. WebKit raises an
/// exception for a handler released without a call, and for a second call.
@MainActor
final class TabDialogs {
    /// The opening frame, as the delegate saw it.
    struct Frame: Sendable, Equatable {
        var origin: String?
        var isMainFrame: Bool
    }

    /// WebKit's completion handler for one dialog, called exactly once.
    @MainActor
    final class Reply {
        private var deliver: (@MainActor (DialogAnswer) -> Void)?

        init(_ deliver: @escaping @MainActor (DialogAnswer) -> Void) {
            self.deliver = deliver
        }

        /// Calls the handler with `answer` if it has not been called yet. Returns whether it did.
        @discardableResult
        func send(_ answer: DialogAnswer) -> Bool {
            guard let deliver else { return false }
            self.deliver = nil
            deliver(answer)
            return true
        }

        var isSent: Bool { deliver == nil }

        /// The view or the tab went away without an answer: the page gets Cancel.
        isolated deinit {
            send(.dismiss)
        }

        static func alert(_ completion: @escaping @MainActor () -> Void) -> Reply {
            Reply { _ in completion() }
        }

        static func confirm(_ completion: @escaping @MainActor (Bool) -> Void) -> Reply {
            Reply { completion($0.isAccept) }
        }

        /// OK sends the given text, else the default text, else an empty string; Cancel sends nil.
        static func prompt(defaultText: String?, _ completion: @escaping @MainActor (String?) -> Void) -> Reply {
            Reply { answer in
                switch answer {
                case .accept(let text): completion(text ?? defaultText ?? "")
                case .dismiss: completion(nil)
                }
            }
        }
    }

    /// How long a confirm or prompt is held before it is dismissed: 10 minutes. Tests pass less.
    static let defaultHoldLimit: Duration = PageDialog.holdLimit

    private struct Held {
        let dialog: PageDialog
        let reply: Reply
        let expiry: Task<Void, Never>
    }

    private let tab: TabID
    private let holdLimit: Duration
    private weak var reporter: (any TabPolicyReporting)?
    private let emit: EventSink
    private var held: [Held] = []
    private var preAnswers: [(token: Int, answer: DialogPreAnswer)] = []
    private var lastScopeToken = 0
    /// The id source when no session reports for this tab (tests): ids then count per tab.
    private var lastLocalDialogID = 0

    init(tab: TabID, holdLimit: Duration = TabDialogs.defaultHoldLimit, reporter: (any TabPolicyReporting)?,
         emit: @escaping EventSink) {
        self.tab = tab
        self.holdLimit = holdLimit
        self.reporter = reporter
        self.emit = emit
    }

    /// The dialogs held now, oldest first.
    var openDialogs: [PageDialog] { held.map(\.dialog) }

    // MARK: Arrival

    /// A dialog from the delegate. Decides it at once or holds it.
    func receive(_ kind: PageDialog.Kind, message: String, defaultText: String? = nil, frame: Frame, reply: Reply) {
        let dialog = PageDialog(id: newDialogID(), tab: tab, kind: kind, message: message,
                                defaultText: kind == .prompt ? defaultText : nil, origin: frame.origin,
                                isMainFrame: frame.isMainFrame)
        emit(.dialogOpened(tab, dialog))
        if kind == .alert {
            finish(dialog, reply: reply, answer: .accept(), resolution: .acceptedAlert)
        } else if let answer = preAnswers.last?.answer.answer(for: kind) {
            finish(dialog, reply: reply, answer: answer, resolution: .answeredInAdvance(answer))
        } else {
            hold(dialog, reply: reply)
        }
    }

    private func newDialogID() -> Int {
        if let reporter { return reporter.newDialogID() }
        lastLocalDialogID += 1
        return lastLocalDialogID
    }

    private func hold(_ dialog: PageDialog, reply: Reply) {
        let limit = holdLimit
        let expiry = Task { @MainActor [weak self] in
            try? await Task.sleep(for: limit)
            guard !Task.isCancelled else { return }
            self?.dismiss(dialogID: dialog.id, because: .timedOut)
        }
        held.append(Held(dialog: dialog, reply: reply, expiry: expiry))
        reporter?.dialogHeld(dialog)
    }

    // MARK: Answers

    /// Answers the oldest held dialog. Nil when none is held.
    func answer(_ answer: DialogAnswer) -> PageDialog? {
        guard !held.isEmpty else { return nil }
        let entry = held.removeFirst()
        entry.expiry.cancel()
        reporter?.pageResumed()
        entry.reply.send(answer)
        emit(.dialogClosed(tab, entry.dialog, .answered(answer)))
        return entry.dialog
    }

    /// Dismisses every held dialog, as Cancel, and reports why.
    func dismissAll(because reason: DialogDismissal) {
        while let entry = held.first {
            dismiss(dialogID: entry.dialog.id, because: reason)
        }
    }

    private func dismiss(dialogID: Int, because reason: DialogDismissal) {
        guard let index = held.firstIndex(where: { $0.dialog.id == dialogID }) else { return }
        let entry = held.remove(at: index)
        entry.expiry.cancel()
        finish(entry.dialog, reply: entry.reply, answer: .dismiss, resolution: .dismissed(reason))
    }

    private func finish(_ dialog: PageDialog, reply: Reply, answer: DialogAnswer, resolution: DialogResolution) {
        reporter?.pageResumed()
        reply.send(answer)
        emit(.dialogClosed(tab, dialog, resolution))
        reporter?.record(.dialogClosed(dialog, resolution))
    }

    // MARK: Pre-answers

    /// Puts `answer` in force until `endPreAnswer(token)`. Scopes nest; the innermost wins.
    func beginPreAnswer(_ answer: DialogPreAnswer) -> Int {
        lastScopeToken += 1
        preAnswers.append((lastScopeToken, answer))
        return lastScopeToken
    }

    func endPreAnswer(_ token: Int) {
        preAnswers.removeAll { $0.token == token }
    }

    /// Releasing the tab without `dismissAll` still answers every held dialog: each `Reply` sends
    /// Cancel when it is released. Nothing is reported then, because nothing is left to report to.
    isolated deinit {
        for entry in held { entry.expiry.cancel() }
    }
}
