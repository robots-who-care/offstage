import AppKit

/// What the Profiles pane shows and changes. The app supplies it (`SettingsProfilesSource`): the profile map and the
/// sessions' profiles live in MCPHost, which the shell does not import.
public enum SettingsProfiles {
    /// One entry of the profile map (`profiles.json`, ofs-5mq.1), as the file spells it.
    public struct MapRow: Equatable, Sendable {
        /// The key: an absolute path, `~` or a path starting with `~/`.
        public var folder: String
        /// The profile name; nil when the file's value is not a string.
        public var profile: String?

        public init(folder: String, profile: String?) {
            self.folder = folder
            self.profile = profile
        }
    }

    /// The map as the file says now.
    public struct Map: Equatable, Sendable {
        public var rows: [MapRow]
        /// What is wrong with the file or with single entries, one line each (`offstage-mcp status` lists the same).
        public var problems: [String]
        /// Why the pane must not change the file (it cannot be used at all, so a write would lose it); nil when it may.
        public var lockedReason: String?

        public init(rows: [MapRow], problems: [String], lockedReason: String? = nil) {
            self.rows = rows
            self.problems = problems
            self.lockedReason = lockedReason
        }
    }

    /// A profile the Tools list offers switches for.
    public struct Profile: Equatable, Sendable {
        /// The profile's identity (`ProfileIdentity.storeKey`): what its switches are stored under.
        public var storeKey: String
        /// What people call it: a name (`work`) or a folder's derived name (`site~3f9a2c1d5e6b`).
        public var name: String
        /// Where it comes from, for the row's tooltip.
        public var detail: String
        /// Whether a session uses it now, attached or detached. A rename leaves such a profile's switches where they are,
        /// since the session keeps the profile it attached with (ofs-m15).
        public var isUsedBySession: Bool
        /// Whether a session uses it by name, with `--profile` or `OFFSTAGE_PROFILE`, not through the map. A rename leaves
        /// such a profile's saved logins with it, since that session asked for the name, not for the folder.
        public var isNamedBySession: Bool

        public init(storeKey: String, name: String, detail: String, isUsedBySession: Bool = false, isNamedBySession: Bool = false) {
            self.storeKey = storeKey
            self.name = name
            self.detail = detail
            self.isUsedBySession = isUsedBySession
            self.isNamedBySession = isNamedBySession
        }
    }
}

/// The app's side of the Profiles pane. Every closure runs on the main actor, when the pane shows or the person changes
/// something; none of them shows anything except `chooseFolder`, which the person starts with the + button.
public struct SettingsProfilesSource {
    /// The map as the file says now.
    public var map: @MainActor () -> SettingsProfiles.Map
    /// Replaces the map's entries, keeping the file's other keys. Throws when the file cannot be written.
    public var saveMap: @MainActor ([SettingsProfiles.MapRow]) throws -> Void
    /// The profiles to offer switches for: those the map names and those sessions use now. The pane adds every profile
    /// that has stored switches.
    public var profiles: @MainActor () -> [SettingsProfiles.Profile]
    /// The name as the map stores it, or nil when `text` breaks the name rule.
    public var validateName: @MainActor (String) -> String?
    /// The name rule in words, for the pane's message.
    public var nameRule: String
    /// The identity (`storeKey`) of the profile a valid name (as `validateName` gives it) names: what its tool switches
    /// are stored under, so a rename can carry them (ofs-m15).
    public var storeKey: @MainActor (_ name: String) -> String
    /// The identifier of the store that holds a profile's saved logins, by its `storeKey`; nil when it has none yet
    /// (ofs-5mq.2). The pane never shows it; it only moves it.
    public var savedStore: @MainActor (_ storeKey: String) -> UUID?
    /// Gives each profile, by its `storeKey`, the saved logins' store, or none for nil, in one write: a rename carries
    /// the logins to the new name this way, and its undo brings them back. Throws when the change cannot be saved.
    public var setSavedStores: @MainActor (_ stores: [String: UUID?]) throws -> Void
    /// Lets the person choose a folder (the app's is an open panel as a sheet on `window`), then calls back with its
    /// path, or nil when they cancel.
    public var chooseFolder: @MainActor (_ window: NSWindow, _ chosen: @escaping @MainActor (String?) -> Void) -> Void
    /// The offers of a moved folder's saved logins waiting for the person (ofs-507), one per candidate folder: the pane
    /// shows each on the new folder's row until it is answered.
    public var loginOffers: @MainActor () -> [SessionLoginOfferRow]
    /// Answers an offer as the person chose in the pane (the shell's handler, `HostShell.setLoginOfferHandler`).
    public var answerLoginOffer: @MainActor (SessionLoginOfferRow, SessionLoginOfferRow.Choice) -> Void

    public init(
        map: @escaping @MainActor () -> SettingsProfiles.Map,
        saveMap: @escaping @MainActor ([SettingsProfiles.MapRow]) throws -> Void,
        profiles: @escaping @MainActor () -> [SettingsProfiles.Profile],
        validateName: @escaping @MainActor (String) -> String?, nameRule: String,
        storeKey: @escaping @MainActor (String) -> String,
        savedStore: @escaping @MainActor (String) -> UUID? = { _ in nil },
        setSavedStores: @escaping @MainActor ([String: UUID?]) throws -> Void = { _ in },
        chooseFolder: @escaping @MainActor (NSWindow, @escaping @MainActor (String?) -> Void) -> Void = SettingsProfilesSource.openPanel,
        loginOffers: @escaping @MainActor () -> [SessionLoginOfferRow] = { [] },
        answerLoginOffer: @escaping @MainActor (SessionLoginOfferRow, SessionLoginOfferRow.Choice) -> Void = { _, _ in }
    ) {
        self.loginOffers = loginOffers
        self.answerLoginOffer = answerLoginOffer
        self.map = map
        self.saveMap = saveMap
        self.profiles = profiles
        self.validateName = validateName
        self.nameRule = nameRule
        self.storeKey = storeKey
        self.savedStore = savedStore
        self.setSavedStores = setSavedStores
        self.chooseFolder = chooseFolder
    }

    /// The standard folder chooser, as a sheet on the Settings window.
    @MainActor
    public static func openPanel(_ window: NSWindow, _ chosen: @escaping @MainActor (String?) -> Void) {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        panel.prompt = "Choose"
        panel.message = "Choose a project folder. Claude Code sessions in it, and in folders inside it, will use one profile."
        panel.beginSheetModal(for: window) { response in
            MainActor.assumeIsolated { chosen(response == .OK ? panel.url?.path : nil) }
        }
    }
}

/// Shared layout for the panes: standard controls in a vertical stack of the window's width.
@MainActor
enum SettingsLayout {
    static let width: CGFloat = 600
    static let margin: CGFloat = 20
    static var contentWidth: CGFloat { width - 2 * margin }

    static func stack(_ rows: [NSView]) -> NSStackView {
        let stack = NSStackView(views: rows)
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 10
        stack.edgeInsets = NSEdgeInsets(top: margin, left: margin, bottom: margin, right: margin)
        stack.translatesAutoresizingMaskIntoConstraints = false
        stack.widthAnchor.constraint(equalToConstant: width).isActive = true
        return stack
    }

    static func note(_ text: String) -> NSTextField {
        let field = NSTextField(wrappingLabelWithString: text)
        field.preferredMaxLayoutWidth = contentWidth
        field.font = .preferredFont(forTextStyle: .subheadline)
        field.textColor = .secondaryLabelColor
        return field
    }

    /// A line that says something went wrong; hidden while `text` is nil.
    static func problemLabel() -> NSTextField {
        let field = NSTextField(wrappingLabelWithString: "")
        field.preferredMaxLayoutWidth = contentWidth
        field.textColor = .systemRed
        field.isHidden = true
        return field
    }

    static func show(_ text: String?, in field: NSTextField) {
        field.stringValue = text ?? ""
        field.isHidden = text == nil
    }

    /// A bordered table in a scroll view of `height` and `width` (the content width unless a group's content is narrower).
    static func scrolled(_ table: NSTableView, height: CGFloat, width: CGFloat = contentWidth) -> NSScrollView {
        let scroll = NSScrollView()
        scroll.documentView = table
        scroll.hasVerticalScroller = true
        scroll.borderType = .bezelBorder
        scroll.translatesAutoresizingMaskIntoConstraints = false
        scroll.widthAnchor.constraint(equalToConstant: width).isActive = true
        scroll.heightAnchor.constraint(equalToConstant: height).isActive = true
        return scroll
    }

    static func table(columns: [(identifier: String, title: String, width: CGFloat)]) -> NSTableView {
        let table = NSTableView()
        table.usesAlternatingRowBackgroundColors = true
        table.allowsEmptySelection = true
        table.allowsMultipleSelection = false
        table.columnAutoresizingStyle = .lastColumnOnlyAutoresizingStyle
        for column in columns {
            let tableColumn = NSTableColumn(identifier: NSUserInterfaceItemIdentifier(column.identifier))
            tableColumn.title = column.title
            tableColumn.width = column.width
            table.addTableColumn(tableColumn)
        }
        return table
    }

    static func label(_ text: String, toolTip: String? = nil) -> NSTextField {
        let field = NSTextField(labelWithString: text)
        field.lineBreakMode = .byTruncatingMiddle
        field.toolTip = toolTip
        return field
    }
}

/// A pane of the Settings window.
@MainActor
protocol SettingsPaneContent: AnyObject {
    var view: NSView { get }
    /// Reads what the pane shows again (each time it is shown, and when the window becomes key).
    func refresh()
    /// Closes any help popover the pane shows (another pane is chosen, or the window closes).
    func closeHelp()
    /// Writes what a field being edited holds now, as leaving it would (another pane is chosen, or the window closes),
    /// so a typed value is never lost.
    func commitEdits()
}

extension SettingsPaneContent {
    func closeHelp() {}
    func commitEdits() {}
}

// MARK: General

/// The General pane, in three groups of rows: Sessions (how long a session is kept after Claude Code detaches, and whether
/// Quit asks first while sessions are connected, ofs-aua), 1Password (the accounts Offstage fills from, ofs-o8t) and Agent
/// passkeys (the passkeys Offstage keeps for the agent, by site, with Remove, ofs-0y0.19). Each
/// setting has one short gray line at most; the longer guidance (what the keep time does, what quitting closes, the
/// 1Password setup steps) is behind a help button on the setting's row or the group's header.
@MainActor
final class GeneralSettingsPane: SettingsPaneContent {
    static let sessionsHeading = "Sessions"
    static let keepTitle = "Keep detached sessions"
    static let keepNote = "How long tabs stay open after Claude Code disconnects."
    /// What VoiceOver calls the pop-up; it reads the chosen time after it ("Keep detached sessions for, 24 hours").
    static let keepAccessibilityLabel = "Keep detached sessions for"
    static let keepHelpTopic = "keeping detached sessions"
    static let keepHelpHeading = "Keeping detached sessions"
    /// The keep time's longer guidance, behind its row's help button. A change reaches the sessions detached already
    /// (`SessionRegistry.keepTimeChanged`), so the help says so.
    static let keepHelpParagraphs = [
        "After Claude Code exits or disconnects, Offstage keeps its session open for the time chosen here, so the agent "
            + "finds its tabs again if the session resumes. Then the session ends and its tabs close.",
        "A change applies at once, to sessions already detached as well: each is kept for the new time, counted from when "
            + "it detached.",
    ]
    /// The switch's title, which VoiceOver reads as its label too.
    static let quitWarningLabel = "Ask before quitting"
    static let quitWarningNote = "Only when sessions are connected."
    static let quitWarningHelpTopic = "asking before quitting"
    static let quitWarningHelpHeading = "Asking before quitting"
    /// What quitting does and when Quit asks, behind the switch's help button.
    static let quitWarningHelpParagraphs = [
        "Quitting Offstage closes the pages of every connected Claude Code session and stops any calls they are making. "
            + "Offstage starts again on an agent's next browser call.",
        "When this is on, Quit asks first while a session is connected; sessions kept after Claude Code disconnected don't "
            + "count. \"Don't ask again\" in that alert turns this off.",
        "Logging out, restarting and shutting down never ask.",
    ]
    /// The space between the groups.
    static let groupSpacing: CGFloat = 20

    /// What the pane says while settings.json cannot be used. The tools a profile can switch off are refused meanwhile,
    /// for every profile (ofs-dc5), so it says that too.
    static func problemText(_ problem: String) -> String {
        "\(problem). Until the file can be read, Offstage uses the defaults and refuses the tools you can switch off in "
            + "Profiles, for every profile. Changing a setting replaces the file."
    }

    let view: NSView
    let keepPopUp = NSPopUpButton(frame: .zero, pullsDown: false)
    let quitWarningSwitch = NSSwitch()
    let problem = SettingsLayout.problemLabel()
    let sessions: SettingsGroup
    let keepRow: SettingsRow
    let quitWarningRow: SettingsRow
    let passwords: PasswordsSettingsGroup
    let passkeys: PasskeysSettingsGroup
    private let store: SettingsStore
    private let log: @MainActor (String) -> Void

    init(store: SettingsStore, passwords: SettingsPasswordsSource? = nil, passkeys: SettingsPasskeysSource? = nil,
         log: @escaping @MainActor (String) -> Void) {
        self.store = store
        self.log = log
        self.passwords = PasswordsSettingsGroup(source: passwords, log: log)
        self.passkeys = PasskeysSettingsGroup(source: passkeys, log: log)
        keepPopUp.addItems(withTitles: DetachedKeep.allCases.map(\.title))
        keepRow = SettingsRow(
            title: Self.keepTitle, control: keepPopUp, note: Self.keepNote,
            help: SettingsHelpButton(topic: Self.keepHelpTopic, heading: Self.keepHelpHeading, paragraphs: Self.keepHelpParagraphs))
        quitWarningRow = SettingsRow(
            title: Self.quitWarningLabel, control: quitWarningSwitch, note: Self.quitWarningNote,
            help: SettingsHelpButton(
                topic: Self.quitWarningHelpTopic, heading: Self.quitWarningHelpHeading, paragraphs: Self.quitWarningHelpParagraphs))
        sessions = SettingsGroup(title: Self.sessionsHeading, rows: [keepRow, quitWarningRow])
        view = SettingsLayout.stack([sessions.view, problem, self.passwords.view, self.passkeys.view])
        if let stack = view as? NSStackView {
            stack.spacing = Self.groupSpacing
            stack.setCustomSpacing(10, after: sessions.view)
        }
        keepPopUp.target = self
        keepPopUp.action = #selector(keepChosen(_:))
        // VoiceOver reads each control by its row's words and the note as its help; the title beside it is its title.
        SettingsAccessibility.set(Self.keepAccessibilityLabel, help: Self.keepNote, for: keepPopUp)
        quitWarningSwitch.setAccessibilityLabel(Self.quitWarningLabel)
        quitWarningSwitch.setAccessibilityHelp(Self.quitWarningNote)
        if let title = quitWarningRow.titleLabel { quitWarningSwitch.setAccessibilityTitleUIElement(title) }
        quitWarningSwitch.target = self
        quitWarningSwitch.action = #selector(quitWarningSwitched(_:))
        refresh()
    }

    /// The pane's groups, top to bottom.
    var groups: [SettingsGroup] { [sessions, passwords.group, passkeys.group] }

    func closeHelp() {
        for button in groups.flatMap(\.helpButtons) { button.closeHelp() }
    }

    /// The 1Password group's email or short name being edited is written.
    func commitEdits() {
        passwords.commitPendingEdits()
    }

    func refresh() {
        let settings = store.current
        keepPopUp.selectItem(at: DetachedKeep.allCases.firstIndex(of: settings.detachedKeep) ?? 0)
        quitWarningSwitch.state = settings.warnsBeforeQuitting ? .on : .off
        SettingsLayout.show(store.problem.map(Self.problemText), in: problem)
        passwords.refresh()
        passkeys.refresh()
    }

    /// Whether the switch shows the quit warning on.
    var shownWarnsBeforeQuitting: Bool { quitWarningSwitch.state == .on }

    @objc func quitWarningSwitched(_ sender: Any?) {
        let isOn = shownWarnsBeforeQuitting
        do {
            try store.update { $0.warnsBeforeQuitting = isOn }
            SettingsLayout.show(nil, in: problem)
            log("settings: Quit \(isOn ? "warns" : "does not warn") while sessions are connected from now on")
        } catch {
            SettingsLayout.show("Offstage couldn't save this setting (\(error)). It applies until Offstage quits.", in: problem)
            log("settings: cannot save the quit warning: \(error)")
        }
    }

    /// The keep time the pop-up shows.
    var shownKeep: DetachedKeep { DetachedKeep.allCases[max(0, keepPopUp.indexOfSelectedItem)] }

    @objc func keepChosen(_ sender: Any?) {
        let keep = shownKeep
        do {
            try store.update { $0.detachedKeep = keep }
            SettingsLayout.show(nil, in: problem)
            log("settings: detached sessions are kept for \(keep.title) from now on")
        } catch {
            SettingsLayout.show("Offstage couldn't save this setting (\(error)). It applies until Offstage quits.", in: problem)
            log("settings: cannot save the keep time: \(error)")
        }
    }
}

// MARK: Profiles

/// The Profiles pane: the offers of a moved folder's saved logins waiting for the person (ofs-507), which folders map to
/// which profile (the profile map, with its problems), and each profile's tool switches.
///
/// **Moved Folders.** While an offer waits, a group above the folders shows one row per offer, titled with the new folder
/// (home as `~`): the offer's line beneath ("Saved logins from ~/…/old/site. That folder is gone. Use its saved logins in
/// this folder?"), then Carry Over and Not Now, each with its tooltip and a VoiceOver label naming the offer. A choice
/// answers through the source inside the Settings window's person span, and the row goes; the group goes with its last
/// row. The offer's notification's Open Settings selects its row (`select(loginOffer:)`). Settings never opens for an
/// offer by itself.
///
/// Every change is one step of the Settings window's undo manager (ofs-ml8.26; `ProfilesPaneChange`, applied by
/// `apply(_:)` in SettingsProfilesEditing.swift), and folders dropped from the Finder onto the map table are added as + adds
/// them (ofs-ml8.27).
@MainActor
final class ProfilesSettingsPane: NSObject, SettingsPaneContent, NSTableViewDataSource, NSTableViewDelegate, NSMenuDelegate,
    NSMenuItemValidation {
    static let foldersHeading = "Folders"
    /// The Folders group's one gray line.
    static let foldersNote = "Sessions in a listed folder use its profile."
    static let foldersHelpTopic = "folders and profiles"
    static let foldersHelpHeading = "How folders choose a profile"
    /// The longer guidance, behind the group's help button.
    static let foldersHelpParagraphs = [
        "Claude Code sessions in a listed folder, or in a folder inside it, use its profile, with its own logins. Every "
            + "other folder gets a profile of its own.",
        "A session started with --profile or OFFSTAGE_PROFILE uses that profile instead. A change applies to sessions "
            + "that start or reconnect from now on.",
        "You can also drag folders from the Finder into the list.",
    ]
    static let toolsHeading = "Tools"
    /// The Tools group's one gray line.
    static let toolsNote = "What the agent may do in each profile's sessions."
    static let toolsHelpTopic = "tool switches"
    static let toolsHelpHeading = "Tool switches"
    static let toolsHelpParagraphs = [
        "Evaluate lets the agent run its own JavaScript in a page of the profile. A change applies to the next call.",
    ]
    static let noProblems = "No problems in the map."
    static let movedHeading = "Moved Folders"
    static let noProfiles = "A profile appears here once a session uses it or the map names it."
    static let unusedDetail = "Has switches set; no session uses it now"

    enum Column {
        static let folder = "folder"
        static let profile = "profile"
        static let name = "name"
        static let evaluate = "evaluate"
    }

    let view: NSView
    let mapTable = SettingsLayout.table(columns: [(Column.folder, "Folder", 320), (Column.profile, "Profile", 194)])
    let toolsTable = SettingsLayout.table(columns: [(Column.name, "Profile", 394), (Column.evaluate, "Evaluate", 120)])
    let foldersGroup: SettingsGroup
    let toolsGroup: SettingsGroup
    let addRemove = NSSegmentedControl()
    /// What the last change did that the tables alone do not show: folders a drop or + found listed already, or a
    /// renamed folder's switches that did not carry over. Hidden while there is nothing to say.
    let notice = SettingsLayout.note("")
    let problemsLabel = SettingsLayout.note("")
    let noProfilesLabel = SettingsLayout.note(ProfilesSettingsPane.noProfiles)
    let problem = SettingsLayout.problemLabel()
    /// The tables' context menu: Undo and Redo, each named for the step it takes.
    let editMenu = NSMenu(title: "Profiles")
    /// Holds the Moved Folders group while an offer waits (ofs-507); hidden while none does.
    let offersContainer = NSStackView()
    /// The Moved Folders group shown now, nil while no offer waits.
    private(set) var offersGroup: SettingsGroup?
    /// The offers the group shows, in its order, and each row's Carry Over and Not Now.
    private(set) var loginOffers: [SessionLoginOfferRow] = []
    private(set) var offerButtons: [(carryOver: NSButton, notNow: NSButton)] = []
    /// The offers answered in the pane, by their wait's identifier, kept out of the group until the source drops them.
    private var answeredOffers: Set<String> = []
    /// Asks the window to fit the pane again after the Moved Folders group came, changed or went.
    var onLayoutChange: (@MainActor () -> Void)?

    /// What the tables show now.
    private(set) var map = SettingsProfiles.Map(rows: [], problems: [])
    private(set) var profiles: [SettingsProfiles.Profile] = []

    let store: SettingsStore
    let source: SettingsProfilesSource?
    let log: @MainActor (String) -> Void
    /// The window the folder chooser's sheet attaches to.
    weak var window: NSWindow?
    /// The Settings window's undo manager, which holds this pane's steps; nil leaves the changes without undo.
    weak var undoManager: UndoManager?
    /// Says a drop's outcome to VoiceOver (`announceToVoiceOver`, only while the window is on screen); tests read it here.
    var announce: @MainActor (_ text: String, _ element: NSView) -> Void = ProfilesSettingsPane.announceToVoiceOver

    init(store: SettingsStore, source: SettingsProfilesSource?, log: @escaping @MainActor (String) -> Void) {
        self.store = store
        self.source = source
        self.log = log
        // The tables fill the group's content width, so the boxes' rows line up with the other panes'.
        let tableWidth = SettingsGroup.contentWidth()
        let mapScroll = SettingsLayout.scrolled(mapTable, height: 130, width: tableWidth)
        let toolsScroll = SettingsLayout.scrolled(toolsTable, height: 130, width: tableWidth)
        for label in [notice, problemsLabel, noProfilesLabel] { label.preferredMaxLayoutWidth = tableWidth }
        let mapContent = NSStackView(views: [mapScroll, addRemove])
        mapContent.orientation = .vertical
        mapContent.alignment = .leading
        mapContent.spacing = 4
        // Each group's one gray line sits directly under the table and its buttons; what changes with the table (the
        // last change's notice, the map's problems, the empty list's words) follows it.
        foldersGroup = SettingsGroup(
            title: Self.foldersHeading,
            help: SettingsHelpButton(topic: Self.foldersHelpTopic, heading: Self.foldersHelpHeading, paragraphs: Self.foldersHelpParagraphs),
            rows: [SettingsRow(content: mapContent, note: Self.foldersNote, status: [notice, problemsLabel])])
        toolsGroup = SettingsGroup(
            title: Self.toolsHeading,
            help: SettingsHelpButton(topic: Self.toolsHelpTopic, heading: Self.toolsHelpHeading, paragraphs: Self.toolsHelpParagraphs),
            rows: [SettingsRow(content: toolsScroll, note: Self.toolsNote, status: [noProfilesLabel])])
        offersContainer.orientation = .vertical
        offersContainer.alignment = .leading
        offersContainer.isHidden = true
        view = SettingsLayout.stack([offersContainer, foldersGroup.view, toolsGroup.view, problem])
        super.init()
        if let stack = view as? NSStackView {
            stack.spacing = GeneralSettingsPane.groupSpacing
            stack.setCustomSpacing(10, after: toolsGroup.view)
        }
        notice.textColor = .labelColor
        notice.isHidden = true
        mapTable.setAccessibilityLabel("Folders and their profiles")
        toolsTable.setAccessibilityLabel("Tool switches by profile")
        toolsTable.tableColumns.last?.headerToolTip = "Lets the agent run its own JavaScript in this profile's pages"
        for table in [mapTable, toolsTable] {
            table.dataSource = self
            table.delegate = self
            table.menu = editMenu
        }
        // Folders dragged from the Finder: the table checks each drag (`validateDrop`) and refuses anything else.
        mapTable.registerForDraggedTypes([.fileURL])
        editMenu.delegate = self
        editMenu.addItem(withTitle: "Undo", action: #selector(undoStep(_:)), keyEquivalent: "").target = self
        editMenu.addItem(withTitle: "Redo", action: #selector(redoStep(_:)), keyEquivalent: "").target = self
        addRemove.segmentCount = 2
        addRemove.trackingMode = .momentary
        addRemove.segmentStyle = .smallSquare
        addRemove.setImage(NSImage(named: NSImage.addTemplateName), forSegment: 0)
        addRemove.setImage(NSImage(named: NSImage.removeTemplateName), forSegment: 1)
        addRemove.setToolTip("Add a folder", forSegment: 0)
        addRemove.setToolTip("Remove the selected folder", forSegment: 1)
        SettingsAccessibility.set("Add or remove a folder", for: addRemove)
        addRemove.target = self
        addRemove.action = #selector(addOrRemove(_:))
        refresh()
    }

    func closeHelp() {
        for button in (foldersGroup.helpButtons + toolsGroup.helpButtons) { button.closeHelp() }
    }

    func refresh() {
        map = source?.map() ?? SettingsProfiles.Map(rows: [], problems: [], lockedReason: "Profiles are not available in this run.")
        profiles = Self.merge(source?.profiles() ?? [], stored: store.current.profiles)
        mapTable.reloadData()
        toolsTable.reloadData()
        updateControls()
        refreshLoginOffers()
    }

    // MARK: Moved Folders (ofs-507)

    /// The offer's line in its row: where the logins come from, then the question.
    static func offerLine(_ offer: SessionLoginOfferRow) -> String {
        "Saved logins from \(MenuText.shortPath(offer.location, home: nil)). \(SessionLoginOfferRow.detail)"
    }

    /// The row's title: the new folder, home as `~` and shortened, or the folder's name when where it is is unknown.
    static func offerTitle(_ offer: SessionLoginOfferRow) -> String {
        offer.newLocation.map { MenuText.shortPath($0, home: nil) } ?? offer.folderName
    }

    /// Reads the offers again and rebuilds the Moved Folders group when they changed.
    func refreshLoginOffers() {
        let listed = source?.loginOffers() ?? []
        let listedIDs = Set(listed.map(PersonWait.loginOfferID))
        answeredOffers.formIntersection(listedIDs)
        let offers = listed.filter { !answeredOffers.contains(PersonWait.loginOfferID($0)) }
        guard offers != loginOffers else { return }
        loginOffers = offers
        offersGroup?.view.removeFromSuperview()
        offersGroup = nil
        offerButtons = []
        selectedOffer = nil
        if !offers.isEmpty {
            let rows = offers.enumerated().map { index, offer in offerRow(offer, index: index) }
            let group = SettingsGroup(title: Self.movedHeading, rows: rows)
            offersContainer.addArrangedSubview(group.view)
            offersGroup = group
        }
        offersContainer.isHidden = offers.isEmpty
        onLayoutChange?()
    }

    private func offerRow(_ offer: SessionLoginOfferRow, index: Int) -> SettingsRow {
        let buttons = SessionLoginOfferRow.Choice.allCases.map { choice in
            let button = NSButton(title: choice.title, target: self, action: #selector(offerAnswered(_:)))
            button.bezelStyle = .push
            button.controlSize = .small
            button.tag = index
            button.identifier = NSUserInterfaceItemIdentifier(choice.rawValue)
            button.toolTip = choice.toolTip(location: offer.location)
            SettingsAccessibility.set("\(choice.title): \(offer.prompt)", help: button.toolTip, for: button)
            return button
        }
        offerButtons.append((buttons[0], buttons[1]))
        let controls = NSStackView(views: buttons)
        controls.orientation = .horizontal
        controls.spacing = 8
        return SettingsRow(title: Self.offerTitle(offer), control: controls, note: Self.offerLine(offer))
    }

    @objc func offerAnswered(_ sender: NSButton) {
        guard let raw = sender.identifier?.rawValue, let choice = SessionLoginOfferRow.Choice(rawValue: raw) else { return }
        answer(offerAt: sender.tag, choice)
    }

    /// The person chose `choice` on row `index`: the offer is answered and its row goes.
    func answer(offerAt index: Int, _ choice: SessionLoginOfferRow.Choice) {
        guard let source, loginOffers.indices.contains(index) else { return }
        let offer = loginOffers[index]
        answeredOffers.insert(PersonWait.loginOfferID(offer))
        log("settings: the person chose \(choice.rawValue) for an offer of a moved folder's saved logins")
        source.answerLoginOffer(offer, choice)
        refreshLoginOffers()
    }

    /// Selects `offer`'s row (the offer's notification's Open Settings): the row is tinted with the accent color and its
    /// Carry Over takes the focus where the keyboard can reach buttons (Full Keyboard Access). Nothing happens for an
    /// offer the pane does not show.
    func select(loginOffer offer: SessionLoginOfferRow) {
        refreshLoginOffers()
        guard let index = loginOffers.firstIndex(of: offer) else { return }
        selectedOffer = index
        for (row, view) in (offersGroup?.rows ?? []).enumerated().map({ ($0.offset, $0.element.view) }) {
            view.wantsLayer = true
            view.layer?.cornerRadius = 6
            view.layer?.backgroundColor = row == index ? NSColor.controlAccentColor.withAlphaComponent(0.14).cgColor : nil
        }
        let button = offerButtons[index].carryOver
        window?.initialFirstResponder = button
        if let window, button.acceptsFirstResponder, !window.makeFirstResponder(button) {
            log("settings: the offer's row could not take the focus")
        }
    }

    /// The row `select(loginOffer:)` selected last (nil before, and after the rows change).
    private(set) var selectedOffer: Int?

    /// The source's profiles, then each profile with stored switches that the source did not list, by name.
    static func merge(_ listed: [SettingsProfiles.Profile], stored: [String: ProfileToolSettings]) -> [SettingsProfiles.Profile] {
        var byKey: [String: SettingsProfiles.Profile] = [:]
        for profile in listed where byKey[profile.storeKey] == nil { byKey[profile.storeKey] = profile }
        for (storeKey, settings) in stored where byKey[storeKey] == nil {
            byKey[storeKey] = SettingsProfiles.Profile(storeKey: storeKey, name: settings.name, detail: unusedDetail)
        }
        return byKey.values.sorted { ($0.name.lowercased(), $0.storeKey) < ($1.name.lowercased(), $1.storeKey) }
    }

    /// Whether the map may be changed now: there is a source and the file can be used.
    var canEditMap: Bool { source != nil && map.lockedReason == nil }

    private func updateControls() {
        let editable = canEditMap
        mapTable.isEnabled = editable
        addRemove.setEnabled(editable, forSegment: 0)
        addRemove.setEnabled(editable && mapTable.selectedRow >= 0, forSegment: 1)
        let lines = (map.lockedReason.map { [$0] } ?? []) + map.problems
        problemsLabel.stringValue = lines.isEmpty ? Self.noProblems : lines.map { "⚠︎ " + $0 }.joined(separator: "\n")
        problemsLabel.textColor = lines.isEmpty ? .secondaryLabelColor : .labelColor
        noProfilesLabel.isHidden = !profiles.isEmpty
    }

    /// Selects the first of `folders` the map lists, as the file spells it, and scrolls to it; with none listed, nothing
    /// is selected.
    func select(folders: [String]) {
        guard let index = folders.lazy.compactMap({ folder in self.map.rows.firstIndex { $0.folder == folder } }).first else {
            mapTable.deselectAll(nil)
            return
        }
        mapTable.selectRowIndexes([index], byExtendingSelection: false)
        mapTable.scrollRowToVisible(index)
    }

    // MARK: Changing the map

    @objc func addOrRemove(_ sender: NSSegmentedControl) {
        if sender.selectedSegment == 0 { addFolder() } else { removeSelectedFolder() }
    }

    /// Asks for a folder and adds it with a profile named after it; a folder already listed is selected instead.
    func addFolder() {
        guard let source, canEditMap, let window else { return }
        source.chooseFolder(window) { [weak self] path in
            guard let self, let path else { return }
            self.add(folder: (path as NSString).abbreviatingWithTildeInPath)
        }
    }

    func add(folder: String) {
        add(folders: [folder])
    }

    func removeSelectedFolder() {
        let index = mapTable.selectedRow
        guard map.rows.indices.contains(index) else { return }
        let row = map.rows[index]
        perform(ProfilesPaneChange(actionName: ProfilesPaneChange.Name.removeFolder,
                                   folders: [.init(folder: row.folder, before: row, after: nil)]))
    }

    /// The profile name typed into row `row`: saved when it keeps the rule, else put back with the rule shown. The
    /// profile's tool switches go with it (`renameChange(of:to:)`, ofs-m15).
    func rename(row: Int, to text: String) {
        guard let source, map.rows.indices.contains(row) else { return }
        guard let name = source.validateName(text.trimmingCharacters(in: .whitespaces)) else {
            SettingsLayout.show("\"\(text)\" is not a profile name: \(source.nameRule).", in: problem)
            mapTable.reloadData(forRowIndexes: [row], columnIndexes: IndexSet(integersIn: 0..<mapTable.numberOfColumns))
            return
        }
        guard name != map.rows[row].profile else { return }
        perform(renameChange(of: map.rows[row], to: name))
    }

    /// The profile name typed for `folder`, found by its key: the table may have changed between the field's edit and
    /// this call.
    func rename(folder: String, to text: String) {
        guard let row = map.rows.firstIndex(where: { $0.folder == folder }) else { return }
        rename(row: row, to: text)
    }

    /// A profile name from a folder's last component: lowercase, other characters as `-`, starting with a letter or digit.
    static func suggestedName(forFolder folder: String) -> String {
        let last = (folder as NSString).lastPathComponent.lowercased()
        let allowed = Set("abcdefghijklmnopqrstuvwxyz0123456789-_.")
        var name = String(last.map { allowed.contains($0) ? $0 : "-" })
        while let first = name.first, !(first.isLetter || first.isNumber) { name.removeFirst() }
        return name.isEmpty ? "profile" : String(name.prefix(64))
    }

    // MARK: Tool switches

    func setEvaluate(_ allowed: Bool, row: Int) {
        guard profiles.indices.contains(row) else { return }
        let profile = profiles[row]
        guard store.current.allowsEvaluate(storeKey: profile.storeKey) != allowed else {
            toolsTable.reloadData(forRowIndexes: [row], columnIndexes: IndexSet(integersIn: 0..<toolsTable.numberOfColumns))
            return
        }
        // The entry's other settings (its read-only default) stay as they are.
        var after = store.current.profiles[profile.storeKey] ?? ProfileToolSettings(name: profile.name)
        after.name = profile.name
        after.allowsEvaluate = allowed
        perform(ProfilesPaneChange(
            actionName: ProfilesPaneChange.Name.toolSwitch("Evaluate", on: allowed),
            switches: [.init(storeKey: profile.storeKey, before: store.current.profiles[profile.storeKey], after: after)]))
    }

    @objc func evaluateToggled(_ sender: NSButton) {
        setEvaluate(sender.state == .on, row: sender.tag)
    }

    /// Return or leaving the field. The save reloads the table the field is in, so it runs on the next turn of the main
    /// queue, after the field has ended editing, for the folder the row showed when the edit ended.
    @objc func profileEdited(_ sender: NSTextField) {
        let row = sender.tag, text = sender.stringValue
        guard map.rows.indices.contains(row) else { return }
        let folder = map.rows[row].folder
        DispatchQueue.main.async { [weak self] in
            MainActor.assumeIsolated { self?.rename(folder: folder, to: text) }
        }
    }

    // MARK: Undo and redo from the context menu

    @objc func undoStep(_ sender: Any?) {
        if undoManager?.canUndo == true { undoManager?.undo() }
    }

    @objc func redoStep(_ sender: Any?) {
        if undoManager?.canRedo == true { undoManager?.redo() }
    }

    /// Names the items for the steps they would take ("Undo Remove Folder"), as an Edit menu does.
    func menuNeedsUpdate(_ menu: NSMenu) {
        guard menu === editMenu else { return }
        menu.items.first { $0.action == #selector(undoStep(_:)) }?.title = undoManager?.undoMenuItemTitle ?? "Undo"
        menu.items.first { $0.action == #selector(redoStep(_:)) }?.title = undoManager?.redoMenuItemTitle ?? "Redo"
    }

    func validateMenuItem(_ menuItem: NSMenuItem) -> Bool {
        switch menuItem.action {
        case #selector(undoStep(_:))?: undoManager?.canUndo == true
        case #selector(redoStep(_:))?: undoManager?.canRedo == true
        default: true
        }
    }

    // MARK: Dropping folders

    func tableView(_ tableView: NSTableView, validateDrop info: any NSDraggingInfo, proposedRow row: Int,
                   proposedDropOperation dropOperation: NSTableView.DropOperation) -> NSDragOperation {
        let operation = dragOperation(for: info, on: tableView)
        // The whole table is the target: a drop adds rows, it does not go between or onto them.
        if !operation.isEmpty { tableView.setDropRow(-1, dropOperation: .on) }
        return operation
    }

    func tableView(_ tableView: NSTableView, acceptDrop info: any NSDraggingInfo, row: Int,
                   dropOperation: NSTableView.DropOperation) -> Bool {
        guard tableView === mapTable else { return false }
        return acceptDrop(info.draggingPasteboard)
    }

    // MARK: Tables

    func numberOfRows(in tableView: NSTableView) -> Int {
        tableView === mapTable ? map.rows.count : profiles.count
    }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        switch tableColumn?.identifier.rawValue {
        case Column.folder?:
            let folder = map.rows[row].folder
            return SettingsLayout.label(folder, toolTip: folder)
        case Column.profile?:
            let field = NSTextField(string: map.rows[row].profile ?? "")
            field.placeholderString = "profile name"
            field.isBordered = false
            field.drawsBackground = false
            field.isEditable = map.lockedReason == nil
            field.tag = row
            field.target = self
            field.action = #selector(profileEdited(_:))
            field.cell?.sendsActionOnEndEditing = true
            field.setAccessibilityLabel("Profile for \(map.rows[row].folder)")
            return field
        case Column.name?:
            let profile = profiles[row]
            return SettingsLayout.label(profile.name, toolTip: profile.detail)
        case Column.evaluate?:
            let profile = profiles[row]
            let box = NSButton(checkboxWithTitle: "", target: self, action: #selector(evaluateToggled(_:)))
            box.state = store.current.allowsEvaluate(storeKey: profile.storeKey) ? .on : .off
            box.tag = row
            SettingsAccessibility.set("Allow evaluate for profile \(profile.name)", for: box)
            return box
        default:
            return nil
        }
    }

    func tableViewSelectionDidChange(_ notification: Notification) {
        updateControls()
    }
}

// MARK: Advanced

/// The Advanced pane: what the status menu's Capabilities submenu showed until ofs-ml8.19. The launch's check of the
/// features built on private WebKit interfaces: a heading with the usable count and its one gray line, then a group with
/// one row per feature (its name on the left, its state in words beside a symbol on the right). A feature's summary is
/// its tooltip; one that is unavailable also has a help button with the summary and the reasons. A long list scrolls
/// inside the pane's fixed height.
@MainActor
final class AdvancedSettingsPane: NSObject, SettingsPaneContent {
    static let checking = "Checking capabilities…"
    /// The most the feature list shows before it scrolls, in points.
    static let listHeight: CGFloat = 340

    let view: NSView
    let heading = PersonWindowLayout.heading(AdvancedSettingsPane.checking)
    let headingNote = SettingsLayout.note("")
    /// The group of feature rows, nil while there are none; rebuilt only when the features change.
    private(set) var featureGroup: SettingsGroup?
    /// The scroll view the group sits in (zero height while there are no features).
    let listScroll = NSScrollView()
    private let listHolder = FlippedView()
    private var listHeight: NSLayoutConstraint!
    /// The height the list has now, for tests.
    var listHeightForTest: CGFloat { listHeight.constant }
    /// The feature rows the group shows now (every row but the heading).
    private(set) var featureRows: [CapabilityMenuRow] = []
    private let rows: @MainActor () -> [CapabilityMenuRow]

    init(rows: @escaping @MainActor () -> [CapabilityMenuRow]) {
        self.rows = rows
        listScroll.drawsBackground = false
        listScroll.hasVerticalScroller = true
        listScroll.autohidesScrollers = true
        listScroll.borderType = .noBorder
        listScroll.translatesAutoresizingMaskIntoConstraints = false
        listScroll.widthAnchor.constraint(equalToConstant: SettingsLayout.contentWidth).isActive = true
        listHeight = listScroll.heightAnchor.constraint(equalToConstant: 0)
        listHeight.isActive = true
        listScroll.isHidden = true
        listHolder.translatesAutoresizingMaskIntoConstraints = false
        listScroll.documentView = listHolder
        let clip = listScroll.contentView
        NSLayoutConstraint.activate([
            listHolder.topAnchor.constraint(equalTo: clip.topAnchor),
            listHolder.leadingAnchor.constraint(equalTo: clip.leadingAnchor),
            listHolder.widthAnchor.constraint(equalTo: clip.widthAnchor),
        ])
        view = SettingsLayout.stack([heading, headingNote, listScroll])
        super.init()
        (view as? NSStackView)?.setCustomSpacing(4, after: heading)
        refresh()
    }

    func refresh() {
        let all = rows()
        heading.stringValue = all.first?.title ?? Self.checking
        headingNote.stringValue = all.first?.detail ?? ""
        headingNote.isHidden = all.isEmpty
        let features = Array(all.dropFirst())
        guard features != featureRows || (featureGroup == nil) != features.isEmpty else { return }
        closeHelp()
        featureRows = features
        for old in listHolder.subviews { old.removeFromSuperview() }
        guard !features.isEmpty else {
            featureGroup = nil
            listHeight.constant = 0
            listScroll.isHidden = true
            return
        }
        let group = SettingsGroup(title: nil, rows: features.map(Self.row))
        featureGroup = group
        group.view.translatesAutoresizingMaskIntoConstraints = false
        listHolder.addSubview(group.view)
        NSLayoutConstraint.activate([
            group.view.topAnchor.constraint(equalTo: listHolder.topAnchor),
            group.view.leadingAnchor.constraint(equalTo: listHolder.leadingAnchor),
            group.view.bottomAnchor.constraint(equalTo: listHolder.bottomAnchor),
        ])
        listScroll.isHidden = false
        listHeight.constant = min(Self.listHeight, group.view.fittingSize.height)
    }

    func closeHelp() {
        for button in featureGroup?.helpButtons ?? [] { button.closeHelp() }
    }

    static func stateWords(_ mark: CapabilityMenuRow.Mark) -> String {
        switch mark {
        case .available: "Available"
        case .unprobed: "Not checked"
        case .unavailable: "Unavailable"
        }
    }

    private static func symbol(_ mark: CapabilityMenuRow.Mark) -> String {
        switch mark {
        case .available: "checkmark.circle"
        case .unprobed: "questionmark.circle"
        case .unavailable: "xmark.circle"
        }
    }

    /// The row for one feature: its name, and its state in words beside a symbol. The summary (and reasons) is the
    /// tooltip of both; an unavailable feature also has a help button that shows it.
    static func row(_ feature: CapabilityMenuRow) -> SettingsRow {
        let words = stateWords(feature.mark)
        let image = NSImageView(image: NSImage(systemSymbolName: symbol(feature.mark), accessibilityDescription: nil) ?? NSImage())
        image.setAccessibilityElement(false)
        let label = SettingsLayout.label(words, toolTip: feature.detail)
        let state = NSStackView(views: [image, label])
        state.orientation = .horizontal
        state.spacing = 4
        state.toolTip = feature.detail
        state.setAccessibilityElement(true)
        state.setAccessibilityRole(.staticText)
        state.setAccessibilityLabel(words)
        let help = feature.mark == .unavailable
            ? SettingsHelpButton(topic: feature.title, heading: feature.title,
                                 paragraphs: feature.detail.split(separator: "\n").map(String.init))
            : nil
        let row = SettingsRow(title: feature.title, control: state, help: help)
        row.titleLabel?.toolTip = feature.detail
        return row
    }
}

/// A view whose origin is at the top left, so a scroll view's document starts at its top.
final class FlippedView: NSView {
    override var isFlipped: Bool { true }
}
