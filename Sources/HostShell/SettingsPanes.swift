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

    public init(
        map: @escaping @MainActor () -> SettingsProfiles.Map,
        saveMap: @escaping @MainActor ([SettingsProfiles.MapRow]) throws -> Void,
        profiles: @escaping @MainActor () -> [SettingsProfiles.Profile],
        validateName: @escaping @MainActor (String) -> String?, nameRule: String,
        storeKey: @escaping @MainActor (String) -> String,
        savedStore: @escaping @MainActor (String) -> UUID? = { _ in nil },
        setSavedStores: @escaping @MainActor ([String: UUID?]) throws -> Void = { _ in },
        chooseFolder: @escaping @MainActor (NSWindow, @escaping @MainActor (String?) -> Void) -> Void = SettingsProfilesSource.openPanel
    ) {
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

    /// A bordered table in a scroll view of `height`, the content width.
    static func scrolled(_ table: NSTableView, height: CGFloat) -> NSScrollView {
        let scroll = NSScrollView()
        scroll.documentView = table
        scroll.hasVerticalScroller = true
        scroll.borderType = .bezelBorder
        scroll.translatesAutoresizingMaskIntoConstraints = false
        scroll.widthAnchor.constraint(equalToConstant: contentWidth).isActive = true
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
}

// MARK: General

/// The General pane: how long a session is kept after Claude Code detaches, whether Quit warns while sessions are
/// connected (ofs-aua), and the Passwords group (the 1Password accounts Offstage fills from, ofs-o8t).
@MainActor
final class GeneralSettingsPane: SettingsPaneContent {
    static let keepLabel = "Keep detached sessions for:"
    static let keepNote = "When Claude Code exits or disconnects, its Offstage session stays open this long, so the agent "
        + "finds its tabs again if the session resumes. A change applies to sessions that detach from now on."
    static let quitWarningLabel = "Warn before quitting while sessions are connected"
    static let quitWarningNote = "Quitting Offstage closes the pages of every connected Claude Code session and stops any "
        + "calls they are making; Offstage starts again on an agent's next browser call. When this is on, Quit asks first. "
        + "Logging out, restarting and shutting down never ask."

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
    let passwords: PasswordsSettingsGroup
    private let store: SettingsStore
    private let log: @MainActor (String) -> Void

    init(store: SettingsStore, passwords: SettingsPasswordsSource? = nil, log: @escaping @MainActor (String) -> Void) {
        self.store = store
        self.log = log
        self.passwords = PasswordsSettingsGroup(source: passwords, log: log)
        keepPopUp.addItems(withTitles: DetachedKeep.allCases.map(\.title))
        keepPopUp.setAccessibilityLabel("Keep detached sessions for")
        let label = NSTextField(labelWithString: Self.keepLabel)
        let row = NSStackView(views: [label, keepPopUp])
        row.orientation = .horizontal
        row.alignment = .firstBaseline
        row.spacing = 8
        let quitWarningLabel = NSTextField(labelWithString: Self.quitWarningLabel)
        let quitWarningRow = NSStackView(views: [quitWarningLabel, quitWarningSwitch])
        quitWarningRow.orientation = .horizontal
        quitWarningRow.alignment = .centerY
        quitWarningRow.spacing = 8
        let keepNote = SettingsLayout.note(Self.keepNote)
        view = SettingsLayout.stack([row, keepNote, quitWarningRow, SettingsLayout.note(Self.quitWarningNote), problem,
                                     self.passwords.view])
        if let stack = view as? NSStackView {
            stack.setCustomSpacing(18, after: keepNote)
            stack.setCustomSpacing(22, after: problem)
        }
        keepPopUp.target = self
        keepPopUp.action = #selector(keepChosen(_:))
        // VoiceOver reads the switch by the row's words, and the note as its help; the label beside it is its title.
        quitWarningSwitch.setAccessibilityLabel(Self.quitWarningLabel)
        quitWarningSwitch.setAccessibilityHelp(Self.quitWarningNote)
        quitWarningSwitch.setAccessibilityTitleUIElement(quitWarningLabel)
        quitWarningSwitch.target = self
        quitWarningSwitch.action = #selector(quitWarningSwitched(_:))
        refresh()
    }

    func refresh() {
        let settings = store.current
        keepPopUp.selectItem(at: DetachedKeep.allCases.firstIndex(of: settings.detachedKeep) ?? 0)
        quitWarningSwitch.state = settings.warnsBeforeQuitting ? .on : .off
        SettingsLayout.show(store.problem.map(Self.problemText), in: problem)
        passwords.refresh()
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

/// The Profiles pane: which folders map to which profile (the profile map, with its problems), and each profile's tool
/// switches.
///
/// Every change is one step of the Settings window's undo manager (ofs-ml8.26; `ProfilesPaneChange`, applied by
/// `apply(_:)` in SettingsProfilesEditing.swift), and folders dropped from the Finder onto the map table are added as + adds
/// them (ofs-ml8.27).
@MainActor
final class ProfilesSettingsPane: NSObject, SettingsPaneContent, NSTableViewDataSource, NSTableViewDelegate, NSMenuDelegate,
    NSMenuItemValidation {
    static let foldersHeading = "Folders"
    static let foldersNote = "Claude Code sessions in a listed folder, or in a folder inside it, use its profile, with its "
        + "own logins. Every other folder gets a profile of its own. A session started with --profile or OFFSTAGE_PROFILE "
        + "uses that profile instead. A change applies to sessions that start or reconnect from now on. You can also drag "
        + "folders from the Finder into the list."
    static let toolsHeading = "Tools"
    static let toolsNote = "What the agent may do in each profile's sessions. Evaluate runs the agent's own JavaScript in "
        + "a page. A change applies to the next call."
    static let noProblems = "No problems in the map."
    static let noProfiles = "A profile appears here once a session uses it or the map names it."
    static let unusedDetail = "Has switches set; no session uses it now"

    enum Column {
        static let folder = "folder"
        static let profile = "profile"
        static let name = "name"
        static let evaluate = "evaluate"
    }

    let view: NSView
    let mapTable = SettingsLayout.table(columns: [(Column.folder, "Folder", 360), (Column.profile, "Profile", 180)])
    let toolsTable = SettingsLayout.table(columns: [(Column.name, "Profile", 380), (Column.evaluate, "Evaluate", 120)])
    let addRemove = NSSegmentedControl()
    /// What the last change did that the tables alone do not show: folders a drop or + found listed already, or a
    /// renamed folder's switches that did not carry over. Hidden while there is nothing to say.
    let notice = SettingsLayout.note("")
    let problemsLabel = SettingsLayout.note("")
    let noProfilesLabel = SettingsLayout.note(ProfilesSettingsPane.noProfiles)
    let problem = SettingsLayout.problemLabel()
    /// The tables' context menu: Undo and Redo, each named for the step it takes.
    let editMenu = NSMenu(title: "Profiles")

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
        let foldersHeading = PersonWindowLayout.heading(Self.foldersHeading)
        let toolsHeading = PersonWindowLayout.heading(Self.toolsHeading)
        let mapScroll = SettingsLayout.scrolled(mapTable, height: 130)
        let toolsScroll = SettingsLayout.scrolled(toolsTable, height: 130)
        view = SettingsLayout.stack([
            foldersHeading, SettingsLayout.note(Self.foldersNote), mapScroll, addRemove, notice, problemsLabel,
            toolsHeading, SettingsLayout.note(Self.toolsNote), toolsScroll, noProfilesLabel, problem,
        ])
        super.init()
        if let stack = view as? NSStackView {
            stack.setCustomSpacing(4, after: mapScroll)
            stack.setCustomSpacing(18, after: problemsLabel)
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
        addRemove.setAccessibilityLabel("Add or remove a folder")
        addRemove.target = self
        addRemove.action = #selector(addOrRemove(_:))
        refresh()
    }

    func refresh() {
        map = source?.map() ?? SettingsProfiles.Map(rows: [], problems: [], lockedReason: "Profiles are not available in this run.")
        profiles = Self.merge(source?.profiles() ?? [], stored: store.current.profiles)
        mapTable.reloadData()
        toolsTable.reloadData()
        updateControls()
    }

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
        perform(ProfilesPaneChange(
            actionName: ProfilesPaneChange.Name.toolSwitch("Evaluate", on: allowed),
            switches: [.init(storeKey: profile.storeKey, before: store.current.profiles[profile.storeKey],
                             after: ProfileToolSettings(name: profile.name, allowsEvaluate: allowed))]))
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
            box.setAccessibilityLabel("Allow evaluate for profile \(profile.name)")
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
/// features built on private WebKit interfaces: a heading with the usable count, then one row per feature, its state in
/// words and its summary (and reasons, when unavailable) in the tooltip.
@MainActor
final class AdvancedSettingsPane: NSObject, SettingsPaneContent, NSTableViewDataSource, NSTableViewDelegate {
    static let checking = "Checking capabilities…"

    enum Column {
        static let feature = "feature"
        static let state = "state"
    }

    let view: NSView
    let heading = PersonWindowLayout.heading(AdvancedSettingsPane.checking)
    let headingNote = SettingsLayout.note("")
    let table = SettingsLayout.table(columns: [(Column.feature, "Feature", 380), (Column.state, "State", 160)])
    /// The feature rows the table shows now (every row but the heading).
    private(set) var featureRows: [CapabilityMenuRow] = []
    private let rows: @MainActor () -> [CapabilityMenuRow]

    init(rows: @escaping @MainActor () -> [CapabilityMenuRow]) {
        self.rows = rows
        view = SettingsLayout.stack([heading, headingNote, SettingsLayout.scrolled(table, height: 300)])
        super.init()
        table.setAccessibilityLabel("Capabilities")
        table.dataSource = self
        table.delegate = self
        refresh()
    }

    func refresh() {
        let all = rows()
        heading.stringValue = all.first?.title ?? Self.checking
        headingNote.stringValue = all.first?.detail ?? ""
        headingNote.isHidden = all.isEmpty
        featureRows = Array(all.dropFirst())
        table.reloadData()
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

    func numberOfRows(in tableView: NSTableView) -> Int { featureRows.count }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        let feature = featureRows[row]
        switch tableColumn?.identifier.rawValue {
        case Column.feature?:
            return SettingsLayout.label(feature.title, toolTip: feature.detail)
        case Column.state?:
            let words = Self.stateWords(feature.mark)
            let image = NSImageView(image: NSImage(systemSymbolName: Self.symbol(feature.mark), accessibilityDescription: nil) ?? NSImage())
            image.setAccessibilityElement(false)
            let label = SettingsLayout.label(words, toolTip: feature.detail)
            let cell = NSStackView(views: [image, label])
            cell.orientation = .horizontal
            cell.spacing = 4
            cell.setAccessibilityElement(true)
            cell.setAccessibilityRole(.staticText)
            cell.setAccessibilityLabel(words)
            return cell
        default:
            return nil
        }
    }
}
