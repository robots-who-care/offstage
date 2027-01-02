import AppKit

/// How Offstage answers a person opening it again from Finder, Spotlight or `open -a` while it runs
/// (`applicationShouldHandleReopen`, ofs-ml8.18).
public enum ReopenResponse: Equatable, Sendable {
    /// Open the status item's menu, as a click on the icon would.
    case statusMenu
    /// The icon is not in the menu bar (or there is no status item): show the menu's items in a window, with a note
    /// on bringing the icon back. `reasons` say why, for the log.
    case fallbackWindow(reasons: [String])
    /// A window the person asked for is already open: bring it forward instead of opening another.
    case bringForward

    public static func decide(presence: StatusItemPresence?, hasOpenPersonWindow: Bool) -> ReopenResponse {
        if hasOpenPersonWindow { return .bringForward }
        guard let presence else { return .fallbackWindow(reasons: ["there is no status item"]) }
        return presence.isShown ? .statusMenu : .fallbackWindow(reasons: presence.reasons)
    }
}

/// What a click on a notification did (ofs-ml8.5), as `status --json` reports it.
public enum NotificationMenuResponse: String, Sendable, Equatable {
    /// The status menu opened (or was asked to).
    case statusMenu = "status_menu"
    /// The icon is not in the menu bar: the fallback window showed the menu's items.
    case fallbackWindow = "fallback_window"
    /// The fallback window was open already and came forward.
    case bringForward = "bring_forward"
    /// A menu the coordinator opened was opening or open already.
    case menuAlreadyOpen = "menu_already_open"
}

/// Everything `PersonWindowCoordinator` does to the screen goes through here. The app's presenter
/// (`AppKitPersonPresenter`) opens the real menu and orders the real windows in; tests use a stand-in that records the
/// calls and shows nothing.
@MainActor
public protocol PersonWindowPresenting: AnyObject {
    /// Opens the status item's menu. Calls `opened(true)` when it begins tracking and later `closed()` when it ends,
    /// or `opened(false)`, and nothing after, when it has not begun within `deadline`. With `highlighting`, the item with
    /// that identifier is highlighted once the menu tracks, when the private highlighting is there (ofs-4hx).
    func openStatusMenu(deadline: Duration, highlighting: NSUserInterfaceItemIdentifier?, opened: @escaping @MainActor (Bool) -> Void,
                        closed: @escaping @MainActor () -> Void)
    /// Activates the app and puts `window` in front of the person, centered.
    func present(_ window: NSWindow)
    /// Activates the app and puts `window` in front of the person where its frame already says (a reveal window, placed
    /// at the session's last frame, ofs-ml8.3).
    func presentInPlace(_ window: NSWindow)
    /// Brings a window that is already open forward again.
    func bringForward(_ window: NSWindow)
    /// Gives activation back to the app the person was using, if Offstage is active.
    func yieldActivation()
    /// Runs `body` on the main actor after `delay`.
    func schedule(after delay: Duration, _ body: @escaping @MainActor () -> Void)
}

extension PersonWindowPresenting {
    /// Presents `window` as `present(_:)` does; a presenter that does not place windows itself needs nothing more.
    public func presentInPlace(_ window: NSWindow) {
        present(window)
    }
}

/// Shows what a person asks to see and nothing else (ofs-ml8.18): the status menu or the fallback window on a reopen,
/// the first run on the first launch a person started, the Settings window when the person chooses Settings… or
/// presses ⌘, in one of these windows (ofs-ml8.19), the quit warning when the person quits while Claude Code
/// sessions are connected (ofs-aua), and a session's page in a reveal window when the person chooses its row in the status
/// menu (ofs-ml8.3).
///
/// **Attribution.** Each of these is person-initiated, so it may activate the app and come forward, and the counters
/// must file it as attributed, never as a steal. The coordinator holds one person-initiated span
/// (`HostCounters.enterPersonSpan()`, the `.humanReveal` scope) from the person's action until the last thing it led to
/// is gone: the menu closed, every window closed. Every window it shows is marked first
/// (`HostCounters.attributePersonWindow(_:)`). When the last one goes it gives activation back (`yieldActivation`) and
/// closes the span `leaveGrace` later, so the resign that follows is the person's too. A launchd launch shows nothing by
/// itself: the app calls `prepareFirstRun` with `.agent` and the decision is skip. Only a person's reopen or link reaches
/// it, from Launch Services or handed over by a copy a person started (ofs-y16).
@MainActor
public final class PersonWindowCoordinator {
    /// How long a reopen waits for the menu to begin tracking before it shows the fallback window instead.
    public static let menuDeadline: Duration = .milliseconds(500)
    /// How long the span stays open after the last window or menu is gone.
    public static let leaveGrace: Duration = .seconds(1)
    /// The longest a menu that never reports closing holds the span. Past it the coordinator lets go, so a lost close
    /// can neither keep every later reopen out nor keep the counters filing events as the person's.
    public static let menuHoldLimit: Duration = .seconds(120)

    /// The status item's facts and menu, read when needed. Nil without a status item.
    public struct StatusMenuAccess {
        public var presence: @MainActor () -> StatusItemPresence?
        public var menu: @MainActor () -> NSMenu?

        public init(presence: @escaping @MainActor () -> StatusItemPresence?, menu: @escaping @MainActor () -> NSMenu?) {
            self.presence = presence
            self.menu = menu
        }
    }

    private let counters: HostCounters
    private let presenter: any PersonWindowPresenting
    private let statusMenu: StatusMenuAccess
    /// The dev switch that can make a reopen count the icon as hidden (ofs-wfs); nil leaves the reading alone.
    private let statusItemDevSwitch: StatusItemDevSwitch?
    private let firstRunStore: FirstRunStore
    private let iconRenderer: StatusIconRenderer?
    private let log: @MainActor (String) -> Void
    /// What the Settings window reads and changes; nil until `HostShell` provides it. Its store also holds the quit
    /// warning's setting.
    var settingsSource: SettingsWindowSource?
    /// What the person's Quit needs from the app; nil in runs that cannot quit this way (the person's Quit then does
    /// nothing).
    private let quit: QuitAccess?

    private var fallback: FallbackMenuWindowController?
    private var firstRun: FirstRunWindowController?
    private var settings: SettingsWindowController?
    private var quitWarning: QuitWarningAlertController?
    /// The open reveal windows, by Claude session id (ofs-ml8.3).
    private var reveals: [String: RevealWindowController] = [:]
    /// The open question windows, by question id (ofs-gft).
    private var questions: [Int: QuestionWindowController] = [:]
    /// What the question window's answers and Show Session do; `HostShell` points them at the app.
    var questionActions = QuestionWindowActions()
    /// Where each session's reveal window was last, and the session window's sidebar.
    private let revealFrames: RevealFrameMemory
    /// The session rows at the last refresh, for the reveal windows (ofs-0rs).
    private var lastSessionRows: [SessionMenuRow] = []
    /// The displays' visible frames, the main display first, for placing a reveal window.
    private let screens: @MainActor () -> [NSRect]
    private var isFirstRunPending = false
    /// A person's launch that is not the first run: after the launch checks it is answered as a reopen.
    private var isLaunchReopenPending = false
    /// A person's launch that a link started (ofs-ml8.28): its span opens at launch, and the link's action answers it,
    /// not a reopen; `finishLinkLaunch()` lets go.
    private var isLaunchLinkHeld = false
    /// The links being handled now, each holding the span (`beginLink`, `endLink`).
    private var linkHolds = 0
    /// Why the state folder is unusable, from the launch; the first-run record is then treated as unreadable.
    private var stateProblem: String?
    /// True from asking for the menu until it closes, fails to open, or outlasts `menuHoldLimit`.
    private var isMenuInProgress = false
    /// Counts menu attempts, so the close of an attempt the coordinator already let go of does nothing.
    private var menuAttempt = 0
    /// Things that keep the span open: a reopen in progress, an open menu, a pending first run, each open window.
    private var holds = 0
    private var isSpanOpen = false
    /// Bumped by every hold and release, so a scheduled close of the span that is no longer the latest does nothing.
    private var spanGeneration = 0
    /// Called each time the span closes, `leaveGrace` after the last window or menu went (ofs-y16: a copy a person
    /// started steps aside for launchd's copy only then).
    public var onIdle: (@MainActor () -> Void)?

    /// True when nothing the coordinator shows or holds for the person is open: no window, no menu it opened, no first
    /// run waiting, no link running. A menu the person opened with their own click is the status item's to report.
    public var isIdle: Bool { holds == 0 }

    /// What the person's Quit needs from the app (ofs-aua).
    public struct QuitAccess {
        /// The sessions Offstage hosts now, attached and detached, in the menu's order.
        public var sessions: @MainActor () -> [QuitWarningSession]
        /// Starts the quit as Offstage always has. The app's closure asks AppKit to terminate (`NSApp.terminate`), and
        /// `applicationShouldTerminate` answers it (the goodbye, the store flush, then the exit).
        public var terminate: @MainActor () -> Void

        public init(sessions: @escaping @MainActor () -> [QuitWarningSession], terminate: @escaping @MainActor () -> Void) {
            self.sessions = sessions
            self.terminate = terminate
        }
    }

    public init(
        counters: HostCounters, presenter: any PersonWindowPresenting, statusMenu: StatusMenuAccess,
        firstRunStore: FirstRunStore, iconRenderer: StatusIconRenderer?, settings: SettingsWindowSource? = nil,
        quit: QuitAccess? = nil, revealFrames: RevealFrameMemory? = nil,
        screens: @escaping @MainActor () -> [NSRect] = { NSScreen.screens.map(\.visibleFrame) },
        statusItemDevSwitch: StatusItemDevSwitch? = nil,
        log: @escaping @MainActor (String) -> Void = { _ in }
    ) {
        self.statusItemDevSwitch = statusItemDevSwitch
        self.revealFrames = revealFrames ?? RevealFrameMemory(stateDirectory: nil)
        self.screens = screens
        self.counters = counters
        self.presenter = presenter
        self.statusMenu = statusMenu
        self.firstRunStore = firstRunStore
        self.iconRenderer = iconRenderer
        self.settingsSource = settings
        self.quit = quit
        self.log = log
    }

    /// The fallback window, while it is open.
    var fallbackWindow: NSWindow? { fallback?.window }
    /// The first-run window and its controller, while it is open.
    var firstRunWindow: NSWindow? { firstRun?.window }
    var firstRunController: FirstRunWindowController? { firstRun }
    /// The Settings window and its controller, while it is open.
    var settingsWindow: NSWindow? { settings?.window }
    var settingsController: SettingsWindowController? { settings }
    /// The quit warning's alert, while it is up.
    var quitWarningController: QuitWarningAlertController? { quitWarning }

    // MARK: Reopen

    /// Answers a reopen: the first run if a person has never seen it (the helper usually starts the app through launchd
    /// before the person opens it, so their first open is a reopen), else the menu when the icon is shown, the fallback
    /// window when it is not (or when the menu does not open in time), or the open window brought forward. The icon's
    /// presence goes through the dev switch, when there is one, so `hidden` gives the fallback window (ofs-wfs).
    public func handleReopen() {
        guard !isMenuInProgress else {
            log("reopen: the menu is already opening or open")
            return
        }
        if fallback == nil, firstRun == nil, !isFirstRunPending, beginFirstRun(origin: .person, stored: storedFirstRun()) == .show {
            log("reopen: the first run has never been shown; showing it")
            presentPendingFirstRun()
            return
        }
        hold()
        let real = statusMenu.presence()
        let presence = statusItemDevSwitch.map { $0.applied(to: real) } ?? real
        let response = ReopenResponse.decide(presence: presence, hasOpenPersonWindow: fallback != nil || firstRun != nil || quitWarning != nil)
        switch response {
        case .bringForward:
            log("reopen: bringing the open window forward")
            for window in [firstRun?.window, fallback?.window, quitWarning?.window].compactMap({ $0 }) { presenter.bringForward(window) }
            release()
        case .statusMenu:
            log("reopen: opening the status menu")
            beginMenuAttempt(for: "reopen", highlighting: nil)
        case .fallbackWindow(let reasons):
            log("reopen: the icon is not in the menu bar (\(reasons.joined(separator: "; "))); showing the fallback window")
            showFallbackWindow()
            release()
        }
    }

    /// Opens the status menu for the person, under a hold the caller took: the attempt releases it when the menu closes,
    /// outlasts `menuHoldLimit`, or does not open within `menuDeadline` (then the fallback window shows instead).
    private func beginMenuAttempt(for what: String, highlighting: NSUserInterfaceItemIdentifier?) {
        isMenuInProgress = true
        menuAttempt += 1
        let attempt = menuAttempt
        presenter.openStatusMenu(deadline: Self.menuDeadline, highlighting: highlighting, opened: { [weak self] didOpen in
            guard let self else { return }
            guard !didOpen else {
                self.presenter.schedule(after: Self.menuHoldLimit) { [weak self] in
                    guard let self, self.endMenuAttempt(attempt) else { return }
                    self.log("\(what): the menu did not report closing within \(Self.menuHoldLimit); letting it go")
                }
                return
            }
            guard self.isMenuInProgress, attempt == self.menuAttempt else { return }
            self.log("\(what): the menu did not open within \(Self.menuDeadline); showing the fallback window")
            self.showFallbackWindow()
            self.endMenuAttempt(attempt)
        }, closed: { [weak self] in
            self?.endMenuAttempt(attempt)
        })
    }

    // MARK: A click on a notification (ofs-ml8.5)

    /// Answers a click on a notification of a wait on the person: the status menu, inside the person's span, or the
    /// fallback window when the icon is not in the menu bar (or the menu does not open in time), or the open fallback
    /// window brought forward. The shell has already brought the session's row to the top; `highlighting` names the
    /// question's Allow item, which the menu highlights once it tracks (ofs-4hx; the fallback window highlights nothing).
    /// Returns the decision and whether the person's span was open for it.
    ///
    /// With `rehearsal` (the dev hook's simulated click) the same decision is made, but nothing is opened or brought
    /// forward, so nothing reaches the screen, and no span is held: opening one would file as the person's the last
    /// activation of the second before it (`HostCounters.enterPersonSpan`) and any in the second after, so a test's steal
    /// around its question would hide behind the rehearsal. It reports the span a real click holds on every path.
    public func openMenuForNotification(rehearsal: Bool = false, highlighting: NSUserInterfaceItemIdentifier? = nil)
        -> (response: NotificationMenuResponse, personSpan: Bool) {
        if !rehearsal { hold() }
        let personSpan = rehearsal || (isSpanOpen && counters.scopes.isOpen(.humanReveal))
        let letGo = { if !rehearsal { self.release() } }
        guard !isMenuInProgress else {
            log("notification click: the menu is already opening or open")
            letGo()
            return (.menuAlreadyOpen, personSpan)
        }
        let real = statusMenu.presence()
        let presence = statusItemDevSwitch.map { $0.applied(to: real) } ?? real
        let rehearsed = rehearsal ? " (rehearsed: nothing shown, no span held)" : ""
        switch ReopenResponse.decide(presence: presence, hasOpenPersonWindow: fallback != nil) {
        case .bringForward:
            log("notification click: bringing the fallback window forward\(rehearsed)")
            if !rehearsal, let fallback { presenter.bringForward(fallback.window) }
            letGo()
            return (.bringForward, personSpan)
        case .fallbackWindow(let reasons):
            log("notification click: the icon is not in the menu bar (\(reasons.joined(separator: "; "))); showing the fallback window\(rehearsed)")
            if !rehearsal { showFallbackWindow() }
            letGo()
            return (.fallbackWindow, personSpan)
        case .statusMenu:
            log("notification click: opening the status menu\(rehearsed)")
            if !rehearsal { beginMenuAttempt(for: "notification click", highlighting: highlighting) }
            return (.statusMenu, personSpan)
        }
    }

    /// Ends menu attempt `attempt` and releases its hold, once: false when it already ended (it closed, failed to open,
    /// or outlasted `menuHoldLimit`) or a newer attempt replaced it.
    @discardableResult
    private func endMenuAttempt(_ attempt: Int) -> Bool {
        guard isMenuInProgress, attempt == menuAttempt else { return false }
        isMenuInProgress = false
        release()
        return true
    }

    /// Keeps the fallback window's items in step with the menu, and each reveal window with its session's row (the shell's
    /// once-a-second refresh, and each change of the rows). Nil rows keep the last ones.
    public func refresh(sessionRows: [SessionMenuRow]? = nil) {
        fallback?.update(menu: statusMenu.menu())
        if let sessionRows { lastSessionRows = sessionRows }
        for (id, reveal) in reveals { reveal.refresh(row: lastSessionRows.first { $0.claudeSessionID == id }) }
        // A question the fresh rows no longer hold ended by itself: its window's answers turn off (ofs-gft).
        if let sessionRows {
            for (id, question) in questions where !sessionRows.contains(where: { $0.approvals.contains { $0.id == id } }) {
                question.showEnded()
            }
        }
        // An offer of a moved folder's saved logins made or answered meanwhile shows or goes in an open Settings (ofs-507).
        settings?.profiles.refreshLoginOffers()
    }

    private func showFallbackWindow() {
        if let fallback {
            presenter.bringForward(fallback.window)
            return
        }
        let controller = FallbackMenuWindowController(menu: statusMenu.menu()) { [weak self] in
            self?.fallbackDidClose()
        }
        fallback = controller
        present(controller.window)
    }

    private func fallbackDidClose() {
        guard let closing = fallback else { return }
        fallback = nil
        retire(closing)
        release()
    }

    // MARK: A person's press in the menu (ofs-87b)

    /// Opens the person-initiated span for a press on a button or item of the status menu, and returns what ends it.
    /// A mouse click and VoiceOver's accessibility press both come here before their action runs, so the activation,
    /// the frontmost change and the window that follow are the person's. What it opens (Settings, a warning) holds the
    /// span in its own right; the returned closure is called once, a turn of the main queue after the action ran.
    public func beginPersonAction() -> @MainActor () -> Void {
        hold()
        var ended = false
        return { [weak self] in
            guard !ended else { return }
            ended = true
            self?.presenter.schedule(after: .zero) { self?.release() }
        }
    }

    // MARK: Settings

    /// Opens the Settings window, or brings the open one forward (ofs-ml8.19), showing `pane` when one is given (the
    /// `offstage://settings?pane=` link, ofs-ml8.28; it is then stored as the last pane, as a click on its toolbar item
    /// would store it) and otherwise the last pane. Only a person gets here: Settings… in the status menu or the fallback
    /// window, ⌘, in a window of Offstage's while it is the key window, or an `offstage://settings` link. The window is
    /// attributed and holds the person-initiated span like the others; closing it gives activation back. With `loginOffer`
    /// (the person's Open Settings on an offer's notification, ofs-507) the Profiles pane selects the offer's row.
    public func showSettings(pane: SettingsPane? = nil, loginOffer: SessionLoginOfferRow? = nil) {
        if let settings {
            log("settings: bringing the open window forward")
            if let pane { settings.show(pane) }
            if let loginOffer { settings.profiles.select(loginOffer: loginOffer) }
            presenter.bringForward(settings.window)
            return
        }
        guard let settingsSource else {
            log("settings: not available in this run")
            return
        }
        log("settings: opening the window")
        let controller = SettingsWindowController(source: settingsSource, log: log) { [weak self] in
            self?.settingsDidClose()
        }
        if let pane { controller.show(pane) }
        if let loginOffer { controller.profiles.select(loginOffer: loginOffer) }
        settings = controller
        present(controller.window)
    }

    private func settingsDidClose() {
        guard let closing = settings else { return }
        settings = nil
        retire(closing)
        log("settings: closed")
        release()
    }

    // MARK: Reveal (ofs-ml8.3)

    /// Shows a session's page in its reveal window, or brings the open one forward. Only a person gets here: the app calls
    /// it when they choose the session's row in the status menu, after the engine has taken the page out of its parked
    /// window. The window opens at the session's last frame (or the page's size, centered on the main display), is
    /// attributed and holds the person-initiated span like the coordinator's other windows, and the presenter activates the
    /// app and makes it key. Closing it (its close button or ⌘W) runs `request.onClose` first, then takes it down, remembers
    /// its frame and, when nothing else of the person's is open, gives activation back.
    public func showReveal(_ request: RevealRequest) {
        let id = request.claudeSessionID
        if let open = reveals[id] {
            log("reveal: bringing the open window forward")
            presenter.bringForward(open.panel)
            return
        }
        var environment = RevealEnvironment()
        environment.schedule = { [weak presenter] delay, body in presenter?.schedule(after: delay, body) }
        environment.sidebarMemory = revealFrames
        let controller = RevealWindowController(request: request, frame: revealFrames.frame(for: id), screens: screens(),
                                                environment: environment) { [weak self] in
            self?.revealCloseRequested(id)
        }
        controller.refresh(row: lastSessionRows.first { $0.claudeSessionID == id })
        reveals[id] = controller
        log("reveal: showing a session (\(reveals.count) open)")
        hold()
        counters.attributePersonWindow(controller.panel, acceptsRiders: true)
        controller.panel.onSettingsShortcut = { [weak self] in self?.showSettings() }
        controller.panel.onQuitShortcut = { [weak self] in self?.requestQuit() }
        presenter.presentInPlace(controller.panel)
    }

    /// Brings the session's open reveal window forward. Returns false when it has none.
    @discardableResult
    public func bringRevealForward(_ claudeSessionID: String) -> Bool {
        guard let open = reveals[claudeSessionID] else { return false }
        presenter.bringForward(open.panel)
        return true
    }

    /// Takes the session's reveal window down without running its `onClose`: the app hid the session itself (the page went
    /// away, the session ended, or a later hand-back). Its frame is remembered. Returns false when it has none.
    @discardableResult
    public func closeReveal(_ claudeSessionID: String) -> Bool {
        guard reveals[claudeSessionID] != nil else { return false }
        finishReveal(claudeSessionID)
        return true
    }

    /// The Claude sessions with a reveal window open, sorted.
    public var revealedSessions: [String] { reveals.keys.sorted() }

    /// The session's reveal window, while it is open.
    func revealPanel(for claudeSessionID: String) -> RevealPanel? { reveals[claudeSessionID]?.panel }

    /// The session's reveal window's controller, while it is open.
    func revealController(for claudeSessionID: String) -> RevealWindowController? { reveals[claudeSessionID] }

    /// The person closed the window (its close button, ⌘W, Hand Back or Couldn't Do It): the pages go back first, then
    /// the window, then the app hears how it was handed back.
    private func revealCloseRequested(_ claudeSessionID: String) {
        guard let controller = reveals[claudeSessionID] else { return }
        log("reveal: the person closed the window")
        controller.endSheet()
        controller.request.onClose()
        finishReveal(claudeSessionID)
        controller.reportCloseResult()
    }

    private func finishReveal(_ claudeSessionID: String) {
        guard let controller = reveals.removeValue(forKey: claudeSessionID) else { return }
        revealFrames.remember(controller.panel.frame, for: claudeSessionID)
        controller.close()
        retire(controller)
        log("reveal: window closed (\(reveals.count) open)")
        // With nothing else of the person's open, `release` gives activation back (`yieldActivation`): the seam handing
        // focus to the app the person used before the reveal (ofs-ml8.15).
        release()
    }

    // MARK: Quit

    /// The person's Quit (ofs-aua): the status menu's Quit (⌘Q while it is open too), the fallback window's Quit, or ⌘Q
    /// in a window of Offstage's while it is the key window. Nothing else calls this: a logout, restart or shutdown, a
    /// SIGTERM, `--dev-quit` and a quit event from another process ask AppKit to terminate directly.
    ///
    /// While at least one session has a helper attached and the warning is on, the alert comes first, and nothing of the
    /// quit starts (no goodbye, no flush, no change to the quit state) until the person chooses Quit. Otherwise, and on
    /// Quit, `QuitAccess.terminate` starts the quit exactly as before. The alert is the person's: it holds the
    /// person-initiated span and is attributed before the presenter activates the app and orders it in, as Settings is;
    /// answering it gives activation back and closes the span `leaveGrace` later. A second Quit while it is up brings it
    /// forward.
    public func requestQuit() {
        guard let quit else {
            log("quit: not available in this run")
            return
        }
        if let quitWarning {
            log("quit: the warning is already up; bringing it forward")
            presenter.bringForward(quitWarning.window)
            return
        }
        let isEnabled = settingsSource?.store.current.warnsBeforeQuitting ?? true
        switch QuitWarningDecision.decide(asker: .person, sessions: quit.sessions(), isEnabled: isEnabled) {
        case .quitNow(let skip):
            log("quit: \(skip.rawValue); quitting")
            quit.terminate()
        case .warn(let warning):
            log("quit: \(warning.sessionCount) connected session\(warning.sessionCount == 1 ? "" : "s"); asking first")
            let controller = QuitWarningAlertController(warning: warning) { [weak self] answer in
                self?.quitWarningAnswered(answer)
            }
            quitWarning = controller
            present(controller.window)
        }
    }

    /// Takes the quit warning down unanswered, if it is up: a quit that does not wait for the person came (a logout,
    /// restart or shutdown, a SIGTERM, or any other terminate request), and it goes on exactly as it would with no alert.
    /// Nothing is stored and nothing more starts here; `reason` is for the log.
    public func closeQuitWarning(because reason: String) {
        guard let closing = quitWarning else { return }
        quitWarning = nil
        closing.close()
        retire(closing)
        log("quit: the warning closed unanswered: \(reason)")
        release()
    }

    private func quitWarningAnswered(_ answer: QuitWarningAnswer) {
        guard let answering = quitWarning else { return }
        quitWarning = nil
        answering.close()
        retire(answering)
        if answer.dontAskAgain { stopWarning() }
        release()
        switch answer {
        case .quit:
            log("quit: the person chose Quit; quitting")
            quit?.terminate()
        case .cancel:
            log("quit: the person chose Cancel; nothing changes")
        }
    }

    /// "Don't ask again": turns the warning off in settings.json, until the General pane's switch turns it back on.
    private func stopWarning() {
        guard let store = settingsSource?.store else {
            log("quit: Don't ask again cannot be stored in this run")
            return
        }
        do {
            try store.update { $0.warnsBeforeQuitting = false }
            log("quit: the warning is off from now on (Don't ask again)")
            // An open Settings window shows the switch Off at once, not at the next time the window becomes key.
            settings?.general.refresh()
        } catch {
            log("quit: cannot store Don't ask again: \(error)")
        }
    }

    // MARK: First run

    /// Decides whether this launch shows the first run, from who started it and the stored record. On `.show` it
    /// writes the `shown` record at once (if that fails, the first run is skipped: it could not be kept to once) and
    /// opens the person-initiated span, so the activation macOS gives a launch from Finder is attributed. The window
    /// itself comes with `presentPendingFirstRun()`, after the launch checks.
    ///
    /// `openedByLink`: Launch Services started the app to open an `offstage://` link (ofs-ml8.28). The launch is still a
    /// person's (the first run shows on the first one), but a later one is answered by the link's action, not as a reopen:
    /// the span opens now all the same, and `finishLinkLaunch()` lets go once the link has run.
    @discardableResult
    public func prepareFirstRun(origin: LaunchOrigin, stateProblem: String? = nil, openedByLink: Bool = false) -> FirstRunDecision {
        self.stateProblem = stateProblem
        let decision = beginFirstRun(origin: origin, stored: storedFirstRun())
        if decision != .show {
            if openedByLink {
                prepareLaunchLink(origin: origin)
            } else {
                prepareLaunchReopen(origin: origin)
            }
        }
        return decision
    }

    private func storedFirstRun() -> FirstRunReading {
        stateProblem.map { .unreadable("the state folder is unusable: \($0)") } ?? firstRunStore.read()
    }

    /// Decides the first run and, on `.show`, records it as shown and holds the span until `presentPendingFirstRun()`.
    private func beginFirstRun(origin: LaunchOrigin, stored: FirstRunReading) -> FirstRunDecision {
        let decision = FirstRun.decide(origin: origin, stored: stored)
        guard decision == .show else { return decision }
        do {
            try firstRunStore.record(.shown)
        } catch {
            let reason = "cannot record the first run: \(error)"
            log("first run skipped: \(reason)")
            return .skip(reason)
        }
        isFirstRunPending = true
        hold()
        return .show
    }

    /// A person opened the app cold after the first run: they get what a reopen gives (the menu, or the fallback
    /// window when the icon is hidden, so a hidden icon never leaves the open with nothing to see). The span opens now,
    /// so the activation macOS gives the launch is attributed; the answer comes with `presentPendingFirstRun()`.
    private func prepareLaunchReopen(origin: LaunchOrigin) {
        guard origin == .person, !isLaunchReopenPending else { return }
        isLaunchReopenPending = true
        hold()
    }

    /// A person's launch that a link started, after the first run: the span opens now, so the activation macOS gives the
    /// launch is attributed, and the link's action (run after the launch checks) is the answer.
    private func prepareLaunchLink(origin: LaunchOrigin) {
        guard origin == .person, !isLaunchLinkHeld else { return }
        isLaunchLinkHeld = true
        hold()
    }

    /// The links that came with a launch have run: lets go of the launch's span (`prepareFirstRun(openedByLink: true)`),
    /// which gives activation back when the links showed nothing. Does nothing for any other launch.
    public func finishLinkLaunch() {
        guard isLaunchLinkHeld else { return }
        isLaunchLinkHeld = false
        log("launch: a link opened the app; its action answered the launch")
        release()
    }

    // MARK: Links (ofs-ml8.28)

    /// An `offstage://` link a person opened is being handled: holds the person-initiated span until `endLink()`, so what
    /// the link shows is the person's and the activation macOS gives it is attributed.
    public func beginLink() {
        linkHolds += 1
        hold()
    }

    /// The link's action has run: lets go of its hold. With nothing of the person's open (the link paused every session,
    /// or was ignored), activation goes back to the app the person was using. Does nothing without a matching `beginLink()`.
    public func endLink() {
        guard linkHolds > 0 else { return }
        linkHolds -= 1
        release()
    }

    /// Shows the first run when a person has never seen it, as a person's cold launch by a link does (ofs-ml8.28), for a
    /// link another copy of the app handed over (ofs-y16). True when it is now showing. Nothing happens while the first
    /// run or the fallback window is already open, or when the record says it was shown.
    @discardableResult
    public func presentFirstRunIfNeverShown() -> Bool {
        guard firstRun == nil, fallback == nil, !isFirstRunPending else { return false }
        guard beginFirstRun(origin: .person, stored: storedFirstRun()) == .show else { return false }
        log("first run: a person's first link; showing the first run before it runs")
        presentPendingFirstRun()
        return true
    }

    /// Shows the first run decided by `prepareFirstRun`, if any, or answers a person's later cold launch as a reopen.
    public func presentPendingFirstRun() {
        if isLaunchReopenPending {
            isLaunchReopenPending = false
            log("launch: a person opened the app; answering as a reopen")
            handleReopen()
            release()
            return
        }
        guard isFirstRunPending else { return }
        isFirstRunPending = false
        let controller = FirstRunWindowController(renderer: iconRenderer) { [weak self] outcome in
            self?.firstRunDidEnd(outcome)
        }
        firstRun = controller
        present(controller.window)
        release()
    }

    private func firstRunDidEnd(_ outcome: FirstRunRecord.Outcome) {
        guard let ending = firstRun else { return }
        firstRun = nil
        retire(ending)
        do {
            try firstRunStore.record(outcome)
        } catch {
            log("cannot record the first run's outcome \(outcome.rawValue): \(error)")
        }
        log("first run \(outcome.rawValue)")
        if outcome == .finished {
            // Show Menu opens the menu as a reopen does, on the next turn of the main queue: not from inside the
            // window's closing, where a menu's tracking loop would run.
            hold()
            presenter.schedule(after: .zero) { [weak self] in
                self?.handleReopen()
                self?.release()
            }
        }
        release()
    }

    // MARK: The question window (ofs-gft)

    /// Shows a question whole in its own window, or brings its open window forward. Only a person gets here: the menu's
    /// Show Full Question… or the card's "?". The window is attributed and holds the person-initiated span like the
    /// others; it reveals nothing and holds nothing of the agent's. Its answers go to `questionActions.answer`, and it
    /// closes then; closing it gives activation back when nothing else of the person's is open.
    func showQuestion(_ content: QuestionWindowContent) {
        let id = content.approvalID
        if let open = questions[id] {
            log("question: bringing the open window forward")
            open.armGuard()
            presenter.bringForward(open.window)
            return
        }
        let actions = questionActions
        let controller = QuestionWindowController(
            content: content, actions: actions,
            schedule: { [weak presenter] delay, body in presenter?.schedule(after: delay, body) },
            onClose: { [weak self] in self?.questionDidClose(id) })
        questions[id] = controller
        log("question: showing a question (\(questions.count) open)")
        present(controller.window)
        // Chosen in a menu that still showed a question that had ended meanwhile.
        if !lastSessionRows.isEmpty, !lastSessionRows.contains(where: { $0.approvals.contains { $0.id == id } }) {
            controller.showEnded()
        }
    }

    /// The open question window for question `id`, for the tests.
    func questionController(for id: Int) -> QuestionWindowController? { questions[id] }

    private func questionDidClose(_ id: Int) {
        guard let closing = questions.removeValue(forKey: id) else { return }
        retire(closing)
        log("question: closed")
        release()
    }

    // MARK: Presenting and the span

    /// Keeps a window's controller, and with it the window, alive until the next turn of the main queue. Both close
    /// callbacks run inside `NSWindow.close()`, and the controller holds the only strong reference to its window.
    private func retire(_ controller: AnyObject) {
        DispatchQueue.main.async { withExtendedLifetime(controller) {} }
    }

    private func present(_ window: NSWindow) {
        hold()
        counters.attributePersonWindow(window)
        (window as? PersonWindow)?.onSettingsShortcut = { [weak self] in self?.showSettings() }
        (window as? PersonWindow)?.onQuitShortcut = { [weak self] in self?.requestQuit() }
        presenter.present(window)
    }

    private func hold() {
        holds += 1
        spanGeneration += 1
        guard !isSpanOpen else { return }
        isSpanOpen = true
        counters.enterPersonSpan()
    }

    private func release() {
        precondition(holds > 0, "release without a matching hold")
        holds -= 1
        spanGeneration += 1
        guard holds == 0 else { return }
        presenter.yieldActivation()
        let generation = spanGeneration
        presenter.schedule(after: Self.leaveGrace) { [weak self] in
            guard let self, self.spanGeneration == generation, self.holds == 0, self.isSpanOpen else { return }
            self.isSpanOpen = false
            self.counters.leavePersonSpan()
            self.onIdle?()
        }
    }
}

/// The app's presenter: the real status menu, real windows, the real activation.
@MainActor
final class AppKitPersonPresenter: PersonWindowPresenting {
    private let statusItem: () -> StatusItemController?
    /// The app the person was using when Offstage came forward for them, which gets activation back (ofs-ml8.15).
    private let handBack: ActivationHandBack

    init(statusItem: @escaping () -> StatusItemController?, handBack: ActivationHandBack = ActivationHandBack()) {
        self.statusItem = statusItem
        self.handBack = handBack
    }

    func openStatusMenu(deadline: Duration, highlighting: NSUserInterfaceItemIdentifier?, opened: @escaping @MainActor (Bool) -> Void,
                        closed: @escaping @MainActor () -> Void) {
        guard let statusItem = statusItem() else {
            opened(false)
            return
        }
        statusItem.openMenu(deadline: deadline, highlighting: highlighting, opened: opened, closed: closed)
    }

    func present(_ window: NSWindow) {
        activateForPerson()
        window.center()
        window.makeKeyAndOrderFront(nil)
    }

    func presentInPlace(_ window: NSWindow) {
        activateForPerson()
        window.makeKeyAndOrderFront(nil)
    }

    func bringForward(_ window: NSWindow) {
        activateForPerson()
        window.makeKeyAndOrderFront(nil)
    }

    /// Hands activation back to the app the person was using before Offstage came forward, or deactivates when that app
    /// is gone (`ActivationHandBack`).
    func yieldActivation() {
        handBack.handBack()
    }

    private func activateForPerson() {
        handBack.willActivate()
        NSApp.activate()
    }

    func schedule(after delay: Duration, _ body: @escaping @MainActor () -> Void) {
        DispatchQueue.main.asyncAfter(deadline: .now() + delay.timeInterval) {
            MainActor.assumeIsolated { body() }
        }
    }
}
