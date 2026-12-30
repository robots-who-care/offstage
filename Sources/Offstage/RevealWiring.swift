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
/// - **Hide.** Closing the window (its close button or ⌘W) gives the pages back to the parked session window, then unmarks
///   the session, so agent calls work again on the same tab with its page state; the shell remembers the window's frame.
///   `hide(_:)` does the same from code (the hand-back of ofs-ml8.4 will call it).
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
        var reveal: @MainActor (_ tab: TabID, _ onEnd: @escaping @MainActor () -> Void) async throws(EngineError) -> RevealedPages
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
    }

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

    /// Shows the session's current tab to the person, or brings its window forward when it is shown already. Only the
    /// status menu's row calls it.
    func show(_ claudeSessionID: String) async {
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
        // The engine can end the reveal before this resumes (the tab closed as the reveal returned): nothing is shown then.
        let end = RevealEnd()
        do {
            pages = try await seams.reveal(target.tab) { [weak self] in
                end.ended = true
                self?.engineEnded(claudeSessionID)
            }
        } catch {
            reveals.set(false, claudeSession: claudeSessionID)
            seams.refresh()
            log("reveal: not shown: \(error.description)", true)
            return
        }
        guard !end.ended else {
            reveals.set(false, claudeSession: claudeSessionID)
            seams.refresh()
            log("reveal: not shown: the session's page went away as it was being shown", false)
            return
        }
        shown[claudeSessionID] = pages.session
        log("reveal: showing a session to the person", false)
        seams.present(RevealRequest(
            claudeSessionID: claudeSessionID, title: seams.title(claudeSessionID), content: pages.content,
            contentSize: pages.contentSize, address: pages.address,
            onClose: { [weak self] in self?.personClosed(claudeSessionID) },
            performEdit: { [weak self] command in self?.edit(command, in: claudeSessionID) }))
        seams.refresh()
    }

    /// Hides the session from code: the pages go back to their parked window, the window is taken down and agent calls
    /// work again. Returns false when the session was not shown.
    @discardableResult
    func hide(_ claudeSessionID: String) -> Bool {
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

    /// The person closed the window: its pages are still in it, and go back first.
    private func personClosed(_ claudeSessionID: String) {
        guard shown[claudeSessionID] != nil else { return }
        log("reveal: the person hid the session", false)
        concealPages(claudeSessionID)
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
            reveal: { tab, onEnd throws(EngineError) in
                let revealed = try await engine.reveal(tab, onEnd: onEnd)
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
            })
    }
}
