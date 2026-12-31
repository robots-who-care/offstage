import AppKit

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
        /// The icon state now showing, as `StatusIconState.rawValue`.
        public let iconState: String
        /// Whether the button dims the icon.
        public let iconAppearsDisabled: Bool
        /// The accessibility description the button carries now (what VoiceOver reads).
        public let iconDescription: String
        /// Whether the icon is in the menu bar as far as the app can tell (ofs-ml8.18).
        public let presence: StatusItemPresence
    }

    private static let fallbackTitle = "Offstage"
    nonisolated static let autosaveName = "offstage.status-item"

    private let statusItem: NSStatusItem
    private let statusMenu: StatusMenu
    private let glyph: NSImage?
    private let renderer: StatusIconRenderer?
    private let defaultsLookup: (String) -> Any?
    private var iconState = StatusIconState.noSessions
    /// The state whose image the button carries, nil before the first `show`. The shell refreshes once a second, and
    /// setting the button's image and label each time cost about 2% of a core at idle on macOS 27.3.1 (the status item
    /// is drawn out of process), so an unchanged state leaves the button alone.
    private var shownState: StatusIconState?
    private let menuTracker = MenuOpenTracker()
    /// The acting state's beam sweep (ofs-ml8.23); nil without the bundled glyphs.
    private var beam: StatusBeamAnimator?
    private var motionObserver: NSObjectProtocol?

    /// Puts the item in the menubar. `glyph` nil falls back to the app's name as text, so the item
    /// is never invisible. `renderer` nil leaves the plain glyph for every state. `defaultsLookup` reads the app's own
    /// defaults, for `presence()`.
    public init(
        glyph: NSImage? = StatusGlyph.load(), renderer: StatusIconRenderer? = StatusIconRenderer.bundled(),
        defaultsLookup: @escaping (String) -> Any? = { UserDefaults.standard.object(forKey: $0) },
        voiceOver: any VoiceOverMonitoring = SystemVoiceOverMonitor(),
        reducesMotion: @escaping () -> Bool = { NSWorkspace.shared.accessibilityDisplayShouldReduceMotion },
        beamScheduler: any BeamScheduling = RunLoopBeamScheduler()
    ) {
        self.glyph = glyph
        self.renderer = renderer
        self.defaultsLookup = defaultsLookup
        statusMenu = StatusMenu(voiceOver: voiceOver)
        statusItem = NSStatusBar.system.statusItem(withLength: glyph == nil ? NSStatusItem.variableLength : NSStatusItem.squareLength)
        statusItem.autosaveName = Self.autosaveName
        configureButton()
        configureBeam(reducesMotion: reducesMotion, scheduler: beamScheduler)
        menuTracker.follow(statusMenu.menu)
        statusItem.menu = statusMenu.menu
        show(.noSessions)
    }

    /// Switches the button's icon to `state`. Without the bundled glyphs the plain glyph stays.
    public func show(_ state: StatusIconState) {
        guard state != shownState else { return }
        shownState = state
        iconState = state
        describe(state)
        // A sweep ends before the new image is set, so no tick can set a frame after the state changed.
        if state != .acting { beam?.setActing(false) }
        guard let renderer, let button = statusItem.button else { return }
        let icon = renderer.icon(for: state)
        icon.image.accessibilityDescription = state.accessibilityDescription
        button.image = icon.image
        button.appearsDisabled = icon.appearsDisabled
        if state == .acting { beam?.setActing(true) }
    }

    /// Makes the beam animator and follows Reduce Motion. The sweep needs the bundled glyphs; without them the item
    /// has no animator, no observer and no timer.
    private func configureBeam(reducesMotion: @escaping () -> Bool, scheduler: any BeamScheduling) {
        guard let renderer else { return }
        let description = StatusIconState.acting.accessibilityDescription
        let animator = StatusBeamAnimator(
            makeFrames: { renderer.actingFrames().map(\.image) },
            apply: { [weak self] image in
                image.accessibilityDescription = description
                self?.statusItem.button?.image = image
            },
            restoreStatic: { [weak self] in
                guard let self, let button = statusItem.button else { return }
                let icon = renderer.icon(for: .acting)
                icon.image.accessibilityDescription = description
                button.image = icon.image
            },
            reducesMotion: reducesMotion, scheduler: scheduler)
        beam = animator
        motionObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.accessibilityDisplayOptionsDidChangeNotification, object: nil, queue: .main
        ) { [weak animator] _ in
            MainActor.assumeIsolated { animator?.motionSettingChanged() }
        }
    }

    /// Whether the beam's timer exists now, for the shell report and the tests.
    public var beamIsSweeping: Bool { beam?.isRunning ?? false }

    private func describe(_ state: StatusIconState) {
        guard let button = statusItem.button else { return }
        let description = state.accessibilityDescription
        button.setAccessibilityLabel(description)
    }

    /// The session rows the menu holds now, in order; empty before the first `showSessions`.
    public var shownSessionRows: [SessionMenuRow] { statusMenu.shownSessionRows }

    /// The menu the item shows, for the reopen fallback window's items.
    public var menu: NSMenu { statusMenu.menu }

    /// Replaces the session list at the top of the menu. Rows equal to the ones showing leave the menu
    /// alone, so a menu the user has open does not flicker once a second.
    public func showSessions(_ rows: [SessionMenuRow]) {
        statusMenu.showSessions(rows)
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

    /// What a session's End Session item does (ofs-ml8.9); see `StatusMenu.onEndSession`.
    public var onEndSession: (@MainActor (String) -> Void)? {
        get { statusMenu.onEndSession }
        set { statusMenu.onEndSession = newValue }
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

    /// Whether the status menu is open now, however it was opened: a person's click on the icon or a reopen.
    public var isMenuOpen: Bool { menuTracker.isOpen }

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

    /// Opens the menu from code, as a click on the icon does (a reopen, ofs-ml8.18). Calls `opened(true)` when the menu
    /// begins tracking and `closed()` when it ends; or `opened(false)`, and nothing after, when it has not begun by
    /// `deadline`: the icon is most likely not in the menu bar, so there is nothing to open the menu from.
    public func openMenu(
        deadline: Duration, opened: @escaping @MainActor (Bool) -> Void, closed: @escaping @MainActor () -> Void
    ) {
        guard let button = statusItem.button else {
            opened(false)
            return
        }
        let attempt = MenuOpenAttempt(opened: opened, closed: closed)
        menuTracker.attempt = attempt
        DispatchQueue.main.asyncAfter(deadline: .now() + deadline.timeInterval) {
            MainActor.assumeIsolated { attempt.expire() }
        }
        button.performClick(nil)
    }

    /// Removes the item from the menubar.
    public func remove() {
        menuTracker.stopFollowing()
        beam?.setActing(false)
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
            iconState: iconState.rawValue,
            iconAppearsDisabled: statusItem.button?.appearsDisabled ?? false,
            iconDescription: statusItem.button?.accessibilityLabel() ?? "",
            presence: presence())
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

    private func menuDidOpen() {
        isOpen = true
        attempt?.menuDidOpen()
    }

    private func menuDidEnd() {
        attempt?.menuDidClose()
        attempt = nil
        guard isOpen else { return }
        isOpen = false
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
