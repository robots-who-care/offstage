import AppKit
import OffstageEngine
import SPIGuard
import WebKit

/// A session's live pages lent to a window the person sees (ofs-ml8.3; docs/architecture.md, "Reveal and hide"): what
/// `WebKitEngine.reveal(_:onEnd:)` returns to the app, which makes `content` the content of its reveal window.
public struct RevealedSession {
    public let session: SessionID
    /// The tab shown: the page in front of `content`.
    public let tab: TabID
    /// The view holding the session's live pages (the session window's stage), to be the content of the person's window.
    public let content: NSView
    /// The size the pages had in the session's parked window: the content size a first reveal starts from.
    public let contentSize: CGSize
    /// The address of the page in front now, for the window's subtitle; nil while that page has none yet.
    public let address: @MainActor () -> URL?
    /// What the hosting switch did to bring the tab live; nil when it was live already.
    public let hostingReport: HostingSwitchReport?
}

/// The page guard in the frames already loaded below a revealed page's main frame (ofs-ml8.3). `setRevealed` switches the
/// main frame's guard and the revealed guard script switches every later document; a frame that was loaded already (a
/// payment form's iframe on a checkout page) is reached here, through the frames the reader enumerates. Best effort and
/// bounded: a frame that does not answer keeps its guard as it was, and the app-side gates decide for it (they let a
/// revealed view's pickers through and claim a hidden one's).
@MainActor
enum PopupGuardFrames {
    /// How long the enumeration may take.
    static let budget: Duration = .seconds(1)

    /// Sets the guard in every subframe of `webView` that answers within `budget` to `enabled`. Returns how many frames
    /// were sent the change and how many were left out.
    ///
    /// The change is sent only if the view's reveal state still asks for it once the frames are known (guard off for a
    /// view marked revealed, on for one that is not), with nothing awaited between that check and the sending: a hide
    /// followed at once by another reveal, or the reverse, has its own pass, and a pass that finishes late sends nothing
    /// instead of undoing it.
    @discardableResult
    static func set(enabled: Bool, in webView: WKWebView, budget: Duration = budget) async -> (sent: Int, omitted: Int) {
        guard webView.url != nil,
              let list = try? await ReaderFrames(webView: webView).enumerate(timeout: budget) else { return (0, 0) }
        guard NativePopupSuppression.isRevealed(webView) != enabled else { return (0, list.omitted) }
        let script = "if (globalThis.\(PopupGuardScript.stateName)) globalThis.\(PopupGuardScript.stateName).enabled = \(enabled);"
        var sent = 0
        for frame in list.frames {
            guard let info = frame.info else { continue }
            webView.evaluateJavaScript(ScriptSourceTap.sent(script), in: info, in: NativePopupSuppression.guardWorld) { _ in }
            sent += 1
        }
        return (sent, list.omitted)
    }
}

extension WebKitSession {
    /// How long a reveal waits for the calls running in the pages it would move: a call that started before the reveal ends
    /// in the page it began in, never in the person's window. Actions are refused from the reveal on: by the app before they
    /// reach the engine (`SessionReveals`), and here, for a call that reached the engine first, where it reaches a page
    /// (`whileUnblocked` refuses it with `humanActive` once the reveal it waited for has ended). `WebKitEngine.reveal`
    /// defaults to the same.
    static let revealCallWait: Duration = .seconds(15)

    /// Why a hosting change that would move a page in or out of the revealed window is refused (ofs-ml8.3).
    static let revealedRefusal = "the person is using this session in a window they opened from Offstage's menu bar icon, "
        + "so its live pages stay where they are until they close it"

    /// Whether the session's pages are lent to a window the person sees.
    var isRevealed: Bool { sessionWindow.isRevealed }

    /// Lends `tab`'s page, with its live popups, to a window the person sees (ofs-ml8.3), and returns it. A hidden tab
    /// switches to live first, in place (the same view, its scroll kept; the switch replaces the view only if the page will
    /// not render in place, as any switch to live does), and any other live page of the session leaves the session window
    /// in place; a live tab comes to the front of its window. Then the session window's stage, with every live view in it,
    /// leaves the parked window (`SessionWindow.reveal()`), every view on it is marked revealed, and the page guard is
    /// switched off in the frames already loaded (`PopupGuardFrames`). Nothing here orders, moves or keys a window: the
    /// caller puts the stage in its window. `onEnd` runs once if the reveal ends without `conceal()`: the session window
    /// closed with its last view (the tab closed, the session unloaded, the app quit).
    ///
    /// Waits, up to `callWait`, for the calls running in the pages it moves, while new calls into them wait for it, and
    /// runs `onWaiting` once when that wait begins (never for a reveal that finds no call running); once it has lent the
    /// pages, those of the waiting calls that would act on a page are refused (`humanActive`) and the reads run. Refused
    /// (`invalidRequest`) when the session is revealed already, when a call is still running at the deadline
    /// (`WebKitEngine.callWaitRefusal`), or when the tab could not be brought live.
    func reveal(_ tab: WebKitTab, callWait: Duration = revealCallWait,
                onEnd: @escaping @MainActor () -> Void,
                onWaiting: (@MainActor () -> Void)? = nil) async throws(EngineError) -> RevealedSession {
        try await hostingSwitches.serialized { () async throws(EngineError) -> RevealedSession in
            guard self.tab(tab.id) === tab, !tab.isClosed else { throw .unknownTab(tab.id) }
            guard !isRevealed else { throw .invalidRequest("the session is shown in a window already") }
            let others = liveTabs(outsideOpenerGroupOf: tab)
            // The tab itself is always among them: a live one is about to move into the person's window as well, so a call
            // running in it is waited for like any other (ofs-23q).
            let moving = others + liveTabsInOpenerGroup(of: tab) + [tab]
            hostingSwitches.startMoving(moving.map(\.id))
            defer {
                hostingSwitches.finishMoving(moving.map(\.id))
                noteHostingState()
            }
            let deadline = ContinuousClock.now + callWait
            var announcedWaiting = false
            while let busy = moving.first(where: \.hasPageCallRunning) {
                if !announcedWaiting {
                    announcedWaiting = true
                    onWaiting?()
                }
                guard ContinuousClock.now < deadline else { throw WebKitEngine.callWaitRefusal(busy.id, after: callWait) }
                try? await Task.sleep(for: .milliseconds(50))
            }
            var report: HostingSwitchReport?
            if tab.hostingMode == .hidden {
                try await sessionWindow.keepingOpen { () async throws(EngineError) in
                    for other in others { Self.logSwitch(leaveSessionWindow(other), trigger: "a reveal") }
                    report = await makeLive(tab)
                }
                if let report { Self.logSwitch(report, trigger: "a reveal") }
            }
            guard !tab.isClosed, tab.hostingMode == .live, sessionWindow.holds(tab.webView) else {
                throw .invalidRequest("the page could not be brought live to show it: \(report?.reason ?? "it is not in the session window")")
            }
            tab.showInSessionWindow()
            let size = sessionWindow.window?.contentView?.frame.size ?? tab.webView.frame.size
            let scroll = tab.webView.url == nil ? nil : await tab.scrollPosition(timeout: Self.scrollReadBeforeAttachTimeout)
            guard let stage = sessionWindow.reveal() else {
                throw .invalidRequest("the session has no live page to show")
            }
            sessionWindow.onRevealEnded = { [weak self] in
                self?.endPersonClipboard()
                onEnd()
            }
            // The session's writes are the person's from here on (ofs-ml8.14): a write it alone made goes to the system
            // clipboard and none goes to an agent; its pages' DOM paste requests show the person WebKit's Paste menu
            // (`setRevealed` switched them on).
            clipboard.policy = .personClipboard
            HostingSwitchLog.logger.notice("reveal: tab \(tab.id.rawValue, privacy: .public) is shown to the person")
            for view in stage.subviews.compactMap({ $0 as? WKWebView }) { await PopupGuardFrames.set(enabled: false, in: view) }
            // The stage moves as a whole, a reparent of the same views; the position is checked once and applied once if
            // it moved, never held, so the person's own scrolling is not fought.
            if let scroll, scroll != .zero, let now = await tab.scrollPosition(timeout: .milliseconds(300)),
               abs(now.x - scroll.x) > 1 || abs(now.y - scroll.y) > 1 {
                _ = await tab.restoreScroll(to: scroll, hold: .zero, limit: .milliseconds(300))
            }
            let webView = tab.webView
            // While revealed, the page in front, which follows the person's choice of another tab (`showRevealed`), and nil
            // while that page has no address yet (a tab with no page, a popup before its first load), never another tab's
            // address; the revealed tab's once the reveal has ended.
            return RevealedSession(session: id, tab: tab.id, content: stage, contentSize: size,
                                   address: { [weak self, weak webView] in
                                       if let self, self.isRevealed { return self.sessionWindow.shownView?.url }
                                       return webView?.url
                                   }, hostingReport: report)
        }
    }

    /// Takes the session's pages back from the person's window into the parked session window, and marks every view hidden
    /// again: the page guard comes back in the main frame and every later document at once, and in frames already loaded
    /// shortly after (`PopupGuardFrames`, best effort; the app-side gates claim a hidden view's pickers meanwhile; a pass
    /// still enumerating when the person reveals the session again sends nothing). The clipboard is private again at once
    /// (`endPersonClipboard`), and DOM paste requests are off again. The tabs stay live, with the same views and their page
    /// state: a person closing the window is never refused, and no page is reloaded. Returns false when the session was not
    /// revealed.
    @discardableResult
    func conceal() -> Bool {
        guard isRevealed else { return false }
        sessionWindow.onRevealEnded = nil
        endPersonClipboard()
        sessionWindow.conceal()
        HostingSwitchLog.logger.notice("reveal: the session's pages are back in their parked window")
        for view in sessionWindow.views {
            Task { @MainActor [weak view] in
                guard let view else { return }
                await PopupGuardFrames.set(enabled: true, in: view)
            }
        }
        return true
    }

    /// Makes the session's clipboard private again when its reveal ends (ofs-ml8.14): a loan of the person's clipboard
    /// ends at once, a write still in progress is decided while the session still counts as the person's (so a copy the
    /// person made just before closing the window reaches their clipboard, and never an agent), and the policy goes back to
    /// `captureForAgent`. Writes the session's pages make in the next `ClipboardCapture.activityWindow` stay private, given
    /// to no one, since a gesture the person gave could still run in page code.
    func endPersonClipboard() {
        PasteboardGate.endPersonClipboardLoan()
        ClipboardCapture.shared.finishAllPending()
        clipboard.policy = .captureForAgent
    }

    /// What the session's pages get when they ask to read the clipboard: shown to the person while revealed.
    var clipboardReadPolicy: ClipboardReadPolicy { isRevealed ? .showToPerson : .refuse }

    /// The live tabs in `tab`'s opener group other than `tab`: they stay in the session window with it, and move with the
    /// stage.
    private func liveTabsInOpenerGroup(of tab: WebKitTab) -> [WebKitTab] {
        let group = rootOpener(of: tab)
        return tabs.filter { $0 !== tab && $0.hostingMode == .live && rootOpener(of: $0) == group }
    }
}

// MARK: The engine's reveal (ofs-ml8.3)

extension WebKitEngine {
    /// Lends `tab`'s session to a window the person sees and returns its pages (`WebKitSession.reveal`). Only the app's
    /// reveal calls it, when the person chooses the session in the status menu: no tool and no host command reaches it.
    /// `onEnd` runs once if the reveal ends without `conceal(_:)` (the session window closed with its last view).
    /// `onWaiting` runs once if the reveal has to wait for calls already running in the pages it moves (ofs-2wl).
    public func reveal(_ tab: TabID, callWait: Duration = .seconds(15),
                       onEnd: @escaping @MainActor () -> Void,
                       onWaiting: (@MainActor () -> Void)? = nil) async throws(EngineError) -> RevealedSession {
        let (session, page) = try lookup(tab)
        return try await session.reveal(page, callWait: callWait, onEnd: onEnd, onWaiting: onWaiting)
    }

    /// The refusal of a reveal whose wait for a call already running in its pages ran out (ofs-2wl): `invalidRequest`,
    /// naming the busy tab and the wait. `isCallWaitRefusal(_:)` tells it apart from the reveal's other refusals.
    nonisolated public static func callWaitRefusal(_ tab: TabID, after wait: Duration) -> EngineError {
        .invalidRequest("tab \(tab) \(callWaitRefusalPhrase) \(wait); try again when it ends")
    }

    /// Whether `error` is the refusal of a reveal that gave up waiting for a running call (`callWaitRefusal`): the one
    /// refusal the person's row explains as the agent's step still running. A tab closed during the wait, or a page that
    /// could not be brought live after it, is refused otherwise.
    nonisolated public static func isCallWaitRefusal(_ error: EngineError) -> Bool {
        guard case .invalidRequest(let message) = error else { return false }
        return message.contains(callWaitRefusalPhrase)
    }

    nonisolated private static let callWaitRefusalPhrase = "still has a call running after"

    /// Takes the session's pages back from the person's window into their parked window (`WebKitSession.conceal`). The
    /// tabs stay live with their page state. Returns false when the session is unknown or was not revealed.
    @discardableResult
    public func conceal(_ session: SessionID) -> Bool {
        (try? self.session(session))?.conceal() ?? false
    }

    /// Whether the session's pages are in a window the person sees.
    public func isRevealed(_ session: SessionID) -> Bool {
        (try? self.session(session))?.isRevealed ?? false
    }
}

// MARK: The human lease (ofs-ml8.4)

extension WebKitSession {
    /// How long an action of a session whose pages are in the person's window waits for them to hand the page back before
    /// the engine refuses it (`humanActive`). The app's handler waits as long before its own refusal (`SessionReveals`).
    static let defaultHumanLeaseWait: Duration = .seconds(2)

    /// How often a wait for the hand-back looks at the reveal.
    static let handBackPoll: Duration = .milliseconds(50)

    /// Waits until the session's pages are back in their parked window or `deadline` passes, whichever comes first, and
    /// returns whether they are back. A canceled call stops waiting. Nothing is sent to a page meanwhile.
    func awaitHandBack(until deadline: ContinuousClock.Instant) async -> Bool {
        while isRevealed {
            let left = ContinuousClock.now.duration(to: deadline)
            guard left > .zero, !Task.isCancelled else { return false }
            try? await Task.sleep(for: min(Self.handBackPoll, left))
        }
        return true
    }

    /// Whether the person still holds the session's pages once the lease's brief wait (`humanLeaseWait`) has passed: false
    /// at once for a session that is not revealed, and as soon as the window closes during the wait.
    func isHeldByPersonAfterLease() async -> Bool {
        guard isRevealed else { return false }
        return !(await awaitHandBack(until: .now + humanLeaseWait))
    }
}

// MARK: The person shows another tab (ofs-ml8.4)

/// One of a revealed session's tabs, as the person's window lists them (`WebKitEngine.revealedTabs(of:)`).
public struct RevealedTab: Sendable, Equatable {
    public let tab: TabID
    public let title: String?
    public let url: URL?
    /// On the revealed stage already, so showing it is a reorder; a hidden tab is brought live into the stage first.
    public let isLive: Bool
    /// The page in front of the person's window now.
    public let isShown: Bool

    public init(tab: TabID, title: String?, url: URL?, isLive: Bool, isShown: Bool) {
        self.tab = tab
        self.title = title
        self.url = url
        self.isLive = isLive
        self.isShown = isShown
    }
}

extension WebKitSession {
    /// Shows `tab` in the person's window while the session is revealed: the person's choice of another of the session's tabs
    /// (never an agent's; no tool or host command reaches it). A tab on the revealed stage already (live) comes to the
    /// front: a reorder of the stage's views, no hosting change, no navigation. A hidden tab is brought live into the stage
    /// under the reveal's rules: calls running in it are waited for (up to `callWait`, while new calls into it wait for the
    /// switch; `onWaiting` runs once when that wait begins), it switches to live in place as any switch to live does (the
    /// same view and scroll; the view is replaced only if the page will not render in place), it is marked revealed as it
    /// enters the stage (`SessionWindow.attach`), and its page guard goes off in the frames already loaded
    /// (`PopupGuardFrames`). The session's other live pages stay on the stage behind it, so going back to one is a reorder;
    /// after the hand-back they go back to the parked window with the stage and stay live until the next hosting switch.
    /// Returns the switch's report, nil for a reorder. Refused (`invalidRequest`) when the session is not revealed, when a
    /// call still runs in the tab at the deadline (`WebKitEngine.callWaitRefusal`), or when the tab could not be brought
    /// live; `unknownTab` for a tab of another session or one that closed.
    ///
    /// Which tab the agent finds current is not changed: it is the registry's (the tab the agent last chose or opened), and
    /// the person's choice here only changes what their window shows.
    func showRevealed(_ tab: WebKitTab, callWait: Duration = revealCallWait,
                      onWaiting: (@MainActor () -> Void)? = nil) async throws(EngineError) -> HostingSwitchReport? {
        try await hostingSwitches.serialized { () async throws(EngineError) -> HostingSwitchReport? in
            guard self.tab(tab.id) === tab, !tab.isClosed else { throw .unknownTab(tab.id) }
            guard isRevealed else { throw .invalidRequest("the session is not shown in a window") }
            if tab.hostingMode == .live, sessionWindow.holds(tab.webView) {
                tab.showInSessionWindow()
                HostingSwitchLog.logger.notice("reveal: the person brought tab \(tab.id.rawValue, privacy: .public) to the front")
                return nil
            }
            hostingSwitches.startMoving([tab.id])
            defer {
                hostingSwitches.finishMoving([tab.id])
                noteHostingState()
            }
            let deadline = ContinuousClock.now + callWait
            var announcedWaiting = false
            while tab.hasPageCallRunning {
                if !announcedWaiting {
                    announcedWaiting = true
                    onWaiting?()
                }
                guard ContinuousClock.now < deadline else { throw WebKitEngine.callWaitRefusal(tab.id, after: callWait) }
                try? await Task.sleep(for: .milliseconds(50))
            }
            guard isRevealed, !tab.isClosed else {
                throw .invalidRequest("the session's window closed, or the tab did, before the tab could be shown")
            }
            let report = await makeLive(tab)
            Self.logSwitch(report, trigger: "the person showing a tab")
            guard !tab.isClosed, tab.hostingMode == .live, sessionWindow.holds(tab.webView) else {
                throw .invalidRequest("the page could not be brought live to show it: \(report.reason ?? "it is not in the session window")")
            }
            tab.showInSessionWindow()
            HostingSwitchLog.logger.notice("reveal: tab \(tab.id.rawValue, privacy: .public) is shown to the person")
            await PopupGuardFrames.set(enabled: false, in: tab.webView)
            return report
        }
    }

    /// The session's tabs as the person's window lists them, in the session's order.
    var revealedTabs: [RevealedTab] {
        tabs.filter { !$0.isClosed }.map { tab in
            RevealedTab(tab: tab.id, title: tab.webView.title.map(LoneSurrogates.repaired), url: tab.webView.url,
                        isLive: tab.hostingMode == .live && sessionWindow.holds(tab.webView), isShown: tab.isShownInSessionWindow)
        }
    }
}

extension WebKitEngine {
    /// Shows one of a revealed session's tabs in the person's window (`WebKitSession.showRevealed`): the person's choice in
    /// their window, which only the app's reveal passes on. No tool, host command or dev hook reaches it.
    @discardableResult
    public func showRevealedTab(_ tab: TabID, callWait: Duration = .seconds(15),
                                onWaiting: (@MainActor () -> Void)? = nil) async throws(EngineError) -> HostingSwitchReport? {
        let (session, page) = try lookup(tab)
        return try await session.showRevealed(page, callWait: callWait, onWaiting: onWaiting)
    }

    /// The session a tab belongs to, or nil for a tab the engine does not know: the app checks that a tab the person chose in
    /// a window is one of that window's session.
    public func session(ofTab tab: TabID) -> SessionID? {
        (try? lookup(tab))?.session.id
    }

    /// A revealed session's tabs, for the person's window; empty for a session that is unknown or not revealed.
    public func revealedTabs(of session: SessionID) -> [RevealedTab] {
        guard let found = try? self.session(session), found.isRevealed else { return [] }
        return found.revealedTabs
    }

    /// The address of the page in front of a revealed session's window, for the window's address field; nil when the session
    /// is unknown, not revealed, or shows no page.
    public func revealedAddress(of session: SessionID) -> URL? {
        guard let found = try? self.session(session), found.isRevealed else { return nil }
        return found.sessionWindow.shownView?.url
    }
}
