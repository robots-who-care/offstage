import Credentials
import Foundation
import HostShell
@testable import OnePasswordCredentials
import Testing

@testable import Offstage

/// A private state folder for one test, never the person's own.
private func passwordsWiringState() throws -> StateDirectory {
    let base = FileManager.default.temporaryDirectory.appending(path: "offstage-passwords-wiring-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
    let state = StateDirectory(root: base.appending(path: "Offstage", directoryHint: .isDirectory))
    try state.prepare()
    return state
}

/// The app's side of the Passwords group (ofs-o8t): credentials.json read and written for Settings, and the provider's
/// states in the pane's words. The provider is the app's, over the real bridge, but only its states are read (the file,
/// the archive's API version, whether 1Password's library exists, the lock): no Check runs, so no client is created and
/// 1Password is never contacted. Account names are made up.
@MainActor
@Suite("Settings wiring: the Passwords group (ofs-o8t)")
struct SettingsPasswordsWiringTests {
    private static func rig() throws -> (state: StateDirectory, provider: OnePasswordProvider, source: SettingsPasswordsSource) {
        let state = try passwordsWiringState()
        let provider = OnePasswordProvider(stateFolder: state.root, appVersion: "test")
        return (state, provider, SettingsPasswordsWiring.source(provider: provider, stateDirectory: state))
    }

    private static func file(_ state: StateDirectory) -> URL { state.root.appending(path: CredentialsConfigFile.fileName) }

    @Test("no file: no rows; a save writes credentials.json atomically, 0600, which the provider then lists")
    func firstSave() throws {
        let (state, provider, source) = try Self.rig()
        #expect(source.accounts() == SettingsPasswords.Accounts(rows: []))
        #expect(provider.state().name == "not_configured")
        try source.saveAccounts([.init(account: "acct-one", label: "personal"), .init(account: "acct-two")])
        var info = stat()
        #expect(stat(Self.file(state).path, &info) == 0 && info.st_mode & 0o777 == 0o600)
        #expect(!FileManager.default.fileExists(atPath: state.root.appending(path: ".credentials.json.writing").path))
        #expect(source.accounts().rows == [.init(account: "acct-one", label: "personal", fileIndex: 0), .init(account: "acct-two", fileIndex: 1)])
        #expect(provider.accountStatuses().map(\.account) == [OnePasswordAccount(account: "acct-one", label: "personal"),
                                                              OnePasswordAccount(account: "acct-two")])
        #expect(provider.clientsCreated == 0)
    }

    @Test("a save keeps every key it does not set")
    func keepsUnknownKeys() throws {
        let (state, _, source) = try Self.rig()
        try state.write(Data(#"{"version": 1, "later": true, "providers": {"other": {"x": 1}, "1password": {"mode": "m", "accounts": [{"account": "acct-one", "color": "blue"}]}}}"#.utf8),
                        named: CredentialsConfigFile.fileName)
        var rows = source.accounts().rows
        rows[0].label = "personal"
        try source.saveAccounts(rows)
        let top = try #require(try JSONSerialization.jsonObject(with: Data(contentsOf: Self.file(state))) as? [String: Any])
        #expect(top["later"] as? Bool == true)
        let providers = try #require(top["providers"] as? [String: Any])
        #expect((providers["other"] as? [String: Any])?["x"] as? Int == 1)
        let section = try #require(providers["1password"] as? [String: Any])
        #expect(section["mode"] as? String == "m")
        let entry = try #require((section["accounts"] as? [[String: Any]])?.first)
        #expect(entry["color"] as? String == "blue" && entry["label"] as? String == "personal")
    }

    @Test("a file Settings cannot parse is locked with the reason, and a save leaves it as it was")
    func unparseableKept() throws {
        let (state, _, source) = try Self.rig()
        let broken = #"{"version": 1, "providers": {"1password": {"accounts": ["acct-one"]}}}"#
        try state.write(Data(broken.utf8), named: CredentialsConfigFile.fileName)
        let listing = source.accounts()
        #expect(listing.rows.isEmpty)
        #expect(listing.lockedReason == "credentials.json can't be used: its \"1password\" \"accounts\" entry 1 is not an object")
        #expect(throws: OnePasswordAccounts.WriteError.self) { try source.saveAccounts([.init(account: "acct-two")]) }
        #expect(try String(contentsOf: Self.file(state), encoding: .utf8) == broken)
        try state.write(Data("not json".utf8), named: CredentialsConfigFile.fileName)
        #expect(source.accounts().lockedReason == "credentials.json can't be used: it is not valid JSON")
    }

    @Test("an account's state is the provider's in the pane's words; an account not listed gets the provider's overall state")
    func states() throws {
        let (_, provider, source) = try Self.rig()
        #expect(source.state("acct-one") == SettingsPasswords.State(kind: .notSetUp, detail: OnePasswordProvider.notSetUp))
        try source.saveAccounts([.init(account: "acct-one")])
        // Before any call for it succeeded, the account is not checked yet: never ready.
        let expected: Set<SettingsPasswords.StateKind> = OnePasswordProvider.libraryInstalled() ? [.notChecked, .locked] : [.unavailable]
        #expect(expected.contains(source.state("acct-one").kind), "\(source.state("acct-one"))")
        #expect(provider.clientsCreated == 0)
        #expect(SettingsPasswordsWiring.state(OnePasswordProvider.noApprovalYet) == SettingsPasswords.State(kind: .notChecked, detail: "click Check"))
        #expect(SettingsPasswordsWiring.state(OnePasswordProvider.noApprovalYet).line == "Not checked yet: click Check")
        #expect(SettingsPasswordsWiring.state(.ready) == SettingsPasswords.State(kind: .ready))
        #expect(SettingsPasswordsWiring.state(.locked) == SettingsPasswords.State(kind: .locked, detail: "the Mac is locked; try again after unlocking"))
        #expect(SettingsPasswordsWiring.state(.needsApproval("waiting")) == SettingsPasswords.State(kind: .needsApproval, detail: "waiting"))
        #expect(SettingsPasswordsWiring.state(.unavailable("gone")) == SettingsPasswords.State(kind: .unavailable, detail: "gone"))
        #expect(SettingsPasswordsWiring.state(.notConfigured("set up")) == SettingsPasswords.State(kind: .notSetUp, detail: "set up"))
    }

    @Test("the rules come from the provider's module and never quote the text")
    func rules() throws {
        let (_, _, source) = try Self.rig()
        #expect(source.accountProblem(" acct") == "has white space at an end or a control character")
        #expect(source.accountProblem("acct-one") == nil)
        #expect(source.labelProblem(String(repeating: "x", count: 65)) == "is longer than 64 characters")
    }
}
