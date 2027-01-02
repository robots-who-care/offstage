import AppKit
import Foundation
import SPIGuard

/// The app's shell: the private state folder, the status item, the invisibility counters, the stored settings and the
/// windows a person asks for (the reopen fallback window and the first run, ofs-ml8.18; the Settings window, ofs-ml8.19;
/// the quit warning, ofs-aua; a session's reveal window, ofs-ml8.3; all through `PersonWindowCoordinator`).
/// `AppController` owns one and calls `start()` at launch and `stop()` at quit; later modules
/// reach the counters and the state folder through it.
@MainActor
public final class HostShell {
    /// Where `stop()` leaves the counters, in the state folder, for harnesses that read them
    /// after the app has quit.
    public static let lastRunCountersFileName = "last-run-counters.json"

    public let counters = HostCounters()
    /// The system notifications of the states that wait on the person (ofs-ml8.5). It posts nothing until the app gives it
    /// the system's center (`startNotifications`), which only the app itself does; a report run and the tests never do.
    public let notifications = PersonWaitNotifier(log: { HostLog.host.notice("\($0, privacy: .public)") })
    public let stateDirectory: StateDirectory
    /// What the person set in the Settings window (`settings.json`), read by the tool host on every call and detach.
    public let settings: SettingsStore

    private let version: String
    private var statusItem: StatusItemController?
    private var personWindows: PersonWindowCoordinator?
    private var stateRepairs = StateDirectory.RepairReport(repaired: [], skipped: [])
    private var stateProblem: String?
    /// Work the app adds to the state folder's launch check (`addStateMaintenance`), run before the mode walk.
    private var stateMaintenance: [@Sendable () -> Void] = []
    private var iconInputs: @MainActor () -> StatusIconInputs = { StatusIconInputs() }
    private var sessionRows: @MainActor () -> [SessionMenuRow] = { [] }
    /// The waits on the person now (ofs-ml8.5), which the notifier follows at every refresh.
    private var personWaits: @MainActor () -> [PersonWait] = { [] }
    /// The session a notification's click opened the menu at (ofs-ml8.5): its rows come first until the menu closes or the
    /// person's span ends.
    private var menuFocusSession: String?
    /// The question that click was about: the menu's card while the focus holds (ofs-l9d); nil for a handoff.
    private var menuFocusApproval: Int?
    /// The highlight a notification's click asked the status menu for, until the menu reports whether it took (ofs-4hx).
    private var highlightWatch = MenuHighlightWatch()
    private var quitSessions: @MainActor () -> [QuitWarningSession] = { [] }
    private var capabilityProblems: [String] = []
    /// The launch report's rows, for Settings' Advanced pane; empty while the checks run.
    private var capabilityRows: [CapabilityMenuRow] = []
    /// The app's side of the Profiles pane, set before `start()`.
    private var profilesSource: SettingsProfilesSource?
    /// The app's side of the General pane's 1Password group, set before `start()`.
    private var passwordsSource: SettingsPasswordsSource?
    /// The app's side of the General pane's passkeys group (ofs-0y0.19), set before `start()`.
    private var passkeysSource: SettingsPasskeysSource?
    private var iconOverride: StatusIconState?
    private var iconTimer: DispatchSourceTimer?
    /// The app's pause of every session (ofs-ml8.13), which lives in the tool layer; nil until the app sets it.
    private var pauseSwitch: PauseSwitch?
    /// What choosing a session row does (ofs-ml8.3): the app's reveal; nil until the app sets it.
    private var revealHandler: (@MainActor (String) -> Void)?
    /// What a read-only session's Turn Off Read-Only does (ofs-5uz.32): the app's turn-off; nil until the app sets it.
    private var readOnlyOffHandler: (@MainActor (String) -> Void)?
    private var savedLoginsHandler: (@MainActor (SessionProfileLogins, Bool) -> Void)?
    private var endSessionHandler: (@MainActor (String) -> Void)?
    private var unloadNowHandler: (@MainActor (String) -> Void)?
    private var keepSessionHandler: (@MainActor (String, SessionKeepChoice) -> Void)?
    /// What choosing an answer under a session's question does (ofs-ml8.8): the app's approvals; nil until the app sets it.
    private var approvalHandler: (@MainActor (Int, SessionApprovalRow.Choice, SessionApprovalRow.AnswerSource) -> Void)?
    private var loginOfferHandler: (@MainActor (SessionLoginOfferRow, SessionLoginOfferRow.Choice) -> Void)?
    /// Told when the person has nothing of Offstage's open any more (`setPersonIdleHandler`, ofs-y16).
    private var personIdleHandler: (@MainActor () -> Void)?
    /// The dev switch that can make a reopen count the icon as hidden (ofs-wfs): `auto` until the dev hook says otherwise,
    /// in memory only.
    let statusItemDevSwitch = StatusItemDevSwitch(log: { HostLog.host.notice("\($0, privacy: .public)") })

    /// How the shell reads and changes the pause of every session (ofs-ml8.13). The pause itself lives with the tool
    /// calls, which the shell does not import; the app stores it and logs each change.
    public struct PauseSwitch {
        /// Whether every session is paused now.
        public var isPaused: @MainActor () -> Bool
        /// Pauses (true) or resumes (false) every session, as the person asked from the menu.
        public var setPaused: @MainActor (Bool) -> Void

        public init(isPaused: @escaping @MainActor () -> Bool, setPaused: @escaping @MainActor (Bool) -> Void) {
            self.isPaused = isPaused
            self.setPaused = setPaused
        }
    }

    /// How often the icon is re-derived from the registry.
    static let iconRefreshInterval: DispatchTimeInterval = .seconds(1)
    /// How long after the status menu closes the shell checks whether the person is done (`setPersonIdleHandler`).
    static let menuCloseSettle: Duration = .milliseconds(300)

    public init(stateDirectory: StateDirectory = .standard(), version: String) {
        self.stateDirectory = stateDirectory
        self.settings = SettingsStore(stateDirectory: stateDirectory)
        self.version = version
    }

    /// Gives the Settings window's Profiles pane the app's side: the profile map and the sessions' profiles, which live
    /// in MCPHost. Call before `start()`.
    public func setProfilesSource(_ source: SettingsProfilesSource) {
        profilesSource = source
        personWindows?.settingsSource = settingsSource()
    }

    /// Gives the General pane's 1Password group the app's side: the accounts in credentials.json, their states and Check,
    /// through the credential provider, which the shell does not import (ofs-o8t). Call before `start()`.
    public func setPasswordsSource(_ source: SettingsPasswordsSource) {
        passwordsSource = source
        personWindows?.settingsSource = settingsSource()
    }

    /// Gives the General pane's passkeys group the app's side: the agent's passkeys by site, and Remove, through the
    /// credentials layer, which the shell does not import (ofs-0y0.19). Call before `start()`.
    public func setPasskeysSource(_ source: SettingsPasskeysSource) {
        passkeysSource = source
        personWindows?.settingsSource = settingsSource()
    }

    /// Adds work to the state folder's launch check: it runs once, off the launch path, on the utility queue that then
    /// walks the folder's modes, and before that walk, so the walk does not visit what it removes (the app's spill
    /// age-out, which the shell does not import). Nothing runs when the root could not be made private. Call before
    /// `start()`.
    public func addStateMaintenance(_ work: @escaping @Sendable () -> Void) {
        stateMaintenance.append(work)
    }

    private func settingsSource() -> SettingsWindowSource {
        SettingsWindowSource(store: settings, profiles: profilesSource, passwords: passwordsSource, passkeys: passkeysSource,
                             capabilityRows: { [weak self] in self?.capabilityRows ?? [] })
    }

    /// Makes the process private by default, prepares the state folder, starts the counters and
    /// puts the status item in the menubar. A state folder problem is logged and reported, not
    /// fatal: the menubar item and the capability list work without it.
    public func start() {
        startWithoutStatusItem()
        showStatusItem()
    }

    /// Everything `start()` does but the status item: the process's private file mode, the state folder, the counters,
    /// the person's windows and the icon's refresh. launchd's copy of the app starts this at once and shows the status
    /// item only once no other copy of Offstage holds the menu bar (ofs-y16), so its files are private and its counters
    /// run while it serves helpers. Until the status item shows, a reopen finds no icon. Runs once.
    public func startWithoutStatusItem() {
        guard personWindows == nil else { return }
        // Files and folders any module creates are owner-only from the first byte.
        umask(0o077)
        prepareStateDirectory()
        LaunchClock.mark("state folder ready")
        counters.start()
        personWindows = PersonWindowCoordinator(
            counters: counters, presenter: AppKitPersonPresenter { [weak self] in self?.statusItem },
            statusMenu: PersonWindowCoordinator.StatusMenuAccess(
                presence: { [weak self] in self?.statusItem?.presence() }, menu: { [weak self] in self?.statusItem?.menu }),
            firstRunStore: FirstRunStore(stateDirectory: stateDirectory), iconRenderer: StatusIconRenderer.bundled(),
            settings: settingsSource(),
            quit: PersonWindowCoordinator.QuitAccess(
                sessions: { [weak self] in self?.quitSessions() ?? [] }, terminate: { NSApp.terminate(nil) }),
            revealFrames: RevealFrameMemory(stateDirectory: stateProblem == nil ? stateDirectory : nil),
            statusItemDevSwitch: statusItemDevSwitch,
            log: { HostLog.host.notice("\($0, privacy: .public)") })
        personWindows?.onIdle = { [weak self] in
            self?.clearMenuFocus()
            self?.reportPersonIdle()
        }
        personWindows?.questionActions = questionWindowActions()
        notifications.openMenu = { [weak self] session, approvalID, rehearsal in
            self?.openMenu(atSession: session, highlightingApproval: approvalID, rehearsal: rehearsal)
                ?? MenuAtSession(response: "none", personSpan: false, firstRowSession: nil)
        }
        notifications.answerApproval = { [weak self] approvalID, choice, rehearsal in
            self?.answerFromNotification(approvalID, with: choice, rehearsal: rehearsal)
                ?? NotificationAnswerOutcome(isPending: false, answered: false, personSpan: false)
        }
        notifications.answerLoginOffer = { [weak self] offer, choice in self?.answerLoginOffer(offer, choice) ?? false }
        notifications.openSettingsForOffer = { [weak self] offer in self?.showSettings(atLoginOffer: offer) }
        notifications.acknowledgeOfferClick = { [weak self] in self?.personWindows?.beginPersonAction()() }
        notifications.openProfilesSettings = { [weak self] in self?.showSettings(pane: .profiles) }
        notifications.announced = AnnouncedNotifications(stateDirectory: stateProblem == nil ? stateDirectory : nil,
                                                         log: { HostLog.host.notice("\($0, privacy: .public)") })
        startIconTimer()
        HostLog.host.info("host shell started, version \(self.version, privacy: .public)")
    }

    /// Puts the status item in the menubar, after `startWithoutStatusItem()` (which it runs first when needed). Runs once.
    public func showStatusItem() {
        startWithoutStatusItem()
        guard statusItem == nil else { return }
        statusItem = StatusItemController()
        LaunchClock.mark("status item made")
        // A menu item's action (Settings…) runs as the menu closes, so the check waits a moment for what it opens.
        statusItem?.onMenuClosed = { [weak self] in
            self?.clearMenuFocus()
            DispatchQueue.main.asyncAfter(deadline: .now() + Self.menuCloseSettle.timeInterval) {
                MainActor.assumeIsolated { self?.reportPersonIdle() }
            }
        }
        statusItem?.beginPersonAction = { [weak self] in self?.personWindows?.beginPersonAction() ?? {} }
        statusItem?.onSettings = { [weak self] in self?.showSettings() }
        statusItem?.onRevealSession = revealHandler
        statusItem?.onTurnOffReadOnly = readOnlyOffHandler
        statusItem?.onSetProfileKeepsSavedLogins = savedLoginsHandler
        statusItem?.onEndSession = endSessionHandler
        statusItem?.onUnloadNow = unloadNowHandler
        statusItem?.onKeepSession = keepSessionHandler
        statusItem?.onAnswerApproval = approvalHandler.map(Self.menuAnswer)
        statusItem?.onShowQuestion = { [weak self] content in self?.showQuestion(content) }
        statusItem?.onHighlightResult = { [weak self] identifier, applied in self?.highlightReported(identifier, applied: applied) }
        statusItem?.onQuit = { [weak self] in self?.requestQuit() }
        statusItem?.onSetPaused = { [weak self] paused in self?.setAllSessionsPaused(paused) }
        refreshStatusIcon()
    }

    /// Whether the status item is in the menubar (`showStatusItem()` ran and `stop()` has not).
    public var isShowingStatusItem: Bool { statusItem != nil }

    /// Answers a person opening the app again from Finder, Spotlight or `open -a` (`applicationShouldHandleReopen`):
    /// the status menu, or the fallback window when the icon is not in the menu bar (ofs-ml8.18). Before `start()`
    /// it does nothing.
    public func handleReopen() {
        personWindows?.handleReopen()
    }

    /// Decides whether this launch shows the first run (ofs-ml8.18), from who started it and `first-run.json` in the
    /// state folder; on `.show` the record says `shown` from now on. Call `presentPendingFirstRun()` to show it.
    /// Before `start()` it decides nothing.
    /// `openedByLink`: Launch Services started the app for an `offstage://` link (ofs-ml8.28); a later launch's answer is
    /// then the link's action, not a reopen (`finishLinkLaunch()` once the links have run).
    @discardableResult
    public func prepareFirstRun(origin: LaunchOrigin, openedByLink: Bool = false) -> FirstRunDecision {
        personWindows?.prepareFirstRun(origin: origin, stateProblem: stateProblem, openedByLink: openedByLink)
            ?? .skip("the shell has not started")
    }

    /// The links that started the app have run (ofs-ml8.28): the launch's span ends, giving activation back when they
    /// showed nothing.
    public func finishLinkLaunch() {
        personWindows?.finishLinkLaunch()
    }

    /// An `offstage://` link a person opened is being handled (ofs-ml8.28): the person-initiated span holds until
    /// `endLink()`. Before `start()` both do nothing.
    public func beginLink() {
        personWindows?.beginLink()
    }

    /// The link's action has run; with nothing of the person's open, activation goes back to the app they were using.
    public func endLink() {
        personWindows?.endLink()
    }

    /// Shows the first run `prepareFirstRun` decided on, if any.
    public func presentPendingFirstRun() {
        personWindows?.presentPendingFirstRun()
    }

    /// Shows the first run when a person has never seen it, for the links another copy of the app handed over (ofs-y16);
    /// true when it is now showing. Before `start()` it does nothing.
    @discardableResult
    public func presentFirstRunIfNeverShown() -> Bool {
        personWindows?.presentFirstRunIfNeverShown() ?? false
    }

    // MARK: Idle (ofs-y16)

    /// True when nothing of Offstage's is open for the person: no window, no status menu, no first run waiting, no link
    /// running. Before `start()` nothing can be open, so it is true.
    public var isPersonIdle: Bool {
        (personWindows?.isIdle ?? true) && !(statusItem?.isMenuOpen ?? false)
    }

    /// Called whenever the person may have become done with Offstage: the person-initiated span closed, or the status menu
    /// closed. It checks `isPersonIdle` before calling `handler`. A copy a person started uses it to step aside for
    /// launchd's copy only once the person has nothing of Offstage's open.
    public func setPersonIdleHandler(_ handler: @escaping @MainActor () -> Void) {
        personIdleHandler = handler
    }

    private func reportPersonIdle() {
        guard isPersonIdle else { return }
        personIdleHandler?()
    }

    /// Opens the Settings window, or brings it forward (Settings… in the status menu, ofs-ml8.19), at `pane` when one is
    /// given (an `offstage://settings?pane=` link, ofs-ml8.28). Before `start()` it does nothing.
    public func showSettings(pane: SettingsPane? = nil) {
        personWindows?.showSettings(pane: pane)
    }

    /// The person's Quit (ofs-aua): the status menu's Quit, the fallback window's and ⌘Q in a window of Offstage's. It
    /// warns first while a Claude Code session is connected and the warning is on, and otherwise asks AppKit to terminate
    /// at once (`PersonWindowCoordinator.requestQuit()`). Before `start()` it does nothing.
    public func requestQuit() {
        personWindows?.requestQuit()
    }

    /// Takes the quit warning down unanswered, if it is up, because a quit that does not wait for the person came: a
    /// logout, restart or shutdown, a SIGTERM, or another terminate request. That quit goes on as it would with no alert.
    public func closeQuitWarning(because reason: String) {
        personWindows?.closeQuitWarning(because: reason)
    }

    // MARK: Reveal (ofs-ml8.3)

    /// Tells the shell what choosing a session row in the status menu does: the app's reveal of that session, with its
    /// Claude session id. Only the person's choice reaches it.
    public func setRevealHandler(_ handler: @escaping @MainActor (String) -> Void) {
        revealHandler = handler
        statusItem?.onRevealSession = handler
    }

    /// Tells the shell what a read-only session's Turn Off Read-Only item does (ofs-5uz.32): the app's turn-off of that
    /// session, with its Claude session id. Only the person's choice in the menu reaches it.
    public func setReadOnlyOffHandler(_ handler: @escaping @MainActor (String) -> Void) {
        readOnlyOffHandler = handler
        statusItem?.onTurnOffReadOnly = handler
    }

    /// Tells the shell what a session's saved-logins item does (ofs-ml8.9): the app's write of the profile's `savedLogins`
    /// setting, with the profile and whether its future browsers keep saved logins. Only the person's choice reaches it.
    public func setSavedLoginsHandler(_ handler: @escaping @MainActor (SessionProfileLogins, Bool) -> Void) {
        savedLoginsHandler = handler
        statusItem?.onSetProfileKeepsSavedLogins = handler
    }

    /// Tells the shell what a detached session's Keep items do: the app's keep of that session, with its Claude session id
    /// and the choice. Only the person's choice reaches it.
    public func setKeepSessionHandler(_ handler: @escaping @MainActor (String, SessionKeepChoice) -> Void) {
        keepSessionHandler = handler
        statusItem?.onKeepSession = handler
    }

    /// Tells the shell what a session's End Session item does (ofs-ml8.9): the app's end of that session, with its Claude
    /// session id. Only the person's choice reaches it.
    public func setEndSessionHandler(_ handler: @escaping @MainActor (String) -> Void) {
        endSessionHandler = handler
        statusItem?.onEndSession = handler
    }

    /// Tells the shell what a session's Unload Now item does (ofs-3jg.10): the app's unload of that session to idle tier 3,
    /// with its Claude session id. Only the person's choice reaches it; it never shows a window.
    public func setUnloadNowHandler(_ handler: @escaping @MainActor (String) -> Void) {
        unloadNowHandler = handler
        statusItem?.onUnloadNow = handler
    }

    /// Tells the shell what choosing an answer under a session's question does (ofs-ml8.8): the app's answer to that
    /// approval, with its id, the choice and where the person chose it (the status menu, or a notification's Options,
    /// ofs-ab4). Only the person's choice reaches it; the menu follows the change at once.
    public func setApprovalHandler(_ handler: @escaping @MainActor (Int, SessionApprovalRow.Choice, SessionApprovalRow.AnswerSource) -> Void) {
        approvalHandler = handler
        statusItem?.onAnswerApproval = Self.menuAnswer(handler)
    }

    /// The handler as the status menu's answer items call it: every answer there is chosen in the menu.
    private static func menuAnswer(_ handler: @escaping @MainActor (Int, SessionApprovalRow.Choice, SessionApprovalRow.AnswerSource) -> Void)
        -> @MainActor (Int, SessionApprovalRow.Choice) -> Void {
        { handler($0, $1, .statusMenu) }
    }

    // MARK: The question window (ofs-gft)

    /// Opens the question window for `content`, or brings its open window forward (`PersonWindowCoordinator.showQuestion`).
    /// Only a person's choice in the menu gets here. Before `start()` it does nothing.
    func showQuestion(_ content: QuestionWindowContent) {
        personWindows?.showQuestion(content)
    }

    /// The question window's answers go to the app's approvals as the question window's (`AnswerSource.questionWindow`),
    /// inside the window's person span; an open menu follows the answer as its own (`menuFollowsWindowAnswer`), and the
    /// icon and the rows follow at once. Show Session is the menu row's reveal.
    func questionWindowActions() -> QuestionWindowActions {
        QuestionWindowActions(
            answer: { [weak self] id, choice in
                guard let self, let approvalHandler = self.approvalHandler else { return }
                approvalHandler(id, choice, .questionWindow)
                self.menuFollowsWindowAnswer(id, choice)
                self.refreshStatusIcon()
            },
            showSession: { [weak self] claudeSessionID in self?.revealHandler?(claudeSessionID) })
    }

    /// How an open menu follows an answer given in a question window: the status item's menu takes it as its own answer
    /// (the card flows to the next one, the header's count drops). The tests put a menu of their own here.
    lazy var menuFollowsWindowAnswer: @MainActor (Int, SessionApprovalRow.Choice) -> Void = { [weak self] id, choice in
        self?.statusItem?.answeredInWindow(id, choice: choice)
    }

    /// Tells the shell what choosing Carry Over or Not Now for an offer of a moved folder's saved logins does (ofs-bkw,
    /// ofs-507): the app's answer, with the offer and the choice. Only the person's choice calls it, on the offer's
    /// notification (`answerLoginOffer`, inside a person span of its own) or in Settings' Profiles pane (inside the Settings
    /// window's span); the span ends when the handler returns, so work the handler starts for later runs outside it.
    public func setLoginOfferHandler(_ handler: @escaping @MainActor (SessionLoginOfferRow, SessionLoginOfferRow.Choice) -> Void) {
        loginOfferHandler = handler
    }

    /// Answers an offer for the person's Carry Over or Not Now on its notification (ofs-507), inside the person's span as a
    /// press in Settings is; nothing is opened or brought forward. False before `start()` or without a handler.
    func answerLoginOffer(_ offer: SessionLoginOfferRow, _ choice: SessionLoginOfferRow.Choice) -> Bool {
        guard let loginOfferHandler, let personWindows else { return false }
        let end = personWindows.beginPersonAction()
        loginOfferHandler(offer, choice)
        end()
        return true
    }

    /// Opens Settings at the Profiles pane with `offer`'s row selected, for the person's Open Settings on its notification
    /// (ofs-507). Settings never opens at an offer by itself.
    func showSettings(atLoginOffer offer: SessionLoginOfferRow) {
        personWindows?.showSettings(pane: .profiles, loginOffer: offer)
    }

    /// Shows a session's page in its reveal window (`PersonWindowCoordinator.showReveal`), or brings the open one forward.
    /// Before `start()` it does nothing.
    public func showReveal(_ request: RevealRequest) {
        personWindows?.showReveal(request)
    }

    /// Brings the session's open reveal window forward; false when it has none.
    @discardableResult
    public func bringRevealForward(_ claudeSessionID: String) -> Bool {
        personWindows?.bringRevealForward(claudeSessionID) ?? false
    }

    /// Takes the session's reveal window down without its close handler (the app hid the session itself); false when it
    /// has none.
    @discardableResult
    public func closeReveal(_ claudeSessionID: String) -> Bool {
        personWindows?.closeReveal(claudeSessionID) ?? false
    }

    /// Tells the shell how to read and change the pause of every session (ofs-ml8.13): the menu's pause item follows it
    /// once a second, with the icon, and at once after the person changes it.
    public func setPauseSwitch(_ pause: PauseSwitch) {
        pauseSwitch = pause
        refreshStatusIcon()
    }

    /// The person's Pause Agents (true) or Resume Agents (false), from the status menu or the reopen fallback
    /// window's copy of it. The icon and the menu show the result at once. Without a pause switch it does nothing.
    public func setAllSessionsPaused(_ paused: Bool) {
        guard let pauseSwitch else { return }
        pauseSwitch.setPaused(paused)
        refreshStatusIcon()
    }

    // MARK: Notifications (ofs-ml8.5)

    /// Gives the notifier the system's notification center. Only the app itself calls it, at launch: the permission is read
    /// then, never asked; it is asked when the first wait on the person begins.
    public func startNotifications(_ poster: any NotificationPosting) {
        notifications.attach(poster)
    }

    /// Tells the shell where the waits on the person come from; the notifier follows them at every refresh, once a second
    /// and at once on a change.
    public func setPersonWaits(_ waits: @escaping @MainActor () -> [PersonWait]) {
        personWaits = waits
        refreshStatusIcon()
    }

    /// Opens the menu at a session, for a click on its notification: the session's rows come first, then the person's span
    /// opens and the menu opens as a reopen opens it (or the fallback window when the icon is hidden). With
    /// `highlightingApproval`, that question's Allow for This Session item (Allow Once for a question without it) is
    /// highlighted once the menu tracks, through the private NSMenu highlighting (ofs-4hx); without it, or in the fallback
    /// window, the rows' order is all. With `rehearsal` (the dev hook's simulated click) the same is decided without opening
    /// anything or holding the person's span, and the rows go back to their order at once. Nil before `start()`.
    ///
    /// The answer's `highlightResult` says what became of the highlight, as the status menu reports it once the highlight
    /// held until the pointer's first real move or did not (ofs-g0q): known when the menu reported during this call,
    /// otherwise pending until it does (then `PersonWaitNotifier.highlightResolved`).
    ///
    /// The clicked question is the menu's card (ofs-l9d) while the focus holds. A click on a handoff's notification (no
    /// question) makes the session's handoff the card, and its Show Session is highlighted.
    @discardableResult
    public func openMenu(atSession claudeSessionID: String?, highlightingApproval approvalID: Int? = nil, rehearsal: Bool = false)
        -> MenuAtSession? {
        guard let personWindows else { return nil }
        menuFocusSession = claudeSessionID
        menuFocusApproval = approvalID
        refreshStatusIcon()
        let rows = statusItem?.shownSessionRows ?? StatusMenuLayout(rows: sessionRows(), focus: menuFocus).allRows
        let (choice, target, showSession) = Self.notificationHighlight(in: rows, session: claudeSessionID, approvalID: approvalID)
        highlightWatch.begin(rehearsal ? nil : target)
        let (response, personSpan) = personWindows.openMenuForNotification(rehearsal: rehearsal, highlighting: target)
        if rehearsal { clearMenuFocus() }
        let route: MenuAtSession.HighlightRoute? = target.map { _ in
            response == .statusMenu && MenuHighlight.isUsable() ? .menuHighlight : .rowsFirst
        }
        let result = highlightWatch.finish(attempted: route == .menuHighlight)
        return MenuAtSession(response: response.rawValue, personSpan: personSpan, firstRowSession: rows.first?.claudeSessionID,
                             highlightChoice: choice, highlightRoute: route, highlightResult: result, highlightShowSession: showSession)
    }

    /// The item a click on a notification highlights in the menu whose rows are `rows`: question `approvalID`'s Allow for
    /// This Session (Allow Once for a question without it), or, for a click with no question on a session with a handoff,
    /// the handoff card's Show Session (`showSession` true). Nil `target` when the rows hold neither.
    static func notificationHighlight(in rows: [SessionMenuRow], session claudeSessionID: String?, approvalID: Int?)
        -> (choice: SessionApprovalRow.Choice?, target: NSUserInterfaceItemIdentifier?, showSession: Bool) {
        let choice = approvalID.flatMap { SessionMenuItems.highlightChoice(in: rows, approvalID: $0) }
        let target = approvalID.flatMap { id in choice.map { SessionMenuItems.approvalChoiceIdentifier(approvalID: id, choice: $0) } }
        if approvalID == nil, let claudeSessionID,
           rows.contains(where: { $0.claudeSessionID == claudeSessionID && $0.handoff != nil }) {
            return (choice, SessionMenuItems.handoffShowIdentifier(claudeSessionID: claudeSessionID), true)
        }
        return (choice, target, false)
    }

    /// What a notification's click brought to the front of the menu, nil when nothing did.
    private var menuFocus: StatusMenuFocus? {
        menuFocusSession == nil && menuFocusApproval == nil ? nil
            : StatusMenuFocus(claudeSessionID: menuFocusSession, approvalID: menuFocusApproval)
    }

    /// The status item tried the highlight a click asked for (ofs-4hx): a click already recorded as pending is settled.
    private func highlightReported(_ identifier: NSUserInterfaceItemIdentifier, applied: Bool) {
        guard let outcome = highlightWatch.report(identifier, applied: applied) else { return }
        notifications.highlightResolved(applied: outcome)
    }

    /// Answers question `approvalID` with `choice` for the person's choice on its notification (ofs-ab4): the menu's own
    /// answer (the handler `setApprovalHandler` set, told the answer came from a notification), run inside the person's
    /// span (`PersonWindowCoordinator.beginPersonAction`) as a press in the menu is. Nothing is opened, brought forward or
    /// activated, and a question that no longer waits, or does not offer the answer, is left alone. With `rehearsal` (the
    /// dev hook) the same is decided and nothing is answered. Before `start()` nothing is answered.
    public func answerFromNotification(_ approvalID: Int, with choice: SessionApprovalRow.Choice, rehearsal: Bool = false)
        -> NotificationAnswerOutcome {
        var beginPersonAction: (@MainActor () -> @MainActor () -> Void)?
        if let personWindows {
            beginPersonAction = { personWindows.beginPersonAction() }
        }
        let counters = counters
        return Self.answer(approvalID, with: choice, rehearsal: rehearsal, rows: sessionRows(), handler: approvalHandler,
                           beginPersonAction: beginPersonAction, isPersonSpanOpen: { counters.scopes.isOpen(.humanReveal) })
    }

    /// `answerFromNotification` over its parts: the rows now (whether the question still waits and offers `choice`), the
    /// menu's answer (given `.notification` as the answer's source), and the person's span.
    static func answer(_ approvalID: Int, with choice: SessionApprovalRow.Choice, rehearsal: Bool, rows: [SessionMenuRow],
                       handler: (@MainActor (Int, SessionApprovalRow.Choice, SessionApprovalRow.AnswerSource) -> Void)?,
                       beginPersonAction: (@MainActor () -> @MainActor () -> Void)?,
                       isPersonSpanOpen: @MainActor () -> Bool) -> NotificationAnswerOutcome {
        let isPending = rows.contains { row in row.approvals.contains { $0.id == approvalID && $0.choices.contains(choice) } }
        guard isPending, let handler else { return NotificationAnswerOutcome(isPending: isPending, answered: false, personSpan: false) }
        if rehearsal { return NotificationAnswerOutcome(isPending: true, answered: false, personSpan: true) }
        guard let beginPersonAction else { return NotificationAnswerOutcome(isPending: true, answered: false, personSpan: false) }
        let end = beginPersonAction()
        let personSpan = isPersonSpanOpen()
        handler(approvalID, choice, .notification)
        end()
        return NotificationAnswerOutcome(isPending: true, answered: true, personSpan: personSpan)
    }

    /// `rows` with the rows of `focus` first, the rest in their order.
    nonisolated static func ordered(_ rows: [SessionMenuRow], focus: String?) -> [SessionMenuRow] {
        guard let focus else { return rows }
        return rows.filter { $0.claudeSessionID == focus } + rows.filter { $0.claudeSessionID != focus }
    }

    private func clearMenuFocus() {
        guard menuFocusSession != nil || menuFocusApproval != nil else { return }
        menuFocusSession = nil
        menuFocusApproval = nil
        refreshStatusIcon()
    }

    /// Whether the person is looking at the menu's items now: the fallback window is open, or the status menu is open and
    /// shows the current rows. The open status menu holds its items still (ofs-l9d), so a wait that begins while it is open
    /// is not in it, and its notification is posted.
    private var isMenuShowing: Bool {
        (statusItem?.isMenuShowingCurrentRows ?? false) || personWindows?.fallbackWindow != nil
    }

    /// Tells the shell where the quit warning reads the sessions from, attached and detached (it counts the attached).
    public func setQuitWarningSessions(_ sessions: @escaping @MainActor () -> [QuitWarningSession]) {
        quitSessions = sessions
    }

    /// Keeps the launch report's rows for Settings' Advanced pane (until ofs-ml8.19 the status menu's Capabilities
    /// submenu), and its unavailable features for the icon.
    public func showCapabilities(_ report: CapabilityReport) {
        capabilityRows = CapabilityMenuRow.rows(for: report.features)
        capabilityProblems = report.features.filter { $0.state == .unavailable }.map { "capability \($0.identifier) is unavailable" }
        refreshStatusIcon()
    }

    /// Tells the shell where the registry's facts come from; the icon follows them once a second
    /// and whenever `refreshStatusIcon()` runs.
    public func setIconInputs(_ inputs: @escaping @MainActor () -> StatusIconInputs) {
        iconInputs = inputs
        refreshStatusIcon()
    }

    /// Tells the shell where the session list comes from; the menu follows it once a second,
    /// together with the icon.
    public func setSessionRows(_ rows: @escaping @MainActor () -> [SessionMenuRow]) {
        sessionRows = rows
        refreshStatusIcon()
    }

    /// Forces one icon state, or `nil` to follow the registry again. For the e2e harness, which
    /// cannot make the real conditions on demand (a dev-signed build only; the caller checks).
    public func overrideIconState(_ state: StatusIconState?) {
        iconOverride = state
        refreshStatusIcon()
    }

    // MARK: The status item's dev switch (ofs-wfs)

    /// Makes a reopen count the icon as hidden (`.hidden`), so it shows the fallback window, or follows the app's own
    /// reading again (`.auto`). For the dev hook `offstage-mcp --dev-status-item` only, in Apple Development builds (the
    /// caller checks); nothing else calls it. In memory only: it changes no setting, and the icon itself stays in the menu
    /// bar. Each change is logged in the `host` category. Returns whether it changed.
    @discardableResult
    public func setStatusItemDevSwitch(_ mode: StatusItemDevSwitch.Mode) -> Bool {
        statusItemDevSwitch.set(mode, real: statusItem?.presence())
    }

    /// The dev switch's mode now.
    public var statusItemDevSwitchMode: StatusItemDevSwitch.Mode { statusItemDevSwitch.mode }

    /// The icon's presence as a reopen goes by it (through the dev switch) and as the app itself reads it; both nil
    /// without a status item.
    public func statusItemPresences() -> (effective: StatusItemPresence?, real: StatusItemPresence?) {
        let real = statusItem?.presence()
        return (statusItemDevSwitch.applied(to: real), real)
    }

    /// The session rows the status menu holds now, for `status --json`; nil without a status item.
    /// Reading them never opens or draws the menu.
    public func shownSessionRows() -> [SessionMenuRow]? {
        statusItem?.shownSessionRows
    }

    /// How the status menu's card is drawn now (ofs-l9d), for `status --json`; nil without a status item.
    public func statusMenuDrawing() -> MenuCardDrawing? {
        statusItem?.menuDrawing
    }

    /// How many sessions wait on a decision as the status menu's Waiting for You header says, and what the person's last
    /// answer in the menu did to it (ofs-ly1), for `status --json`; nil without a status item.
    public func statusMenuFlow() -> (waitingSessions: Int, lastSwap: StatusMenuSwap?)? {
        statusItem.map { ($0.menuWaitingSessions, $0.lastMenuSwap) }
    }

    /// The icon state and why, as the registry and the capability report say now.
    public func iconAssessment() -> StatusIconAssessment {
        // The clipboard and DOM paste gates' problems are read live: either backstop can act at any time (ofs-vhe.32,
        // ofs-vhe.34).
        let assessed = StatusIconAssessment.assess(iconInputs(),
                                                   problems: capabilityProblems + PasteboardGate.problems + DOMPasteGate.problems)
        guard let iconOverride else { return assessed }
        return StatusIconAssessment(state: iconOverride, reasons: iconOverride == .pausedOrError ? ["forced by the dev hook"] : [])
    }

    /// The accessibility description the status button carries now; the state's own when there is no status item.
    public func iconDescription() -> String {
        statusItem?.facts().iconDescription ?? iconAssessment().state.accessibilityDescription
    }

    /// The state the status button shows now (acting during the acting hold, ofs-ml8.23) and what the beam shows
    /// (`StatusBeamAnimator.Style`); nil without a status item.
    public func statusIconShown() -> (state: StatusIconState?, beam: StatusBeamAnimator.Style)? {
        statusItem.map { ($0.shownIconState, $0.beamStyle) }
    }

    /// Derives the icon state and shows it. A state the dev hook forces skips the acting hold.
    public func refreshStatusIcon() {
        statusItem?.show(iconAssessment().state, immediately: iconOverride != nil)
        statusItem?.showPaused(pauseSwitch?.isPaused() ?? false)
        let rows = sessionRows()
        statusItem?.showSessions(Self.ordered(rows, focus: menuFocusSession), focus: menuFocus)
        personWindows?.refresh(sessionRows: rows)
        notifications.update(personWaits(), isMenuShowing: isMenuShowing)
    }

    /// Stops the counters, saves them to the state folder and takes the status item down.
    public func stop() {
        iconTimer?.cancel()
        iconTimer = nil
        notifications.stop()
        counters.stop()
        saveCounters()
        statusItem?.remove()
        statusItem = nil
    }

    /// Everything the shell can say about itself, for `Offstage --shell-report`.
    public func report() -> ShellReport {
        ShellReport(
            activationPolicy: NSApp.activationPolicy().description,
            counters: counters.snapshot(),
            stateDirectory: ShellReport.StateFacts(
                path: stateDirectory.root.path, repaired: stateRepairs.repaired,
                skipped: stateRepairs.skipped, problem: stateProblem),
            statusItem: statusItem?.facts(),
            settings: ShellReport.SettingsFacts(
                detachedKeepSeconds: Int(settings.detachedKeepSeconds), problem: settings.problem,
                capabilityTitles: capabilityRows.map(\.title)))
    }

    private func startIconTimer() {
        let timer = DispatchSource.makeTimerSource(queue: .main)
        timer.schedule(deadline: .now() + Self.iconRefreshInterval, repeating: Self.iconRefreshInterval, leeway: .milliseconds(250))
        timer.setEventHandler { [weak self] in
            MainActor.assumeIsolated { self?.refreshStatusIcon() }
        }
        timer.activate()
        iconTimer = timer
    }

    /// Makes the root private on the launch path, then runs the app's maintenance and checks every mode below it on a
    /// background queue (`StateDirectory.prepareRoot()`, `checkStateFolder`): the tree grows with every spilled read, and
    /// walking it held the launch up. The report's repairs fill in when the walk ends; a walk that fails marks the
    /// folder unusable from then on.
    private func prepareStateDirectory() {
        do {
            stateRepairs = try stateDirectory.prepareRoot()
            HostLog.host.info("state folder ready, \(self.stateRepairs.repaired.count, privacy: .public) modes repaired at the root")
            logRepairs(stateRepairs.repaired)
        } catch {
            stateProblem = String(describing: error)
            HostLog.host.error("state folder unusable: \(error.description, privacy: .private)")
            return
        }
        let directory = stateDirectory
        let rootRepairs = stateRepairs.repaired
        let maintenance = stateMaintenance
        DispatchQueue.global(qos: .utility).async { [weak self] in
            let (outcome, milliseconds) = Self.checkStateFolder(directory, after: maintenance)
            DispatchQueue.main.async {
                MainActor.assumeIsolated { self?.finishStateRepair(outcome, rootRepairs: rootRepairs, milliseconds: milliseconds) }
            }
        }
    }

    /// The state folder's launch check, off the launch path: each piece of maintenance in turn, then the walk of every
    /// mode, so the walk visits only what the maintenance kept. Returns the walk's outcome and how long the walk alone
    /// took, in milliseconds.
    nonisolated static func checkStateFolder(
        _ directory: StateDirectory, after maintenance: [@Sendable () -> Void]
    ) -> (Result<StateDirectory.RepairReport, StateDirectory.Failure>, Double) {
        for work in maintenance { work() }
        let started = ContinuousClock.now
        let outcome = Result { () throws(StateDirectory.Failure) in try directory.repairPermissions() }
        return (outcome, (ContinuousClock.now - started) / .milliseconds(1))
    }

    private func finishStateRepair(
        _ outcome: Result<StateDirectory.RepairReport, StateDirectory.Failure>, rootRepairs: [StateDirectory.Repair],
        milliseconds: Double
    ) {
        switch outcome {
        case .success(let report):
            stateRepairs = StateDirectory.RepairReport(repaired: rootRepairs + report.repaired, skipped: report.skipped)
            HostLog.host.info(
                "state folder modes checked in \(Int(milliseconds.rounded()), privacy: .public) ms, \(report.repaired.count, privacy: .public) repaired")
            logRepairs(report.repaired)
        case .failure(let error):
            stateProblem = String(describing: error)
            HostLog.host.error("state folder unusable: \(error.description, privacy: .private)")
        }
    }

    private func logRepairs(_ repairs: [StateDirectory.Repair]) {
        for repair in repairs {
            HostLog.host.notice("repaired \(repair.path, privacy: .private): \(repair.was, privacy: .public) to \(repair.now, privacy: .public)")
        }
    }

    private func saveCounters() {
        guard stateProblem == nil else { return }
        do {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            try stateDirectory.write(try encoder.encode(counters.snapshot()), named: Self.lastRunCountersFileName)
        } catch {
            HostLog.host.error("cannot save counters: \(String(describing: error), privacy: .private)")
        }
    }
}

extension NSApplication.ActivationPolicy {
    fileprivate var description: String {
        switch self {
        case .regular: "regular"
        case .accessory: "accessory"
        case .prohibited: "prohibited"
        @unknown default: "unknown"
        }
    }
}
