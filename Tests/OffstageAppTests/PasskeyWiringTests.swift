import Credentials
import Foundation
import HostShell
import MCPHost
import MCPTools
import OffstageEngine
import RelayWire
import Synchronization
import Testing

@testable import Offstage

/// The app's agent-owned passkeys (ofs-0y0.19): which store each session gets, which session its questions go to, and what
/// Settings and `status` list. The vault is over in-memory items and software keys, and the store map is in a scratch
/// folder: no test touches the Keychain, the Secure Enclave or the person's state folder.
@MainActor
@Suite("Passkey wiring")
struct PasskeyWiringTests {
    static let identifier = UUID(uuidString: "0F6B2C8E-1111-4A5B-9C3D-000000000001")!
    static let other = UUID(uuidString: "8C1D93A0-2222-4A5B-9C3D-000000000002")!
    static let account = PasskeyAccount(userHandle: Data([1, 2, 3]), name: "agent", displayName: "Agent")

    /// Never locked: the session's own lock state is not read, since the Mac may be locked while tests run.
    struct Unlocked: ScreenLockChecking {
        func isScreenLocked() -> Bool { false }
    }

    static func vault(_ items: InMemoryPasskeyItems = InMemoryPasskeyItems()) -> PasskeyVault {
        PasskeyVault(items: items, keys: PasskeyKeys.software, screenLock: Unlocked())
    }

    /// A store map in a scratch folder, with `entries`.
    static func storeMap(_ entries: [String: UUID]) throws -> ProfileStoreMap {
        let folder = FileManager.default.temporaryDirectory.appending(path: "offstage-passkey-wiring-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let file = folder.appending(path: ProfileStoreMap.fileName)
        let map = ProfileStoreMap(file: file) { data in try data.write(to: file) }
        try map.update(entries.mapValues { $0 })
        return map
    }

    @Test("a non-persistent session gets an in-memory store of its own; a persistent one the vault's store for its identifier")
    func storePerSession() throws {
        let vault = Self.vault()
        let make = PasskeyWiring.authenticators(vault: vault, approvals: PersonApprovals(), claudeSession: { _ in "claude-a" },
                                                isPaused: { false })
        let ephemeral = try #require(make(SessionID("s1"), .ephemeral))
        let another = try #require(make(SessionID("s2"), .ephemeral))
        #expect(ephemeral.store is InMemoryPasskeyKeyStore)
        #expect((ephemeral.store as? InMemoryPasskeyKeyStore) !== (another.store as? InMemoryPasskeyKeyStore), "one store per session")
        let persistent = try #require(make(SessionID("s3"), .persistent(profile: Self.identifier)))
        let store = try #require(persistent.store as? PersistentPasskeyKeyStore)
        #expect(store.scope == "0f6b2c8e-1111-4a5b-9c3d-000000000001")
        #expect(persistent.approval is PasskeyPersonApproval)
    }

    @Test("a page's question goes to the Claude session that owns the browser; a browser nobody owns is refused without asking")
    func questionsFindTheirSession() async throws {
        let approvals = PersonApprovals()
        let make = PasskeyWiring.authenticators(vault: Self.vault(), approvals: approvals,
                                                claudeSession: { $0 == SessionID("owned") ? "claude-a" : nil }, isPaused: { false })
        let request = PasskeyApprovalRequest(action: .create(Self.account), relyingPartyID: "example.com",
                                             caller: PasskeyCaller(origin: CredentialOrigin(scheme: "https", host: "example.com", port: nil)!))
        let orphan = try #require(make(SessionID("orphan"), .ephemeral)).approval
        #expect(await orphan.approve(request) == false)
        #expect(approvals.pending().isEmpty)

        let owned = try #require(make(SessionID("owned"), .ephemeral)).approval
        async let answer = owned.approve(request)
        var pending: [PendingApproval] = []
        for _ in 0..<500 where pending.isEmpty {
            pending = approvals.pending()
            try await Task.sleep(for: .milliseconds(5))
        }
        let question = try #require(pending.first)
        #expect(question.request.session == "claude-a")
        approvals.answer(question.id, with: .allowOnce)
        #expect(await answer)
    }

    @Test("while every session is paused, a page's request is refused without asking, even one an earlier allow covers")
    func pauseRefuses() async throws {
        let paused = Mutex(false)
        let approvals = PersonApprovals(isPaused: { paused.withLock { $0 } })
        let make = PasskeyWiring.authenticators(vault: Self.vault(), approvals: approvals, claudeSession: { _ in "claude-a" },
                                                isPaused: { paused.withLock { $0 } })
        let approval = try #require(make(SessionID("owned"), .ephemeral)).approval
        let record = PasskeyRecord(credentialID: Data(repeating: 1, count: 32), relyingPartyID: "example.com", account: Self.account,
                                   publicKey: Data([4] + Array(repeating: 1, count: 64)), signCount: 0, created: .distantPast,
                                   lastUsed: .distantPast)
        let signIn = PasskeyApprovalRequest(action: .signIn(record), relyingPartyID: "example.com",
                                            caller: PasskeyCaller(origin: CredentialOrigin(scheme: "https", host: "example.com", port: nil)!))
        async let first = approval.approve(signIn)
        var pending: [PendingApproval] = []
        for _ in 0..<500 where pending.isEmpty {
            pending = approvals.pending()
            try await Task.sleep(for: .milliseconds(5))
        }
        approvals.answer(try #require(pending.first).id, with: .allowForSession)
        #expect(await first)

        paused.withLock { $0 = true }
        approvals.pauseBegan()
        #expect(await approval.approve(signIn) == false)
        #expect(approvals.pending().isEmpty)
    }

    @Test("status counts passkeys per site and names each profile from the store map, with no ID or key")
    func status() async throws {
        let items = InMemoryPasskeyItems()
        let vault = Self.vault(items)
        let work = PasskeyWiring.scope(of: Self.identifier)
        _ = try await vault.store(scope: work).createCredential(relyingPartyID: "example.com", account: Self.account)
        _ = try await vault.store(scope: work).createCredential(relyingPartyID: "example.com",
                                                                 account: PasskeyAccount(userHandle: Data([9]), name: "b", displayName: "B"))
        let record = try await vault.store(scope: PasskeyWiring.scope(of: Self.other)).createCredential(relyingPartyID: "a.test", account: Self.account)
        let map = try Self.storeMap(["name:work": Self.identifier])
        let names = PasskeyWiring.profileNames(stores: map)
        #expect(names == [work: "work"])
        let status = PasskeyWiring.status(of: vault, names: names)
        #expect(status == PasskeyStatus(total: 3, sites: [PasskeyStatus.Site(site: "a.test", profile: nil, passkeys: 1),
                                                          PasskeyStatus.Site(site: "example.com", profile: "work", passkeys: 2)]))
        let json = StatusJSON.string(from: status)
        #expect(json.contains(#""sites":[{"passkeys":1,"site":"a.test"}"#), "\(json)")
        #expect(!json.contains(WebAuthnEncoding.base64URL(record.credentialID)) && !json.contains(Self.identifier.uuidString.lowercased()))

        items.setFailure(.unavailable("the Keychain is locked"), for: .summaries)
        vault.reload()
        #expect(PasskeyWiring.status(of: vault, names: names) == PasskeyStatus(total: 0, sites: [], problem: "the Keychain is locked"))
    }

    @Test("a folder profile is named by its derived name, never its path")
    func folderProfileName() throws {
        let key = "/private/tmp/offstage-tests/site"
        let map = try Self.storeMap(["folder:" + key: Self.identifier])
        let name = try #require(PasskeyWiring.profileNames(stores: map)[PasskeyWiring.scope(of: Self.identifier)])
        #expect(name.hasPrefix("site~") && !name.contains("/"), "\(name)")
        #expect(PasskeyWiring.profileNames(stores: nil).isEmpty)
    }

    @Test("Settings lists the sites with their profiles and removes one site's passkeys in its profile")
    func settings() async throws {
        let items = InMemoryPasskeyItems()
        let vault = Self.vault(items)
        let work = PasskeyWiring.scope(of: Self.identifier)
        _ = try await vault.store(scope: work).createCredential(relyingPartyID: "example.com", account: Self.account)
        _ = try await vault.store(scope: work).createCredential(relyingPartyID: "a.test", account: Self.account)
        let source = PasskeyWiring.settingsSource(vault: vault, stores: try Self.storeMap(["name:work": Self.identifier]))
        let listing = source.sites()
        #expect(listing.problem == nil)
        #expect(listing.rows.map { "\($0.site) \($0.profile ?? "-") \($0.count)" } == ["a.test work 1", "example.com work 1"])
        let removed = try await source.remove(try #require(listing.rows.last))
        #expect(removed == 1)
        #expect(source.sites().rows.map(\.site) == ["a.test"])
        #expect(items.items.count == 1)

        items.setFailure(.unavailable("denied"), for: .delete)
        await #expect(throws: (any Error).self) { try await source.remove(try #require(source.sites().rows.first)) }
        items.setFailure(.unavailable("locked"), for: .summaries)
        #expect(source.sites() == SettingsPasskeys.Listing(rows: [], problem: "locked"))
    }
}
