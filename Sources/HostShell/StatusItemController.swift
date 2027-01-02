import AppKit
import SPIGuard

/// The menubar status item: the spotlight glyph, and a menu of the session list, Pause Agents and the Settings…
/// and Quit buttons.
///
/// The glyph shows one of the five `StatusIconState`s. The menu is a `StatusMenu`: the session list sits at the top,
/// above the icon row, and is replaced whenever the rows change (`showSessions`). `presence()` says whether the icon
/// is in the menu bar as far as the app can tell, and `openMenu` opens the menu from code for a reopen (ofs-ml8.18).
@MainActor
public final class StatusItemController {
    /// What the item looks like right now, for the shell report and the tests.
    public struct Facts: Sendable, Equatable, Codable {
        public let isVisible: Bool
        /// "spotlight" when the glyph loaded, "text" when the item falls back to its name.
        public let glyph: String
        public let glyphIsTemplate: Bool
        /// True when the item's window is visible, on a screen and at the status bar level.
        public let isInMenubar: Bool
        /// Titles of the top-level menu items; separators appear as "-".
        public let menuTitles: [String]
        /// Titles of the session rows, in order; "No sessions" when the list is empty.
        public let sessionTitles: [String]
        /// The icon state now showing, as `StatusIconState.rawValue`: acting during the acting hold (ofs-ml8.23).
        public let iconState: String
        /// Whether the acting hold keeps acting on the button after the last call ended.
        public let iconHeld: Bool
        /// What the beam shows now, as `StatusBeamAnimator.Style.rawValue`: none, layers, frames or still.
        public let beam: String
        /// Whether the button dims the icon.
        public let iconAppearsDisabled: Bool
        /// The accessibility description the button carries now (what VoiceOver reads).
        public let iconDescription: String
        /// Whether the icon is in the menu bar as far as the app can tell (ofs-ml8.18).
        public let presence: StatusItemPresence
        /// How the menu's card is drawn now, as `MenuCardDrawing.rawValue`: cards or plain (ofs-l9d).
        public let menuDrawing: String
        /// How many sessions wait on a decision, as the menu's Waiting for You header says (ofs-ly1).
        public let menuWaitingSessions: Int
    }

    private static let fallbackTitle = "Offstage"
    nonisolated static let autosaveName = "offstage.status-item"

    private let statusItem: NSStatusItem
    private let statusMenu: StatusMenu
    private let glyph: NSImage?
    private let renderer: StatusIconRenderer?
    private let defaultsLookup: (String) -> Any?
    private let menuTracker = MenuOpenTracker()
    /// Keeps a notification's highlight on its item until the pointer moves (ofs-g0q).
    private var holder: MenuHighlightHolder!
    /// Samples the pointer while the menu tracks, for the hold and the card's click guard: a timer in the common modes.
    private var trackingTimer: Timer?
    /// How often the pointer is sampled while the menu is open and the hold or the click guard still needs it.
    static let trackingInterval: TimeInterval = 0.05
    /// Puts each state on the button, with the acting hold and the beam's wave (ofs-ml8.23). The shell refreshes once a
    /// second, and setting the button's image and label each time cost about 2% of a core at idle on macOS 27.3.1 (the
    /// status item is drawn out of process), so an unchanged state leaves the button alone.
    private var presenter: StatusIconPresenter?
    private var motionObserver: NSObjectProtocol?

    /// Puts the item in the menubar. `glyph` nil falls back to the app's name as text, so the item
    /// is never invisible. `renderer` nil leaves the plain glyph for every state. `defaultsLookup` reads the app's own
    /// defaults, for `presence()` and the beam's drawing (`BeamDrawing.defaultsKey`).
    public init(
        glyph: NSImage? = StatusGlyph.load(), renderer: StatusIconRenderer? = StatusIconRenderer.bundled(),
        defaultsLookup: @escaping (String) -> Any? = { UserDefaults.standard.object(forKey: $0) },
        voiceOver: any VoiceOverMonitoring = SystemVoiceOverMonitor(),
        assistiveTechnology: any AssistiveTechnologyMonitoring = SystemAssistiveTechnologyMonitor(),
        reducesMotion: @escaping () -> Bool = { NSWorkspace.shared.accessibilityDisplayShouldReduceMotion },
        beamScheduler: any BeamScheduling = RunLoopBeamScheduler()
    ) {
        self.glyph = glyph
        self.renderer = renderer
        self.defaultsLookup = defaultsLookup
        let statusMenu = StatusMenu(voiceOver: voiceOver, assistiveTechnology: assistiveTechnology, defaultsLookup: defaultsLookup,
                                    announce: StatusMenu.postAnnouncement, reducesMotion: reducesMotion)
        self.statusMenu = statusMenu
        statusItem = NSStatusBar.system.statusItem(withLength: glyph == nil ? NSStatusItem.variableLength : NSStatusItem.squareLength)
        statusItem.autosaveName = Self.autosaveName
        configureButton()
        configurePresenter(reducesMotion: reducesMotion, scheduler: beamScheduler)
        holder = MenuHighlightHolder(
            highlight: { [weak self] identifier in
                guard let self else { return false }
                return statusMenu.highlightItem(identifier, using: self.highlighter)
            },
            highlighted: { statusMenu.highlightedIdentifier }, pointer: { NSEvent.mouseLocation },
            report: { [weak self] identifier, held in self?.holdEnded(identifier, held: held) })
        menuTracker.onWillOpen = { [weak self] in
            self?.statusMenu.menuWillOpen()
            self?.startTracking()
        }
        menuTracker.onDidClose = { [weak self] in
            self?.holder.menuClosed()
            self?.statusMenu.menuDidClose()
            self?.stopTracking()
        }
        // AppKit is about to move the highlight: the answer gate hears which item (ofs-ly1); look again on the next turn, once
        // it has moved.
        menuTracker.onWillHighlight = { [weak self] item in
            self?.statusMenu.itemWillHighlight(item)
            RunLoop.main.perform(inModes: [.common]) { MainActor.assumeIsolated { self?.trackingTick() } }
        }
        // The person's answer swapped the card (ofs-ly1): a notification's highlight hold ends there, reporting whether it
        // held until then, and the pointer is sampled again for the re-armed guard.
        statusMenu.onSwap = { [weak self] in
            self?.holder.menuClosed()
            self?.startTracking()
        }
        statusMenu.onReopenAfterAnswer = { [weak self] reported in
            guard let self else { return reported(false) }
            self.reopenAfterAnswer(reported)
        }
        menuTracker.follow(statusMenu.menu)
        statusItem.menu = statusMenu.menu
        show(.noSessions)
    }

    /// Switches the button's icon to `state`, after the acting hold when it follows acting. Without the bundled glyphs
    /// the plain glyph stays and only the accessibility label changes.
    ///
    /// - Parameter immediately: Skip the acting hold (a state the dev hook forces).
    public func show(_ state: StatusIconState, immediately: Bool = false) {
        presenter?.show(state, immediately: immediately)
    }

    /// Makes the presenter and follows Reduce Motion and the menu's opening and closing (which highlight the button).
    private func configurePresenter(reducesMotion: @escaping () -> Bool, scheduler: any BeamScheduling) {
        guard let button = statusItem.button else { return }
        let presenter = StatusIconPresenter(
            button: button, renderer: renderer, drawing: BeamDrawing.chosen(by: defaultsLookup),
            setAppearsDisabled: { [weak button] in button?.appearsDisabled = $0 },
            reducesMotion: reducesMotion, scheduler: scheduler)
        self.presenter = presenter
        menuTracker.onOpenChanged = { [weak presenter] in
            presenter?.highlightMayHaveChanged()
            // The button's highlight may change just after the menu's notification; look again on the next turn.
            DispatchQueue.main.async { [weak presenter] in MainActor.assumeIsolated { presenter?.highlightMayHaveChanged() } }
        }
        guard renderer != nil else { return }
        motionObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.accessibilityDisplayOptionsDidChangeNotification, object: nil, queue: .main
        ) { [weak presenter] _ in
            MainActor.assumeIsolated { presenter?.motionSettingChanged() }
        }
    }

    /// What the beam shows now (`StatusBeamAnimator.Style`), for the shell report, `status` and the tests.
    public var beamStyle: StatusBeamAnimator.Style { presenter?.beam?.style ?? .none }

    /// The state the button shows now, acting during the acting hold; nil before the first `show`.
    public var shownIconState: StatusIconState? { presenter?.shownState }

    /// Whether the acting hold is running.
    public var isIconHeld: Bool { presenter?.isHolding ?? false }

    /// The session rows the menu holds now, in order; empty before the first `showSessions`.
    public var shownSessionRows: [SessionMenuRow] { statusMenu.shownSessionRows }

    /// The menu the item shows, for the reopen fallback window's items.
    public var menu: NSMenu { statusMenu.menu }

    /// Replaces the session part of the menu, with `focus` (a notification's click) as its card. Rows equal to the ones
    /// showing leave the menu alone, so a menu the user has open does not flicker once a second.
    public func showSessions(_ rows: [SessionMenuRow], focus: StatusMenuFocus? = nil) {
        statusMenu.showSessions(rows, focus: focus)
    }

    /// How the menu's card is drawn now (ofs-l9d).
    public var menuDrawing: MenuCardDrawing { statusMenu.shownDrawing }

    /// How many sessions wait on a decision, as the Waiting for You header says (ofs-ly1).
    public var menuWaitingSessions: Int { statusMenu.waitingSessions }

    /// What the person's last answer in the menu did to it (ofs-ly1); nil before the first.
    public var lastMenuSwap: StatusMenuSwap? { statusMenu.lastSwap }

    /// How long the menu has to open again after an answer closed it.
    static let reopenDeadline: Duration = .seconds(2)

    /// An answer AppKit sent after closing the menu (ofs-ly1), or a press the menu held back after AppKit closed it: the
    /// menu opens again at once with the next card, as a click on the icon would open it, and `reported` hears whether it
    /// did. Nothing shows when it does not open in time.
    private func reopenAfterAnswer(_ reported: @escaping @MainActor (Bool) -> Void) {
        guard !menuTracker.isOpen else { return reported(true) }
        HostLog.host.notice("status menu: an answer closed the menu; opening it again with the next card")
        openMenu(deadline: Self.reopenDeadline, opened: { didOpen in
            if !didOpen { HostLog.host.notice("status menu: it did not open again after the answer") }
            reported(didOpen)
        }, closed: {})
    }

    /// How a press on Settings… or Quit opens the person span (`PersonWindowCoordinator.beginPersonAction()`, ofs-87b).
    var beginPersonAction: PersonActionBegin? {
        get { statusMenu.beginPersonAction }
        set { statusMenu.beginPersonAction = newValue }
    }

    /// What choosing Settings… does (`PersonWindowCoordinator.showSettings()`, set by `HostShell`).
    public var onSettings: (@MainActor () -> Void)? {
        get { statusMenu.onSettings }
        set { statusMenu.onSettings = newValue }
    }

    /// What choosing Quit Offstage does (`PersonWindowCoordinator.requestQuit()`, set by `HostShell`).
    public var onQuit: (@MainActor () -> Void)? {
        get { statusMenu.onQuit }
        set { statusMenu.onQuit = newValue }
    }

    /// What choosing Pause Agents or Resume Agents does, with the state the item named (ofs-ml8.13; set by
    /// `HostShell`).
    public var onSetPaused: (@MainActor (Bool) -> Void)? {
        get { statusMenu.onSetPaused }
        set { statusMenu.onSetPaused = newValue }
    }

    /// What choosing a session row does (ofs-ml8.3): show that session to the person.
    public var onRevealSession: (@MainActor (String) -> Void)? {
        get { statusMenu.onRevealSession }
        set { statusMenu.onRevealSession = newValue }
    }

    /// What a session's saved-logins item does (ofs-ml8.9); see `StatusMenu.onSetProfileKeepsSavedLogins`.
    public var onSetProfileKeepsSavedLogins: (@MainActor (SessionProfileLogins, Bool) -> Void)? {
        get { statusMenu.onSetProfileKeepsSavedLogins }
        set { statusMenu.onSetProfileKeepsSavedLogins = newValue }
    }

    /// What a detached session's Keep items do; see `StatusMenu.onKeepSession`.
    public var onKeepSession: (@MainActor (String, SessionKeepChoice) -> Void)? {
        get { statusMenu.onKeepSession }
        set { statusMenu.onKeepSession = newValue }
    }

    /// What a session's End Session item does (ofs-ml8.9); see `StatusMenu.onEndSession`.
    public var onEndSession: (@MainActor (String) -> Void)? {
        get { statusMenu.onEndSession }
        set { statusMenu.onEndSession = newValue }
    }

    /// What a session's Unload Now item does (ofs-3jg.10); see `StatusMenu.onUnloadNow`.
    public var onUnloadNow: (@MainActor (String) -> Void)? {
        get { statusMenu.onUnloadNow }
        set { statusMenu.onUnloadNow = newValue }
    }

    /// What choosing a read-only session's Turn Off Read-Only does (ofs-5uz.32).
    public var onTurnOffReadOnly: (@MainActor (String) -> Void)? {
        get { statusMenu.onTurnOffReadOnly }
        set { statusMenu.onTurnOffReadOnly = newValue }
    }

    /// What choosing an answer under a session's question does (ofs-ml8.8): answer the app's approval.
    public var onAnswerApproval: (@MainActor (Int, SessionApprovalRow.Choice) -> Void)? {
        get { statusMenu.onAnswerApproval }
        set { statusMenu.onAnswerApproval = newValue }
    }

    /// What Show Full Question… and the card's "?" do (ofs-gft): open the question window with what it shows.
    public var onShowQuestion: (@MainActor (QuestionWindowContent) -> Void)? {
        get { statusMenu.onShowQuestion }
        set { statusMenu.onShowQuestion = newValue }
    }

    /// The person answered a question in its question window (ofs-gft): an open menu follows it as its own answer.
    public func answeredInWindow(_ id: Int, choice: SessionApprovalRow.Choice) {
        statusMenu.answeredInWindow(id, choice: choice)
    }

    /// Whether the status menu is open now, however it was opened: a person's click on the icon or a reopen.
    public var isMenuOpen: Bool { menuTracker.isOpen }

    /// Whether the status menu is open and shows the rows it was last given: false while it holds changes back until it
    /// closes (ofs-l9d), so a wait that began while it was open, which it does not show, is not taken as seen.
    public var isMenuShowingCurrentRows: Bool { menuTracker.isOpen && !statusMenu.holdsChanges }

    /// Called when the status menu closes, however it was opened (ofs-y16: a copy a person started steps aside only once
    /// nothing of Offstage's is open).
    public var onMenuClosed: (@MainActor () -> Void)? {
        get { menuTracker.onClosed }
        set { menuTracker.onClosed = newValue }
    }

    /// Shows whether every session is paused on the menu's pause item.
    public func showPaused(_ paused: Bool) {
        statusMenu.showPaused(paused)
    }

    /// Whether the icon is in the menu bar, as far as the app can tell (`StatusItemPresence`).
    public func presence() -> StatusItemPresence {
        StatusItemPresence(
            isVisible: statusItem.isVisible, isInMenubar: isInMenubar,
            systemVisibility: StatusItemPresence.systemVisibility(autosaveName: Self.autosaveName, lookup: defaultsLookup))
    }

    /// Highlights an item of the open menu (ofs-4hx): the private NSMenu highlighting behind its guard
    /// (`MenuHighlight`). False when it could not.
    var highlighter: @MainActor (NSMenuItem, NSMenu) -> Bool = { MenuHighlight.highlight($0, in: $1) }

    /// Told, once for each `openMenu` that asked for a highlight (ofs-4hx, ofs-g0q), whether it held: true when the item
    /// was highlighted and stayed highlighted (put back while AppKit moved it) until the pointer's first real move, the
    /// keys, or the menu's closing; false when the menu did not open, closed first or no longer had the item, the
    /// highlight did not take after one more try, or putting it back did not take.
    var onHighlightResult: (@MainActor (NSUserInterfaceItemIdentifier, Bool) -> Void)?

    /// How long after a highlight that did not take it is tried once more: AppKit can reset a menu's highlight as it
    /// begins following the pointer.
    static let highlightRetryDelay: TimeInterval = 0.1

    /// Opens the menu from code, as a click on the icon does (a reopen, ofs-ml8.18; a click on a notification, ofs-ml8.5).
    /// Calls `opened(true)` when the menu begins tracking and `closed()` when it ends; or `opened(false)`, and nothing
    /// after, when it has not begun by `deadline`: the icon is most likely not in the menu bar, so there is nothing to open
    /// the menu from. With `highlighting`, the item with that identifier is highlighted once the menu tracks (ofs-4hx), as
    /// the arrow keys would, so Return chooses it; without the private highlighting nothing is highlighted.
    public func openMenu(
        deadline: Duration, highlighting: NSUserInterfaceItemIdentifier? = nil, opened: @escaping @MainActor (Bool) -> Void,
        closed: @escaping @MainActor () -> Void
    ) {
        guard let button = statusItem.button else {
            if let highlighting { onHighlightResult?(highlighting, false) }
            opened(false)
            return
        }
        // A notification's click with a highlight: the card draws with its answers kept low, out of reach of a second
        // click (ofs-4hx), when the private highlighting can run.
        if highlighting != nil { statusMenu.startFromNotification() }
        let attempt = MenuOpenAttempt(opened: { [weak self] didOpen in
            if !didOpen { self?.statusMenu.cancelNotificationStart() }
            if let highlighting {
                if didOpen { self?.highlightWhileTracking(highlighting) } else { self?.onHighlightResult?(highlighting, false) }
            }
            opened(didOpen)
        }, closed: closed)
        menuTracker.attempt = attempt
        DispatchQueue.main.asyncAfter(deadline: .now() + deadline.timeInterval) {
            MainActor.assumeIsolated { attempt.expire() }
        }
        button.performClick(nil)
    }

    /// Highlights the item on the menu's next turn of the run loop in its tracking mode (a common mode), once AppKit has
    /// begun tracking: a highlight made as the menu is about to open would be reset when tracking starts. Nothing is
    /// highlighted when the menu has closed meanwhile. Whether it took is checked on the menu's highlighted item; one that
    /// did not is tried once more `highlightRetryDelay` later (a timer in the common modes, which run while the menu
    /// tracks). `onHighlightResult` hears the outcome once.
    private func highlightWhileTracking(_ identifier: NSUserInterfaceItemIdentifier) {
        RunLoop.main.perform(inModes: [.common]) { [weak self] in
            MainActor.assumeIsolated { self?.highlight(identifier, mayRetry: true) }
        }
    }

    private func highlight(_ identifier: NSUserInterfaceItemIdentifier, mayRetry: Bool) {
        guard menuTracker.isOpen else {
            HostLog.host.notice("status menu: closed before the question's allow item was highlighted")
            onHighlightResult?(identifier, false)
            return
        }
        let called = statusMenu.highlightItem(identifier, using: highlighter)
        if called, statusMenu.highlightedIdentifier == identifier {
            HostLog.host.notice("status menu: highlighted the question's allow item for the notification's click; holding it until the pointer moves")
            holder.begin(identifier, origin: statusMenu.pointerGuard.origin ?? NSEvent.mouseLocation)
            startTracking()
        } else if called, mayRetry {
            HostLog.host.notice("status menu: the question's allow item is not highlighted after the call; trying once more")
            let timer = Timer(timeInterval: Self.highlightRetryDelay, repeats: false) { [weak self] _ in
                MainActor.assumeIsolated { self?.highlight(identifier, mayRetry: false) }
            }
            RunLoop.main.add(timer, forMode: .common)
        } else {
            HostLog.host.notice("status menu: could not highlight the question's allow item; the session's rows come first")
            onHighlightResult?(identifier, false)
        }
    }

    /// The hold ended (ofs-g0q): whether the highlight held until the pointer's first real move.
    private func holdEnded(_ identifier: NSUserInterfaceItemIdentifier, held: Bool) {
        HostLog.host.notice("status menu: the highlight \(held ? "held" : "did not hold", privacy: .public) until the pointer moved (\(self.holder.reapplications, privacy: .public) put back)")
        onHighlightResult?(identifier, held)
    }

    /// Samples the pointer while the menu is open, until the hold has ended and the pointer has moved.
    private func startTracking() {
        guard trackingTimer == nil, menuTracker.isOpen else { return }
        let timer = Timer(timeInterval: Self.trackingInterval, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.trackingTick() }
        }
        RunLoop.main.add(timer, forMode: .common)
        trackingTimer = timer
    }

    private func stopTracking() {
        trackingTimer?.invalidate()
        trackingTimer = nil
    }

    private func trackingTick() {
        statusMenu.samplePointer()
        holder.tick()
        if !holder.isHolding, statusMenu.isPointerSettled { stopTracking() }
    }

    /// Removes the item from the menubar.
    public func remove() {
        stopTracking()
        menuTracker.stopFollowing()
        presenter?.stop()
        if let motionObserver { NSWorkspace.shared.notificationCenter.removeObserver(motionObserver) }
        motionObserver = nil
        NSStatusBar.system.removeStatusItem(statusItem)
    }

    /// The item's current look and menu contents.
    public func facts() -> Facts {
        Facts(
            isVisible: statusItem.isVisible,
            glyph: glyph == nil ? "text" : "spotlight",
            glyphIsTemplate: statusItem.button?.image?.isTemplate ?? false,
            isInMenubar: isInMenubar,
            menuTitles: statusMenu.titles,
            sessionTitles: statusMenu.sessionTitles,
            iconState: (presenter?.shownState ?? .noSessions).rawValue,
            iconHeld: isIconHeld,
            beam: beamStyle.rawValue,
            iconAppearsDisabled: statusItem.button?.appearsDisabled ?? false,
            iconDescription: statusItem.button?.accessibilityLabel() ?? "",
            presence: presence(), menuDrawing: statusMenu.shownDrawing.rawValue, menuWaitingSessions: statusMenu.waitingSessions)
    }

    /// On macOS 27 the window server does not list a status item's window under its app, and the
    /// window in this process is a proxy with a zero-height frame. What it does report truthfully
    /// is that the proxy is visible, on a screen and at the status bar level. (Its occlusion state
    /// is a private value, 8192, with the public `visible` bit unset, so it says nothing.)
    private var isInMenubar: Bool {
        guard let window = statusItem.button?.window else { return false }
        return window.isVisible && window.screen != nil && window.level == .statusBar
    }

    private func configureButton() {
        guard let button = statusItem.button else { return }
        if let glyph {
            button.image = glyph
            button.imagePosition = .imageOnly
        } else {
            button.title = Self.fallbackTitle
        }
        button.toolTip = Self.fallbackTitle
        button.setAccessibilityLabel(Self.fallbackTitle)
    }
}

/// One `openMenu` call: reports the menu opening (or not by its deadline) once, then its closing.
@MainActor
final class MenuOpenAttempt {
    private enum Phase { case waiting, open, finished }

    private var phase = Phase.waiting
    private let opened: @MainActor (Bool) -> Void
    private let closed: @MainActor () -> Void

    init(opened: @escaping @MainActor (Bool) -> Void, closed: @escaping @MainActor () -> Void) {
        self.opened = opened
        self.closed = closed
    }

    /// The menu began tracking. Ignored after the deadline: the fallback window is already the answer.
    func menuDidOpen() {
        guard phase == .waiting else { return }
        phase = .open
        opened(true)
    }

    func menuDidClose() {
        guard phase == .open else { return }
        phase = .finished
        closed()
    }

    /// The deadline passed. Reports a menu that never opened; an open or finished one is left alone.
    func expire() {
        guard phase == .waiting else { return }
        phase = .finished
        opened(false)
    }
}

/// Hands the status menu's opening and closing to the `openMenu` attempt in progress, if any. A person's own click on
/// the icon opens the menu with no attempt, and nothing happens but `isOpen` and `onClosed`. It hears both the menu's
/// delegate calls and its tracking notifications, in case one of the two is not sent for a status item on this macOS;
/// the attempt takes the first of each.
@MainActor
final class MenuOpenTracker: NSObject, NSMenuDelegate {
    var attempt: MenuOpenAttempt?
    /// True from the menu's opening until its closing, with or without an attempt.
    private(set) var isOpen = false
    /// Called once each time an open menu closes.
    var onClosed: (@MainActor () -> Void)?
    /// Called when the menu opens and again when it closes (the status button's highlight follows).
    var onOpenChanged: (@MainActor () -> Void)?
    /// Called once when the menu opens, before `onOpenChanged`, and once when it closes.
    var onWillOpen: (@MainActor () -> Void)?
    var onDidClose: (@MainActor () -> Void)?
    /// Called when the open menu is about to move its highlight, with the item it highlights.
    var onWillHighlight: (@MainActor (NSMenuItem?) -> Void)?
    private var observers: [NSObjectProtocol] = []

    /// Follows `menu`'s tracking notifications as well as its delegate calls.
    func follow(_ menu: NSMenu) {
        menu.delegate = self
        let center = NotificationCenter.default
        observers = [
            center.addObserver(forName: NSMenu.didBeginTrackingNotification, object: menu, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.menuDidOpen() }
            },
            center.addObserver(forName: NSMenu.didEndTrackingNotification, object: menu, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.menuDidEnd() }
            },
        ]
    }

    func stopFollowing() {
        observers.forEach(NotificationCenter.default.removeObserver)
        observers = []
    }

    func menuWillOpen(_ menu: NSMenu) {
        menuDidOpen()
    }

    func menuDidClose(_ menu: NSMenu) {
        menuDidEnd()
    }

    func menu(_ menu: NSMenu, willHighlight item: NSMenuItem?) {
        onWillHighlight?(item)
    }

    private func menuDidOpen() {
        let changed = !isOpen
        isOpen = true
        if changed { onWillOpen?() }
        attempt?.menuDidOpen()
        if changed { onOpenChanged?() }
    }

    private func menuDidEnd() {
        attempt?.menuDidClose()
        attempt = nil
        guard isOpen else { return }
        isOpen = false
        onDidClose?()
        onOpenChanged?()
        onClosed?()
    }
}

extension Duration {
    /// The duration in seconds, for Dispatch.
    var timeInterval: TimeInterval {
        let parts = components
        return TimeInterval(parts.seconds) + TimeInterval(parts.attoseconds) / 1e18
    }
}
