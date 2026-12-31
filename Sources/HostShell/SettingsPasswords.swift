import AppKit

/// What the 1Password group of the General pane shows and changes (ofs-o8t). The app supplies it
/// (`SettingsPasswordsSource`): the accounts live in `credentials.json`, read, written and checked through the password
/// manager's provider, which the shell does not import.
public enum SettingsPasswords {
    /// One account as the file lists it.
    public struct Account: Equatable, Sendable {
        /// The account's email as the password manager lists it (its name or ID works too): whatever the person typed.
        public var account: String
        /// The person's short name for it; empty for none.
        public var label: String
        /// Where the entry was in the file's list when it was read, so a write keeps the entry's other keys; nil for an
        /// account the pane adds.
        public var fileIndex: Int?

        public init(account: String, label: String = "", fileIndex: Int? = nil) {
            self.account = account
            self.label = label
            self.fileIndex = fileIndex
        }
    }

    /// The accounts as the file says now.
    public struct Accounts: Equatable, Sendable {
        public var rows: [Account]
        /// Why the pane must not change the file (it cannot be read as it is, so a write would lose it); nil when it may.
        public var lockedReason: String?

        public init(rows: [Account], lockedReason: String? = nil) {
            self.rows = rows
            self.lockedReason = lockedReason
        }
    }

    /// An account's state, in the words the pane shows.
    public enum StateKind: String, Equatable, Sendable {
        /// `notChecked`: listed, but no call for it has succeeded in this run (no Check yet, or none answered), so nothing
        /// says yet that it works.
        case notSetUp, notChecked, needsApproval, ready, locked, unavailable

        /// The state line's first words.
        public var words: String {
            switch self {
            case .notSetUp: "Not set up"
            case .notChecked: "Not checked yet"
            case .needsApproval: "Needs approval"
            case .ready: "Ready"
            case .locked: "Locked"
            case .unavailable: "Unavailable"
            }
        }
    }

    /// An account's live state: what a call for it would meet now, read without asking the password manager.
    public struct State: Equatable, Sendable {
        public var kind: StateKind
        public var detail: String?

        public init(kind: StateKind, detail: String? = nil) {
            self.kind = kind
            self.detail = detail
        }

        /// The state line: the words, then the detail.
        public var line: String { kind.words + (detail.map { ": \($0)" } ?? "") }
    }

    /// What a Check found: a count, or why it failed.
    public enum CheckOutcome: Equatable, Sendable {
        /// The account answered and lists this many Login and Password items.
        case listed(items: Int)
        /// The call failed; the text says why and what to do.
        case failed(String)
    }
}

/// The app's side of the 1Password group. Every closure runs on the main actor, when the pane shows or the person changes
/// something; `check` is the only one that may ask the password manager (the person clicked Check), and nothing here
/// shows a window.
public struct SettingsPasswordsSource {
    /// The accounts as the file says now.
    public var accounts: @MainActor () -> SettingsPasswords.Accounts
    /// Replaces the account list, keeping the file's other keys (written atomically, 0600). Throws when the file cannot
    /// be written or must not be (its shape cannot be kept).
    public var saveAccounts: @MainActor ([SettingsPasswords.Account]) throws -> Void
    /// The live state of a listed account.
    public var state: @MainActor (_ account: String) -> SettingsPasswords.State
    /// The person's Check: the first call for a listed account (the password manager may ask them to approve Offstage).
    /// Answers counts only, never a value.
    public var check: @MainActor (_ account: String) async -> SettingsPasswords.CheckOutcome
    /// Why a text cannot be an account (words to follow "The account", never quoting it), or nil.
    public var accountProblem: @MainActor (String) -> String?
    /// Why a text cannot be a short name (words to follow "The short name"), or nil.
    public var labelProblem: @MainActor (String) -> String?

    public init(
        accounts: @escaping @MainActor () -> SettingsPasswords.Accounts,
        saveAccounts: @escaping @MainActor ([SettingsPasswords.Account]) throws -> Void,
        state: @escaping @MainActor (String) -> SettingsPasswords.State,
        check: @escaping @MainActor (String) async -> SettingsPasswords.CheckOutcome,
        accountProblem: @escaping @MainActor (String) -> String?,
        labelProblem: @escaping @MainActor (String) -> String?
    ) {
        self.accounts = accounts
        self.saveAccounts = saveAccounts
        self.state = state
        self.check = check
        self.accountProblem = accountProblem
        self.labelProblem = labelProblem
    }
}

/// One account's row in the 1Password group's table: the email field, the short-name field, and the status (the
/// account's state line and, after a Check, what it found), each in the cell view of its column. The views live as long
/// as the row, so the state lines change in place and a field being edited keeps its focus.
@MainActor
final class PasswordsAccountRow {
    /// The space between a cell's contents and the top and bottom of its row.
    static let cellInset: CGFloat = 4
    /// The space between a cell's contents and the sides of its column.
    static let cellPadding: CGFloat = 2
    static let statusSpacing: CGFloat = 2

    let accountField = NSTextField(string: "")
    let labelField = NSTextField(string: "")
    let stateLabel = PasswordsAccountRow.statusLabel()
    let checkLabel = PasswordsAccountRow.statusLabel()
    /// The cell views the table shows for this row, one per column.
    let accountCell: NSTableCellView
    let labelCell: NSTableCellView
    let statusCell: NSTableCellView
    /// The row's place in the table, from 1, which its VoiceOver labels name.
    private(set) var position = 0

    init(position: Int, account: SettingsPasswords.Account) {
        accountField.stringValue = account.account
        accountField.placeholderString = PasswordsSettingsGroup.accountColumn
        labelField.stringValue = account.label
        labelField.placeholderString = "Optional"
        for field in [accountField, labelField] {
            field.isBordered = false
            field.drawsBackground = false
            field.lineBreakMode = .byTruncatingTail
            field.cell?.sendsActionOnEndEditing = true
        }
        checkLabel.isHidden = true
        checkLabel.textColor = .secondaryLabelColor
        let status = NSStackView(views: [stateLabel, checkLabel])
        status.orientation = .vertical
        status.alignment = .leading
        status.spacing = Self.statusSpacing
        accountCell = Self.cell(accountField)
        labelCell = Self.cell(labelField)
        statusCell = Self.cell(status)
        move(to: position)
    }

    /// Gives the row its place: its VoiceOver labels name the account by position.
    func move(to position: Int) {
        guard position != self.position else { return }
        self.position = position
        accountField.setAccessibilityLabel("Email for account \(position)")
        labelField.setAccessibilityLabel("Short name for account \(position)")
        stateLabel.setAccessibilityLabel("State of account \(position)")
        checkLabel.setAccessibilityLabel("Check result for account \(position)")
    }

    /// The field of the row being edited now, if one is.
    var editingField: NSTextField? {
        [accountField, labelField].first { $0.currentEditor() != nil }
    }

    /// The row's height with the status cell `statusWidth` wide: the taller of a field and the status lines (they wrap
    /// at that width less the padding), with the cell inset above and below.
    func measureHeight(statusWidth: CGFloat) -> CGFloat {
        let width = max(20, statusWidth - 2 * Self.cellPadding)
        var status = Self.textHeight(stateLabel, width: width)
        if !checkLabel.isHidden { status += Self.statusSpacing + Self.textHeight(checkLabel, width: width) }
        return ceil(max(accountField.intrinsicContentSize.height, status)) + 2 * Self.cellInset
    }

    /// A status line: the small system font, wrapping within its column.
    private static func statusLabel() -> NSTextField {
        let field = NSTextField(wrappingLabelWithString: "")
        field.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
        return field
    }

    /// The height of `field`'s text wrapped at `width`; the field wraps at that width from now on.
    private static func textHeight(_ field: NSTextField, width: CGFloat) -> CGFloat {
        field.preferredMaxLayoutWidth = width
        return field.cell?.cellSize(forBounds: NSRect(x: 0, y: 0, width: width, height: 10_000)).height ?? 0
    }

    /// A cell view holding `content` at the top of the row, the column's width less the padding.
    private static func cell(_ content: NSView) -> NSTableCellView {
        let cell = NSTableCellView()
        content.translatesAutoresizingMaskIntoConstraints = false
        cell.addSubview(content)
        NSLayoutConstraint.activate([
            content.leadingAnchor.constraint(equalTo: cell.leadingAnchor, constant: cellPadding),
            content.trailingAnchor.constraint(equalTo: cell.trailingAnchor, constant: -cellPadding),
            content.topAnchor.constraint(equalTo: cell.topAnchor, constant: cellInset),
        ])
        if let field = content as? NSTextField { cell.textField = field }
        return cell
    }
}

/// The 1Password group of the General pane (ofs-o8t): the 1Password accounts Offstage fills from, in a table (email,
/// short name, status), with + and − below it and Check for the selected account. One gray line says the accounts are
/// searched together; the setup steps are behind the group's help button.
///
/// - The accounts are `credentials.json`'s list, read through the source. Each is entered by its email as 1Password
///   lists it (whatever the person types is kept: the password manager also takes an account's name or ID).
/// - No Return is needed: a field's text is written when the field ends editing (Return, Tab or leaving it), and also
///   when the person clicks Check, + or −, selects another row, switches pane or closes the window, so a typed value is
///   never lost. A change applies to the next call, with no restart.
/// - Saving never ends the person's editing or moves focus: a write or the state refresh changes only the rows and
///   fields that differ, leaves a field being edited alone, and adds or removes a row without reloading the others.
/// - + opens one new row, selected and focused; it is written once its email field holds an account that keeps the
///   rules. An account already listed, an empty one or one with stray white space is refused with the reason, and
///   nothing is written. − takes the selected account off the list (on the new row it only closes it).
/// - Check is the person's own first call for the selected account (the new row is written first); while it runs the
///   row says 1Password may ask for approval, and afterward it shows the count it found or why it failed. One Check per
///   account at a time. Until a call for an account succeeds, its state reads not checked yet.
/// - A file the pane cannot keep is never overwritten: the group shows why and offers no change.
/// - Log lines name accounts by position, never by name.
@MainActor
final class PasswordsSettingsGroup: NSObject, NSTableViewDataSource, NSTableViewDelegate, NSTextFieldDelegate {
    static let heading = "1Password"
    /// What the help button explains, for its accessibility label.
    static let helpTopic = "1Password accounts"
    /// Where 1Password lists each account's email. One phrase, so the guidance is corrected in one place.
    static let whereEmailsShow = "the account menu > Manage Accounts…, under the account's name"
    /// The 1Password setting the SDK needs.
    static let integrationSetting = "Integrate with 1Password SDKs"
    /// The group's one gray line.
    static let note = "Accounts are searched together."
    static let helpHeading = "Adding a 1Password account"
    /// The setup steps, behind the help button.
    static let helpParagraphs = [
        "1. In 1Password, turn on “\(integrationSetting)” in Settings > Developer.",
        "2. Click + and type the account's email as 1Password lists it: \(whereEmailsShow).",
        "3. Click Check. 1Password asks you to approve Offstage, once for each account.",
        "The short name (for example personal or work) is what an agent's sign-in choices show for the account; left "
            + "empty, they show the email.",
    ]
    static var helpText: String { helpParagraphs.joined(separator: "\n") }
    static let accountColumn = "Email"
    static let labelColumn = "Short name"
    static let statusColumn = "Status"
    static let noAccounts = "No account yet: click + and type its email."
    static let draftState = SettingsPasswords.State(kind: .notSetUp, detail: "type the account's email")
    static let checkingText = "Checking… If 1Password asks, approve Offstage there."
    static let unavailableText = "Passwords are not available in this run."
    /// The refusal for an email emptied on a saved row.
    static let emptyAccount = "The email can't be empty; click − to take the account off the list."
    static let accountWidth: CGFloat = 170
    static let labelWidth: CGFloat = 100
    /// The most rows the table shows before it scrolls.
    static let visibleRows = 5
    /// The table's height with no row: room for the empty note.
    static let emptyRowsHeight: CGFloat = 26

    enum Column {
        static let account = "account"
        static let label = "label"
        static let status = "status"
    }

    /// The segments of the + and − control.
    enum Segment {
        static let add = 0
        static let remove = 1
    }

    static let addLabel = "Add a 1Password account"

    /// The group box, its header and help button, and the one row holding the table.
    let group: SettingsGroup
    let view: NSStackView
    let help: SettingsHelpButton
    let table: NSTableView
    let tableScroll: NSScrollView
    /// The table with the empty note over it.
    let tableArea = NSView()
    /// + and − at the leading end, Check at the trailing end.
    let buttonsStrip = NSStackView()
    /// + and −, as the Profiles pane has them under its folders.
    let addRemove = NSSegmentedControl()
    let checkButton = NSButton(title: "Check", target: nil, action: nil)
    let noAccountsLabel = NSTextField(labelWithString: PasswordsSettingsGroup.noAccounts)
    let problem = SettingsLayout.problemLabel()
    /// The rows shown now: one per saved account, then the new row while there is one.
    private(set) var rows: [PasswordsAccountRow] = []
    /// The accounts as the file said at the last refresh.
    private(set) var saved: [SettingsPasswords.Account] = []
    /// The new row's texts, until its account is written.
    private(set) var draft: SettingsPasswords.Account?
    /// Why the file must not be changed, from the last refresh.
    private(set) var lockedReason: String?
    /// The Checks running now and the last outcome of each, by account.
    private(set) var checking: Set<String> = []
    private(set) var checkOutcomes: [String: SettingsPasswords.CheckOutcome] = [:]
    /// The task of the last Check started, so a test can wait for it.
    private(set) var lastCheck: Task<Void, Never>?
    /// How many times the table reloaded every row (the first build, a file changed elsewhere, a lock); a test checks
    /// that a save or a refresh does not.
    private(set) var reloads = 0
    /// Called when the group's height may have changed (rows added or removed, a status line grown), so the window can
    /// fit it.
    var onLayoutChange: (@MainActor () -> Void)?

    private let source: SettingsPasswordsSource?
    private let log: @MainActor (String) -> Void
    private let tableHeight: NSLayoutConstraint
    private var rowHeights: [CGFloat] = []
    private var hasBuiltRows = false
    private var stateTimer: Timer?

    /// A field being edited, by the account its row shows, so it can be found again after the rows are made anew.
    private struct EditingSpot {
        enum Row: Equatable {
            case saved(String)
            case draft
        }

        var row: Row
        var isAccount: Bool
        var text: String
    }

    init(source: SettingsPasswordsSource?, log: @escaping @MainActor (String) -> Void) {
        self.source = source
        self.log = log
        let width = SettingsGroup.contentWidth()
        table = SettingsLayout.table(columns: [
            (Column.account, Self.accountColumn, Self.accountWidth),
            (Column.label, Self.labelColumn, Self.labelWidth),
            (Column.status, Self.statusColumn, width - Self.accountWidth - Self.labelWidth - 16),
        ])
        tableScroll = NSScrollView()
        tableScroll.documentView = table
        tableScroll.hasVerticalScroller = true
        tableScroll.autohidesScrollers = true
        tableScroll.borderType = .bezelBorder
        // Tiled once at its width now, so the status column has its final width before any row is measured: the rows'
        // heights follow how the status lines wrap in it.
        tableScroll.frame = NSRect(x: 0, y: 0, width: width, height: 200)
        tableScroll.tile()
        table.sizeLastColumnToFit()
        tableScroll.translatesAutoresizingMaskIntoConstraints = false
        tableHeight = tableScroll.heightAnchor.constraint(equalToConstant: Self.emptyRowsHeight)
        tableArea.translatesAutoresizingMaskIntoConstraints = false
        tableArea.addSubview(tableScroll)
        noAccountsLabel.textColor = .secondaryLabelColor
        noAccountsLabel.translatesAutoresizingMaskIntoConstraints = false
        tableArea.addSubview(noAccountsLabel)
        NSLayoutConstraint.activate([
            tableArea.widthAnchor.constraint(equalToConstant: width),
            tableScroll.leadingAnchor.constraint(equalTo: tableArea.leadingAnchor),
            tableScroll.trailingAnchor.constraint(equalTo: tableArea.trailingAnchor),
            tableScroll.topAnchor.constraint(equalTo: tableArea.topAnchor),
            tableScroll.bottomAnchor.constraint(equalTo: tableArea.bottomAnchor),
            tableHeight,
            noAccountsLabel.centerXAnchor.constraint(equalTo: tableArea.centerXAnchor),
            noAccountsLabel.centerYAnchor.constraint(equalTo: tableArea.centerYAnchor,
                                                     constant: (table.headerView?.frame.height ?? 0) / 2),
        ])

        checkButton.bezelStyle = .push
        SettingsAccessibility.set("Check the selected account", for: checkButton)
        checkButton.toolTip = "Ask 1Password for the selected account's logins now (it may ask you to approve Offstage)"
        addRemove.segmentCount = 2
        addRemove.trackingMode = .momentary
        addRemove.segmentStyle = .smallSquare
        // VoiceOver reads each segment by its picture's description, and its tooltip as help.
        addRemove.setImage(Self.segmentImage(NSImage.addTemplateName, label: Self.addLabel), forSegment: Segment.add)
        addRemove.setImage(Self.segmentImage(NSImage.removeTemplateName, label: "Remove the selected account"), forSegment: Segment.remove)
        addRemove.setToolTip("Add an account", forSegment: Segment.add)
        addRemove.setToolTip("Take the selected account off the list", forSegment: Segment.remove)
        SettingsAccessibility.set("Add or remove a 1Password account", for: addRemove)
        buttonsStrip.orientation = .horizontal
        buttonsStrip.alignment = .centerY
        buttonsStrip.distribution = .gravityAreas
        buttonsStrip.addView(addRemove, in: .leading)
        buttonsStrip.addView(checkButton, in: .trailing)
        buttonsStrip.translatesAutoresizingMaskIntoConstraints = false
        buttonsStrip.widthAnchor.constraint(equalToConstant: width).isActive = true
        problem.preferredMaxLayoutWidth = width

        let content = NSStackView(views: [tableArea, buttonsStrip, problem])
        content.orientation = .vertical
        content.alignment = .leading
        content.spacing = 6
        content.setCustomSpacing(4, after: tableArea)
        help = SettingsHelpButton(topic: Self.helpTopic, heading: Self.helpHeading, paragraphs: Self.helpParagraphs)
        group = SettingsGroup(title: Self.heading, help: help, rows: [SettingsRow(content: content, note: Self.note)])
        view = group.view
        super.init()
        table.setAccessibilityLabel("1Password accounts")
        table.dataSource = self
        table.delegate = self
        tableArea.isHidden = source == nil
        buttonsStrip.isHidden = source == nil
        addRemove.target = self
        addRemove.action = #selector(addOrRemove(_:))
        checkButton.target = self
        checkButton.action = #selector(checkClicked(_:))
        refresh()
        // The state lines follow the accounts while the window is on screen (an agent's call can make one ready).
        stateTimer = Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { [weak self] timer in
            guard let self else {
                timer.invalidate()
                return
            }
            MainActor.assumeIsolated {
                if self.view.window?.isVisible == true { self.updateStates() }
            }
        }
    }

    /// Reads the accounts again. While the file lists as many accounts as there are saved rows, the rows stay and only
    /// the fields that differ change (never one being edited); the rows are made anew only when the file's list grew or
    /// shrank elsewhere or the file became usable or unusable, and then a field being edited gets its focus and text back.
    /// The state lines are read every time.
    func refresh() {
        guard let source else {
            SettingsLayout.show(Self.unavailableText, in: problem)
            problem.textColor = .secondaryLabelColor
            addRemove.setEnabled(false, forSegment: Segment.add)
            addRemove.setEnabled(false, forSegment: Segment.remove)
            checkButton.isEnabled = false
            noAccountsLabel.isHidden = true
            return
        }
        let listing = source.accounts()
        let lockedChanged = listing.lockedReason != lockedReason
        lockedReason = listing.lockedReason
        if lockedChanged, lockedReason == nil { SettingsLayout.show(nil, in: problem) }
        if !hasBuiltRows || lockedChanged || listing.rows.count != saved.count || rows.count != saved.count + (draft == nil ? 0 : 1) {
            let spot = editingSpot()
            saved = listing.rows
            rebuildRows()
            if let spot { restore(spot) }
        } else {
            saved = listing.rows
            updateRowsInPlace()
        }
        updateStates()
    }

    /// The saved rows' fields set to the file's texts where they differ, except a field being edited.
    private func updateRowsInPlace() {
        for (row, account) in zip(rows, saved) {
            for (field, text) in [(row.accountField, account.account), (row.labelField, account.label)]
            where field.currentEditor() == nil && field.stringValue != text {
                field.stringValue = text
            }
        }
    }

    /// Makes the rows again from the saved accounts and the new row, then selects `selection` (nil keeps the selected
    /// row where it is; the first build selects the first account, so Check is ready for it).
    private func rebuildRows(selecting selection: Int? = nil) {
        var selected = selection ?? table.selectedRow
        if !hasBuiltRows, selection == nil, selected < 0 { selected = 0 }
        hasBuiltRows = true
        let shown = saved + (draft.map { [$0] } ?? [])
        rows = shown.enumerated().map { index, account in makeRow(position: index + 1, account: account) }
        rowHeights = []
        reloads += 1
        table.reloadData()
        if rows.indices.contains(selected) {
            table.selectRowIndexes([selected], byExtendingSelection: false)
        } else {
            table.deselectAll(nil)
        }
        updateRowHeights(force: true)
    }

    private func makeRow(position: Int, account: SettingsPasswords.Account) -> PasswordsAccountRow {
        let row = PasswordsAccountRow(position: position, account: account)
        row.accountField.target = self
        row.accountField.action = #selector(accountEdited(_:))
        row.accountField.delegate = self
        row.labelField.target = self
        row.labelField.action = #selector(labelEdited(_:))
        row.labelField.delegate = self
        return row
    }

    /// The field being edited now, by its row's account, with the text typed so far.
    private func editingSpot() -> EditingSpot? {
        for (index, row) in rows.enumerated() {
            guard let field = row.editingField else { continue }
            let key: EditingSpot.Row = saved.indices.contains(index) ? .saved(saved[index].account) : .draft
            return EditingSpot(row: key, isAccount: field === row.accountField, text: field.stringValue)
        }
        return nil
    }

    /// Puts the focus back in the field `spot` names, with its text, when its row is still shown.
    private func restore(_ spot: EditingSpot) {
        let index: Int? = switch spot.row {
        case .saved(let account): saved.firstIndex { $0.account == account }
        case .draft: draft == nil ? nil : saved.count
        }
        guard let index, rows.indices.contains(index), let window = table.window else { return }
        let field = spot.isAccount ? rows[index].accountField : rows[index].labelField
        _ = table.view(atColumn: spot.isAccount ? 0 : 1, row: index, makeIfNecessary: true)
        field.stringValue = spot.text
        guard window.makeFirstResponder(field) else { return }
        field.currentEditor()?.selectedRange = NSRange(location: (spot.text as NSString).length, length: 0)
    }

    /// The state lines, the Check lines and which controls are enabled, from what is known now. Never touches a field's
    /// text, so a field being edited keeps its editor.
    func updateStates() {
        guard let source else { return }
        let editable = lockedReason == nil
        for (index, row) in rows.enumerated() {
            let isDraft = index >= saved.count
            let account = isDraft ? nil : saved[index].account
            let state = account.map { source.state($0) } ?? Self.draftState
            if row.stateLabel.stringValue != state.line { row.stateLabel.stringValue = state.line }
            row.stateLabel.textColor = state.kind == .ready ? .secondaryLabelColor : .labelColor
            if let account, checking.contains(account) {
                SettingsLayout.show(Self.checkingText, in: row.checkLabel)
            } else {
                SettingsLayout.show(account.flatMap { checkOutcomes[$0] }.map(Self.checkLine), in: row.checkLabel)
            }
            for field in [row.accountField, row.labelField] where field.isEditable != editable {
                field.isEditable = editable
            }
        }
        if let lockedReason {
            SettingsLayout.show("\(lockedReason). Offstage won't change the file; fix or remove it, and the accounts show "
                + "here again.", in: problem)
        }
        updateControls()
        updateRowHeights()
    }

    /// Which of Check, + and − are enabled, and their VoiceOver labels, for the selected row. Check and + also work on
    /// the new row once its email field holds text: the click writes it first.
    private func updateControls() {
        guard source != nil else { return }
        let editable = lockedReason == nil
        let selected = table.selectedRow
        let draftTyped = draft != nil && !typedDraftAccount.isEmpty
        if saved.indices.contains(selected) {
            checkButton.isEnabled = editable && !checking.contains(saved[selected].account)
        } else {
            checkButton.isEnabled = editable && selected == saved.count && draftTyped
        }
        addRemove.setEnabled(editable && rows.indices.contains(selected), forSegment: Segment.remove)
        addRemove.setEnabled(editable && (draft == nil || draftTyped), forSegment: Segment.add)
        // VoiceOver names the account Check and − act on, by position, as each row's own labels do.
        let position = rows.indices.contains(selected) ? selected + 1 : nil
        SettingsAccessibility.set(position.map { "Check account \($0)" } ?? "Check the selected account", for: checkButton)
        let removeLabel = position.map { "Remove account \($0)" } ?? "Remove the selected account"
        if addRemove.image(forSegment: Segment.remove)?.accessibilityDescription != removeLabel {
            addRemove.setImage(Self.segmentImage(NSImage.removeTemplateName, label: removeLabel), forSegment: Segment.remove)
        }
        noAccountsLabel.isHidden = !rows.isEmpty || !editable
    }

    /// What the new row's email field holds now, typed or written, trimmed; empty without a new row.
    private var typedDraftAccount: String {
        guard draft != nil, let row = rows.last else { return "" }
        return row.accountField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Measures the rows again and, when a height changed, tells the table and fits the table's height to its rows (up
    /// to `visibleRows`; more scroll), then asks the window to fit.
    private func updateRowHeights(force: Bool = false) {
        // A status cell is as wide as its column; a point to spare, so a line never wraps where the measure said it
        // would not.
        let statusWidth = (table.tableColumns.last?.width ?? 200) - 1
        let heights = rows.map { $0.measureHeight(statusWidth: statusWidth) }
        guard force || heights != rowHeights else { return }
        rowHeights = heights
        if !rows.isEmpty { table.noteHeightOfRows(withIndexesChanged: IndexSet(integersIn: 0..<rows.count)) }
        // The table's own height for its rows, with the padding its style puts above and below them; past
        // `visibleRows` the rest scroll.
        var rowsHeight = rows.isEmpty ? Self.emptyRowsHeight : table.intrinsicContentSize.height
        if rows.count > Self.visibleRows {
            rowsHeight -= table.rect(ofRow: rows.count - 1).maxY - table.rect(ofRow: Self.visibleRows - 1).maxY
        }
        let contentHeight = (table.headerView?.frame.height ?? 0) + rowsHeight
        let frame = NSScrollView.frameSize(
            forContentSize: NSSize(width: SettingsGroup.contentWidth(), height: contentHeight), horizontalScrollerClass: nil,
            verticalScrollerClass: nil, borderType: tableScroll.borderType, controlSize: .regular, scrollerStyle: .overlay)
        let height = ceil(frame.height)
        guard tableHeight.constant != height else { return }
        tableHeight.constant = height
        onLayoutChange?()
    }

    /// What the Check line says about an outcome: counts only.
    static func checkLine(_ outcome: SettingsPasswords.CheckOutcome) -> String {
        switch outcome {
        case .listed(let items):
            "Checked: 1Password answered and lists \(items) login\(items == 1 ? "" : "s") in this account."
        case .failed(let reason):
            "Check failed: \(reason)."
        }
    }

    // MARK: Changes

    /// + or −. Which segment was clicked is read first: the write below updates the control (its − label follows the
    /// selection), which can clear a momentary control's selected segment.
    @objc func addOrRemove(_ sender: NSSegmentedControl) {
        addOrRemove(segment: sender.selectedSegment)
    }

    /// + (`Segment.add`) or − (any other segment), after writing a field being edited.
    func addOrRemove(segment: Int) {
        commitPendingEdits()
        if segment == Segment.add { addAccount() } else { remove(row: table.selectedRow) }
    }

    /// Writes the text of the field being edited now, as leaving it would: before Check, + and −, another row, another
    /// pane or a closed window, so a typed value is never lost. The field keeps its editor (and its text when refused).
    func commitPendingEdits() {
        for (index, row) in rows.enumerated() {
            guard let field = row.editingField else { continue }
            if field === row.accountField {
                commitAccount(row: index, text: field.stringValue)
            } else {
                commitLabel(row: index, text: field.stringValue)
            }
            return
        }
    }

    /// Opens the new row (one at a time; a new row with an email typed is written first), selected, and focused when the
    /// window is on screen. The other rows stay as they are: a field being edited there keeps its editor.
    func addAccount() {
        guard source != nil, lockedReason == nil else { return }
        if draft != nil, !typedDraftAccount.isEmpty { commitAccount(row: saved.count, text: typedDraftAccount) }
        guard draft == nil, rows.count == saved.count else { return }
        let account = SettingsPasswords.Account(account: "")
        draft = account
        let index = rows.count
        rows.append(makeRow(position: index + 1, account: account))
        table.insertRows(at: [index], withAnimation: [])
        table.selectRowIndexes([index], byExtendingSelection: false)
        updateStates()
        guard let window = table.window else { return }
        table.scrollRowToVisible(index)
        _ = table.view(atColumn: 0, row: index, makeIfNecessary: true)
        window.makeFirstResponder(rows[index].accountField)
    }

    /// Return or leaving an email field. Written on the next turn of the main queue, after the field has ended editing;
    /// the row is found by its field then, so a row removed meanwhile writes nothing.
    @objc func accountEdited(_ sender: NSTextField) {
        let text = sender.stringValue
        DispatchQueue.main.async { [weak self, weak sender] in
            MainActor.assumeIsolated {
                guard let self, let sender, let row = self.rows.firstIndex(where: { $0.accountField === sender }) else { return }
                self.commitAccount(row: row, text: text)
            }
        }
    }

    @objc func labelEdited(_ sender: NSTextField) {
        let text = sender.stringValue
        DispatchQueue.main.async { [weak self, weak sender] in
            MainActor.assumeIsolated {
                guard let self, let sender, let row = self.rows.firstIndex(where: { $0.labelField === sender }) else { return }
                self.commitLabel(row: row, text: text)
            }
        }
    }

    /// Typing in a field: Check and + follow whether the new row's email holds text.
    func controlTextDidChange(_ notification: Notification) {
        updateControls()
    }

    /// Check, for the selected account; a field being edited (the new row's email included) is written first.
    @objc func checkClicked(_ sender: Any?) {
        commitPendingEdits()
        let selected = table.selectedRow
        if selected == saved.count, draft != nil, !typedDraftAccount.isEmpty {
            commitAccount(row: selected, text: typedDraftAccount)
        }
        check(row: selected)
    }

    /// The account typed into row `row`: written when it keeps the rules and is not listed already; otherwise the
    /// reason is shown and nothing is written (a saved row gets its account back once its field is no longer edited;
    /// the new row keeps what was typed).
    func commitAccount(row: Int, text: String) {
        guard let source, lockedReason == nil, rows.indices.contains(row) else { return }
        let account = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let isDraft = row >= saved.count
        if isDraft {
            draft?.account = account
            guard !account.isEmpty else { return }
        } else if account == saved[row].account {
            setUnlessEditing(rows[row].accountField, to: account)
            return
        }
        if account.isEmpty {
            refuse(Self.emptyAccount, row: row, isDraft: isDraft)
            return
        }
        if let reason = source.accountProblem(account) {
            refuse("The email \(reason).", row: row, isDraft: isDraft)
            return
        }
        if let other = saved.indices.first(where: { $0 != row && saved[$0].account == account }) {
            refuse("That account is listed already (row \(other + 1)).", row: row, isDraft: isDraft)
            return
        }
        var accounts = saved
        if isDraft {
            accounts.append(SettingsPasswords.Account(account: account, label: draft?.label ?? ""))
        } else {
            checkOutcomes[saved[row].account] = nil
            accounts[row].account = account
        }
        if save(accounts, what: "account \(row + 1)'s email") {
            // The file lists them now. The new row becomes a saved row in place (the same row views, so a field being
            // edited elsewhere keeps its editor); `refresh` reads the file back for the rows' places in it.
            saved = accounts
            if isDraft { draft = nil }
        }
        refresh()
    }

    /// The short name typed into row `row`: kept with the new row until its account is written, else written when it
    /// keeps the rules.
    func commitLabel(row: Int, text: String) {
        guard let source, lockedReason == nil, rows.indices.contains(row) else { return }
        let label = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if let reason = source.labelProblem(label) {
            SettingsLayout.show("The short name \(reason).", in: problem)
            setUnlessEditing(rows[row].labelField, to: row < saved.count ? saved[row].label : draft?.label ?? "")
            return
        }
        guard row < saved.count else {
            draft?.label = label
            return
        }
        guard label != saved[row].label else { return }
        var accounts = saved
        accounts[row].label = label
        save(accounts, what: "account \(row + 1)'s short name")
        refresh()
    }

    /// Takes row `row` off the list (the new row is only closed), removing only that row from the table. Nothing is
    /// selected afterward, so a second − does not take another account by accident.
    func remove(row: Int) {
        guard lockedReason == nil, rows.indices.contains(row) else { return }
        guard row < saved.count else {
            draft = nil
            removeRow(at: row)
            updateStates()
            return
        }
        var accounts = saved
        let removed = accounts.remove(at: row)
        checkOutcomes[removed.account] = nil
        if save(accounts, what: "the list without account \(row + 1)") { removeRow(at: row) }
        refresh()
    }

    /// Removes one row from the table without reloading the others, renumbers the rest, and selects nothing.
    private func removeRow(at index: Int) {
        rows.remove(at: index)
        if index < saved.count { saved.remove(at: index) }
        if rowHeights.indices.contains(index) { rowHeights.remove(at: index) }
        table.removeRows(at: [index], withAnimation: [])
        for (offset, row) in rows.enumerated() { row.move(to: offset + 1) }
        table.deselectAll(nil)
        updateRowHeights(force: true)
    }

    /// The person's Check for saved row `row`: runs the source's check, then shows its outcome and the new state.
    func check(row: Int) {
        guard let source, lockedReason == nil, saved.indices.contains(row) else { return }
        let account = saved[row].account
        guard !checking.contains(account) else { return }
        checking.insert(account)
        updateStates()
        log("settings: checking 1Password account \(row + 1)")
        lastCheck = Task { [weak self] in
            let outcome = await source.check(account)
            guard let self else { return }
            self.checking.remove(account)
            self.checkOutcomes[account] = outcome
            let position = (self.saved.firstIndex { $0.account == account } ?? row) + 1
            switch outcome {
            case .listed(let items): self.log("settings: 1Password account \(position) checked, \(items) items listed")
            case .failed: self.log("settings: 1Password account \(position) check failed")
            }
            self.updateStates()
        }
    }

    private func refuse(_ reason: String, row: Int, isDraft: Bool) {
        SettingsLayout.show(reason, in: problem)
        if !isDraft { setUnlessEditing(rows[row].accountField, to: saved[row].account) }
    }

    /// Sets a field's text unless the person is editing it (their text stays until they leave the field).
    private func setUnlessEditing(_ field: NSTextField, to text: String) {
        guard field.currentEditor() == nil, field.stringValue != text else { return }
        field.stringValue = text
    }

    /// Writes `accounts`; on failure says so and leaves the file as it was.
    @discardableResult
    private func save(_ accounts: [SettingsPasswords.Account], what: String) -> Bool {
        guard let source else { return false }
        do {
            try source.saveAccounts(accounts)
            SettingsLayout.show(nil, in: problem)
            log("settings: 1Password accounts saved (\(what)), \(accounts.count) listed")
            return true
        } catch {
            SettingsLayout.show("Offstage couldn't save the accounts (\(error)).", in: problem)
            log("settings: cannot save the 1Password accounts (\(what)): \(error)")
            return false
        }
    }

    // MARK: Table

    func numberOfRows(in tableView: NSTableView) -> Int { rows.count }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        guard rows.indices.contains(row) else { return nil }
        switch tableColumn?.identifier.rawValue {
        case Column.account?: return rows[row].accountCell
        case Column.label?: return rows[row].labelCell
        case Column.status?: return rows[row].statusCell
        default: return nil
        }
    }

    func tableView(_ tableView: NSTableView, heightOfRow row: Int) -> CGFloat {
        rowHeights.indices.contains(row) ? rowHeights[row] : tableView.rowHeight
    }

    /// Another row selected: a field being edited is written first.
    func tableViewSelectionDidChange(_ notification: Notification) {
        commitPendingEdits()
        updateStates()
    }

    /// A column can change width during the window's own layout, so the rows are measured again (and the window
    /// refitted) on the next turn of the main queue, not inside that layout.
    func tableViewColumnDidResize(_ notification: Notification) {
        DispatchQueue.main.async { [weak self] in
            MainActor.assumeIsolated { self?.updateRowHeights() }
        }
    }

    // MARK: Building

    /// A copy of a standard template image (+ or −) described as `label`, which VoiceOver reads for its segment.
    private static func segmentImage(_ name: NSImage.Name, label: String) -> NSImage? {
        let image = NSImage(named: name)?.copy() as? NSImage
        image?.accessibilityDescription = label
        return image
    }
}
