import AppKit

/// What the Passwords group of the General pane shows and changes (ofs-o8t). The app supplies it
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

/// The app's side of the Passwords group. Every closure runs on the main actor, when the pane shows or the person changes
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

/// One account's row in the Passwords group: the account field, the short-name field, Check and Remove on one line,
/// then the account's state line and, after a Check, what it found.
@MainActor
final class PasswordsAccountRow {
    static let accountWidth: CGFloat = 250
    static let labelWidth: CGFloat = 130

    let view: NSStackView
    let accountField = NSTextField(string: "")
    let labelField = NSTextField(string: "")
    let checkButton = NSButton(title: "Check", target: nil, action: nil)
    let removeButton = NSButton(title: "Remove", target: nil, action: nil)
    let stateLabel = SettingsLayout.note("")
    let checkLabel = SettingsLayout.note("")

    init(position: Int, account: SettingsPasswords.Account) {
        accountField.stringValue = account.account
        accountField.placeholderString = "Account name or ID"
        accountField.widthAnchor.constraint(equalToConstant: Self.accountWidth).isActive = true
        accountField.cell?.sendsActionOnEndEditing = true
        accountField.lineBreakMode = .byTruncatingTail
        labelField.stringValue = account.label
        labelField.placeholderString = "Optional"
        labelField.widthAnchor.constraint(equalToConstant: Self.labelWidth).isActive = true
        labelField.cell?.sendsActionOnEndEditing = true
        checkButton.bezelStyle = .push
        removeButton.bezelStyle = .push
        for control in [accountField, labelField, checkButton, removeButton] as [NSControl] { control.tag = position - 1 }
        checkLabel.isHidden = true
        accountField.setAccessibilityLabel("Account \(position), its name or ID as 1Password shows it")
        labelField.setAccessibilityLabel("Short name for account \(position)")
        checkButton.setAccessibilityLabel("Check account \(position)")
        checkButton.toolTip = "Ask 1Password for this account's logins now (it may ask you to approve Offstage)"
        removeButton.setAccessibilityLabel("Remove account \(position)")
        removeButton.toolTip = "Take this account off the list"
        stateLabel.setAccessibilityLabel("State of account \(position)")
        checkLabel.setAccessibilityLabel("Check result for account \(position)")
        let line = NSStackView(views: [accountField, labelField, checkButton, removeButton])
        line.orientation = .horizontal
        line.alignment = .firstBaseline
        line.spacing = 8
        view = NSStackView(views: [line, stateLabel, checkLabel])
        view.orientation = .vertical
        view.alignment = .leading
        view.spacing = 4
    }
}

/// The Passwords group of the General pane (ofs-o8t): the 1Password accounts Offstage fills from, one row each with
/// its live state and a Check button, Add Account below, and guidance on naming each account.
///
/// - The accounts are `credentials.json`'s list, read through the source. A change is written as soon as a field ends
///   editing (Return, Tab or leaving it) and applies to the next call, with no restart.
/// - Add Account opens one new row; it is written once its account field holds a name that keeps the rules. An
///   account already listed, an empty one or one with stray white space is refused with the reason, and nothing is
///   written.
/// - Check is the person's own first call for a saved account; while it runs the row says 1Password may ask for
///   approval, and afterwards it shows the count it found or why it failed.
/// - A file the pane cannot keep is never overwritten: the group shows why and offers no change.
/// - Log lines name accounts by position, never by name.
@MainActor
final class PasswordsSettingsGroup: NSObject {
    static let heading = "Passwords"
    /// Where 1Password shows each account's name. One phrase, so the guidance is corrected in one place.
    static let whereNamesShow = "at the top of the sidebar in the 1Password app"
    static let guidance = "Offstage fills sign-ins from every 1Password account listed here, searched together. Type each "
        + "account's name as 1Password shows it \(whereNamesShow), or the account's ID, and press Return. Then click Check: "
        + "1Password asks you to approve Offstage, once for each account. The short name (for example personal or work) is "
        + "what an agent's sign-in choices show for the account; left empty, they show the name you typed."
    static let accountColumn = "Account name or ID"
    static let labelColumn = "Short name"
    static let noAccounts = "No account yet: click Add Account."
    static let draftState = SettingsPasswords.State(kind: .notSetUp, detail: "type the account's name or ID, then press Return")
    static let checkingText = "Checking… If 1Password asks, approve Offstage there."
    static let unavailableText = "Passwords are not available in this run."

    let view: NSStackView
    let rowsStack = NSStackView()
    let addButton = NSButton(title: "Add Account", target: nil, action: nil)
    let noAccountsLabel = SettingsLayout.note(PasswordsSettingsGroup.noAccounts)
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
    /// Called when the group's height may have changed (rows added or removed), so the window can fit it.
    var onLayoutChange: (@MainActor () -> Void)?

    private let source: SettingsPasswordsSource?
    private let log: @MainActor (String) -> Void
    private var stateTimer: Timer?

    init(source: SettingsPasswordsSource?, log: @escaping @MainActor (String) -> Void) {
        self.source = source
        self.log = log
        let heading = PersonWindowLayout.heading(Self.heading)
        let accountHeader = SettingsLayout.label(Self.accountColumn)
        accountHeader.widthAnchor.constraint(equalToConstant: PasswordsAccountRow.accountWidth).isActive = true
        let labelHeader = SettingsLayout.label(Self.labelColumn)
        labelHeader.widthAnchor.constraint(equalToConstant: PasswordsAccountRow.labelWidth).isActive = true
        let header = NSStackView(views: [accountHeader, labelHeader])
        header.orientation = .horizontal
        header.spacing = 8
        rowsStack.orientation = .vertical
        rowsStack.alignment = .leading
        rowsStack.spacing = 10
        addButton.bezelStyle = .push
        addButton.setAccessibilityLabel("Add a 1Password account")
        view = NSStackView(views: [heading, SettingsLayout.note(Self.guidance), header, rowsStack, noAccountsLabel, addButton, problem])
        view.orientation = .vertical
        view.alignment = .leading
        view.spacing = 8
        super.init()
        header.isHidden = source == nil
        addButton.target = self
        addButton.action = #selector(addAccountClicked(_:))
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
            addButton.isEnabled = false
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

    private func rebuildRows() {
        for row in rows { rowsStack.removeArrangedSubview(row.view); row.view.removeFromSuperview() }
        let shown = saved + (draft.map { [$0] } ?? [])
        rows = shown.enumerated().map { index, account in
            let row = PasswordsAccountRow(position: index + 1, account: account)
            row.accountField.target = self
            row.accountField.action = #selector(accountEdited(_:))
            row.labelField.target = self
            row.labelField.action = #selector(labelEdited(_:))
            row.checkButton.target = self
            row.checkButton.action = #selector(checkClicked(_:))
            row.removeButton.target = self
            row.removeButton.action = #selector(removeClicked(_:))
            rowsStack.addArrangedSubview(row.view)
            return row
        }
        onLayoutChange?()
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
            row.checkButton.isEnabled = editable && account.map { !checking.contains($0) } ?? false
            row.removeButton.isEnabled = editable
        }
        noAccountsLabel.isHidden = !rows.isEmpty || !editable
        addButton.isEnabled = editable && draft == nil
        if let lockedReason {
            SettingsLayout.show("\(lockedReason). Offstage won't change the file; fix or remove it, and the accounts show "
                + "here again.", in: problem)
        }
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

    @objc func addAccountClicked(_ sender: Any?) {
        addAccount()
    }

    /// Opens the new row (one at a time), focused when the window is on screen.
    func addAccount() {
        guard source != nil, lockedReason == nil, draft == nil else { return }
        draft = SettingsPasswords.Account(account: "")
        rebuildRows()
        updateStates()
        if let field = rows.last?.accountField, let window = field.window { window.makeFirstResponder(field) }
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

    @objc func checkClicked(_ sender: NSButton) {
        check(row: sender.tag)
    }

    @objc func removeClicked(_ sender: NSButton) {
        remove(row: sender.tag)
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

    /// Takes row `row` off the list (the new row is only closed).
    func remove(row: Int) {
        guard lockedReason == nil, rows.indices.contains(row) else { return }
        guard row < saved.count else {
            draft = nil
            rebuildRows()
            updateStates()
            return
        }
        var accounts = saved
        let removed = accounts.remove(at: row)
        checkOutcomes[removed.account] = nil
        save(accounts, what: "the list without account \(row + 1)")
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
}
