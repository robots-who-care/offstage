import AppKit
import HostShell
import MCPHost
import MCPTools
import OffstageEngine
import OSLog
import WebKitEngine

/// What the person's window and the menu do about a handoff and the human lease (ofs-ml8.6, ofs-ml8.4; docs/architecture.md,
/// "request_human" and "The human lease"): the app-facing half, which the reveal window's buttons and the menu rows call.
///
/// The window reaches it through the reveal (`AppReveal.Seams.connect(to:)`):
///
/// - **Hand Back** (`handBack`): the session's `request_human` call ends "handed back", then the page goes back to the
///   agent (`AppReveal.hide`). The window's Hand Back, its close button and ⌘W all come here once the window has put the
///   pages back and gone, while the session is still marked, so the page given back names the handoff. (A reveal that
///   ends otherwise, the engine's end or a hide from code, also hands back: `HumanHandoffs` follows the reveal's end.)
/// - **Couldn't Do It** (`couldntDoIt`): the call ends "couldn't do it", a result of its own so the agent can tell a failed
///   handoff from a finished one, then the page goes back. With no handoff waiting the window's close is a plain close.
/// - **Another tab** (`showTab`): the person's choice of another of the session's tabs while the window is open; only the
///   window calls it, never an agent. The agent's current tab does not change; the handoff's reply names the tab the person
///   last showed, which is the one in front as they close the window (`personClosing`), a page the window brought
///   forward itself included.
/// - **The menu row and the window's cards**: `handoffRow` is the menu's handoff card and `revealHandoff` the window's (the
///   agent's reason and, until the person takes over, the deadline), and `heldPage` the lease for the window's held note
///   ("Acting · held since 10:04 AM", "It tried to act 3 times").
/// - **The held-page reminder** (`HeldPageReminder`): one notification per reveal once the window has been unfocused for
///   5 minutes while the agent waits for its page; the window tells it when its focus changes (`windowFocusChanged`).
@MainActor
final class AppHandoff {
    /// What the controller asks of the reveal and the engine; the product's are `AppHandoff.product`, a test passes stand-ins.
    struct Seams {
        /// Takes the session's window down and gives its pages back (`AppReveal.hide`); false when it was not shown.
        var hide: @MainActor (_ claudeSessionID: String) -> Bool
        /// Whether the session is shown to the person now (`AppReveal.isShown`).
        var isShown: @MainActor (_ claudeSessionID: String) -> Bool
        /// Shows one of the session's tabs in the person's window (`WebKitEngine.showRevealedTab`).
        var showTab: @MainActor (_ tab: TabID) async throws(EngineError) -> Void
        /// The Claude session a tab belongs to, or nil (the registry's ledger).
        var claudeSession: @MainActor (_ tab: TabID) -> String?
        /// A shown session's tabs for the window's tab list (`WebKitEngine.revealedTabs`); empty when it is not shown.
        var tabs: @MainActor (_ claudeSessionID: String) -> [RevealedTab] = { _ in [] }
        /// The menu changed.
        var refresh: @MainActor () -> Void
    }

    private let handoffs: HumanHandoffs
    private let reveals: SessionReveals
    private let seams: Seams
    let reminder: HeldPageReminder
    private let log: @MainActor (_ message: String, _ isError: Bool) -> Void

    init(handoffs: HumanHandoffs, reveals: SessionReveals, seams: Seams, reminder: HeldPageReminder,
         log: @escaping @MainActor (_ message: String, _ isError: Bool) -> Void = AppReveal.hostLog) {
        self.handoffs = handoffs
        self.reveals = reveals
        self.seams = seams
        self.reminder = reminder
        self.log = log
        // The reminder follows the reveals: a window opening, the agent refused while the person holds its page, and the
        // page handed back. A reveal begins and ends on the main thread (`AppReveal`), and is followed at once, before the
        // window's first focus change; a refusal comes from a tool call's thread and goes through the main queue.
        reveals.addObserver { [weak self] change in
            if Thread.isMainThread {
                MainActor.assumeIsolated { self?.follow(change) }
            } else {
                DispatchQueue.main.async { MainActor.assumeIsolated { self?.follow(change) } }
            }
        }
    }

    private func follow(_ change: SessionReveals.Change) {
        switch change {
        case .revealed(let session, _):
            reminder.revealBegan(session)
            // A handoff waiting as the person opens the window is theirs now: its agent waits for the page from here on.
            if handoffs.pending(in: session) != nil { reminder.agentWaiting(session) }
        case .refused(let session, _):
            reminder.agentWaiting(session)
        case .handedBack(let session, _):
            reminder.revealEnded(session)
        }
    }

    // MARK: The window's buttons

    /// The window's Hand Back (or its close button, or ⌘W): the handoff ends "handed back", then the window goes and the
    /// page goes back to the agent. Returns whether a handoff was waiting (the window goes either way).
    @discardableResult
    func handBack(_ claudeSessionID: String) -> Bool {
        let ended = handoffs.handBack(claudeSessionID, from: "the session window")
        _ = seams.hide(claudeSessionID)
        seams.refresh()
        return ended
    }

    /// The window's Couldn't Do It: the handoff ends "couldn't do it", then the window goes and the page goes back to the
    /// agent. Returns whether a handoff was waiting; with none, nothing is ended here. On the window's path the window is already down by then, and a plain close follows.
    @discardableResult
    func couldntDoIt(_ claudeSessionID: String) -> Bool {
        guard handoffs.couldntDoIt(claudeSessionID, from: "the window's Couldn't Do It") else { return false }
        _ = seams.hide(claudeSessionID)
        seams.refresh()
        return true
    }

    /// The person ends the session from the menu: its handoff ends as the session ending (the agent's reply says so), before
    /// the window comes down, which would end a taken-over handoff as a hand-back. Then the window goes.
    func endSessionByPerson(_ claudeSessionID: String) {
        handoffs.endSession(claudeSessionID)
        _ = seams.hide(claudeSessionID)
        seams.refresh()
    }

    /// Whether the window offers Hand Back and Couldn't Do It now: a handoff of the session waits for the person.
    func offersHandoffButtons(_ claudeSessionID: String) -> Bool {
        handoffs.pending(in: claudeSessionID) != nil
    }

    /// The person chose another of the session's tabs in the window: a live one comes to the front, a hidden one is brought
    /// live into the window first. Refused for a tab of another session, or while the session is not shown.
    func showTab(_ tab: TabID, in claudeSessionID: String) async throws(EngineError) {
        guard seams.isShown(claudeSessionID), seams.claudeSession(tab) == claudeSessionID else {
            throw .invalidRequest("that tab is not one of the shown session's")
        }
        try await seams.showTab(tab)
        handoffs.personShowedTab(tab.rawValue, in: claudeSessionID)
        log("reveal: the person showed another of the session's tabs", false)
        seams.refresh()
    }

    /// The shown session's tabs, for the window's tab list: title, address, whether live, and which is in front.
    func tabs(_ claudeSessionID: String) -> [RevealedTab] {
        seams.isShown(claudeSessionID) ? seams.tabs(claudeSessionID) : []
    }

    /// The person is closing the session's window, before its pages go back: the tab in front is the one they last showed,
    /// whether they chose it here (`showTab`), the window brought it forward itself (a page already in the window, a
    /// popup), or it is the handed-over tab again. The handoff's reply names it when it is not the handed-over tab.
    func personClosing(_ claudeSessionID: String) {
        guard let front = tabs(claudeSessionID).first(where: \.isShown) else { return }
        handoffs.personShowedTab(front.tab.rawValue, in: claudeSessionID)
    }

    /// The window's focus changed (it became key, or stopped being key): the held-page reminder counts unfocused time.
    func windowFocusChanged(_ claudeSessionID: String, isFocused: Bool) {
        reminder.windowFocusChanged(claudeSessionID, isFocused: isFocused)
    }

    // MARK: What the menu and the window read

    /// The menu's handoff card for the session: the agent's reason, and the deadline until the person takes over (after
    /// that the call waits for the hand-back, so no deadline shows). Nil when no handoff waits.
    func handoffRow(_ claudeSessionID: String) -> SessionHandoffRow? {
        Self.row(for: handoffs.pending(in: claudeSessionID))
    }

    nonisolated static func row(for pending: PendingHandoff?) -> SessionHandoffRow? {
        guard let pending else { return nil }
        return SessionHandoffRow(reason: pending.reason, deadline: pending.isTakenOver ? nil : pending.deadline)
    }

    /// The window's handoff card as the window opens, the same as the menu's (`handoffRow`): a window opening takes the
    /// handoff over, so no deadline shows. The menu row keeps it current while the window is open.
    func revealHandoff(_ claudeSessionID: String) -> RevealHandoff? {
        handoffRow(claudeSessionID).map { RevealHandoff(reason: $0.reason, deadline: $0.deadline) }
    }

    /// The lease while the person holds the session's page: when they took it, and the agent's refused actions since.
    func heldPage(_ claudeSessionID: String) -> HeldPage? {
        reveals.lease(of: claudeSessionID).map(HeldPage.init)
    }
}

/// The human lease as the window's held note shows it (ofs-ml8.4): since when the person holds the page and the agent's
/// tries. The menu row does not show it yet.
struct HeldPage: Equatable {
    var since: Date
    /// The agent's actions refused while the person holds the page.
    var agentTries: Int
    var firstTry: Date?
    var lastTry: Date?

    init(_ lease: SessionReveals.Lease) {
        since = lease.revealedAt
        agentTries = lease.refusedActions
        firstTry = lease.firstRefusal
        lastTry = lease.lastRefusal
    }
}

extension RevealHeldFacts {
    /// The window's held note from the lease: since the person took the page, the agent's refused actions and the last.
    init(_ held: HeldPage) {
        self.init(since: held.since, attempts: held.agentTries, lastAttempt: held.lastTry)
    }
}

extension AppReveal.Seams {
    /// Connects the session window's handoff seams to the app's handoff controller (ofs-ml8.6, ofs-ml8.4): the handoff card,
    /// Hand Back and Couldn't Do It, another tab shown, the held note, the window's focus and the tab in front as the person
    /// closes it. `handoff` is read at each use: the controller is made after the reveal (it hides through it), and with
    /// none every seam does nothing (Couldn't Do It then ends the reveal as a close does).
    mutating func connect(to handoff: @escaping @MainActor () -> AppHandoff?) {
        self.handoff = { handoff()?.revealHandoff($0) }
        handedBack = { _ = handoff()?.handBack($0) }
        couldNotDoIt = { _ = handoff()?.couldntDoIt($0) }
        showTab = { claudeSessionID, tab throws(EngineError) in
            guard let handoff = handoff() else { throw .invalidRequest("the app has no handoffs to show a tab through") }
            try await handoff.showTab(tab, in: claudeSessionID)
        }
        heldPage = { handoff()?.heldPage($0) }
        focusChanged = { handoff()?.windowFocusChanged($0, isFocused: $1) }
        closing = { handoff()?.personClosing($0) }
    }
}

extension AppHandoff {
    /// The product's seams: the app's reveal for the window, the WebKit engine for the tabs, the registry for whose tab it is.
    static func product(reveal: AppReveal?, engine: WebKitEngine, registry: SessionRegistry, shell: HostShell?) -> Seams {
        Seams(
            hide: { [weak reveal] in reveal?.hide($0) ?? false },
            isShown: { [weak reveal] in reveal?.isShown($0) ?? false },
            showTab: { tab throws(EngineError) in _ = try await engine.showRevealedTab(tab) },
            claudeSession: { tab in engine.session(ofTab: tab).flatMap { registry.claudeSession(ofEngineSession: $0) } },
            tabs: { claudeSessionID in
                registry.revealTarget(ofClaudeSession: claudeSessionID).map { engine.revealedTabs(of: $0.engineSession) } ?? []
            },
            refresh: { [weak shell] in shell?.refreshStatusIcon() })
    }
}
