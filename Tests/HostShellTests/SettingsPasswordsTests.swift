import AppKit
import Foundation
import Testing

@testable import HostShell

/// A private state folder for one test, under the temporary directory: never the person's own.
private func passwordsScratchState() throws -> StateDirectory {
    let base = FileManager.default.temporaryDirectory.appending(path: "offstage-passwords-test-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
    let state = StateDirectory(root: base.appending(path: "Offstage", directoryHint: .isDirectory))
    try state.prepare()
    return state
}

/// A Passwords source that keeps the "file" in memory and records what the group asks for. Account names are made up.
@MainActor
private final class StandInPasswords {
    var accounts = SettingsPasswords.Accounts(rows: [])
    var saved: [[SettingsPasswords.Account]] = []
    var states: [String: SettingsPasswords.State] = [:]
    var checks: [String] = []
    var outcome: SettingsPasswords.CheckOutcome = .listed(items: 3)
    var saveError: (any Error)?
    /// While true, a Check waits for `release()`.
    var holdChecks = false
    private(set) var pending: CheckedContinuation<Void, Never>?

    func release() {
        pending?.resume()
        pending = nil
    }

    var source: SettingsPasswordsSource {
        SettingsPasswordsSource(
            accounts: { self.accounts },
            saveAccounts: { rows in
                if let error = self.saveError { throw error }
                self.saved.append(rows)
                // What a write and a fresh read give: the same rows, each at its new place in the file.
                self.accounts.rows = rows.enumerated().map { SettingsPasswords.Account(account: $1.account, label: $1.label, fileIndex: $0) }
            },
            state: { self.states[$0] ?? SettingsPasswords.State(kind: .needsApproval, detail: "no approval yet") },
            check: { account in
                self.checks.append(account)
                if self.holdChecks { await withCheckedContinuation { self.pending = $0 } }
                if case .listed = self.outcome { self.states[account] = SettingsPasswords.State(kind: .ready) }
                return self.outcome
            },
            accountProblem: { text in
                if text.isEmpty { return "is empty" }
                return text.trimmingCharacters(in: .whitespacesAndNewlines) == text ? nil : "has white space at an end or a control character"
            },
            labelProblem: { $0.count > 64 ? "is longer than 64 characters" : nil })
    }
}

private struct DiskFull: Error, CustomStringConvertible {
    var description: String { "disk full" }
}

/// Log lines, captured.
@MainActor
private final class LogLines {
    var all: [String] = []
}

@MainActor
@Suite("Settings: the Passwords group in General (ofs-o8t)")
struct SettingsPasswordsTests {
    private func group(_ stand: StandInPasswords, log: LogLines = LogLines()) -> PasswordsSettingsGroup {
        PasswordsSettingsGroup(source: stand.source) { log.all.append($0) }
    }

    @Test("a heading, help on where 1Password shows each account's name and that the ID works too, and a row per account")
    func rows() {
        let stand = StandInPasswords()
        stand.accounts.rows = [.init(account: "acct-one", label: "personal", fileIndex: 0), .init(account: "acct-two", fileIndex: 1)]
        stand.states["acct-one"] = SettingsPasswords.State(kind: .ready)
        let group = group(stand)
        #expect(PasswordsSettingsGroup.heading == "1Password")
        #expect(PasswordsSettingsGroup.helpText.contains(PasswordsSettingsGroup.whereNamesShow))
        #expect(PasswordsSettingsGroup.helpText.contains("or the account's ID"))
        #expect(PasswordsSettingsGroup.helpText.contains("Check"))
        #expect(group.rows.count == 2)
        #expect(group.rows.map(\.accountField.stringValue) == ["acct-one", "acct-two"])
        #expect(group.rows.map(\.labelField.stringValue) == ["personal", ""])
        #expect(group.rows.map(\.stateLabel.stringValue) == ["Ready", "Needs approval: no approval yet"])
        #expect(group.rows.allSatisfy { $0.checkLabel.isHidden })
        // Check acts on the selected account: it is ready for each saved one.
        for index in group.rows.indices {
            group.table.selectRowIndexes([index], byExtendingSelection: false)
            #expect(group.checkButton.isEnabled && group.canRemove, "row \(index + 1)")
        }
        #expect(group.noAccountsLabel.isHidden && group.canAdd)
    }

    @Test("the state words: not set up, needs approval, ready, locked, unavailable, each with its detail")
    func stateWords() {
        #expect(SettingsPasswords.State(kind: .notSetUp, detail: "add it").line == "Not set up: add it")
        #expect(SettingsPasswords.State(kind: .needsApproval, detail: "waiting").line == "Needs approval: waiting")
        #expect(SettingsPasswords.State(kind: .ready).line == "Ready")
        #expect(SettingsPasswords.State(kind: .locked, detail: "the Mac is locked").line == "Locked: the Mac is locked")
        #expect(SettingsPasswords.State(kind: .unavailable, detail: "1Password is not installed").line == "Unavailable: 1Password is not installed")
    }

    @Test("with no account: the empty note; + opens one new row, not set up, and is dimmed until it is written")
    func addAccount() {
        let stand = StandInPasswords()
        let group = group(stand)
        #expect(group.rows.isEmpty && !group.noAccountsLabel.isHidden)
        group.addAccount()
        #expect(group.rows.count == 1 && group.draft != nil)
        #expect(group.rows[0].stateLabel.stringValue == "Not set up: type the account's name or ID, then press Return")
        #expect(group.table.selectedRow == 0, "the new row is selected")
        #expect(!group.checkButton.isEnabled, "nothing to check before the account is written")
        #expect(!group.canAdd)
        group.addAccount()
        #expect(group.rows.count == 1, "one new row at a time")
        #expect(stand.saved.isEmpty, "an empty row is not written")
        // A short name typed first waits for the account.
        group.commitLabel(row: 0, text: " personal ")
        #expect(stand.saved.isEmpty)
        group.commitAccount(row: 0, text: "  acct-one ")
        #expect(stand.saved == [[.init(account: "acct-one", label: "personal")]])
        #expect(group.draft == nil && group.rows.count == 1)
        #expect(group.rows[0].stateLabel.stringValue == "Needs approval: no approval yet", "the state line follows the account")
        #expect(group.table.selectedRow == 0 && group.checkButton.isEnabled && group.canAdd)
    }

    @Test("an account that breaks a rule, or is listed already, is refused with the reason and nothing is written")
    func refusals() {
        let stand = StandInPasswords()
        stand.accounts.rows = [.init(account: "acct-one", fileIndex: 0), .init(account: "acct-two", fileIndex: 1)]
        let group = group(stand)
        group.commitAccount(row: 1, text: "acct-one")
        #expect(group.problem.stringValue == "That account is listed already (row 1).")
        #expect(group.rows[1].accountField.stringValue == "acct-two", "a saved row gets its account back")
        group.commitAccount(row: 0, text: "")
        #expect(group.problem.stringValue == "The account can't be empty; use Remove to take an account off the list.")
        group.addAccount()
        group.commitAccount(row: 2, text: "acct-two")
        #expect(group.problem.stringValue == "That account is listed already (row 2).")
        #expect(group.draft?.account == "acct-two", "the new row keeps what was typed, to be corrected")
        group.commitLabel(row: 0, text: String(repeating: "x", count: 65))
        #expect(group.problem.stringValue == "The short name is longer than 64 characters.")
        #expect(group.rows[0].labelField.stringValue == "")
        #expect(stand.saved.isEmpty)
        #expect(!group.problem.isHidden)
    }

    @Test("a saved row's account or short name is written with its place in the file, so the entry keeps its other keys")
    func editing() {
        let stand = StandInPasswords()
        stand.accounts.rows = [.init(account: "acct-one", fileIndex: 0), .init(account: "acct-two", label: "work", fileIndex: 1)]
        let group = group(stand)
        group.commitAccount(row: 1, text: "acct-two-fixed")
        #expect(stand.saved.last == [.init(account: "acct-one", fileIndex: 0), .init(account: "acct-two-fixed", label: "work", fileIndex: 1)])
        group.commitLabel(row: 0, text: "personal")
        #expect(stand.saved.last?.first == .init(account: "acct-one", label: "personal", fileIndex: 0))
        group.commitLabel(row: 0, text: "personal")
        group.commitAccount(row: 0, text: "acct-one")
        #expect(stand.saved.count == 2, "an unchanged field writes nothing")
        #expect(group.problem.isHidden)
    }

    @Test("Remove takes a saved account off the list; on the new row it only closes it")
    func remove() {
        let stand = StandInPasswords()
        stand.accounts.rows = [.init(account: "acct-one", fileIndex: 0), .init(account: "acct-two", fileIndex: 1)]
        let group = group(stand)
        group.addAccount()
        group.remove(row: 2)
        #expect(group.draft == nil && group.rows.count == 2 && stand.saved.isEmpty)
        group.remove(row: 0)
        #expect(stand.saved == [[.init(account: "acct-two", fileIndex: 1)]])
        #expect(group.rows.map(\.accountField.stringValue) == ["acct-two"])
    }

    @Test("Check runs the person's first call for the row's account: it says it is checking, then the count and the new state")
    func check() async {
        let stand = StandInPasswords()
        stand.accounts.rows = [.init(account: "acct-one", fileIndex: 0), .init(account: "acct-two", fileIndex: 1)]
        stand.holdChecks = true
        let log = LogLines()
        let group = group(stand, log: log)
        group.check(row: 1)
        #expect(group.rows[1].checkLabel.stringValue == PasswordsSettingsGroup.checkingText && !group.rows[1].checkLabel.isHidden)
        group.table.selectRowIndexes([1], byExtendingSelection: false)
        #expect(!group.checkButton.isEnabled, "one Check at a time per account")
        group.table.selectRowIndexes([0], byExtendingSelection: false)
        #expect(group.checkButton.isEnabled)
        for _ in 0..<1000 where stand.pending == nil { await Task.yield() }
        #expect(stand.checks == ["acct-two"])
        stand.release()
        await group.lastCheck?.value
        #expect(group.rows[1].checkLabel.stringValue == "Checked: 1Password answered and lists 3 logins in this account.")
        #expect(group.rows[1].stateLabel.stringValue == "Ready")
        group.table.selectRowIndexes([1], byExtendingSelection: false)
        #expect(group.checkButton.isEnabled)
        stand.holdChecks = false
        stand.outcome = .failed("approve Offstage in 1Password")
        group.check(row: 0)
        await group.lastCheck?.value
        #expect(group.rows[0].checkLabel.stringValue == "Check failed: approve Offstage in 1Password.")
        #expect(PasswordsSettingsGroup.checkLine(.listed(items: 1)) == "Checked: 1Password answered and lists 1 login in this account.")
        #expect(log.all.contains("settings: 1Password account 2 checked, 3 items listed"))
        #expect(log.all.contains("settings: 1Password account 1 check failed"))
        #expect(!log.all.joined(separator: "\n").contains("acct-"), "log lines name accounts by position only")
    }

    @Test("a file the pane can't keep: no editing, the reason shown, nothing written; once fixed, the rows come back")
    func lockedFile() {
        let stand = StandInPasswords()
        stand.accounts = SettingsPasswords.Accounts(rows: [], lockedReason: "credentials.json can't be used: it is not valid JSON")
        let group = group(stand)
        #expect(!group.canAdd && group.noAccountsLabel.isHidden)
        #expect(group.problem.stringValue == "credentials.json can't be used: it is not valid JSON. Offstage won't change the file; "
            + "fix or remove it, and the accounts show here again.")
        group.addAccount()
        #expect(group.rows.isEmpty && stand.saved.isEmpty)
        stand.accounts = SettingsPasswords.Accounts(rows: [.init(account: "acct-one", fileIndex: 0)])
        group.refresh()
        #expect(group.rows.count == 1 && group.canAdd && group.problem.isHidden)
    }

    @Test("a save that fails says so and leaves the rows as the file has them")
    func failedSave() {
        let stand = StandInPasswords()
        stand.saveError = DiskFull()
        let group = group(stand)
        group.addAccount()
        group.commitAccount(row: 0, text: "acct-one")
        #expect(group.problem.stringValue == "Offstage couldn't save the accounts (disk full).")
        #expect(group.draft?.account == "acct-one", "the new row stays, to try again")
    }

    @Test("VoiceOver: every field, state line, Check line and button has a label")
    func accessibilityLabels() {
        let stand = StandInPasswords()
        stand.accounts.rows = [.init(account: "acct-one", fileIndex: 0), .init(account: "acct-two", fileIndex: 1)]
        let group = group(stand)
        let row = group.rows[1]
        group.table.selectRowIndexes([1], byExtendingSelection: false)
        #expect(row.accountField.accessibilityLabel() == "Account 2, its name or ID as 1Password shows it")
        #expect(row.labelField.accessibilityLabel() == "Short name for account 2")
        #expect(row.stateLabel.accessibilityLabel() == "State of account 2")
        #expect(row.checkLabel.accessibilityLabel() == "Check result for account 2")
        #expect(group.checkButton.accessibilityLabel() == "Check account 2")
        #expect(group.spokenLabel(ofSegment: PasswordsSettingsGroup.Segment.remove) == "Remove account 2")
        #expect(group.checkButton.cell?.accessibilityLabel() == "Check account 2", "on the cell VoiceOver meets too")
        #expect(group.spokenLabel(ofSegment: PasswordsSettingsGroup.Segment.add) == "Add a 1Password account")
        // VoiceOver reads a state line's label, then its text.
        #expect(row.stateLabel.accessibilityValue() as? String == "Needs approval: no approval yet")
        for (index, row) in group.rows.enumerated() {
            group.table.selectRowIndexes([index], byExtendingSelection: false)
            for element in [row.accountField, row.labelField, row.stateLabel, row.checkLabel, group.checkButton] as [NSView] {
                #expect(element.accessibilityLabel()?.isEmpty == false)
            }
            #expect(group.spokenLabel(ofSegment: PasswordsSettingsGroup.Segment.remove) == "Remove account \(index + 1)")
        }
    }

    @Test("without the app's source the group says passwords are not available and offers nothing")
    func noSource() {
        let group = PasswordsSettingsGroup(source: nil) { _ in }
        #expect(group.problem.stringValue == PasswordsSettingsGroup.unavailableText && !group.problem.isHidden)
        #expect(!group.canAdd && !group.canRemove && !group.checkButton.isEnabled)
        group.addAccount()
        #expect(group.rows.isEmpty)
    }

    @Test("in the window: General holds the group, a new row refits the window, the layout is unambiguous, nothing on screen")
    func inTheWindow() throws {
        let stand = StandInPasswords()
        stand.accounts.rows = [.init(account: "acct-one", fileIndex: 0)]
        let store = SettingsStore(stateDirectory: try passwordsScratchState())
        let controller = SettingsWindowController(
            source: SettingsWindowSource(store: store, profiles: nil, passwords: stand.source, capabilityRows: { [] })) {}
        controller.show(.general)
        let window = controller.window
        let pane = controller.general
        #expect(pane.passwords.rows.count == 1)
        #expect(pane.passwords.view.isDescendant(of: pane.view))
        let before = window.frame
        pane.passwords.addAccount()
        let after = window.frame
        #expect(after.height > before.height, "the window grows with the new row")
        #expect(abs(after.maxY - before.maxY) < 0.5, "its top edge stays where it was")
        let content = try #require(window.contentView)
        content.layoutSubtreeIfNeeded()
        #expect(!content.hasAmbiguousLayout)
        #expect(window.contentRect(forFrameRect: window.frame).width == SettingsLayout.width)
        #expect(!window.isVisible && window.windowNumber <= 0)
    }

    @Test("General built on its own carries the group, and its refresh reads the accounts again")
    func generalRefresh() throws {
        let stand = StandInPasswords()
        let pane = GeneralSettingsPane(store: SettingsStore(stateDirectory: try passwordsScratchState()), passwords: stand.source) { _ in }
        #expect(pane.passwords.rows.isEmpty)
        stand.accounts.rows = [.init(account: "acct-one", fileIndex: 0)]
        pane.refresh()
        #expect(pane.passwords.rows.map(\.accountField.stringValue) == ["acct-one"])
    }
}
