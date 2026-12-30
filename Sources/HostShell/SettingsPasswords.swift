import AppKit

/// What the 1Password group of the General pane shows and changes (ofs-o8t). The app supplies it
/// (`SettingsPasswordsSource`): the accounts live in `credentials.json`, read, written and checked through the password
/// manager's provider, which the shell does not import.
public enum SettingsPasswords {
    /// One account as the file lists it.
    public struct Account: Equatable, Sendable {
        /// The account as the password manager shows it, or its ID.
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
        case notSetUp, needsApproval, ready, locked, unavailable

        /// The state line's first words.
        public var words: String {
            switch self {
            case .notSetUp: "Not set up"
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

/// One account's row in the 1Password group's table: the account field, the short-name field, and the status (the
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

    init(position: Int, account: SettingsPasswords.Account) {
        accountField.stringValue = account.account
        accountField.placeholderString = "Account name or ID"
        labelField.stringValue = account.label
        labelField.placeholderString = "Optional"
        for field in [accountField, labelField] {
            field.isBordered = false
            field.drawsBackground = false
            field.lineBreakMode = .byTruncatingTail
            field.cell?.sendsActionOnEndEditing = true
            field.tag = position - 1
        }
        checkLabel.isHidden = true
        checkLabel.textColor = .secondaryLabelColor
        accountField.setAccessibilityLabel("Account \(position), its name or ID as 1Password shows it")
        labelField.setAccessibilityLabel("Short name for account \(position)")
        stateLabel.setAccessibilityLabel("State of account \(position)")
        checkLabel.setAccessibilityLabel("Check result for account \(position)")
        let status = NSStackView(views: [stateLabel, checkLabel])
        status.orientation = .vertical
        status.alignment = .leading
        status.spacing = Self.statusSpacing
        accountCell = Self.cell(accountField)
        labelCell = Self.cell(labelField)
        statusCell = Self.cell(status)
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

/// The 1Password group of the General pane (ofs-o8t): the 1Password accounts Offstage fills from, in a table (account,
/// short name, status), with + and − below it and Check for the selected account. One gray line says the accounts are
/// searched together; the setup steps are behind the group's help button.
///
/// - The accounts are `credentials.json`'s list, read through the source. A change is written as soon as a field ends
///   editing (Return, Tab or leaving it) and applies to the next call, with no restart.
/// - + opens one new row, selected and focused; it is written once its account field holds a name that keeps the rules.
///   An account already listed, an empty one or one with stray white space is refused with the reason, and nothing is
///   written. − takes the selected account off the list (on the new row it only closes it).
/// - Check is the person's own first call for the selected saved account; while it runs the row says 1Password may ask
///   for approval, and afterward it shows the count it found or why it failed. One Check per account at a time.
/// - A file the pane cannot keep is never overwritten: the group shows why and offers no change.
/// - Log lines name accounts by position, never by name.
@MainActor
final class PasswordsSettingsGroup: NSObject, NSTableViewDataSource, NSTableViewDelegate {
    static let heading = "1Password"
    /// What the help button explains, for its accessibility label.
    static let helpTopic = "1Password accounts"
    /// Where 1Password shows each account's name. One phrase, so the guidance is corrected in one place.
    static let whereNamesShow = "at the top of the sidebar in the 1Password app"
    /// The group's one gray line.
    static let note = "Accounts are searched together."
    static let helpHeading = "Adding a 1Password account"
    /// The setup steps, behind the help button.
    static let helpParagraphs = [
        "1. Click +, type the account's name as 1Password shows it \(whereNamesShow), or the account's ID, and press Return.",
        "2. With the account selected, click Check. 1Password asks you to approve Offstage, once for each account.",
        "The short name (for example personal or work) is what an agent's sign-in choices show for the account; left "
            + "empty, they show the name you typed.",
    ]
    static var helpText: String { helpParagraphs.joined(separator: "\n") }
    static let accountColumn = "Account name or ID"
    static let labelColumn = "Short name"
    static let statusColumn = "Status"
    static let noAccounts = "No account yet: click + to add one."
    static let draftState = SettingsPasswords.State(kind: .notSetUp, detail: "type the account's name or ID, then press Return")
    static let checkingText = "Checking… If 1Password asks, approve Offstage there."
    static let unavailableText = "Passwords are not available in this run."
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
    /// Called when the group's height may have changed (rows added or removed, a status line grown), so the window can
    /// fit it.
    var onLayoutChange: (@MainActor () -> Void)?

    private let source: SettingsPasswordsSource?
    private let log: @MainActor (String) -> Void
    private let tableHeight: NSLayoutConstraint
    private var rowHeights: [CGFloat] = []
    private var hasBuiltRows = false
    private var stateTimer: Timer?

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

    /// Reads the accounts again. The rows are rebuilt only when the file's list changed, so a field being edited keeps
    /// its focus; the state lines are read every time.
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
        if listing.rows != saved || rows.count != saved.count + (draft == nil ? 0 : 1) || lockedChanged {
            saved = listing.rows
            rebuildRows()
        }
        updateStates()
    }

    /// Makes the rows again from the saved accounts and the new row, then selects `selection` (nil keeps the selected
    /// row where it is; the first build selects the first account, so Check is ready for it).
    private func rebuildRows(selecting selection: Int? = nil) {
        var selected = selection ?? table.selectedRow
        if !hasBuiltRows, selection == nil, selected < 0 { selected = 0 }
        hasBuiltRows = true
        let shown = saved + (draft.map { [$0] } ?? [])
        rows = shown.enumerated().map { index, account in
            let row = PasswordsAccountRow(position: index + 1, account: account)
            row.accountField.target = self
            row.accountField.action = #selector(accountEdited(_:))
            row.labelField.target = self
            row.labelField.action = #selector(labelEdited(_:))
            return row
        }
        rowHeights = []
        table.reloadData()
        if rows.indices.contains(selected) {
            table.selectRowIndexes([selected], byExtendingSelection: false)
        } else {
            table.deselectAll(nil)
        }
        updateRowHeights(force: true)
    }

    /// The state lines, the Check lines and which controls are enabled, from what is known now.
    func updateStates() {
        guard let source else { return }
        let editable = lockedReason == nil
        for (index, row) in rows.enumerated() {
            let isDraft = index >= saved.count
            let account = isDraft ? nil : saved[index].account
            let state = account.map { source.state($0) } ?? Self.draftState
            row.stateLabel.stringValue = state.line
            row.stateLabel.textColor = state.kind == .ready ? .secondaryLabelColor : .labelColor
            if let account, checking.contains(account) {
                SettingsLayout.show(Self.checkingText, in: row.checkLabel)
            } else {
                SettingsLayout.show(account.flatMap { checkOutcomes[$0] }.map(Self.checkLine), in: row.checkLabel)
            }
            row.accountField.isEditable = editable
            row.labelField.isEditable = editable
        }
        let selected = table.selectedRow
        let selectedAccount = saved.indices.contains(selected) ? saved[selected].account : nil
        checkButton.isEnabled = editable && selectedAccount.map { !checking.contains($0) } ?? false
        addRemove.setEnabled(editable && rows.indices.contains(selected), forSegment: Segment.remove)
        // VoiceOver names the account Check and − act on, by position, as each row's own labels do.
        let position = rows.indices.contains(selected) ? selected + 1 : nil
        SettingsAccessibility.set(position.map { "Check account \($0)" } ?? "Check the selected account", for: checkButton)
        let removeLabel = position.map { "Remove account \($0)" } ?? "Remove the selected account"
        if addRemove.image(forSegment: Segment.remove)?.accessibilityDescription != removeLabel {
            addRemove.setImage(Self.segmentImage(NSImage.removeTemplateName, label: removeLabel), forSegment: Segment.remove)
        }
        noAccountsLabel.isHidden = !rows.isEmpty || !editable
        addRemove.setEnabled(editable && draft == nil, forSegment: Segment.add)
        if let lockedReason {
            SettingsLayout.show("\(lockedReason). Offstage won't change the file; fix or remove it, and the accounts show "
                + "here again.", in: problem)
        }
        updateRowHeights()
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

    /// + or −.
    @objc func addOrRemove(_ sender: NSSegmentedControl) {
        if sender.selectedSegment == Segment.add { addAccount() } else { remove(row: table.selectedRow) }
    }

    /// Opens the new row (one at a time), selected, and focused when the window is on screen.
    func addAccount() {
        guard source != nil, lockedReason == nil, draft == nil else { return }
        draft = SettingsPasswords.Account(account: "")
        let index = saved.count
        rebuildRows(selecting: index)
        updateStates()
        guard let window = table.window, rows.indices.contains(index) else { return }
        table.scrollRowToVisible(index)
        _ = table.view(atColumn: 0, row: index, makeIfNecessary: true)
        window.makeFirstResponder(rows[index].accountField)
    }

    /// Return or leaving an account field. The save rebuilds the rows, so it runs on the next turn of the main queue,
    /// after the field has ended editing.
    @objc func accountEdited(_ sender: NSTextField) {
        let row = sender.tag, text = sender.stringValue
        DispatchQueue.main.async { [weak self] in
            MainActor.assumeIsolated { self?.commitAccount(row: row, text: text) }
        }
    }

    @objc func labelEdited(_ sender: NSTextField) {
        let row = sender.tag, text = sender.stringValue
        DispatchQueue.main.async { [weak self] in
            MainActor.assumeIsolated { self?.commitLabel(row: row, text: text) }
        }
    }

    /// Check, for the selected account.
    @objc func checkClicked(_ sender: Any?) {
        check(row: table.selectedRow)
    }

    /// The account typed into row `row`: written when it keeps the rules and is not listed already; otherwise the
    /// reason is shown and nothing is written (a saved row gets its account back; the new row keeps what was typed).
    func commitAccount(row: Int, text: String) {
        guard let source, lockedReason == nil, rows.indices.contains(row) else { return }
        let account = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let isDraft = row >= saved.count
        if isDraft {
            draft?.account = account
            guard !account.isEmpty else { return }
        } else if account == saved[row].account {
            rows[row].accountField.stringValue = account
            return
        }
        if let reason = account.isEmpty ? "can't be empty; use Remove to take an account off the list" : source.accountProblem(account) {
            refuse("The account \(reason).", row: row, isDraft: isDraft)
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
        if save(accounts, what: "account \(row + 1)'s name"), isDraft { draft = nil }
        refresh()
    }

    /// The short name typed into row `row`: kept with the new row until its account is written, else written when it
    /// keeps the rules.
    func commitLabel(row: Int, text: String) {
        guard let source, lockedReason == nil, rows.indices.contains(row) else { return }
        let label = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if let reason = source.labelProblem(label) {
            SettingsLayout.show("The short name \(reason).", in: problem)
            rows[row].labelField.stringValue = row < saved.count ? saved[row].label : draft?.label ?? ""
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

    /// Takes row `row` off the list (the new row is only closed). Nothing is selected afterward, so a second − does not
    /// take another account by accident.
    func remove(row: Int) {
        guard lockedReason == nil, rows.indices.contains(row) else { return }
        guard row < saved.count else {
            draft = nil
            rebuildRows(selecting: -1)
            updateStates()
            return
        }
        var accounts = saved
        let removed = accounts.remove(at: row)
        checkOutcomes[removed.account] = nil
        if save(accounts, what: "the list without account \(row + 1)") { table.deselectAll(nil) }
        refresh()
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
        if !isDraft { rows[row].accountField.stringValue = saved[row].account }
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

    func tableViewSelectionDidChange(_ notification: Notification) {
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
