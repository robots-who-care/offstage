import AppKit

/// The menubar status item: the spotlight glyph, the session list, a capability submenu and Quit.
///
/// The glyph shows one of the five `StatusIconState`s. The session list sits under the heading and
/// is replaced whenever the rows change (`showSessions`).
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
        /// Titles of the capability submenu's items.
        public let capabilityTitles: [String]
        /// Titles of the session rows, in order; "No sessions" when the list is empty.
        public let sessionTitles: [String]
        /// The icon state now showing, as `StatusIconState.rawValue`.
        public let iconState: String
        /// Whether the button dims the icon.
        public let iconAppearsDisabled: Bool
        /// The accessibility description the button carries now (what VoiceOver reads).
        public let iconDescription: String
    }

    /// Below the heading and its separator.
    private static let firstSessionIndex = 2

    private static let fallbackTitle = "Offstage"
    private static let autosaveName = "offstage.status-item"

    /// Marks the items of the session list, so they can be replaced without touching the rest.
    private static let sessionItemTag = 0x5E55

    private let statusItem: NSStatusItem
    private let capabilitySubmenu = NSMenu(title: "Capabilities")
    private let glyph: NSImage?
    private let renderer: StatusIconRenderer?
    private var iconState = StatusIconState.noSessions
    private var sessionRows: [SessionMenuRow]?

    /// Puts the item in the menubar. `glyph` nil falls back to the app's name as text, so the item
    /// is never invisible. `renderer` nil leaves the plain glyph for every state.
    public init(version: String, glyph: NSImage? = StatusGlyph.load(), renderer: StatusIconRenderer? = StatusIconRenderer.bundled()) {
        self.glyph = glyph
        self.renderer = renderer
        statusItem = NSStatusBar.system.statusItem(withLength: glyph == nil ? NSStatusItem.variableLength : NSStatusItem.squareLength)
        statusItem.autosaveName = Self.autosaveName
        configureButton()
        statusItem.menu = makeMenu(version: version)
        showCapabilities([])
        showSessions([])
        show(.noSessions)
    }

    /// Switches the button's icon to `state`. Without the bundled glyphs the plain glyph stays.
    public func show(_ state: StatusIconState) {
        iconState = state
        describe(state)
        guard let renderer, let button = statusItem.button else { return }
        let icon = renderer.icon(for: state)
        icon.image.accessibilityDescription = state.accessibilityDescription
        button.image = icon.image
        button.appearsDisabled = icon.appearsDisabled
    }

    private func describe(_ state: StatusIconState) {
        guard let button = statusItem.button else { return }
        let description = state.accessibilityDescription
        button.setAccessibilityLabel(description)
    }

    /// The session rows the menu holds now, in order; empty before the first `showSessions`.
    public var shownSessionRows: [SessionMenuRow] { sessionRows ?? [] }

    /// Replaces the session list under the heading. Rows equal to the ones showing leave the menu
    /// alone, so a menu the user has open does not flicker once a second.
    public func showSessions(_ rows: [SessionMenuRow]) {
        guard rows != sessionRows, let menu = statusItem.menu else { return }
        sessionRows = rows
        for item in menu.items where item.tag == Self.sessionItemTag { menu.removeItem(item) }
        for (offset, item) in SessionMenuItems.items(for: rows).enumerated() {
            item.tag = Self.sessionItemTag
            menu.insertItem(item, at: Self.firstSessionIndex + offset)
        }
    }

    /// Replaces the submenu's contents. An empty list shows that the launch checks are running.
    public func showCapabilities(_ rows: [CapabilityMenuRow]) {
        capabilitySubmenu.removeAllItems()
        guard !rows.isEmpty else {
            capabilitySubmenu.addItem(withTitle: "Checking capabilities…", action: nil, keyEquivalent: "")
            return
        }
        rows.forEach { capabilitySubmenu.addItem(menuItem(for: $0)) }
    }

    /// Removes the item from the menubar.
    public func remove() {
        NSStatusBar.system.removeStatusItem(statusItem)
    }

    /// The item's current look and menu contents.
    public func facts() -> Facts {
        Facts(
            isVisible: statusItem.isVisible,
            glyph: glyph == nil ? "text" : "spotlight",
            glyphIsTemplate: statusItem.button?.image?.isTemplate ?? false,
            isInMenubar: isInMenubar,
            menuTitles: statusItem.menu?.items.map { $0.isSeparatorItem ? "-" : $0.title } ?? [],
            capabilityTitles: capabilitySubmenu.items.map(\.title),
            sessionTitles: statusItem.menu?.items.filter { $0.tag == Self.sessionItemTag }.map(\.title) ?? [],
            iconState: iconState.rawValue,
            iconAppearsDisabled: statusItem.button?.appearsDisabled ?? false,
            iconDescription: statusItem.button?.accessibilityLabel() ?? "")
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

    private func makeMenu(version: String) -> NSMenu {
        let menu = NSMenu(title: Self.fallbackTitle)
        // Informational items have no action; with auto-enabling off they still draw as live text.
        menu.autoenablesItems = false
        let heading = menu.addItem(withTitle: "Offstage \(version)", action: nil, keyEquivalent: "")
        heading.isEnabled = false
        menu.addItem(.separator())
        // The session items go here, between the first and second separator.
        menu.addItem(.separator())
        let capabilities = menu.addItem(withTitle: "Capabilities", action: nil, keyEquivalent: "")
        capabilities.submenu = capabilitySubmenu
        capabilitySubmenu.autoenablesItems = false
        menu.addItem(.separator())
        let quit = menu.addItem(withTitle: "Quit Offstage", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        quit.target = NSApp
        return menu
    }

    private func menuItem(for row: CapabilityMenuRow) -> NSMenuItem {
        let item = NSMenuItem(title: row.title, action: nil, keyEquivalent: "")
        item.toolTip = row.detail
        item.state = switch row.mark {
        case .available: .on
        case .unprobed: .mixed
        case .unavailable: .off
        }
        return item
    }
}
