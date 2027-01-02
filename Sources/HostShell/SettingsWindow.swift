import AppKit

/// What the Settings window reads and changes (ofs-ml8.19): the stored settings, the app's side of the Profiles pane and
/// of the General pane's 1Password group (ofs-o8t), the capability rows the Advanced pane shows, and what the About pane
/// reads from the bundle (ofs-ml8.22).
public struct SettingsWindowSource {
    public var store: SettingsStore
    /// Nil in runs with no tool host; the Profiles pane then says profiles are not available.
    public var profiles: SettingsProfilesSource?
    /// Nil in runs without the app's credential provider; the 1Password group then says passwords are not available.
    public var passwords: SettingsPasswordsSource?
    /// Nil in runs without the app's passkey store; the passkeys group then says passkeys are not available (ofs-0y0.19).
    public var passkeys: SettingsPasskeysSource?
    public var capabilityRows: @MainActor () -> [CapabilityMenuRow]
    /// Read when a Settings window is built, never at launch: the app's own bundle by default.
    public var about: @MainActor () -> SettingsAboutSource

    public init(store: SettingsStore, profiles: SettingsProfilesSource?, passwords: SettingsPasswordsSource? = nil,
                passkeys: SettingsPasskeysSource? = nil, capabilityRows: @escaping @MainActor () -> [CapabilityMenuRow],
                about: @escaping @MainActor () -> SettingsAboutSource = { SettingsAboutSource(bundle: .main) }) {
        self.store = store
        self.profiles = profiles
        self.passwords = passwords
        self.passkeys = passkeys
        self.capabilityRows = capabilityRows
        self.about = about
    }
}

/// The standard macOS Settings window (ofs-ml8.19): a toolbar of panes (General,
/// Profiles, Advanced, and About last, ofs-ml8.22), the title following the pane, minimize and zoom dimmed (titled and closable only), the last pane
/// restored, standard controls only. Each change is stored at once and applies without a restart.
///
/// A person opens it, from Settings… in the status menu or with ⌘, in a window of Offstage's
/// (`PersonWindowCoordinator.showSettings()`, which presents it and attributes it). Building it shows nothing: the
/// window is deferred and reaches the window server only when the coordinator's presenter orders it in.
///
/// **Undo (ofs-ml8.26).** The window's undo manager is the controller's `undoManager`, which holds the Profiles pane's
/// changes, one step each. The window offers it only while the Profiles pane shows, so ⌘Z never undoes a change the
/// person cannot see; the steps stay while another pane shows and are there again when Profiles comes back. Closing
/// the window empties it.
@MainActor
final class SettingsWindowController: NSObject, NSWindowDelegate, NSToolbarDelegate {
    static let toolbarIdentifier = NSToolbar.Identifier("offstage.settings")

    let window: PersonWindow
    let toolbar = NSToolbar(identifier: SettingsWindowController.toolbarIdentifier)
    let general: GeneralSettingsPane
    let profiles: ProfilesSettingsPane
    let advanced: AdvancedSettingsPane
    let about: AboutSettingsPane
    /// The Profiles pane's steps, for ⌘Z and ⇧⌘Z and the tables' context menu.
    let undoManager = UndoManager()
    /// What the window offers while another pane shows, so ⌘Z there finds nothing to undo. (Answering nil instead makes
    /// the window create an undo manager of its own and keep it, without asking again.)
    let otherPanesUndoManager = UndoManager()
    private(set) var pane: SettingsPane = .general
    private let store: SettingsStore
    private let log: @MainActor (String) -> Void
    private let onClose: @MainActor () -> Void

    init(source: SettingsWindowSource, log: @escaping @MainActor (String) -> Void = { _ in }, onClose: @escaping @MainActor () -> Void) {
        store = source.store
        self.log = log
        self.onClose = onClose
        window = PersonWindowLayout.makeWindow(title: SettingsPane.general.title, width: SettingsLayout.width)
        general = GeneralSettingsPane(store: source.store, passwords: source.passwords, passkeys: source.passkeys, log: log)
        profiles = ProfilesSettingsPane(store: source.store, source: source.profiles, log: log)
        advanced = AdvancedSettingsPane(rows: source.capabilityRows)
        about = AboutSettingsPane(source: source.about())
        super.init()
        window.delegate = self
        window.toolbarStyle = .preference
        window.titleVisibility = .visible
        toolbar.delegate = self
        toolbar.displayMode = .iconAndLabel
        toolbar.allowsUserCustomization = false
        toolbar.autosavesConfiguration = false
        window.toolbar = toolbar
        profiles.window = window
        profiles.undoManager = undoManager
        general.passwords.onLayoutChange = { [weak self] in
            guard let self, self.pane == .general else { return }
            self.fitWindow()
        }
        about.onLayoutChange = { [weak self] in
            guard let self, self.pane == .about else { return }
            self.fitWindow()
        }
        profiles.onLayoutChange = { [weak self] in
            guard let self, self.pane == .profiles else { return }
            self.fitWindow()
        }
        // Quitting need not close the window, so a typed value is also written when the app is about to end.
        NotificationCenter.default.addObserver(self, selector: #selector(appWillTerminate(_:)),
                                               name: NSApplication.willTerminateNotification, object: nil)
        show(source.store.current.lastPane ?? .general, remember: false)
    }

    @objc func appWillTerminate(_ notification: Notification) {
        content(pane).commitEdits()
    }

    /// Losing key status (another window or app takes the focus) writes a field still being edited.
    func windowDidResignKey(_ notification: Notification) {
        content(pane).commitEdits()
    }

    /// Shows `pane`: writes what the pane shown before was editing, selects the new pane's toolbar item, titles the
    /// window after it, reads its contents again, fits the window to it (keeping the top edge where it is) and stores it
    /// as the pane to restore.
    func show(_ pane: SettingsPane, remember: Bool = true) {
        if pane != self.pane {
            content(self.pane).commitEdits()
            content(self.pane).closeHelp()
        }
        self.pane = pane
        toolbar.selectedItemIdentifier = Self.itemIdentifier(pane)
        window.title = pane.title
        let content = self.content(pane)
        content.refresh()
        let view = content.view
        if window.contentView !== view {
            window.contentView = view
            fitWindow()
        }
        // The file is replaced only when a setting changes: never for the pane alone while it cannot be read.
        guard remember, store.problem == nil, store.current.lastPane != pane else { return }
        do {
            try store.update { $0.lastPane = pane }
        } catch {
            log("settings: cannot store the last pane: \(error)")
        }
    }

    /// Fits the window to the shown pane's content, keeping its top edge where it is (a pane shown, the 1Password
    /// group's rows added or removed, or one of the About pane's disclosures opened or closed).
    func fitWindow() {
        guard let view = window.contentView else { return }
        let top = window.frame.maxY
        let size = view.fittingSize
        var frame = window.frameRect(forContentRect: NSRect(origin: .zero, size: size))
        frame.origin = NSPoint(x: window.frame.minX, y: top - frame.height)
        window.setFrame(frame, display: window.isVisible, animate: window.isVisible)
    }

    private func content(_ pane: SettingsPane) -> any SettingsPaneContent {
        switch pane {
        case .general: general
        case .profiles: profiles
        case .advanced: advanced
        case .about: about
        }
    }

    @objc func paneChosen(_ sender: NSToolbarItem) {
        guard let pane = SettingsPane(rawValue: sender.itemIdentifier.rawValue) else { return }
        show(pane)
    }

    // MARK: Window

    func windowWillClose(_ notification: Notification) {
        content(pane).commitEdits()
        content(pane).closeHelp()
        undoManager.removeAllActions()
        onClose()
    }

    /// The window's undo manager: the Profiles pane's steps while that pane shows, else one with nothing in it.
    func windowWillReturnUndoManager(_ window: NSWindow) -> UndoManager? {
        pane == .profiles ? undoManager : otherPanesUndoManager
    }

    /// The Profiles pane reads the map and the sessions again when the person comes back to the window.
    func windowDidBecomeKey(_ notification: Notification) {
        content(pane).refresh()
    }

    // MARK: Toolbar

    static func itemIdentifier(_ pane: SettingsPane) -> NSToolbarItem.Identifier {
        NSToolbarItem.Identifier(pane.rawValue)
    }

    func toolbarDefaultItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
        SettingsPane.allCases.map(Self.itemIdentifier)
    }

    func toolbarAllowedItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
        toolbarDefaultItemIdentifiers(toolbar)
    }

    func toolbarSelectableItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
        toolbarDefaultItemIdentifiers(toolbar)
    }

    func toolbar(
        _ toolbar: NSToolbar, itemForItemIdentifier itemIdentifier: NSToolbarItem.Identifier, willBeInsertedIntoToolbar flag: Bool
    ) -> NSToolbarItem? {
        guard let pane = SettingsPane(rawValue: itemIdentifier.rawValue) else { return nil }
        let item = NSToolbarItem(itemIdentifier: itemIdentifier)
        item.label = pane.title
        item.paletteLabel = pane.title
        item.toolTip = pane.title
        item.image = NSImage(systemSymbolName: pane.symbolName, accessibilityDescription: pane.title)
        item.target = self
        item.action = #selector(paneChosen(_:))
        return item
    }
}
