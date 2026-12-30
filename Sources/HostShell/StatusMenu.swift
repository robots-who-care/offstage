import AppKit

/// The status item's menu (ofs-ml8.29): the session list, a separator, and one row of icon buttons for Settings… and
/// Quit Offstage. It shows no app name or version; those live in Settings (docs/decisions.md, "No name or version in
/// the status menu; About is a Settings pane").
///
/// The row is the view of one item (`StatusMenuActionRow`). Two hidden items follow it, Settings… (⌘,) and Quit
/// Offstage (⌘Q). They allow their key equivalents while hidden, so ⌘, and ⌘Q work while the menu is open; they hold
/// the actions the row's buttons send; and they are what the reopen fallback window shows as its two buttons. They stay
/// the last two items, so `titles` ends with Settings… and Quit Offstage.
///
/// Built apart from the status item, so the reopen fallback window can show the same items (ofs-ml8.18) and the tests
/// can build the menu without putting anything in the menubar. Nothing here opens or draws the menu. What the
/// Capabilities submenu showed until ofs-ml8.19 is now Settings' Advanced pane.
@MainActor
public final class StatusMenu {
    static let title = "Offstage"
    static let settingsTitle = "Settings…"
    static let quitTitle = "Quit Offstage"

    /// The session list starts at the top of the menu.
    private static let firstSessionIndex = 0

    /// Marks the items of the session list, so they can be replaced without touching the rest.
    private static let sessionItemTag = 0x5E55

    /// The menu the status item shows.
    public let menu: NSMenu
    /// The row of icon buttons at the bottom of the menu.
    let actionRow: StatusMenuActionRow
    private var sessionRows: [SessionMenuRow]?
    /// The targets of Settings… and Quit Offstage; menu items hold their targets weakly.
    private let settingsAction = MenuClosureAction()
    private let quitAction = MenuClosureAction()

    public init() {
        menu = NSMenu(title: Self.title)
        // Informational items have no action; with auto-enabling off they still draw as live text.
        menu.autoenablesItems = false
        // The session items go here, above the separator.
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
        let rowItem = NSMenuItem(title: StatusMenuActionRow.itemTitle, action: nil, keyEquivalent: "")
        rowItem.view = actionRow
        menu.addItem(rowItem)
        for item in [settings, quit] {
            item.isHidden = true
            item.allowsKeyEquivalentWhenHidden = true
            menu.addItem(item)
        }
        showSessions([])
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
        for item in menu.items where item.tag == Self.sessionItemTag { menu.removeItem(item) }
        for (offset, item) in SessionMenuItems.items(for: rows).enumerated() {
            item.tag = Self.sessionItemTag
            menu.insertItem(item, at: Self.firstSessionIndex + offset)
        }
    }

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

    @objc(runClosureAction:) func runClosureAction(_ sender: Any?) {
        body?()
    }
}

/// One item of a menu as a person sees it: what the reopen fallback window shows for it, and how a test compares the
/// window with the menu (ofs-ml8.18).
///
/// An item drawn by a view of its own (the status menu's icon row) has no entry: the window cannot copy a view, and the
/// row's buttons send the actions of the hidden items after it, which do have entries. A hidden item is kept, so the
/// window shows Settings… and Quit Offstage as labelled buttons (ofs-ml8.29).
public struct StatusMenuEntry: Sendable, Equatable {
    public enum Kind: String, Sendable, Equatable {
        case separator
        /// An item with no action and no submenu: a session row, "No sessions".
        case text
        /// An item that does something when chosen (Settings…, Quit Offstage, hidden in the menu behind the icon row).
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
