import Credentials
import Foundation
import OnePasswordBridge
import Testing
@testable import OnePasswordCredentials

/// The provider with several listed accounts (ofs-o8t), over the stand-in bridge: nothing here creates an SDK client or
/// contacts 1Password. Account names are made up.
@Suite("1Password provider, several accounts")
struct OnePasswordSeveralAccountsTests {
    static let personalItem = OnePasswordBridge.ItemOverview(
        vaultId: "vault1", itemId: "itemA", title: "Personal login", category: "Login",
        websites: [.init(url: "https://login.example.test", label: "website", autofillBehavior: "AnywhereOnWebsite")])
    static let workItem = OnePasswordBridge.ItemOverview(
        vaultId: "vault2", itemId: "itemB", title: "Work login", category: "Login",
        websites: [.init(url: "https://example.test", label: "website", autofillBehavior: "AnywhereOnWebsite")])

    /// Two accounts: the first with a short name, the second without; each lists its own item for login.example.test.
    static func twoAccounts() -> Fixture {
        let fixture = Fixture(config: Fixture.accountsConfig([(placeholderAccount, "personal"), (secondPlaceholderAccount, nil)]))
        fixture.bridge.setItems([personalItem], forAccount: placeholderAccount)
        fixture.bridge.setItems([workItem], forAccount: secondPlaceholderAccount)
        return fixture
    }

    static let personalID = CredentialItemID(rawValue: "a1.vault1.itemA")
    static let workID = CredentialItemID(rawValue: "a2.vault2.itemB")
    static let noApprovalYet = "no 1Password approval yet in this run of Offstage; the first call asks for one"

    @Test("each account's client is made lazily, by the first call that needs it, and only for that account")
    func lazyPerAccount() async throws {
        let fixture = Self.twoAccounts()
        #expect(fixture.provider.accountStatuses().map(\.state) == [.needsApproval(Self.noApprovalYet), .needsApproval(Self.noApprovalYet)])
        #expect(fixture.bridge.calls.isEmpty, "states create nothing")
        #expect(fixture.provider.slot(forAccount: placeholderAccount) == nil)
        // A candidate search asks every account, so both get a client, each for its own account.
        _ = try await fixture.provider.candidates(for: loginOrigin)
        #expect(Set(fixture.bridge.createdAccounts) == [placeholderAccount, secondPlaceholderAccount])
        #expect(fixture.bridge.createCount == 2)
        // Reads go to the account the item is in, on that account's client.
        let personalHandle = try #require(fixture.bridge.handles(of: placeholderAccount).first)
        let workHandle = try #require(fixture.bridge.handles(of: secondPlaceholderAccount).first)
        _ = try await fixture.provider.resolve(SecretRequest(item: Self.workID, field: .password, origin: loginOrigin))
        #expect(fixture.bridge.calls.last == .password(client: workHandle, item: "vault2.itemB", deadline: .seconds(30)))
        _ = try await fixture.provider.oneTimeCode(for: Self.personalID, boundTo: loginOrigin)
        #expect(fixture.bridge.calls.last == .totp(client: personalHandle, item: "vault1.itemA", deadline: .seconds(30)))
        #expect(fixture.bridge.createCount == 2, "no new client for later reads")
    }

    @Test("a read for one account makes only that account's client")
    func readMakesOneClient() async throws {
        let fixture = Self.twoAccounts()
        _ = try await fixture.provider.resolve(SecretRequest(item: Self.workID, field: .password, origin: loginOrigin))
        #expect(fixture.bridge.createdAccounts == [secondPlaceholderAccount])
        #expect(fixture.provider.accountStatuses().map(\.state) == [.needsApproval(Self.noApprovalYet), .ready])
    }

    @Test("candidates merge in list order, each with its account's label (the short name, else the account as typed)")
    func mergeAndLabels() async throws {
        let fixture = Self.twoAccounts()
        let search = try await fixture.provider.searchCandidates(for: loginOrigin)
        #expect(search.unanswered.isEmpty)
        #expect(search.candidates.map(\.id) == [Self.personalID, Self.workID])
        #expect(search.candidates.map(\.account) == ["personal", secondPlaceholderAccount])
        #expect(search.candidates.map(\.title) == ["Personal login", "Work login"])
        #expect(try await fixture.provider.candidates(for: loginOrigin) == search.candidates)
        // Each account keeps its own item list, so the second search lists nothing again.
        let lists = fixture.bridge.calls.filter { if case .list = $0 { true } else { false } }
        #expect(lists.count == 2)
    }

    @Test("an id names its account by token: a token no account holds, or an account taken off the list, is not found")
    func qualifiedIDs() async throws {
        let fixture = Self.twoAccounts()
        _ = try await fixture.provider.candidates(for: loginOrigin)
        let unknown = SecretRequest(item: CredentialItemID(rawValue: "a9.vault2.itemB"), field: .password, origin: loginOrigin)
        #expect(await outcome { try await fixture.provider.resolve(unknown) }.failure
            == .notFound("the item's 1Password account is no longer listed in Offstage Settings > General > Passwords"))
        #expect(!fixture.bridge.calls.contains { if case .password = $0 { true } else { false } })
    }

    @Test("when one account does not answer, the others' candidates come back with the one that did not, and why")
    func partialAnswer() async throws {
        let fixture = Self.twoAccounts()
        fixture.bridge.script(create: .answer(.failure(BridgeFailure(code: "needs-approval", message: "Denied authorization for SDK client"))),
                              forAccount: secondPlaceholderAccount)
        let search = try await fixture.provider.searchCandidates(for: loginOrigin)
        #expect(search.candidates.map(\.id) == [Self.personalID])
        #expect(search.unanswered == [UnansweredAccount(position: 2, label: secondPlaceholderAccount, error: .approvalRequired("approve Offstage in 1Password"))])
        #expect(fixture.events.all.contains("candidates from 1 of 2 accounts; no answer from account 2 (approval_required)"))
        #expect(!fixture.events.all.joined(separator: "\n").contains("placeholder"), "accounts are logged by position only")
        // candidates(for:) gives what answered and does not throw.
        fixture.bridge.script(create: .answer(.failure(BridgeFailure(code: "unavailable", message: "connection channel is closed"))),
                              forAccount: secondPlaceholderAccount)
        #expect(try await fixture.provider.candidates(for: loginOrigin).map(\.id) == [Self.personalID])
    }

    @Test("an account still waiting for its approval does not hold back the others past its own window")
    func slowAccount() async throws {
        let fixture = Self.twoAccounts()
        let gate = Gate()
        fixture.bridge.script(create: .block(gate, then: .success(50)), forAccount: secondPlaceholderAccount)
        let search = Task { await outcome { try await fixture.provider.searchCandidates(for: loginOrigin) } }
        #expect(await gate.waitUntilEntered())
        // The first account answers in full (its item's details read) while the second still waits; only then does the
        // second's approval window run out, so the clock moves no deadline of the first.
        let detailsRead: @Sendable () -> Bool = {
            fixture.bridge.calls.contains { if case .details = $0 { true } else { false } }
        }
        #expect(await eventually { detailsRead() && fixture.clock.pendingDelays == [.seconds(60)] })
        fixture.clock.advance(by: .seconds(60))
        let answer = try #require(await search.value.value)
        #expect(answer.candidates.map(\.id) == [Self.personalID])
        #expect(answer.unanswered.map(\.error) == [.approvalRequired("approve Offstage in 1Password")])
        gate.open()
        #expect(await eventually { fixture.bridge.released == [50] }, "the approval that came late is released, never used")
    }

    @Test("when no account answers, the search throws the first listed account's error")
    func allFail() async {
        let fixture = Self.twoAccounts()
        fixture.bridge.script(create: .answer(.failure(BridgeFailure(code: "unavailable", message: "connection channel is closed"))),
                              forAccount: placeholderAccount)
        fixture.bridge.script(create: .answer(.failure(BridgeFailure(code: "needs-approval", message: "Denied authorization"))),
                              forAccount: secondPlaceholderAccount)
        #expect(await outcome { try await fixture.provider.searchCandidates(for: loginOrigin) }.failure
            == .unavailable("1Password is not available: connection channel is closed"))
        // The other order: the first account's error still wins.
        fixture.bridge.script(create: .answer(.failure(BridgeFailure(code: "needs-approval", message: "Denied authorization"))),
                              forAccount: placeholderAccount)
        fixture.bridge.script(create: .answer(.failure(BridgeFailure(code: "unavailable", message: "connection channel is closed"))),
                              forAccount: secondPlaceholderAccount)
        #expect(await outcome { try await fixture.provider.candidates(for: loginOrigin) }.failure == .approvalRequired("approve Offstage in 1Password"))
    }

    @Test("a locked Mac fails the search at once for every account, with no bridge call")
    func lockedSearch() async {
        let fixture = Self.twoAccounts()
        fixture.lock.set(true)
        #expect(await outcome { try await fixture.provider.searchCandidates(for: loginOrigin) }.failure == .locked)
        #expect(fixture.bridge.calls.isEmpty)
        #expect(fixture.provider.state() == .locked)
        #expect(fixture.provider.accountStatuses().map(\.state) == [.locked, .locked])
    }

    @Test("an account taken off the list drops its client at the next use; listed again, it keeps its token and gets a new client")
    func removedAccount() async throws {
        let fixture = Self.twoAccounts()
        _ = try await fixture.provider.candidates(for: loginOrigin)
        let workHandle = try #require(fixture.bridge.handles(of: secondPlaceholderAccount).first)
        fixture.writeConfig(Fixture.accountsConfig([(placeholderAccount, "personal")]))
        #expect(fixture.bridge.released.isEmpty, "nothing is released until the next use")
        #expect(fixture.provider.state() == .ready, "the state lists only the accounts in the file")
        #expect(try await fixture.provider.candidates(for: loginOrigin).map(\.id) == [Self.personalID])
        #expect(fixture.bridge.released == [workHandle])
        #expect(fixture.provider.slot(forAccount: secondPlaceholderAccount) == nil)
        #expect(await outcome { try await fixture.provider.resolve(SecretRequest(item: Self.workID, field: .password, origin: loginOrigin)) }.failure
            == .notFound("the item's 1Password account is no longer listed in Offstage Settings > General > Passwords"))
        #expect(fixture.events.all.contains("an account was taken off the list; its 1Password client is released"))
        fixture.writeConfig(Fixture.accountsConfig([(placeholderAccount, "personal"), (secondPlaceholderAccount, "work")]))
        let again = try await fixture.provider.candidates(for: loginOrigin)
        #expect(again.map(\.id) == [Self.personalID, Self.workID], "the same token, so an id given before still reaches it")
        #expect(again.last?.account == "work", "a short name added later labels the next candidates")
        #expect(fixture.bridge.handles(of: secondPlaceholderAccount).count == 2)
    }

    @Test("an account taken off the list while its approval is pending releases the client when it comes")
    func removedWhileApproving() async throws {
        let fixture = Self.twoAccounts()
        let gate = Gate()
        fixture.bridge.script(create: .block(gate, then: .success(70)), forAccount: secondPlaceholderAccount)
        let read = Task { await outcome { try await fixture.provider.resolve(SecretRequest(item: Self.workID, field: .password, origin: loginOrigin)) } }
        #expect(await gate.waitUntilEntered())
        fixture.writeConfig(Fixture.accountsConfig([(placeholderAccount, nil)]))
        _ = try await fixture.provider.candidates(for: loginOrigin)
        gate.open()
        #expect(await read.value.failure == .unavailable("this 1Password account was taken off the list in Offstage Settings > General > Passwords"))
        #expect(await eventually { fixture.bridge.released.contains(70) })
    }

    @Test("status: ready only when every account is; otherwise the account that most needs the person, every account by position")
    func overallState() async throws {
        let fixture = Self.twoAccounts()
        #expect(fixture.provider.state() == .needsApproval(
            "account 1 needs approval: \(Self.noApprovalYet); account 2 needs approval: \(Self.noApprovalYet)"))
        _ = try await fixture.provider.resolve(SecretRequest(item: Self.personalID, field: .password, origin: loginOrigin))
        #expect(fixture.provider.state() == .needsApproval("account 1 ready; account 2 needs approval: \(Self.noApprovalYet)"))
        _ = try await fixture.provider.resolve(SecretRequest(item: Self.workID, field: .password, origin: loginOrigin))
        #expect(fixture.provider.state() == .ready)
        // An account 1Password cannot serve makes the whole state unavailable, still naming each account by position.
        fixture.bridge.script(password: .answer(.failure(BridgeFailure(code: "unavailable", message: "no account named second-placeholder"))))
        _ = await outcome { try await fixture.provider.resolve(SecretRequest(item: Self.workID, field: .password, origin: loginOrigin)) }
        let state = fixture.provider.state()
        #expect(state == .unavailable("account 1 ready; account 2 unavailable: 1Password is not available: no account named account 2"))
        #expect(!(state.detail ?? "").contains("placeholder"), "status never names an account, even in 1Password's own words")
        let statuses = fixture.provider.accountStatuses()
        #expect(statuses.map(\.position) == [1, 2])
        #expect(statuses.map(\.account) == [OnePasswordAccount(account: placeholderAccount, label: "personal"),
                                             OnePasswordAccount(account: secondPlaceholderAccount)])
        #expect(statuses.map(\.state.name) == ["ready", "unavailable"])
    }

    @Test("Check: the account's first call lists its items and answers a count; the list then serves candidates")
    func check() async throws {
        let fixture = Self.twoAccounts()
        fixture.bridge.setItems([Self.workItem, Self.personalItem], forAccount: secondPlaceholderAccount)
        let found = try await fixture.provider.check(account: secondPlaceholderAccount)
        #expect(found == OnePasswordProvider.AccountCheck(items: 2))
        #expect(fixture.bridge.calls.map { call -> String in
            switch call {
            case .create(let account, let deadline): "create \(account == secondPlaceholderAccount ? "second" : "first") \(deadline)"
            case .list(_, let deadline): "list \(deadline)"
            default: "other"
            }
        } == ["create second 60.0 seconds", "list 30.0 seconds"])
        #expect(fixture.provider.accountStatuses().map(\.state.name) == ["needs_approval", "ready"])
        #expect(fixture.events.all.contains("account 2: checked from Settings: 2 items listed"))
        #expect(!fixture.events.all.joined(separator: "\n").contains("placeholder"))
        let unlisted = await outcome { try await fixture.provider.check(account: "not-listed-placeholder") }.failure
        #expect(unlisted == .notConfigured("this account is not saved yet; type it in Offstage Settings > General > Passwords and press Return"))
    }

    @Test("a repeated account is listed once, at its first place")
    func repeatedAccount() async throws {
        let fixture = Fixture(config: Fixture.accountsConfig([(placeholderAccount, "first"), (placeholderAccount, "again")]))
        #expect(fixture.provider.accountStatuses().map(\.account) == [OnePasswordAccount(account: placeholderAccount, label: "first")])
        fixture.bridge.setDefaultItems([Self.personalItem])
        #expect(try await fixture.provider.candidates(for: loginOrigin).map(\.account) == ["first"])
        #expect(fixture.bridge.createCount == 1)
    }

    @Test("the old single account still works, without a short name")
    func legacyAccount() async throws {
        let fixture = Fixture()
        #expect(fixture.provider.accountStatuses().map(\.account) == [OnePasswordAccount(account: placeholderAccount)])
        fixture.bridge.setDefaultItems([Self.personalItem])
        #expect(try await fixture.provider.candidates(for: loginOrigin).map(\.account) == [placeholderAccount])
    }

    @Test("wrappers forward the search, so the unanswered accounts reach the app's callers")
    func wrappersForward() async throws {
        let fixture = Self.twoAccounts()
        fixture.bridge.script(create: .answer(.failure(BridgeFailure(code: "needs-approval", message: "Denied authorization"))),
                              forAccount: secondPlaceholderAccount)
        let selectable = SelectableCredentialProvider(default: fixture.provider)
        let registering = RegisteringCredentialProvider(selectable) { _, _ in }
        let search = try await registering.searchCandidates(for: loginOrigin)
        #expect(search.candidates.count == 1 && search.unanswered.map(\.position) == [2])
    }
}

/// `credentials.json`'s 1Password section as Settings reads and writes it (ofs-o8t). Made-up accounts only.
@Suite("1Password accounts in credentials.json")
struct OnePasswordAccountsFileTests {
    static func data(_ text: String) -> CredentialsConfigFile.Contents { .data(Data(text.utf8)) }

    static func object(_ data: Data) throws -> [String: Any] {
        try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
    }

    @Test("the provider reads the list in order with short names trimmed; the old single account as one")
    func providerReading() throws {
        let section = Data(#"{"accounts": [{"account": "acct-one", "label": " personal "}, {"account": "acct-two", "label": ""}, {"account": "acct-three", "label": null}]}"#.utf8)
        let accounts = try OnePasswordAccounts.accounts(in: section).get()
        #expect(accounts == [OnePasswordAccount(account: "acct-one", label: "personal"), OnePasswordAccount(account: "acct-two"),
                             OnePasswordAccount(account: "acct-three")])
        #expect(accounts.map(\.candidateLabel) == ["personal", "acct-two", "acct-three"])
        #expect(try OnePasswordAccounts.accounts(in: Data(#"{"account": "acct-old"}"#.utf8)).get() == [OnePasswordAccount(account: "acct-old")])
        #expect(try OnePasswordAccounts.accounts(in: Data(#"{"account": "acct-old", "accounts": [{"account": "acct-new"}]}"#.utf8)).get()
            == [OnePasswordAccount(account: "acct-new")], "the list wins over the old key")
        #expect(try OnePasswordAccounts.accounts(in: Data("{}".utf8)).get().isEmpty)
    }

    @Test("Settings lists every entry it can keep, an account breaking the rules included, with each entry's place in the file")
    func listing() {
        let listing = OnePasswordAccounts.listing(of: Self.data(
            #"{"version": 1, "providers": {"1password": {"accounts": [{"account": "acct-one", "label": "personal"}, {"account": " acct-two"}]}}}"#))
        #expect(listing == OnePasswordAccounts.Listing(rows: [
            .init(account: "acct-one", label: "personal", fileIndex: 0), .init(account: " acct-two", label: "", fileIndex: 1),
        ]))
        #expect(OnePasswordAccounts.listing(of: .missingFile) == OnePasswordAccounts.Listing(rows: []))
        #expect(OnePasswordAccounts.listing(of: Self.data(#"{"version": 1, "providers": {"1password": {"account": "acct-old"}}}"#))
            == OnePasswordAccounts.Listing(rows: [.init(account: "acct-old", fileIndex: 0)]))
    }

    @Test("a file Settings cannot keep is locked, with the reason and no value", arguments: [
        ("not json", "it is not valid JSON"),
        (#"{"version": 2}"#, "its \"version\" is not 1"),
        (#"[1, 2]"#, "its top level is not a JSON object"),
        (#"{"version": 1, "providers": []}"#, "its \"providers\" is not an object"),
        (#"{"version": 1, "providers": {"1password": "acct-secret-word"}}"#, "is not an object"),
        (#"{"version": 1, "providers": {"1password": {"accounts": {"account": "acct-secret-word"}}}}"#, "\"accounts\" is not a list"),
        (#"{"version": 1, "providers": {"1password": {"accounts": ["acct-secret-word"]}}}"#, "entry 1 is not an object"),
        (#"{"version": 1, "providers": {"1password": {"accounts": [{"account": 7}]}}}"#, "entry 1 has no \"account\" text"),
        (#"{"version": 1, "providers": {"1password": {"accounts": [{"account": "acct-secret-word", "label": ["x"]}]}}}"#, "\"label\" that is not text"),
        (#"{"version": 1, "providers": {"1password": {"account": 7}}}"#, "\"account\" is not a string"),
    ])
    func locked(text: String, reason: String) throws {
        let listing = OnePasswordAccounts.listing(of: Self.data(text))
        let locked = try #require(listing.lockedReason)
        #expect(listing.rows.isEmpty)
        #expect(locked.hasPrefix("credentials.json can't be used: "), "\(locked)")
        #expect(locked.contains(reason), "\(locked)")
        #expect(!locked.contains("acct-secret-word"))
        #expect(throws: OnePasswordAccounts.WriteError.locked(locked)) {
            try OnePasswordAccounts.fileData(replacing: [.init(account: "acct-one")], over: Self.data(text))
        }
    }

    @Test("an unreadable file is locked too")
    func unusableFile() {
        #expect(OnePasswordAccounts.listing(of: .unusable("it is larger than 65536 bytes")).lockedReason
            == "credentials.json can't be used: it is larger than 65536 bytes")
    }

    @Test("a write keeps every key it does not set: at the top, other providers, the section and each kept entry")
    func keepsUnknownKeys() throws {
        let before = Self.data("""
            {"version": 1, "later": {"x": 1}, "providers": {"other": {"token": "keep"},
             "1password": {"mode": "fast", "account": "acct-old-key",
                           "accounts": [{"account": "acct-one", "label": "personal", "colour": "blue"},
                                        {"account": "acct-two", "pinned": true}]}}}
            """)
        let rows = [OnePasswordAccounts.Row(account: "acct-two-renamed", label: "work", fileIndex: 1),
                    OnePasswordAccounts.Row(account: "acct-one", label: "", fileIndex: 0),
                    OnePasswordAccounts.Row(account: "acct-new", label: "  extra  ")]
        let written = try Self.object(OnePasswordAccounts.fileData(replacing: rows, over: before))
        #expect(written["version"] as? Int == 1)
        #expect((written["later"] as? [String: Any])?["x"] as? Int == 1)
        let providers = try #require(written["providers"] as? [String: Any])
        #expect((providers["other"] as? [String: Any])?["token"] as? String == "keep")
        let section = try #require(providers["1password"] as? [String: Any])
        #expect(section["mode"] as? String == "fast")
        #expect(section["account"] == nil, "the list replaces the old single account")
        let entries = try #require(section["accounts"] as? [[String: Any]])
        #expect(entries.count == 3)
        #expect(entries[0]["account"] as? String == "acct-two-renamed" && entries[0]["label"] as? String == "work")
        #expect(entries[0]["pinned"] as? Bool == true, "a renamed entry keeps its other keys")
        #expect(entries[1]["account"] as? String == "acct-one" && entries[1]["label"] == nil, "an empty short name is left out")
        #expect(entries[1]["colour"] as? String == "blue")
        #expect(entries[2]["account"] as? String == "acct-new" && entries[2]["label"] as? String == "extra")
        // The provider reads the written file back.
        let accounts = try OnePasswordAccounts.accounts(in: JSONSerialization.data(withJSONObject: section)).get()
        #expect(accounts.map(\.candidateLabel) == ["work", "acct-one", "extra"])
    }

    @Test("a first write creates the file's envelope; the old single account becomes the list")
    func firstWrite() throws {
        let created = try Self.object(OnePasswordAccounts.fileData(replacing: [.init(account: "acct-one", label: "personal")], over: .missingFile))
        #expect(created["version"] as? Int == 1)
        let entries = (((created["providers"] as? [String: Any])?["1password"] as? [String: Any])?["accounts"] as? [[String: Any]])
        #expect(entries?.count == 1 && entries?.first?["account"] as? String == "acct-one" && entries?.first?["label"] as? String == "personal")
        let converted = try Self.object(OnePasswordAccounts.fileData(
            replacing: [.init(account: "acct-old", label: "old", fileIndex: 0)],
            over: Self.data(#"{"version": 1, "providers": {"1password": {"account": "acct-old"}}}"#)))
        let section = (converted["providers"] as? [String: Any])?["1password"] as? [String: Any]
        #expect(section?["account"] == nil)
        #expect((section?["accounts"] as? [[String: Any]])?.first?["label"] as? String == "old")
        let emptied = try Self.object(OnePasswordAccounts.fileData(replacing: [], over: Self.data(#"{"version": 1}"#)))
        #expect((((emptied["providers"] as? [String: Any])?["1password"] as? [String: Any])?["accounts"] as? [Any])?.isEmpty == true)
    }

    @Test("rows that break a rule are refused before anything is written, by position, quoting nothing")
    func rowRules() {
        #expect(OnePasswordAccounts.rowsProblem([.init(account: "acct-one"), .init(account: "acct-one")]) == "Rows 1 and 2 name the same account.")
        #expect(OnePasswordAccounts.rowsProblem([.init(account: "")]) == "The account in row 1 is empty.")
        #expect(OnePasswordAccounts.rowsProblem([.init(account: "acct-one"), .init(account: "acct two ")])
            == "The account in row 2 has white space at an end or a control character.")
        #expect(OnePasswordAccounts.rowsProblem([.init(account: "acct-one", label: String(repeating: "x", count: 65))])
            == "The short name in row 1 is longer than 64 characters.")
        #expect(OnePasswordAccounts.rowsProblem([.init(account: String(repeating: "a", count: 257))]) == "The account in row 1 is longer than 256 characters.")
        #expect(throws: OnePasswordAccounts.WriteError.invalid("Rows 1 and 2 name the same account.")) {
            try OnePasswordAccounts.fileData(replacing: [.init(account: "acct-one"), .init(account: "acct-one")], over: .missingFile)
        }
        #expect(OnePasswordAccounts.accountProblem("acct-one") == nil)
        #expect(OnePasswordAccounts.labelProblem("") == nil)
        #expect(OnePasswordAccounts.labelProblem("work\u{7}") == "has a control character")
    }

    @Test("qualified item ids: a token, then the vault and item")
    func qualifiedIDs() {
        let id = QualifiedItemID(token: "a12", reference: ItemReference(vaultID: "vault1", itemID: "itemA"))
        #expect(id.id.rawValue == "a12.vault1.itemA")
        #expect(QualifiedItemID(id.id) == id)
        for raw in ["vault1.itemA", "a.vault1.itemA", "b1.vault1.itemA", "a1.vault1", "a1x.vault1.itemA", "a1.vault1.item-A", "a1234567890.v.i"] {
            #expect(QualifiedItemID(CredentialItemID(rawValue: raw)) == nil, "\(raw)")
        }
    }
}
