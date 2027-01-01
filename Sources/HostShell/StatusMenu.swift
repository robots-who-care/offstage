import AppKit

/// The status item's menu (ofs-ml8.29): the session list, a separator, Pause Agents (ofs-ml8.13), another
/// separator, and one row of icon buttons for Settings… and Quit Offstage. It shows no app name or version; those live in
/// Settings.
///
/// Choosing a session row shows that session's page to the person in a window (ofs-ml8.3; `onRevealSession`), or brings
/// the window forward when it is already shown. A row whose session has no page yet is dimmed. A question a session's call
/// waits on (ofs-ml8.8) follows its row, indented, with its answers (`onAnswerApproval`).
///
/// Pause Agents is one item whose title changes: it reads Resume Agents while every session is paused, and
/// its VoiceOver label and tooltip follow the title. Choosing it asks for the state its title names (`onSetPaused`), so a
/// title that has not caught up yet never turns into the opposite of what the person read.
///
/// The row is the view of one item (`StatusMenuActionRow`). Two items follow it, Settings… (⌘,) and Quit Offstage
/// (⌘Q), hidden while the row shows. They allow their key equivalents while hidden, so ⌘, and ⌘Q work while the menu is
/// open; they hold the actions the row's buttons send; and they are what the reopen fallback window shows as its two
/// buttons. They stay the last two items, so `titles` ends with Settings… and Quit Offstage.
///
/// While VoiceOver runs (ofs-t1w) the row is hidden and those two items show instead, as ordinary menu items: VoiceOver
/// reads the row as one item and reaches its two buttons only by interacting with it, while two plain items are each
/// reached with VO-Down. The state comes from a `VoiceOverMonitoring` (the system's by default) and is followed as it
/// changes; `showsPlainItems` says which is showing.
///
/// Built apart from the status item, so the reopen fallback window can show the same items (ofs-ml8.18) and the tests
/// can build the menu without putting anything in the menubar. Nothing here opens or draws the menu. What the
/// Capabilities submenu showed until ofs-ml8.19 is now Settings' Advanced pane.
@MainActor
public final class StatusMenu {
    static let title = "Offstage"
    static let settingsTitle = "Settings…"
    static let quitTitle = "Quit Offstage"
    /// The pause item's title while the sessions run, and while they are paused (ofs-ml8.13).
    public static let pauseTitle = "Pause Agents"
    public static let resumeTitle = "Resume Agents"
    /// The pause item's tooltip in each state: what choosing it does.
    static let pauseToolTip = "Stop every agent, including ones that connect later, from clicking, typing, navigating or running scripts until you resume. Agents can still read pages. The pause stays on if Offstage restarts."
    static let resumeToolTip = "Let agents act on pages again, in every session."

    /// The session list starts at the top of the menu.
    private static let firstSessionIndex = 0

    /// Marks the items of the session list, so they can be replaced without touching the rest.
    private static let sessionItemTag = 0x5E55

    /// The menu the status item shows.
    public let menu: NSMenu
    /// The row of icon buttons at the bottom of the menu.
    let actionRow: StatusMenuActionRow
    /// Pause Agents, or Resume Agents while paused (ofs-ml8.13).
    let pauseItem: NSMenuItem
    /// The item whose view is the icon row, hidden while VoiceOver runs (ofs-t1w).
    let rowItem: NSMenuItem
    /// The Settings… and Quit Offstage items: hidden behind the icon row, shown instead of it while VoiceOver runs.
    let settingsItem: NSMenuItem
    let quitItem: NSMenuItem
    private let voiceOver: any VoiceOverMonitoring
    /// Whether the plain Settings… and Quit Offstage items show instead of the icon row (VoiceOver is running).
    public private(set) var showsPlainItems = false
    private var sessionRows: [SessionMenuRow]?
    /// Whether the pause item shows the paused state (Resume Agents).
    public private(set) var showsPaused = false
    /// The targets of Settings…, Quit Offstage and the pause item; menu items hold their targets weakly.
    private let settingsAction = MenuClosureAction()
    private let quitAction = MenuClosureAction()
    private let pauseAction = MenuClosureAction()
    private var setPaused: (@MainActor (Bool) -> Void)?
    private var revealSession: (@MainActor (String) -> Void)?
    private var turnOffReadOnly: (@MainActor (String) -> Void)?
    private var setProfileKeepsSavedLogins: (@MainActor (SessionProfileLogins, Bool) -> Void)?
    private var endSession: (@MainActor (String) -> Void)?
    private var answerApproval: (@MainActor (Int, SessionApprovalRow.Choice) -> Void)?
    private var answerLoginOffer: (@MainActor (SessionLoginOfferRow, SessionLoginOfferRow.Choice) -> Void)?
    /// How a person's choice of an offer's answer opens the person span (ofs-bkw); the same as the icon row's.
    private var personAction: PersonActionBegin?

    public init(voiceOver: any VoiceOverMonitoring = ManualVoiceOverMonitor()) {
        self.voiceOver = voiceOver
        menu = NSMenu(title: Self.title)
        // Informational items have no action; with auto-enabling off they still draw as live text.
        menu.autoenablesItems = false
        // The session items go here, above the separator.
        menu.addItem(.separator())
        // Pause Agents in a group of its own, between the sessions and the icon row.
        // The item keeps its target alive, as Settings… does, so the fallback window's button can send its action.
        pauseItem = NSMenuItem(title: Self.pauseTitle, action: #selector(MenuClosureAction.runClosureAction(_:)), keyEquivalent: "")
        pauseItem.target = pauseAction
        pauseItem.representedObject = pauseAction
        menu.addItem(pauseItem)
        menu.addItem(.separator())
        let settings = NSMenuItem(title: Self.settingsTitle, action: #selector(MenuClosureAction.runClosureAction(_:)), keyEquivalent: ",")
        settings.keyEquivalentModifierMask = .command
        settings.target = settingsAction
        // A menu item does not retain its target. The item keeps it, so the fallback window's button, which holds the
        // item, can send its action even if this object goes first.
        settings.representedObject = settingsAction
        // Quit runs `onQuit` (the person's Quit, which may warn first, ofs-aua) rather than sending `terminate(_:)` to
        // the application itself; the item keeps its target alive, as Settings… does.
        let quit = NSMenuItem(title: Self.quitTitle, action: #selector(MenuClosureAction.runClosureAction(_:)), keyEquivalent: "q")
        quit.target = quitAction
        quit.representedObject = quitAction
        actionRow = StatusMenuActionRow([(.settings, settings), (.quit, quit)])
        rowItem = NSMenuItem(title: StatusMenuActionRow.itemTitle, action: nil, keyEquivalent: "")
        rowItem.view = actionRow
        menu.addItem(rowItem)
        settingsItem = settings
        quitItem = quit
        for item in [settings, quit] {
            item.allowsKeyEquivalentWhenHidden = true
            menu.addItem(item)
        }
        showPlainItems(voiceOver.isRunning)
        voiceOver.onChange { [weak self] running in self?.showPlainItems(running) }
        showSessions([])
        describePauseItem()
        pauseAction.body = { [weak self] in
            guard let self else { return }
            self.setPaused?(!self.showsPaused)
        }
    }

    /// Shows the plain Settings… and Quit Offstage items instead of the icon row, or the icon row and not the items
    /// (ofs-t1w). The same state leaves the menu alone.
    func showPlainItems(_ plain: Bool) {
        showsPlainItems = plain
        rowItem.isHidden = plain
        settingsItem.isHidden = !plain
        quitItem.isHidden = !plain
    }

    /// What choosing the pause item does: `HostShell` points it at the app's pause, with the state the item's title
    /// named (true for Pause Agents, false for Resume Agents). Unset, the item does nothing.
    public var onSetPaused: (@MainActor (Bool) -> Void)? {
        get { setPaused }
        set { setPaused = newValue }
    }

    /// Shows whether every session is paused: the item reads Resume Agents while they are, else Pause Agents.
    /// The same state leaves the item alone, so an open menu does not flicker at the once-a-second refresh.
    public func showPaused(_ paused: Bool) {
        guard paused != showsPaused else { return }
        showsPaused = paused
        describePauseItem()
    }

    /// The pause item's title, VoiceOver label and tooltip for the state shown.
    private func describePauseItem() {
        let title = showsPaused ? Self.resumeTitle : Self.pauseTitle
        pauseItem.title = title
        pauseItem.setAccessibilityLabel(title)
        pauseItem.toolTip = showsPaused ? Self.resumeToolTip : Self.pauseToolTip
    }

    /// What choosing a session row does (ofs-ml8.3): `HostShell` points it at the app's reveal, with the row's Claude session
    /// id. Unset, the rows have no action. Setting it rebuilds the rows showing now, so they carry it at once.
    public var onRevealSession: (@MainActor (String) -> Void)? {
        get { revealSession }
        set {
            revealSession = newValue
            let rows = sessionRows ?? []
            sessionRows = nil
            showSessions(rows)
        }
    }

    /// What choosing a read-only session's Turn Off Read-Only does (ofs-5uz.32): `HostShell` points it at the app's turn-off,
    /// with the row's Claude session id. Unset, read-only rows have no such item. Setting it rebuilds the rows showing now.
    public var onTurnOffReadOnly: (@MainActor (String) -> Void)? {
        get { turnOffReadOnly }
        set {
            turnOffReadOnly = newValue
            let rows = sessionRows ?? []
            sessionRows = nil
            showSessions(rows)
        }
    }

    /// What choosing a session's saved-logins item does (ofs-ml8.9): `HostShell` points it at the app's write of the
    /// profile's `savedLogins` setting, with the profile and the new state (true: its future browsers keep saved logins).
    /// Unset, rows have no such item. Setting it rebuilds the rows showing now.
    public var onSetProfileKeepsSavedLogins: (@MainActor (SessionProfileLogins, Bool) -> Void)? {
        get { setProfileKeepsSavedLogins }
        set {
            setProfileKeepsSavedLogins = newValue
            let rows = sessionRows ?? []
            sessionRows = nil
            showSessions(rows)
        }
    }

    /// What choosing a session's End Session does (ofs-ml8.9): `HostShell` points it at the app's end of that session, with
    /// its Claude session id. Unset, rows have no End Session item. Setting it rebuilds the rows showing now.
    public var onEndSession: (@MainActor (String) -> Void)? {
        get { endSession }
        set {
            endSession = newValue
            let rows = sessionRows ?? []
            sessionRows = nil
            showSessions(rows)
        }
    }

    /// What choosing an answer under a session's question does (ofs-ml8.8): `HostShell` points it at the app's approvals,
    /// with the question's id and the choice. Unset, the answers are dimmed. Setting it rebuilds the rows showing now.
    public var onAnswerApproval: (@MainActor (Int, SessionApprovalRow.Choice) -> Void)? {
        get { answerApproval }
        set {
            answerApproval = newValue
            let rows = sessionRows ?? []
            sessionRows = nil
            showSessions(rows)
        }
    }

    /// What choosing Carry Over or Not Now under an offer of a moved folder's saved logins does (ofs-bkw): `HostShell` points
    /// it at the app's answer, with the offer and the choice. Unset, the answers are dimmed. Setting it rebuilds the rows
    /// showing now.
    public var onAnswerLoginOffer: (@MainActor (SessionLoginOfferRow, SessionLoginOfferRow.Choice) -> Void)? {
        get { answerLoginOffer }
        set {
            answerLoginOffer = newValue
            let rows = sessionRows ?? []
            sessionRows = nil
            showSessions(rows)
        }
    }

    /// How a person's press on Settings… or Quit Offstage opens the person-initiated span (ofs-87b): `HostShell` points it
    /// at `PersonWindowCoordinator.beginPersonAction()`. It covers the icon row's buttons (a click and VoiceOver's
    /// press), the plain items, and the answers to an offer of a moved folder's saved logins (ofs-bkw).
    var beginPersonAction: PersonActionBegin? {
        get { actionRow.beginPersonAction }
        set {
            actionRow.beginPersonAction = newValue
            settingsAction.beginPersonAction = newValue
            quitAction.beginPersonAction = newValue
            personAction = newValue
            let rows = sessionRows ?? []
            sessionRows = nil
            showSessions(rows)
        }
    }

    /// What choosing Settings… does: `HostShell` points it at `PersonWindowCoordinator.showSettings()`.
    public var onSettings: (@MainActor () -> Void)? {
        get { settingsAction.body }
        set { settingsAction.body = newValue }
    }

    /// What choosing Quit Offstage does (the icon row's ✕, ⌘Q while the menu is open, the fallback window's Quit):
    /// `HostShell` points it at `PersonWindowCoordinator.requestQuit()`, which warns first while sessions are connected
    /// and otherwise asks AppKit to terminate at once. Unset, Quit does nothing.
    public var onQuit: (@MainActor () -> Void)? {
        get { quitAction.body }
        set { quitAction.body = newValue }
    }

    /// The session rows the menu holds now, in order; empty before the first `showSessions`.
    public var shownSessionRows: [SessionMenuRow] { sessionRows ?? [] }

    /// Replaces the session list at the top of the menu. Rows equal to the ones showing leave the menu
    /// alone, so a menu the user has open does not flicker once a second.
    public func showSessions(_ rows: [SessionMenuRow]) {
        guard rows != sessionRows else { return }
        sessionRows = rows
        for item in menu.items where item.tag == Self.sessionItemTag || item.tag == SessionMenuItems.approvalItemTag
            || item.tag == SessionMenuItems.loginOfferItemTag {
            menu.removeItem(item)
        }
        // The rows call through the menu, so a handler set later reaches rows built before it.
        var choose: (@MainActor (String) -> Void)?
        if revealSession != nil {
            choose = { [weak self] claudeSessionID in self?.revealSession?(claudeSessionID) }
        }
        var turnOff: (@MainActor (String) -> Void)?
        if turnOffReadOnly != nil {
            turnOff = { [weak self] claudeSessionID in self?.turnOffReadOnly?(claudeSessionID) }
        }
        var setLogins: (@MainActor (SessionProfileLogins, Bool) -> Void)?
        if setProfileKeepsSavedLogins != nil {
            setLogins = { [weak self] logins, keeps in self?.setProfileKeepsSavedLogins?(logins, keeps) }
        }
        var end: (@MainActor (String) -> Void)?
        if endSession != nil {
            end = { [weak self] claudeSessionID in self?.endSession?(claudeSessionID) }
        }
        var answer: (@MainActor (Int, SessionApprovalRow.Choice) -> Void)?
        if answerApproval != nil {
            answer = { [weak self] id, choice in self?.answerApproval?(id, choice) }
        }
        var answerOffer: (@MainActor (SessionLoginOfferRow, SessionLoginOfferRow.Choice) -> Void)?
        if answerLoginOffer != nil {
            answerOffer = { [weak self] offer, choice in self?.answerLoginOffer?(offer, choice) }
        }
        var person: PersonActionBegin?
        if personAction != nil {
            person = { [weak self] in self?.personAction?() ?? {} }
        }
        let items = SessionMenuItems.items(for: rows, choose: choose, answer: answer, turnOffReadOnly: turnOff,
                                           setProfileKeepsSavedLogins: setLogins, endSession: end,
                                           answerLoginOffer: answerOffer, beginPersonAction: person)
        for (offset, item) in items.enumerated() {
            // A question's and an offer's items keep their own tags; every other item is the session list's.
            if item.tag != SessionMenuItems.approvalItemTag && item.tag != SessionMenuItems.loginOfferItemTag {
                item.tag = Self.sessionItemTag
            }
            menu.insertItem(item, at: Self.firstSessionIndex + offset)
        }
    }

    /// Highlights the item with `identifier` in the open menu through `highlighter` (ofs-4hx: a question's Allow item when a
    /// click on its notification opened the menu). False, highlighting nothing, when the menu has no such item or it is
    /// hidden or dimmed, or when `highlighter` could not (the private highlighting is missing): the session's rows, which
    /// the shell put first, are then all the menu does for the click.
    @discardableResult
    func highlightItem(_ identifier: NSUserInterfaceItemIdentifier, using highlighter: (NSMenuItem, NSMenu) -> Bool) -> Bool {
        guard let item = menu.items.first(where: { $0.identifier == identifier }), !item.isHidden, item.isEnabled else { return false }
        return highlighter(item, menu)
    }

    /// The identifier of the item the open menu highlights now (`NSMenu.highlightedItem`), nil when none is: whether a
    /// highlight took (ofs-4hx).
    var highlightedIdentifier: NSUserInterfaceItemIdentifier? { menu.highlightedItem?.identifier }

    /// Titles of the items of the sessions' questions and their answers (ofs-ml8.8), in order.
    var approvalTitles: [String] { menu.items.filter { $0.tag == SessionMenuItems.approvalItemTag }.map(\.title) }

    /// The items of the offers of a moved folder's saved logins and their answers (ofs-bkw), in order.
    var loginOfferItems: [NSMenuItem] { menu.items.filter { $0.tag == SessionMenuItems.loginOfferItemTag } }

    /// Titles of the top-level items; separators appear as "-", the icon row as `StatusMenuActionRow.itemTitle`, and
    /// the hidden items by their titles.
    var titles: [String] { menu.items.map { $0.isSeparatorItem ? "-" : $0.title } }

    /// Titles of the session rows, in order; "No sessions" when the list is empty.
    var sessionTitles: [String] { menu.items.filter { $0.tag == Self.sessionItemTag }.map(\.title) }
}

/// Runs a closure when a menu item or a control sends its action. The closure is set after the menu is built. (Not
/// `perform(_:)`, which is NSObject's `performSelector:`; see `MenuItemAction`.)
@MainActor
final class MenuClosureAction: NSObject {
    var body: (@MainActor () -> Void)?
    /// Opens the person-initiated span around the action (ofs-87b): choosing the item by any route, the plain items
    /// VoiceOver shows included, enters the span first.
    var beginPersonAction: PersonActionBegin?

    @objc(runClosureAction:) func runClosureAction(_ sender: Any?) {
        let end = beginPersonAction?()
        body?()
        end?()
    }
}

/// One item of a menu as a person sees it: what the reopen fallback window shows for it, and how a test compares the
/// window with the menu (ofs-ml8.18).
///
/// An item drawn by a view of its own (the status menu's icon row) has no entry: the window cannot copy a view, and the
/// row's buttons send the actions of the hidden items after it, which do have entries. A hidden item is kept, so the
/// window shows Settings… and Quit Offstage as labeled buttons (ofs-ml8.29).
public struct StatusMenuEntry: Sendable, Equatable {
    public enum Kind: String, Sendable, Equatable {
        case separator
        /// An item with no action and no submenu: a session row, "No sessions".
        case text
        /// An item that does something when chosen (Pause Agents; Settings… and Quit Offstage, hidden in the menu
        /// behind the icon row).
        case action
        /// An item that opens a submenu. The status menu has none since ofs-ml8.19; the fallback window still mirrors one.
        case submenu
    }

    /// A check mark, a dash or nothing, as `NSMenuItem.state`.
    public enum Mark: String, Sendable, Equatable {
        case none, on, mixed
    }

    public var kind: Kind
    public var title: String
    public var subtitle: String?
    public var badge: String?
    public var toolTip: String?
    public var isEnabled: Bool
    public var mark: Mark
    /// The submenu's items, for `.submenu`.
    public var children: [StatusMenuEntry]

    public init(
        kind: Kind, title: String, subtitle: String? = nil, badge: String? = nil, toolTip: String? = nil,
        isEnabled: Bool = true, mark: Mark = .none, children: [StatusMenuEntry] = []
    ) {
        self.kind = kind
        self.title = title
        self.subtitle = subtitle
        self.badge = badge
        self.toolTip = toolTip
        self.isEnabled = isEnabled
        self.mark = mark
        self.children = children
    }

    /// The entries of the items of `menu` that `mirroredItems(of:)` keeps, in order, submenus included.
    @MainActor
    public static func entries(of menu: NSMenu) -> [StatusMenuEntry] {
        mirroredItems(of: menu).map(entry(for:))
    }

    /// The items of `menu` that have an entry: every item but those drawn by a view of their own.
    @MainActor
    static func mirroredItems(of menu: NSMenu) -> [NSMenuItem] {
        menu.items.filter { $0.view == nil }
    }

    @MainActor
    static func entry(for item: NSMenuItem) -> StatusMenuEntry {
        if item.isSeparatorItem { return StatusMenuEntry(kind: .separator, title: "") }
        let kind: Kind = item.submenu != nil ? .submenu : (item.action != nil ? .action : .text)
        let mark: Mark = switch item.state {
        case .on: .on
        case .mixed: .mixed
        default: .none
        }
        let subtitle = item.subtitle.flatMap { $0.isEmpty ? nil : $0 }
        return StatusMenuEntry(
            kind: kind, title: item.title, subtitle: subtitle, badge: item.badge?.stringValue, toolTip: item.toolTip,
            isEnabled: item.isEnabled, mark: mark, children: item.submenu.map(entries(of:)) ?? [])
    }
}
