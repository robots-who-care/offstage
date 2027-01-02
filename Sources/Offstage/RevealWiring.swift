import AppKit
import HostShell
import MCPHost
import MCPTools
import OffstageEngine
import OSLog
import WebKitEngine

/// The person's reveal of a session (ofs-ml8.3; docs/architecture.md, "Reveal and hide"): what choosing a session's row in
/// the status menu does, and the one way a session's pages reach a window on a display.
///
/// - **Show.** The session is marked revealed first (`SessionReveals`), so from then on its agent's actions are refused and
///   nothing the agent sends lands in the person's window; then the engine brings the session's current tab live (no
///   reload) and lends its pages, and the shell shows them in the reveal window, active and key. A session shown already
///   is brought forward. A session with no page, or one whose reveal the engine refuses (a call still running after the
///   wait), is unmarked again and nothing is shown; the log says why.
/// - **Edit keys.** An Edit menu key the person pressed in the page and the page left unhandled (the window answers it,
///   `RevealRequest.performEdit`) goes to the engine for the shown session (`WebKitEngine.performRevealedEdit`, ofs-ml8.14),
///   which edits the page and lends the person's clipboard for a paste. Nothing but the window sends it.
/// - **Hide.** Closing the window (its close button, ⌘W, Hand Back or Couldn't Do It) gives the pages back to the parked
///   session window; the window then says how it was closed, the session's handoff ends with that result (`Seams.handedBack`,
///   `couldNotDoIt`: `AppHandoff`, ofs-ml8.6), and only then is the session unmarked, so agent calls work again on the same
///   tab with its page state, and Couldn't Do It is never taken for the hand-back that the reveal's end makes. The shell
///   remembers the window's frame. `hide(_:)` does the same from code, and finishes a close whose result is being handled
///   (the hand-back's own hide).
/// - **The handoff in the window** (ofs-ml8.6, ofs-ml8.4): the card of the session's pending handoff (`Seams.handoff`, kept
///   current by the menu row), another of the session's tabs shown on the person's choice (`Seams.showTab`; a failure is
///   logged and the window stays as it was), the held note from the reveal's lease (`Seams.heldPage`), and the window's
///   focus for the held-page reminder (`Seams.focusChanged`).
/// - **The page goes away.** When the engine ends a reveal itself (the tab closed, the session unloaded), the window is
///   taken down and the session unmarked; when that happens before the engine's reveal has returned, no window is shown.
/// - **Only the person.** Nothing calls `show` but the status menu's row (`HostShell.setRevealHandler`): no tool, no host
///   command, no dev hook. A reveal works while every session is paused: pausing stops the agents, not the person.
@MainActor
final class AppReveal {
    /// What the controller asks of the engine, the registry and the shell; the product's are `AppReveal.product`, a test
    /// passes stand-ins.
    struct Seams {
        /// The Claude session's engine session and current tab, or nil when it has no page.
        var target: @MainActor (_ claudeSessionID: String) -> RevealTarget?
        /// Lends the tab's session to the person's window; the closure runs if the engine ends the reveal itself.
        var reveal: @MainActor (_ tab: TabID, _ onEnd: @escaping @MainActor () -> Void,
                                _ onWaiting: @escaping @MainActor () -> Void) async throws(EngineError) -> RevealedPages
        /// Gives the session's pages back to their parked window.
        var conceal: @MainActor (_ session: SessionID) -> Void
        /// The session's menu title, for the window's title.
        var title: @MainActor (_ claudeSessionID: String) -> String
        /// Shows the reveal window (`HostShell.showReveal`).
        var present: @MainActor (_ request: RevealRequest) -> Void
        /// Brings an open reveal window forward; false when the session has none.
        var bringForward: @MainActor (_ claudeSessionID: String) -> Bool
        /// Takes a reveal window down without its close handler.
        var close: @MainActor (_ claudeSessionID: String) -> Void
        /// The menu changed (a row's shown state).
        var refresh: @MainActor () -> Void
        /// Sends an Edit menu key the page left unhandled to the shown session's page (ofs-ml8.14).
        var edit: @MainActor (_ session: SessionID, _ command: PersonEditingCommand) -> Void = { _, _ in }
        /// Runs `body` once after `delay`: it ends a "could not show" note. One timer at a time, only while a note shows.
        var after: @MainActor (_ delay: Duration, _ body: @escaping @MainActor () -> Void) -> Void = AppReveal.sleepThen
        /// The person answered one of the session's questions in its window (ofs-0rs).
        var answer: @MainActor (_ approvalID: Int, _ choice: SessionApprovalRow.Choice) -> Void = { _, _ in }
        /// The person chose Turn Off Read-Only in the session's window (ofs-0rs).
        var turnOffReadOnly: @MainActor (_ claudeSessionID: String) -> Void = { _ in }
        /// The session's tabs for the window's Tabs list, a popup's opener included (ofs-0rs); empty lists the pages on the
        /// stage.
        var tabs: @MainActor (_ session: SessionID) -> [RevealTab] = { _ in [] }
        /// The session's pending handoff as its window opens, for the handoff card (ofs-ml8.6); the menu row keeps it
        /// current from then on. Nil when none waits.
        var handoff: @MainActor (_ claudeSessionID: String) -> RevealHandoff? = { _ in nil }
        /// The person closed the window any way but Couldn't Do It (`AppHandoff.handBack`): after the pages went back and
        /// before the session is unmarked.
        var handedBack: @MainActor (_ claudeSessionID: String) -> Void = { _ in }
        /// The person chose Couldn't Do It (`AppHandoff.couldntDoIt`), at the same point; nil leaves the button out.
        var couldNotDoIt: (@MainActor (_ claudeSessionID: String) -> Void)?
        /// Shows another of the session's tabs in the window on the person's choice (`AppHandoff.showTab`); nil leaves the
        /// tabs outside the window dimmed.
        var showTab: (@MainActor (_ claudeSessionID: String, _ tab: TabID) async throws(EngineError) -> Void)?
        /// The human lease while the person holds the page (`AppHandoff.heldPage`), for the window's held note.
        var heldPage: @MainActor (_ claudeSessionID: String) -> HeldPage? = { _ in nil }
        /// The window became key or stopped being key (`AppHandoff.windowFocusChanged`, the held-page reminder).
        var focusChanged: @MainActor (_ claudeSessionID: String, _ isFocused: Bool) -> Void = { _, _ in }
        /// The person closed the window, before its pages go back (`AppHandoff.personClosing`: the tab in front).
        var closing: @MainActor (_ claudeSessionID: String) -> Void = { _ in }
    }

    /// How long the row says a reveal could not happen (ofs-2wl).
    static let failureNoteDuration: Duration = .seconds(30)

    /// The pages the engine lent: what the window needs of `RevealedSession`, without WebKit's types, so a test can make one.
    struct RevealedPages {
        var session: SessionID
        var tab: TabID
        var content: NSView
        var contentSize: CGSize
        var address: @MainActor () -> URL?
    }

    private let reveals: SessionReveals
    private let seams: Seams
    private let log: @MainActor (_ message: String, _ isError: Bool) -> Void
    /// The engine session of each revealed Claude session.
    private var shown: [String: SessionID] = [:]
    /// Reveals asked for and not finished yet, so a second click while the engine works does not start another.
    private var starting: Set<String> = []
    /// Sessions the person closed whose window has not said how yet: their pages went back, and they stay marked until it
    /// does, so the handoff ends with the person's result before the reveal's end hands the page back.
    private var closing: Set<String> = []
    /// What each session's row says about its reveal (ofs-2wl), with the number it was set under, so an older failure
    /// note's expiry does not end a newer one. A session's entry goes when its note does (a shown window, a new attempt, the
    /// expiry), so a session that ended leaves none behind once its last note expires.
    private(set) var notes: [String: (note: SessionRevealNote, number: Int)] = [:]
    /// The last number a note was set under, across sessions; numbers are never reused.
    private var lastNoteNumber = 0

    init(reveals: SessionReveals, seams: Seams,
         log: @escaping @MainActor (_ message: String, _ isError: Bool) -> Void = AppReveal.hostLog) {
        self.reveals = reveals
        self.seams = seams
        self.log = log
    }

    /// Whether the Claude session is shown to the person now (or its reveal is starting).
    func isShown(_ claudeSessionID: String) -> Bool {
        shown[claudeSessionID] != nil || starting.contains(claudeSessionID)
    }

    /// What the session's row says about its reveal now: waiting for the agent's running step, or why it did not happen
    /// (for `failureNoteDuration`); nil otherwise.
    func note(for claudeSessionID: String) -> SessionRevealNote? { notes[claudeSessionID]?.note }

    private func setNote(_ note: SessionRevealNote?, for claudeSessionID: String) {
        guard let note else {
            notes[claudeSessionID] = nil
            return
        }
        lastNoteNumber += 1
        let number = lastNoteNumber
        notes[claudeSessionID] = (note, number)
        guard case .couldNotShow = note else { return }
        seams.after(Self.failureNoteDuration) { [weak self] in
            guard let self, self.notes[claudeSessionID]?.number == number else { return }
            self.notes[claudeSessionID] = nil
            self.seams.refresh()
        }
    }

    /// Shows the session's current tab to the person, or brings its window forward when it is shown already. Only the
    /// status menu's row calls it.
    func show(_ claudeSessionID: String) async {
        finishClose(claudeSessionID)
        if shown[claudeSessionID] != nil {
            if seams.bringForward(claudeSessionID) { return }
        }
        guard !starting.contains(claudeSessionID) else { return }
        guard let target = seams.target(claudeSessionID) else {
            log("reveal: the session has no page to show", false)
            return
        }
        starting.insert(claudeSessionID)
        defer { starting.remove(claudeSessionID) }
        // Marked before the engine moves anything: no agent action starts in the pages from here on.
        reveals.set(true, claudeSession: claudeSessionID)
        seams.refresh()
        let pages: RevealedPages
        setNote(nil, for: claudeSessionID)
        // The engine can end the reveal before this resumes (the tab closed as the reveal returned): nothing is shown then.
        let end = RevealEnd()
        do {
            pages = try await seams.reveal(target.tab, { [weak self] in
                end.ended = true
                self?.engineEnded(claudeSessionID)
            }, { [weak self] in
                // Calls already running in the pages are finishing: the row says so while nothing is shown.
                self?.setNote(.waitingForStep, for: claudeSessionID)
                self?.seams.refresh()
            })
        } catch {
            reveals.set(false, claudeSession: claudeSessionID)
            // Only the wait's own deadline means the agent's step still runs; a tab closed during the wait, or a page that
            // could not be brought live after it, gets the plain reason.
            let reason = WebKitEngine.isCallWaitRefusal(error) ? SessionRevealNote.stepStillRunningReason
                : "the page could not be shown"
            setNote(.couldNotShow(reason: reason), for: claudeSessionID)
            seams.refresh()
            log("reveal: not shown: \(error.description)", true)
            return
        }
        setNote(nil, for: claudeSessionID)
        guard !end.ended else {
            reveals.set(false, claudeSession: claudeSessionID)
            seams.refresh()
            log("reveal: not shown: the session's page went away as it was being shown", false)
            return
        }
        shown[claudeSessionID] = pages.session
        log("reveal: showing a session to the person", false)
        var request = RevealRequest(
            claudeSessionID: claudeSessionID, title: seams.title(claudeSessionID), content: pages.content,
            contentSize: pages.contentSize, address: pages.address,
            onClose: { [weak self] in self?.personClosed(claudeSessionID) },
            performEdit: { [weak self] command in self?.edit(command, in: claudeSessionID) })
        // The session window (ofs-0rs): its questions answered there, read-only turned off there, and the session's tabs.
        let seams = seams
        request.answer = { id, choice in seams.answer(id, choice) }
        request.turnOffReadOnly = { seams.turnOffReadOnly(claudeSessionID) }
        let session = pages.session
        request.tabs = { seams.tabs(session) }
        // The handoff (ofs-ml8.6, ofs-ml8.4): its card, how the person closed the window, another tab shown, the held note
        // and the window's focus.
        request.handoff = seams.handoff(claudeSessionID)
        request.handedBack = { [weak self] in self?.personEnded(claudeSessionID, couldNotDoIt: false) }
        if seams.couldNotDoIt != nil {
            request.couldNotDoIt = { [weak self] in self?.personEnded(claudeSessionID, couldNotDoIt: true) }
        }
        if seams.showTab != nil {
            request.showTab = { [weak self] tab in self?.showTab(TabID(tab), in: claudeSessionID) }
        }
        request.heldFacts = { seams.heldPage(claudeSessionID).map(RevealHeldFacts.init) }
        request.focusChanged = { isFocused in seams.focusChanged(claudeSessionID, isFocused) }
        seams.present(request)
        seams.refresh()
    }

    /// Hides the session from code: the pages go back to their parked window, the window is taken down and agent calls
    /// work again. Returns false when the session was not shown.
    @discardableResult
    func hide(_ claudeSessionID: String) -> Bool {
        // A close of the person's whose result is being handled (the hand-back's own hide): the pages went back and the
        // window is down already; only the mark is left.
        if closing.contains(claudeSessionID) {
            finishClose(claudeSessionID)
            return true
        }
        guard shown[claudeSessionID] != nil else { return false }
        concealPages(claudeSessionID)
        seams.close(claudeSessionID)
        return true
    }

    /// An Edit menu key the person pressed in the shown session's page, which the page left unhandled: to the engine for
    /// that session, only while it is shown.
    private func edit(_ command: PersonEditingCommand, in claudeSessionID: String) {
        guard let session = shown[claudeSessionID] else { return }
        seams.edit(session, command)
    }

    /// The person closed the window: its pages are still in it, and go back first. The session stays marked until the
    /// window says how it was closed (`personEnded`), right after; should it not, the close finishes on the main actor's
    /// next turn, so the agent is never kept out.
    private func personClosed(_ claudeSessionID: String) {
        guard let session = shown[claudeSessionID] else { return }
        log("reveal: the person hid the session", false)
        // While the pages are still shown: the handoff notes the tab in front.
        seams.closing(claudeSessionID)
        shown[claudeSessionID] = nil
        seams.conceal(session)
        closing.insert(claudeSessionID)
        Task { @MainActor [weak self] in self?.finishClose(claudeSessionID) }
    }

    /// How the person closed the window, which it says once the pages went back and it is down: the session's handoff ends
    /// with that result while the session is still marked, so Couldn't Do It is not taken for the hand-back the reveal's
    /// end makes and the page given back names the handoff. Then the session is unmarked (the hand-back's own hide may have
    /// done it already). Nothing for a close that did not follow the person's (the engine's end, a hide from code).
    private func personEnded(_ claudeSessionID: String, couldNotDoIt: Bool) {
        guard closing.contains(claudeSessionID) else { return }
        if couldNotDoIt, let end = seams.couldNotDoIt {
            end(claudeSessionID)
        } else {
            seams.handedBack(claudeSessionID)
        }
        finishClose(claudeSessionID)
    }

    /// Unmarks a session the person closed, once: agent calls work again.
    private func finishClose(_ claudeSessionID: String) {
        guard closing.remove(claudeSessionID) != nil else { return }
        reveals.set(false, claudeSession: claudeSessionID)
        seams.refresh()
    }

    /// The person chose a tab outside the window: the app shows it, and a failure leaves the window as it was, logged.
    private func showTab(_ tab: TabID, in claudeSessionID: String) {
        guard let showTab = seams.showTab else { return }
        let log = log
        Task { @MainActor in
            do throws(EngineError) {
                try await showTab(claudeSessionID, tab)
            } catch {
                log("reveal: another of the session's tabs could not be shown: \(error.description)", true)
            }
        }
    }

    private func concealPages(_ claudeSessionID: String) {
        guard let session = shown.removeValue(forKey: claudeSessionID) else { return }
        seams.conceal(session)
        reveals.set(false, claudeSession: claudeSessionID)
        seams.refresh()
    }

    /// The engine ended the reveal (no page is left): the window goes and the session is unmarked.
    private func engineEnded(_ claudeSessionID: String) {
        guard shown.removeValue(forKey: claudeSessionID) != nil else { return }
        log("reveal: the session's page went away, so its window closed", false)
        reveals.set(false, claudeSession: claudeSessionID)
        seams.close(claudeSessionID)
        seams.refresh()
    }

    /// Whether the engine ended one reveal (its `onEnd` ran), for `show` to see once the engine's reveal returns.
    @MainActor
    private final class RevealEnd {
        var ended = false
    }

    /// The product's timer for a note: one sleep, started when a failure note appears.
    static func sleepThen(_ delay: Duration, _ body: @escaping @MainActor () -> Void) {
        Task { @MainActor in
            try? await Task.sleep(for: delay)
            body()
        }
    }

    static func hostLog(_ message: String, _ isError: Bool) {
        if isError {
            HostLog.host.error("\(message, privacy: .public)")
        } else {
            HostLog.host.notice("\(message, privacy: .public)")
        }
    }
}

extension AppReveal {
    /// The product's seams: the registry's ledger for the target, the WebKit engine for the pages, the shell for the
    /// window, and the menu rows for the title.
    static func product(engine: WebKitEngine, registry: SessionRegistry, shell: HostShell,
                        title: @escaping @MainActor (String) -> String) -> Seams {
        Seams(
            target: { registry.revealTarget(ofClaudeSession: $0) },
            reveal: { tab, onEnd, onWaiting throws(EngineError) in
                // A session idle tier 2 unloaded opens its tabs again first (ofs-3jg.11).
                await registry.restoreReleasedTabs(holding: tab)
                let revealed = try await engine.reveal(tab, onEnd: onEnd, onWaiting: onWaiting)
                return RevealedPages(session: revealed.session, tab: revealed.tab, content: revealed.content,
                                     contentSize: revealed.contentSize, address: revealed.address)
            },
            conceal: { engine.conceal($0) },
            title: title,
            present: { [weak shell] in shell?.showReveal($0) },
            bringForward: { [weak shell] in shell?.bringRevealForward($0) ?? false },
            close: { [weak shell] in shell?.closeReveal($0) },
            refresh: { [weak shell] in shell?.refreshStatusIcon() },
            edit: { session, command in
                guard let edit = RevealedEdit(rawValue: command.rawValue) else { return }
                engine.performRevealedEdit(edit, in: session)
            },
            tabs: { session in
                engine.revealTabs(in: session).map { tab in
                    RevealTab(id: tab.tab.rawValue, title: tab.title, url: tab.url, openedBy: tab.openedBy?.rawValue, viewID: tab.view)
                }
            })
    }
}
