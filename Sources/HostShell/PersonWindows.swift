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

/// Everything `PersonWindowCoordinator` does to the screen goes through here. The app's presenter
/// (`AppKitPersonPresenter`) opens the real menu and orders the real windows in; tests use a stand-in that records the
/// calls and shows nothing.
@MainActor
public protocol PersonWindowPresenting: AnyObject {
    /// Opens the status item's menu. Calls `opened(true)` when it begins tracking and later `closed()` when it ends,
    /// or `opened(false)`, and nothing after, when it has not begun within `deadline`.
    func openStatusMenu(deadline: Duration, opened: @escaping @MainActor (Bool) -> Void, closed: @escaping @MainActor () -> Void)
    /// Activates the app and puts `window` in front of the person, centred.
    func present(_ window: NSWindow)
    /// Brings a window that is already open forward again.
    func bringForward(_ window: NSWindow)
    /// Gives activation back to the app the person was using, if Offstage is active.
    func yieldActivation()
    /// Runs `body` on the main actor after `delay`.
    func schedule(after delay: Duration, _ body: @escaping @MainActor () -> Void)
}

/// Shows what a person asks to see and nothing else (ofs-ml8.18): the status menu or the fallback window on a reopen,
/// the first run on the first launch a person started, and the Settings window when the person chooses Settings… or
/// presses ⌘, in one of these windows (ofs-ml8.19).
///
/// **Attribution.** Each of these is person-initiated, so it may activate the app and come forward, and the counters
/// must file it as attributed, never as a steal. The coordinator holds one person-initiated span
/// (`HostCounters.enterPersonSpan()`, the `.humanReveal` scope) from the person's action until the last thing it led to
/// is gone: the menu closed, every window closed. Every window it shows is marked first
/// (`HostCounters.attributePersonWindow(_:)`). When the last one goes it gives activation back (`yieldActivation`) and
/// closes the span `leaveGrace` later, so the resign that follows is the person's too. A launchd launch never reaches
/// any of this: the app calls `prepareFirstRun` with `.agent` and the decision is skip, and no reopen is sent.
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
    private let firstRunStore: FirstRunStore
    private let iconRenderer: StatusIconRenderer?
    private let log: @MainActor (String) -> Void
    /// What the Settings window reads and changes; nil until `HostShell` provides it.
    var settingsSource: SettingsWindowSource?

    private var fallback: FallbackMenuWindowController?
    private var firstRun: FirstRunWindowController?
    private var settings: SettingsWindowController?
    private var isFirstRunPending = false
    /// A person's launch that is not the first run: after the launch checks it is answered as a reopen.
    private var isLaunchReopenPending = false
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

    public init(
        counters: HostCounters, presenter: any PersonWindowPresenting, statusMenu: StatusMenuAccess,
        firstRunStore: FirstRunStore, iconRenderer: StatusIconRenderer?, settings: SettingsWindowSource? = nil,
        log: @escaping @MainActor (String) -> Void = { _ in }
    ) {
        self.counters = counters
        self.presenter = presenter
        self.statusMenu = statusMenu
        self.firstRunStore = firstRunStore
        self.iconRenderer = iconRenderer
        self.settingsSource = settings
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

    // MARK: Reopen

    /// Answers a reopen: the first run if a person has never seen it (the helper usually starts the app through launchd
    /// before the person opens it, so their first open is a reopen), else the menu when the icon is shown, the fallback
    /// window when it is not (or when the menu does not open in time), or the open window brought forward.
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
        let response = ReopenResponse.decide(presence: statusMenu.presence(), hasOpenPersonWindow: fallback != nil || firstRun != nil)
        switch response {
        case .bringForward:
            log("reopen: bringing the open window forward")
            for window in [firstRun?.window, fallback?.window].compactMap({ $0 }) { presenter.bringForward(window) }
            release()
        case .statusMenu:
            log("reopen: opening the status menu")
            isMenuInProgress = true
            menuAttempt += 1
            let attempt = menuAttempt
            presenter.openStatusMenu(deadline: Self.menuDeadline, opened: { [weak self] didOpen in
                guard let self else { return }
                guard !didOpen else {
                    self.presenter.schedule(after: Self.menuHoldLimit) { [weak self] in
                        guard let self, self.endMenuAttempt(attempt) else { return }
                        self.log("reopen: the menu did not report closing within \(Self.menuHoldLimit); letting it go")
                    }
                    return
                }
                guard self.isMenuInProgress, attempt == self.menuAttempt else { return }
                self.log("reopen: the menu did not open within \(Self.menuDeadline); showing the fallback window")
                self.showFallbackWindow()
                self.endMenuAttempt(attempt)
            }, closed: { [weak self] in
                self?.endMenuAttempt(attempt)
            })
        case .fallbackWindow(let reasons):
            log("reopen: the icon is not in the menu bar (\(reasons.joined(separator: "; "))); showing the fallback window")
            showFallbackWindow()
            release()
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

    /// Keeps the fallback window's items in step with the menu (the shell's once-a-second refresh).
    public func refresh() {
        fallback?.update(menu: statusMenu.menu())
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

    // MARK: Settings

    /// Opens the Settings window, or brings the open one forward (ofs-ml8.19). Only a person gets here: Settings… in the
    /// status menu or the fallback window, or ⌘, in a window of Offstage's while it is the key window. The window is
    /// attributed and holds the person-initiated span like the others; closing it gives activation back.
    public func showSettings() {
        if let settings {
            log("settings: bringing the open window forward")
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

    // MARK: First run

    /// Decides whether this launch shows the first run, from who started it and the stored record. On `.show` it
    /// writes the `shown` record at once (if that fails, the first run is skipped: it could not be kept to once) and
    /// opens the person-initiated span, so the activation macOS gives a launch from Finder is attributed. The window
    /// itself comes with `presentPendingFirstRun()`, after the launch checks.
    @discardableResult
    public func prepareFirstRun(origin: LaunchOrigin, stateProblem: String? = nil) -> FirstRunDecision {
        self.stateProblem = stateProblem
        let decision = beginFirstRun(origin: origin, stored: storedFirstRun())
        if decision != .show { prepareLaunchReopen(origin: origin) }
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
        }
    }
}

/// The app's presenter: the real status menu, real windows, the real activation.
@MainActor
final class AppKitPersonPresenter: PersonWindowPresenting {
    private let statusItem: () -> StatusItemController?

    init(statusItem: @escaping () -> StatusItemController?) {
        self.statusItem = statusItem
    }

    func openStatusMenu(deadline: Duration, opened: @escaping @MainActor (Bool) -> Void, closed: @escaping @MainActor () -> Void) {
        guard let statusItem = statusItem() else {
            opened(false)
            return
        }
        statusItem.openMenu(deadline: deadline, opened: opened, closed: closed)
    }

    func present(_ window: NSWindow) {
        NSApp.activate()
        window.center()
        window.makeKeyAndOrderFront(nil)
    }

    func bringForward(_ window: NSWindow) {
        NSApp.activate()
        window.makeKeyAndOrderFront(nil)
    }

    func yieldActivation() {
        if NSApp.isActive { NSApp.deactivate() }
    }

    func schedule(after delay: Duration, _ body: @escaping @MainActor () -> Void) {
        DispatchQueue.main.asyncAfter(deadline: .now() + delay.timeInterval) {
            MainActor.assumeIsolated { body() }
        }
    }
}
