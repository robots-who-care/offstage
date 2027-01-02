import Credentials
import Foundation
import OnePasswordBridge
import Synchronization
import Testing
@testable import OnePasswordCredentials

/// The 1Password provider against a stand-in bridge and a manual clock (ofs-57v.2). Nothing here creates an SDK client
/// or contacts 1Password: every bridge call goes to `StandInBridge`.
@Suite("1Password provider")
struct OnePasswordProviderTests {
    // MARK: Lazy, single client

    @Test("constructing the provider and reading its state create no client and call nothing")
    func nothingRunsUntilACall() {
        let fixture = Fixture()
        #expect(fixture.bridge.calls.isEmpty)
        #expect(fixture.provider.state() == .needsApproval("no 1Password approval yet in this run of Offstage; the first call asks for one"))
        #expect(fixture.provider.name == "1password")
        #expect(fixture.bridge.calls.isEmpty, "state() must not reach the bridge")
    }

    @Test("the first call creates the client with the approval window; later calls and concurrent callers share it")
    func lazySingleClient() async throws {
        let fixture = Fixture()
        let gate = Gate()
        fixture.bridge.script(create: .block(gate, then: .success(7)))
        let first = Task { await outcome { try await fixture.provider.resolve(passwordRequest) } }
        #expect(await gate.waitUntilEntered())
        #expect(fixture.provider.state() == .needsApproval("waiting for approval in 1Password"))
        let others = (0..<3).map { _ in Task { await outcome { try await fixture.provider.resolve(passwordRequest) } } }
        await settle()
        gate.open()
        #expect(await first.value.value?.revealedString() == "fixture-password-1")
        for other in others { #expect(await other.value.value != nil) }
        #expect(fixture.bridge.createCount == 1)
        #expect(fixture.bridge.calls.first == .create(account: placeholderAccount, deadline: .seconds(60)))
        let passwordClients = fixture.bridge.calls.compactMap { if case .password(let client, _, _) = $0 { client } else { nil } }
        #expect(passwordClients == [7, 7, 7, 7])
        #expect(fixture.provider.state() == .ready)
        #expect(fixture.bridge.released.isEmpty)
    }

    @Test("every bridge call carries its deadline: 60 s to create, 30 s to read a fresh client")
    func deadlinesReachTheBridge() async {
        let fixture = Fixture()
        _ = await outcome { try await fixture.provider.resolve(passwordRequest) }
        _ = await outcome { try await fixture.provider.oneTimeCode(for: itemA, boundTo: loginOrigin) }
        #expect(fixture.bridge.calls == [
            .create(account: placeholderAccount, deadline: .seconds(60)),
            .password(client: 1, item: "vault1.itemA", deadline: .seconds(30)),
            .totp(client: 1, item: "vault1.itemA", deadline: .seconds(30)),
        ])
    }

    // MARK: Deadlines

    @Test("a hung call times out at its deadline, the client is retired, released when the call returns, and replaced")
    func hungCallTimesOut() async throws {
        let fixture = Fixture()
        _ = try await fixture.provider.resolve(passwordRequest)
        let gate = Gate()
        fixture.bridge.script(password: .block(gate, then: .success(ItemSecret(websites: [], value: SecretValue("late")))))
        let done = Flag()
        let task = Task {
            let result = await outcome { try await fixture.provider.resolve(passwordRequest) }
            done.set()
            return result
        }
        #expect(await gate.waitUntilEntered())
        #expect(await fixture.clock.waitForSleeper(dueIn: .seconds(30)))
        fixture.clock.advance(by: .seconds(29))
        await settle()
        #expect(!done.isSet, "the call must not fail before its deadline")
        fixture.clock.advance(by: .seconds(1))
        let result = await task.value
        #expect(result.failure == .timedOut("1Password did not answer within 30 s; try again (1Password will ask for approval again)"))
        #expect(fixture.bridge.released.isEmpty, "the stuck call still holds its client")
        #expect(fixture.client.snapshot.live == nil)
        #expect(fixture.provider.state() == .needsApproval("the last 1Password call did not answer in time; the next call asks 1Password for approval again"))
        gate.open()
        #expect(await eventually { fixture.bridge.released == [1] }, "released once the stuck call returned")
        _ = try await fixture.provider.resolve(passwordRequest)
        #expect(fixture.bridge.createCount == 2)
        #expect(fixture.provider.state() == .ready)
    }

    @Test("a late result is dropped: not delivered, nothing logged, and its client released")
    func lateResultIsDropped() async throws {
        let fixture = Fixture()
        _ = try await fixture.provider.resolve(passwordRequest)
        let gate = Gate()
        let lateSecret = "late-fixture-secret-9"
        fixture.bridge.script(password: .block(gate, then: .success(ItemSecret(
            websites: [OnePasswordBridge.Website(url: "https://login.example.test", label: "", autofillBehavior: "AnywhereOnWebsite")],
            value: SecretValue(lateSecret)))))
        let task = Task { await outcome { try await fixture.provider.resolve(passwordRequest) } }
        #expect(await gate.waitUntilEntered())
        #expect(await fixture.clock.waitForSleeper(dueIn: .seconds(30)))
        fixture.clock.advance(by: .seconds(30))
        let result = await task.value
        #expect(result.value == nil)
        let linesAtTimeout = fixture.events.all
        gate.open()
        #expect(await eventually { fixture.bridge.released == [1] })
        await settle()
        #expect(fixture.events.all == linesAtTimeout, "the late result is not logged")
        #expect(!fixture.events.all.joined().contains(lateSecret))
        #expect(!"\(result)".contains(lateSecret))
        #expect(fixture.client.snapshot.inFlight.isEmpty)
    }

    @Test("a canceled caller returns at once; the call's late result settles its lease and keeps the client")
    func cancellation() async throws {
        let fixture = Fixture()
        _ = try await fixture.provider.resolve(passwordRequest)
        let gate = Gate()
        fixture.bridge.script(password: .block(gate, then: .success(ItemSecret(websites: [], value: SecretValue("x")))))
        let task = Task { await outcome { try await fixture.provider.resolve(passwordRequest) } }
        #expect(await gate.waitUntilEntered())
        task.cancel()
        #expect(await task.value.failure == .canceled)
        #expect(fixture.client.snapshot.live == 1)
        gate.open()
        #expect(await eventually { fixture.client.snapshot.inFlight.isEmpty })
        #expect(fixture.bridge.released.isEmpty)
    }

    @Test("a caller canceled while waiting for approval returns at once; the creation goes on for the others")
    func canceledWhileWaitingForApproval() async throws {
        let fixture = Fixture()
        let gate = Gate()
        fixture.bridge.script(create: .block(gate, then: .success(4)))
        let first = Task { await outcome { try await fixture.provider.resolve(passwordRequest) } }
        #expect(await gate.waitUntilEntered())
        let second = Task { await outcome { try await fixture.provider.resolve(passwordRequest) } }
        await settle()
        second.cancel()
        #expect(await second.value.failure == .canceled)
        gate.open()
        #expect(await first.value.value != nil)
        #expect(fixture.bridge.createCount == 1)
        #expect(fixture.provider.state() == .ready)
    }

    @Test("a client unused past the lapse margin gets the approval window for its next read, since 1Password may ask inside it")
    func idleClientReadsWithTheApprovalWindow() async throws {
        let fixture = Fixture()
        _ = try await fixture.provider.resolve(passwordRequest)
        fixture.clock.advance(by: .seconds(9 * 60))
        #expect(fixture.provider.state() == .needsApproval("unused for 9 minutes; 1Password asks again after 10 idle minutes"))
        let gate = Gate()
        fixture.bridge.script(password: .block(gate, then: .success(ItemSecret(websites: [], value: SecretValue("x")))))
        let task = Task { await outcome { try await fixture.provider.resolve(passwordRequest) } }
        #expect(await gate.waitUntilEntered())
        #expect(await fixture.clock.waitForSleeper(dueIn: .seconds(60)))
        fixture.clock.advance(by: .seconds(60))
        #expect(await task.value.failure == .approvalRequired("approve Offstage in 1Password"))
        #expect(fixture.bridge.calls.last == .password(client: 1, item: "vault1.itemA", deadline: .seconds(60)))
        gate.open()
        #expect(await eventually { fixture.bridge.released == [1] })
    }

    // MARK: Locked Mac

    @Test("on a locked Mac every operation fails at once with the decided text and no bridge call")
    func lockedFailsAtOnce() async {
        let fixture = Fixture()
        fixture.lock.set(true)
        #expect(fixture.provider.state() == .locked)
        let results: [CredentialError?] = [
            await outcome { try await fixture.provider.candidates(for: loginOrigin) }.failure,
            await outcome { try await fixture.provider.resolve(passwordRequest) }.failure,
            await outcome { try await fixture.provider.oneTimeCode(for: itemA, boundTo: loginOrigin) }.failure,
        ]
        for error in results {
            #expect(error == .locked)
            #expect(error.map(String.init(describing:)) == "the Mac is locked; try again after unlocking")
        }
        #expect(fixture.bridge.calls.isEmpty)
        #expect(fixture.events.all.contains("the Mac is locked; a credential call was refused without asking 1Password"))
    }

    @Test("a Mac locked while a read is in flight: the read's refusal leads to the lock text, not a new client")
    func lockBeforeReapproval() async throws {
        let fixture = Fixture()
        _ = try await fixture.provider.resolve(passwordRequest)
        let gate = Gate()
        // What 1Password answers once the screen locks (spike 4): read as a lapsed approval.
        fixture.bridge.script(password: .block(gate, then: .failure(BridgeFailure(code: "needs-approval", message: "Denied authorization for SDK client"))))
        let task = Task { await outcome { try await fixture.provider.resolve(passwordRequest) } }
        #expect(await gate.waitUntilEntered())
        fixture.lock.set(true)
        gate.open()
        #expect(await task.value.failure == .locked)
        #expect(fixture.bridge.createCount == 1, "no new client, so no approval prompt, while the Mac is locked")
        fixture.lock.set(false)
        _ = try await fixture.provider.resolve(passwordRequest)
        #expect(fixture.bridge.createCount == 2, "after unlocking, the next call asks for approval again")
    }

    // MARK: Re-approval

    @Test("a lapsed approval waits up to 60 s for a new one, then fails with \"approve Offstage in 1Password\"")
    func needsApprovalWaitsThenFails() async throws {
        let fixture = Fixture()
        _ = try await fixture.provider.resolve(passwordRequest)
        fixture.bridge.script(password: .answer(.failure(BridgeFailure(code: "needs-approval", message: "invalid client id"))))
        let gate = Gate()
        fixture.bridge.script(create: .block(gate, then: .success(2)))
        let done = Flag()
        let task = Task {
            let result = await outcome { try await fixture.provider.resolve(passwordRequest) }
            done.set()
            return result
        }
        #expect(await gate.waitUntilEntered())
        #expect(await fixture.clock.waitForSleeper(dueIn: .seconds(60)))
        #expect(fixture.bridge.released == [1], "the lapsed client is released at once (no call holds it)")
        #expect(fixture.provider.state() == .needsApproval("waiting for approval in 1Password"))
        fixture.clock.advance(by: .seconds(59))
        await settle()
        #expect(!done.isSet, "still waiting for the person at 59 s")
        fixture.clock.advance(by: .seconds(1))
        let error = try #require(await task.value.failure)
        #expect(error == .approvalRequired("approve Offstage in 1Password"))
        #expect(String(describing: error) == "approve Offstage in 1Password")
        #expect(fixture.bridge.sdkCalls.last == .create(account: placeholderAccount, deadline: .seconds(60)))
        #expect(fixture.bridge.sdkCalls.count == 4, "create, read, the read that found the lapse, the new client")
        gate.open()
        #expect(await eventually { fixture.bridge.released == [1, 2] }, "the approval that came late is released, never used")
        #expect(fixture.client.snapshot.live == nil)
    }

    @Test("a revoked approval recovers when the person approves within the window: a new client, the call once more")
    func needsApprovalRecovers() async throws {
        let fixture = Fixture()
        _ = try await fixture.provider.resolve(passwordRequest)
        fixture.bridge.script(password: .answer(.failure(BridgeFailure(code: "needs-approval", message: "Denied authorization for SDK client"))))
        let secret = try await fixture.provider.resolve(passwordRequest)
        #expect(secret.revealedString() == "fixture-password-1")
        #expect(fixture.bridge.createCount == 2)
        #expect(fixture.bridge.released == [1])
        #expect(fixture.provider.state() == .ready)
        #expect(fixture.events.all.contains("account 1: waiting for 1Password's approval again"))
    }

    @Test("a second lapse right after the new approval fails with the approval text, not a retry loop")
    func secondLapseFails() async throws {
        let fixture = Fixture()
        _ = try await fixture.provider.resolve(passwordRequest)
        let lapse = BridgeFailure(code: "needs-approval", message: "invalid client id")
        fixture.bridge.script(password: .answer(.failure(lapse)), .answer(.failure(lapse)))
        #expect(await outcome { try await fixture.provider.resolve(passwordRequest) }.failure == .approvalRequired("approve Offstage in 1Password"))
        #expect(fixture.bridge.createCount == 2)
    }

    // MARK: Error mapping

    @Test("a read's bridge failures map to credential errors, and those that kill the client retire it", arguments: [
        (BridgeFailure(code: "unavailable", message: "connection was unexpectedly dropped by the desktop app"),
         CredentialError.unavailable("1Password is not available: connection was unexpectedly dropped by the desktop app"), true),
        (BridgeFailure(code: "not-found", message: "the item has no password field"), CredentialError.notFound("the item has no password field"), false),
        (BridgeFailure(code: "rate-limited", message: "too many"), CredentialError.rateLimited("1Password refused for too many requests: too many"), false),
        (BridgeFailure(code: "failed", message: "boom"), CredentialError.failed("1Password failed: boom"), false),
        (BridgeFailure(code: "bad-request", message: "itemId must be ASCII letters and digits", isBadRequest: true),
         CredentialError.failed("the 1Password bridge refused the request: itemId must be ASCII letters and digits"), false),
        (BridgeFailure(code: "timeout", message: "1Password did not answer in time"),
         CredentialError.timedOut("1Password did not answer within 30 s; try again (1Password will ask for approval again)"), true),
        (BridgeFailure(code: "totp-failed", message: "1Password could not compute the item's one-time code"),
         CredentialError.failed("1Password could not compute the item's one-time code"), false),
    ])
    func readErrorMapping(failure: BridgeFailure, expected: CredentialError, retires: Bool) async throws {
        let fixture = Fixture()
        _ = try await fixture.provider.resolve(passwordRequest)
        fixture.bridge.script(password: .answer(.failure(failure)))
        #expect(await outcome { try await fixture.provider.resolve(passwordRequest) }.failure == expected)
        #expect(fixture.bridge.released == (retires ? [1] : []))
        #expect(fixture.client.snapshot.live == (retires ? nil : 1))
    }

    @Test("a client creation's bridge failures map to credential errors", arguments: [
        (BridgeFailure(code: "needs-approval", message: "Denied authorization for SDK client"), CredentialError.approvalRequired("approve Offstage in 1Password")),
        (BridgeFailure(code: "timeout", message: "1Password did not answer in time"), CredentialError.approvalRequired("approve Offstage in 1Password")),
        (BridgeFailure(code: "unavailable", message: "1Password desktop application not found"),
         CredentialError.unavailable("1Password is not available: 1Password desktop application not found")),
        (BridgeFailure(code: "rate-limited", message: "slow"), CredentialError.rateLimited("1Password refused for too many requests: slow")),
        (BridgeFailure(code: "panic", message: "the SDK panicked"), CredentialError.failed("1Password could not create a client: the SDK panicked")),
    ])
    func creationErrorMapping(failure: BridgeFailure, expected: CredentialError) async {
        let fixture = Fixture()
        fixture.bridge.script(create: .answer(.failure(failure)))
        #expect(await outcome { try await fixture.provider.resolve(passwordRequest) }.failure == expected)
        #expect(fixture.bridge.sdkCalls.count == 1, "no read without a client")
        if case .unavailable(let text) = expected {
            #expect(fixture.provider.state() == .unavailable(text))
        }
    }

    @Test("a creation that the person does not approve within 60 s fails with the approval text")
    func creationTimesOut() async {
        let fixture = Fixture()
        let gate = Gate()
        fixture.bridge.script(create: .block(gate, then: .success(3)))
        let task = Task { await outcome { try await fixture.provider.resolve(passwordRequest) } }
        #expect(await gate.waitUntilEntered())
        #expect(await fixture.clock.waitForSleeper(dueIn: .seconds(60)))
        fixture.clock.advance(by: .seconds(60))
        #expect(await task.value.failure == .approvalRequired("approve Offstage in 1Password"))
        #expect(fixture.provider.state() == .needsApproval("1Password's approval was not given; the next call asks again"))
        gate.open()
        #expect(await eventually { fixture.bridge.released == [3] })
    }

    // MARK: Origin binding and results

    @Test("a resolve for another origin is refused and the secret never leaves the provider")
    func originMismatch() async throws {
        let fixture = Fixture()
        let secretText = "mismatch-fixture-secret-4"
        fixture.bridge.script(password: .answer(.success(ItemSecret(
            websites: [OnePasswordBridge.Website(url: "https://login.other.test", label: "", autofillBehavior: "AnywhereOnWebsite")],
            value: SecretValue(secretText)))))
        let error = try #require(await outcome { try await fixture.provider.resolve(passwordRequest) }.failure)
        #expect(error == .originMismatch(origin: loginOrigin, itemWebsites: ["https://login.other.test"]))
        #expect(!String(describing: error).contains(secretText))
    }

    @Test("matching is by registrable domain on the websites read with each value; ExactDomain stays exact")
    func registrableDomainBinding() async throws {
        let fixture = Fixture()
        let parent = OnePasswordBridge.Website(url: "https://example.test", label: "", autofillBehavior: "AnywhereOnWebsite")
        fixture.bridge.script(password: .answer(.success(ItemSecret(websites: [parent], value: SecretValue("registrable-secret-1")))))
        #expect(try await fixture.provider.resolve(passwordRequest).revealedString() == "registrable-secret-1",
                "an item for example.test fills login.example.test")
        let exact = OnePasswordBridge.Website(url: "https://example.test", label: "", autofillBehavior: "ExactDomain")
        fixture.bridge.script(password: .answer(.success(ItemSecret(websites: [exact], value: SecretValue("registrable-secret-2")))))
        #expect(await outcome { try await fixture.provider.resolve(passwordRequest) }.failure
            == .originMismatch(origin: loginOrigin, itemWebsites: ["https://example.test"]))
        fixture.bridge.setDefaultWebsites([.init(url: "https://example.test", label: "", autofillBehavior: "Never")])
        #expect(await outcome { try await fixture.provider.oneTimeCode(for: itemA, boundTo: loginOrigin) }.failure
            == .originMismatch(origin: loginOrigin, itemWebsites: ["https://example.test"]))
    }

    @Test("a fill into a frame from another site than the top page is matched against the frame: the top page's item is refused")
    func frameOriginBinding() async throws {
        let fixture = Fixture()
        // The top page is login.example.test (the item's site); the field is in a frame from widgets.other.test.
        let frame = try #require(CredentialOrigin(scheme: "https", host: "widgets.other.test", port: nil))
        fixture.bridge.setDefaultItems([OnePasswordBridge.ItemOverview(vaultId: "vault1", itemId: "itemA", title: "Example", category: "Login",
                                                                       websites: [.init(url: "https://login.example.test", label: "", autofillBehavior: "AnywhereOnWebsite")])])
        #expect(try await fixture.provider.candidates(for: frame).isEmpty)
        #expect(await outcome { try await fixture.provider.resolve(SecretRequest(item: itemA, field: .password, origin: frame)) }.failure
            == .originMismatch(origin: frame, itemWebsites: ["https://login.example.test"]))
        #expect(try await fixture.provider.candidates(for: loginOrigin).map(\.id) == [itemA])
    }

    @Test("an origin that can never be filled, or an item id the provider did not issue, is refused before any bridge call")
    func refusedBeforeTheBridge() async {
        let fixture = Fixture()
        let http = CredentialOrigin(scheme: "http", host: "login.example.test", port: nil)!
        let refusedOrigin = await outcome { try await fixture.provider.candidates(for: http) }.failure
        #expect(refusedOrigin == .invalidRequest("http://login.example.test cannot be filled from 1Password: only https frames, or http on this Mac (localhost), can be"))
        for raw in ["vault1/itemA", "vault1.", ".itemA", "a.b.c", "vault1.item-A", "", "vault1.itemA", "b1.vault1.itemA", "a1.vault1",
                    "a.vault1.itemA", "a1234567890.vault1.itemA"] {
            let request = SecretRequest(item: CredentialItemID(rawValue: raw), field: .password, origin: loginOrigin)
            let error = await outcome { try await fixture.provider.resolve(request) }.failure
            #expect(error == .invalidRequest("\(raw) is not an item id from 1Password's candidate list"), "\(raw)")
        }
        #expect(fixture.bridge.calls.isEmpty)
    }

    @Test("candidates keep matching Login and Password items with details, and drop Never websites and unreadable ids")
    func candidates() async throws {
        let fixture = Fixture()
        let login = OnePasswordBridge.Website(url: "https://login.example.test/signin", label: "website", autofillBehavior: "AnywhereOnWebsite")
        fixture.bridge.setDefaultItems([
            OnePasswordBridge.ItemOverview(vaultId: "vault1", itemId: "itemA", title: "Example", category: "Login", websites: [login]),
            OnePasswordBridge.ItemOverview(vaultId: "vault1", itemId: "itemB", title: "Other", category: "Login",
                                           websites: [.init(url: "https://other.test", label: "", autofillBehavior: "AnywhereOnWebsite")]),
            OnePasswordBridge.ItemOverview(vaultId: "vault1", itemId: "itemC", title: "Never", category: "Login",
                                           websites: [.init(url: "https://login.example.test", label: "", autofillBehavior: "Never")]),
            OnePasswordBridge.ItemOverview(vaultId: "vault1", itemId: "itemD", title: "Unknown rule", category: "Login",
                                           websites: [.init(url: "https://login.example.test", label: "", autofillBehavior: "SomethingNew")]),
            OnePasswordBridge.ItemOverview(vaultId: "vault/1", itemId: "itemE", title: "Bad id", category: "Login", websites: [login]),
        ])
        fixture.bridge.setDefaultDetails(OnePasswordBridge.ItemDetails(
            vaultId: "vault1", itemId: "itemA", title: "Example", category: "Login", websites: [login],
            username: "user@example.test", hasPassword: true, hasTotp: true))
        let candidates = try await fixture.provider.candidates(for: loginOrigin)
        #expect(candidates == [CredentialCandidate(
            id: itemA, title: "Example", websites: [CredentialWebsite(url: "https://login.example.test/signin", autofill: .anywhereOnWebsite)],
            username: "user@example.test", hasOneTimeCode: true, account: placeholderAccount)],
            "the id names the account by its token; the label is the account as typed when it has no short name")
        #expect(fixture.bridge.calls == [
            .create(account: placeholderAccount, deadline: .seconds(60)),
            .list(client: 1, deadline: .seconds(30)),
            .details(client: 1, item: "vault1.itemA", deadline: .seconds(30)),
        ])
    }

    // MARK: Item overview cache

    /// One Login item for login.example.test, as 1Password lists it.
    static let listedItem = OnePasswordBridge.ItemOverview(
        vaultId: "vault1", itemId: "itemA", title: "Example", category: "Login",
        websites: [.init(url: "https://login.example.test", label: "website", autofillBehavior: "AnywhereOnWebsite")])

    @Test("the cached item type holds an id, a title and websites with their autofill rules, and nothing that could hold a secret")
    func cachedOverviewHoldsNoSecret() {
        let overview = CachedItemOverview(id: cachedItemA, title: "Example",
                                          websites: [CredentialWebsite(url: "https://login.example.test", autofill: .exactDomain)])
        // The stored properties and their types, all the way down: strings, the autofill rule, and containers of them.
        let fields = Mirror(reflecting: overview).children.map { ($0.label, ObjectIdentifier(type(of: $0.value))) }
        #expect(fields.map(\.0) == ["id", "title", "websites"])
        #expect(fields.map(\.1) == [ObjectIdentifier(CredentialItemID.self), ObjectIdentifier(String.self),
                                    ObjectIdentifier([CredentialWebsite].self)])
        let idFields = Mirror(reflecting: overview.id).children.map { ($0.label, ObjectIdentifier(type(of: $0.value))) }
        #expect(idFields.map(\.0) == ["rawValue"])
        #expect(idFields.map(\.1) == [ObjectIdentifier(String.self)])
        let websiteFields = Mirror(reflecting: overview.websites[0]).children.map { ($0.label, ObjectIdentifier(type(of: $0.value))) }
        #expect(websiteFields.map(\.0) == ["url", "autofill"])
        #expect(websiteFields.map(\.1) == [ObjectIdentifier(String.self), ObjectIdentifier(CredentialWebsite.Autofill.self)])
        // No field anywhere is a SecretValue or bytes: every leaf is a string or an autofill rule.
        var leaves = 0
        func visit(_ value: Any) {
            #expect(!(value is SecretValue) && !(value is Data) && !(value is [UInt8]), "\(type(of: value))")
            if value is String || value is CredentialWebsite.Autofill {
                leaves += 1
                return
            }
            for child in Mirror(reflecting: value).children { visit(child.value) }
        }
        visit(overview)
        #expect(leaves == 4)
    }

    @Test("candidates reuse the item list their client made, for the overview lifetime; the cache keeps no username or secret")
    func overviewsAreReused() async throws {
        let fixture = Fixture()
        fixture.bridge.setDefaultItems([Self.listedItem])
        #expect(try await fixture.provider.candidates(for: loginOrigin).map(\.id) == [itemA])
        _ = try await fixture.provider.resolve(passwordRequest)
        _ = try await fixture.provider.oneTimeCode(for: itemA, boundTo: loginOrigin)
        fixture.clock.advance(by: .seconds(4 * 60))
        let again = try await fixture.provider.candidates(for: loginOrigin)
        #expect(again.map(\.id) == [itemA])
        #expect(again.first?.username == "user@example.test", "usernames are read per item, not cached")
        #expect(fixture.bridge.calls == [
            .create(account: placeholderAccount, deadline: .seconds(60)),
            .list(client: 1, deadline: .seconds(30)),
            .details(client: 1, item: "vault1.itemA", deadline: .seconds(30)),
            .password(client: 1, item: "vault1.itemA", deadline: .seconds(30)),
            .totp(client: 1, item: "vault1.itemA", deadline: .seconds(30)),
            .details(client: 1, item: "vault1.itemA", deadline: .seconds(30)),
        ])
        let cached = try #require(fixture.overviews.overviews(listedBy: 1))
        #expect(cached == [CachedItemOverview(id: cachedItemA, title: "Example",
                                              websites: [CredentialWebsite(url: "https://login.example.test", autofill: .anywhereOnWebsite)])])
        var dumped = ""
        dump(cached, to: &dumped)
        for value in ["fixture-password-1", "123456", "user@example.test"] { #expect(!dumped.contains(value)) }
        // Past the lifetime (5 minutes by default) the next candidates list again.
        fixture.clock.advance(by: .seconds(60))
        _ = try await fixture.provider.candidates(for: loginOrigin)
        #expect(fixture.bridge.calls.suffix(2) == [.list(client: 1, deadline: .seconds(30)), .details(client: 1, item: "vault1.itemA", deadline: .seconds(30))])
    }

    @Test("a cached list with no match for the frame is listed again, so an item just added is found")
    func missListsAgain() async throws {
        let fixture = Fixture()
        fixture.bridge.setDefaultItems([Self.listedItem])
        _ = try await fixture.provider.candidates(for: loginOrigin)
        let added = OnePasswordBridge.ItemOverview(vaultId: "vault1", itemId: "itemB", title: "New", category: "Login",
                                                   websites: [.init(url: "https://new.other.test", label: "", autofillBehavior: "AnywhereOnWebsite")])
        fixture.bridge.setDefaultItems([Self.listedItem, added])
        let other = try #require(CredentialOrigin(scheme: "https", host: "new.other.test", port: nil))
        #expect(try await fixture.provider.candidates(for: other).map(\.id.rawValue) == ["a1.vault1.itemB"])
        #expect(fixture.bridge.calls.filter { if case .list = $0 { true } else { false } }.count == 2)
        #expect(fixture.overviews.overviews(listedBy: 1)?.count == 2, "the new list replaced the old one")
    }

    @Test("a list serves only while its client is approved and in use, and a locked Mac clears it and still fails at once")
    func overviewsFollowTheClient() async throws {
        let fixture = Fixture(deadlines: .init(overviewLifetime: .seconds(30 * 60)))
        fixture.bridge.setDefaultItems([Self.listedItem])
        _ = try await fixture.provider.candidates(for: loginOrigin)
        // Idle past the lapse margin: the client is no longer ready, so the list is not used (and the read gets the
        // approval window, since 1Password may ask).
        fixture.clock.advance(by: .seconds(9 * 60))
        _ = try await fixture.provider.candidates(for: loginOrigin)
        #expect(fixture.bridge.calls.filter { if case .list = $0 { true } else { false } }
            == [.list(client: 1, deadline: .seconds(30)), .list(client: 1, deadline: .seconds(60))])
        // A locked Mac: refused before the cache or the bridge, and the list is dropped.
        let before = fixture.bridge.calls.count
        fixture.lock.set(true)
        #expect(await outcome { try await fixture.provider.candidates(for: loginOrigin) }.failure == .locked)
        #expect(fixture.bridge.calls.count == before)
        #expect(!fixture.overviews.hasFreshList)
        fixture.lock.set(false)
        _ = try await fixture.provider.candidates(for: loginOrigin)
        #expect(fixture.bridge.calls.filter { if case .list = $0 { true } else { false } }.count == 3)
        // A retired client's list is not used by the next one.
        fixture.bridge.script(password: .answer(.failure(BridgeFailure(code: BridgeFailure.unavailable, message: "1Password went away"))))
        _ = await outcome { try await fixture.provider.resolve(passwordRequest) }
        _ = try await fixture.provider.candidates(for: loginOrigin)
        #expect(fixture.bridge.calls.contains { if case .list(client: 2, _) = $0 { true } else { false } })
    }

    @Test("a one-time code comes back redacted with its period; a username resolves through the item's details")
    func codeAndUsername() async throws {
        let fixture = Fixture()
        let code = try await fixture.provider.oneTimeCode(for: itemA, boundTo: loginOrigin)
        #expect(code.period == .seconds(30))
        #expect(code.code.revealedString() == "123456")
        #expect("\(code.code)" == SecretValue.redacted)
        let username = try await fixture.provider.resolve(SecretRequest(item: itemA, field: .username, origin: loginOrigin))
        #expect(username.revealedString() == "user@example.test")
        fixture.bridge.setDefaultDetails(OnePasswordBridge.ItemDetails(
            vaultId: "vault1", itemId: "itemA", title: "Example", category: "Login",
            websites: [.init(url: "https://login.example.test", label: "", autofillBehavior: "AnywhereOnWebsite")],
            username: nil, hasPassword: true, hasTotp: false))
        #expect(await outcome { try await fixture.provider.resolve(SecretRequest(item: itemA, field: .username, origin: loginOrigin)) }.failure
            == .notFound("the item has no username"))
    }

    @Test("descriptions of results and errors never show a secret")
    func redactedDescriptions() async throws {
        let fixture = Fixture()
        let secret = try await fixture.provider.resolve(passwordRequest)
        var dumped = ""
        dump(secret, to: &dumped)
        for text in ["\(secret)", String(reflecting: secret), dumped, "\(Result<SecretValue, CredentialError>.success(secret))"] {
            #expect(!text.contains("fixture-password-1"))
        }
        #expect(!fixture.events.all.joined(separator: "\n").contains("fixture-password-1"))
        #expect(!fixture.events.all.joined(separator: "\n").contains(placeholderAccount), "the account is personal: never logged")
    }

    // MARK: Configuration

    @Test("no credentials.json, no 1password section or no account is not configured, points at Settings, and calls nothing")
    func notConfigured() async throws {
        let fixture = Fixture(config: nil)
        let expected = "1Password is not set up: add your 1Password account in Offstage Settings > General > 1Password"
        #expect(OnePasswordProvider.notSetUp == expected)
        #expect(fixture.provider.state() == .notConfigured(expected))
        #expect(await outcome { try await fixture.provider.resolve(passwordRequest) }.failure == .notConfigured(expected))
        #expect(await outcome { try await fixture.provider.candidates(for: loginOrigin) }.failure == .notConfigured(expected))
        for config in [#"{"version": 1, "providers": {"other": {}}}"#, #"{"version": 1}"#,
                       #"{"version": 1, "providers": {"1password": {}}}"#, #"{"version": 1, "providers": {"1password": {"accounts": []}}}"#] {
            fixture.writeConfig(config)
            #expect(fixture.provider.state() == .notConfigured(expected), "\(config)")
            #expect(await outcome { try await fixture.provider.searchCandidates(for: loginOrigin) }.failure == .notConfigured(expected))
        }
        #expect(!expected.contains("credentials.json"), "the person is sent to Settings, not to the file")
        #expect(fixture.bridge.calls.isEmpty)
    }

    @Test("a malformed credentials.json is unavailable with the reason, never quoting an account", arguments: [
        (#"{"version": 1, "providers": {"1password": {"account": " Personal Fixture"}}}"#, "has white space at an end or a control character"),
        (#"{"version": 1, "providers": {"1password": {"account": "Personal\u0007Fixture"}}}"#, "has white space at an end or a control character"),
        (#"{"version": 1, "providers": {"1password": {"account": ""}}}"#, "\"account\" is empty"),
        (#"{"version": 1, "providers": {"1password": {"account": 42}}}"#, "\"account\" is not a string"),
        (#"{"version": 1, "providers": {"1password": []}}"#, "is not an object"),
        (#"{"version": 2, "providers": {}}"#, "its \"version\" is not 1"),
        ("{not json", "it is not valid JSON"),
        (#"{"version": 1, "providers": {"1password": {"accounts": "Personal Fixture"}}}"#, "\"accounts\" is not a list"),
        (#"{"version": 1, "providers": {"1password": {"accounts": ["Personal Fixture"]}}}"#, "\"accounts\" entry 1 is not an object"),
        (#"{"version": 1, "providers": {"1password": {"accounts": [{"account": "Personal Fixture"}, {"label": "work"}]}}}"#,
         "\"accounts\" entry 2 has no \"account\""),
        (#"{"version": 1, "providers": {"1password": {"accounts": [{"account": "Personal Fixture "}]}}}"#,
         "\"accounts\" entry 1 has an \"account\" that has white space at an end or a control character"),
        (#"{"version": 1, "providers": {"1password": {"accounts": [{"account": "Personal Fixture", "label": 7}]}}}"#,
         "\"accounts\" entry 1 has a \"label\" that is not a string"),
        (#"{"version": 1, "providers": {"1password": {"accounts": [{"account": "Personal Fixture", "label": "Personal\u0007"}]}}}"#,
         "\"accounts\" entry 1 has a \"label\" that has a control character"),
    ])
    func malformedConfig(config: String, reason: String) async {
        let fixture = Fixture(config: config)
        guard case .unavailable(let text) = fixture.provider.state() else {
            Issue.record("expected unavailable, got \(fixture.provider.state())")
            return
        }
        #expect(text.contains("credentials.json cannot be used: "))
        #expect(text.contains(reason), "\(text)")
        #expect(!text.contains("Personal"), "the account is never quoted")
        #expect(await outcome { try await fixture.provider.resolve(passwordRequest) }.failure == .unavailable(text))
        #expect(fixture.bridge.calls.isEmpty)
    }

    @Test("status text replaces an account as a whole word only, so a short account leaves other words alone")
    func scrubsWholeWords() {
        let state = CredentialProviderState.unavailable("Work vault: network is down; the work.example account")
        let scrubbed = OnePasswordProvider.scrubbed(state, account: "work", position: 2)
        #expect(scrubbed == .unavailable("account 2 vault: network is down; the account 2.example account"))
        #expect(OnePasswordProvider.scrubbed(.unavailable("networking"), account: "work", position: 1) == .unavailable("networking"))
    }

    @Test("a longer account than 256 characters is refused")
    func overlongAccount() {
        let fixture = Fixture(config: #"{"version": 1, "providers": {"1password": {"account": "\#(String(repeating: "a", count: 257))"}}}"#)
        #expect(fixture.provider.state() == .unavailable("\(OnePasswordProvider.displayPath(CredentialsConfigFile(stateFolder: fixture.folder).url)) cannot be used: its \"1password\" \"account\" is longer than 256 characters"))
    }

    @Test("a changed account needs no relaunch: the next call makes the new account's client and releases the old one")
    func accountChanged() async throws {
        let fixture = Fixture()
        _ = try await fixture.provider.resolve(passwordRequest)
        fixture.writeConfig(#"{"version": 1, "providers": {"1password": {"account": "another-placeholder"}}}"#)
        #expect(fixture.provider.state() == .needsApproval("no 1Password approval yet in this run of Offstage; the first call asks for one"))
        fixture.bridge.setDefaultItems([Self.listedItem])
        let found = try await fixture.provider.candidates(for: loginOrigin)
        #expect(found.map(\.id.rawValue) == ["a2.vault1.itemA"], "a new account gets the next token, so an old id never reaches it")
        #expect(fixture.bridge.createdAccounts == [placeholderAccount, "another-placeholder"])
        #expect(fixture.bridge.released == [1], "the first account's client is released at the next use")
        #expect(await outcome { try await fixture.provider.resolve(passwordRequest) }.failure
            == .notFound("the item's 1Password account is no longer listed in Offstage Settings > General > 1Password"))
        #expect(fixture.provider.state() == .ready)
        #expect(!fixture.events.all.joined(separator: "\n").contains("placeholder"), "accounts are logged by position only")
    }

    // MARK: Waits told to the calling task (ofs-ml8.7)

    /// The spans one task hears through `ApprovalWaitReport`, in order: "began", then "ended <how>".
    final class HeardSpans: Sendable {
        private let lines = Mutex<[String]>([])
        var all: [String] { lines.withLock { $0 } }
        var observer: ApprovalWaitReport.Observer {
            ApprovalWaitReport.Observer(began: { [self] in
                record("began")
                return { [self] end in record("ended \(end)") }
            })
        }

        private func record(_ line: String) { lines.withLock { $0.append(line) } }

        /// Runs `body` with this record as the task's observer.
        func listening<Value: Sendable>(_ body: () async -> Value) async -> Value {
            await ApprovalWaitReport.$observer.withValue(observer) { await body() }
        }
    }

    @Test("a call hears its own wait on a creation, started or joined, and how it ended; a state read and an unbound call hear nothing")
    func creationWaitsTold() async throws {
        let fixture = Fixture()
        let gate = Gate()
        fixture.bridge.script(create: .block(gate, then: .success(7)))
        let first = HeardSpans(), joined = HeardSpans()
        let starter = Task { await first.listening { await outcome { try await fixture.provider.resolve(passwordRequest) } } }
        #expect(await gate.waitUntilEntered())
        let joiner = Task { await joined.listening { await outcome { try await fixture.provider.resolve(passwordRequest) } } }
        let unbound = Task { await outcome { try await fixture.provider.resolve(passwordRequest) } }
        #expect(await eventually { joined.all == ["began"] }, "\(joined.all)")
        #expect(first.all == ["began"])
        _ = fixture.provider.state()
        gate.open()
        #expect(await starter.value.value != nil)
        #expect(await joiner.value.value != nil)
        #expect(await unbound.value.value != nil)
        #expect(first.all == ["began", "ended answered"])
        #expect(joined.all == ["began", "ended answered"])

        // Approved and in use: the next call waits on nobody.
        let later = HeardSpans()
        _ = await later.listening { await outcome { try await fixture.provider.resolve(passwordRequest) } }
        #expect(later.all.isEmpty, "\(later.all)")
    }

    @Test("a creation that times out, or that 1Password refuses, ends the call's wait timed out or refused")
    func creationWaitEnds() async {
        let fixture = Fixture()
        let gate = Gate()
        fixture.bridge.script(create: .block(gate, then: .success(3)))
        let heard = HeardSpans()
        let task = Task { await heard.listening { await outcome { try await fixture.provider.resolve(passwordRequest) } } }
        #expect(await gate.waitUntilEntered())
        #expect(await fixture.clock.waitForSleeper(dueIn: .seconds(60)))
        fixture.clock.advance(by: .seconds(60))
        #expect(await task.value.failure == .approvalRequired("approve Offstage in 1Password"))
        #expect(heard.all == ["began", "ended timedOut"])
        gate.open()

        let refusing = Fixture()
        refusing.bridge.script(create: .answer(.failure(BridgeFailure(code: "needs-approval", message: "Denied authorization for SDK client"))))
        let denied = HeardSpans()
        #expect(await denied.listening { await outcome { try await refusing.provider.resolve(passwordRequest) } }.failure
            == .approvalRequired("approve Offstage in 1Password"))
        #expect(denied.all == ["began", "ended refused"])
    }

    @Test("a call on a ready account waits on nobody while another listed account has no approval yet and the state says needs approval")
    func secondUnusedAccount() async throws {
        let fixture = Fixture(config: Fixture.accountsConfig([(placeholderAccount, nil), (secondPlaceholderAccount, nil)]))
        _ = try await fixture.provider.resolve(passwordRequest)
        #expect(fixture.provider.state().name == "needs_approval", "account 2 has no approval yet: \(fixture.provider.state())")
        let heard = HeardSpans()
        let secret = await heard.listening { await outcome { try await fixture.provider.resolve(passwordRequest) } }
        #expect(secret.value?.revealedString() == "fixture-password-1")
        #expect(heard.all.isEmpty, "\(heard.all)")
        #expect(fixture.bridge.createdAccounts == [placeholderAccount], "the second account was never asked")
    }

    @Test("a read on a client idle 9 minutes may be re-authorized, so it is told as a possible wait; under 9 minutes it is not")
    func idleReadWaitsTold() async throws {
        let fixture = Fixture()
        _ = try await fixture.provider.resolve(passwordRequest)
        fixture.clock.advance(by: .seconds(8 * 60))
        let fresh = HeardSpans()
        _ = await fresh.listening { await outcome { try await fixture.provider.resolve(passwordRequest) } }
        #expect(fresh.all.isEmpty, "used 8 minutes ago: \(fresh.all)")

        fixture.clock.advance(by: .seconds(9 * 60))
        #expect(fixture.provider.state() == .needsApproval("unused for 9 minutes; 1Password asks again after 10 idle minutes"))
        let idle = HeardSpans()
        _ = await idle.listening { await outcome { try await fixture.provider.resolve(passwordRequest) } }
        // Answered at once: the call's record holds it to a grace before it counts as a wait for the person.
        #expect(idle.all == ["began", "ended answered"], "\(idle.all)")

        fixture.clock.advance(by: .seconds(9 * 60))
        let gate = Gate()
        fixture.bridge.script(password: .block(gate, then: .success(ItemSecret(websites: [], value: SecretValue("x")))))
        let stuck = HeardSpans()
        let task = Task { await stuck.listening { await outcome { try await fixture.provider.resolve(passwordRequest) } } }
        #expect(await gate.waitUntilEntered())
        #expect(await fixture.clock.waitForSleeper(dueIn: .seconds(60)))
        fixture.clock.advance(by: .seconds(60))
        #expect(await task.value.failure == .approvalRequired("approve Offstage in 1Password"))
        #expect(stuck.all == ["began", "ended timedOut"])
        gate.open()
    }

    // MARK: Status

    @Test("state follows the client without creating one: none yet, ready, idle, and back")
    func statusWithoutAClient() async throws {
        let fixture = Fixture()
        #expect(fixture.provider.state().name == "needs_approval")
        #expect(fixture.bridge.calls.isEmpty)
        _ = try await fixture.provider.resolve(passwordRequest)
        let calls = fixture.bridge.calls.count
        #expect(fixture.provider.state() == .ready)
        fixture.clock.advance(by: .seconds(8 * 60))
        #expect(fixture.provider.state() == .ready)
        fixture.clock.advance(by: .seconds(60))
        #expect(fixture.provider.state().name == "needs_approval")
        fixture.lock.set(true)
        #expect(fixture.provider.state() == .locked)
        fixture.lock.set(false)
        fixture.installed.set(false)
        #expect(fixture.provider.state() == .unavailable(OnePasswordProvider.notInstalled))
        #expect(await outcome { try await fixture.provider.resolve(passwordRequest) }.failure == .unavailable(OnePasswordProvider.notInstalled))
        #expect(fixture.bridge.calls.count == calls, "state() and the refused call reached no bridge function")
    }

    @Test("a stale bridge archive is unavailable before any call")
    func staleArchive() async {
        let fixture = Fixture()
        fixture.bridge.setVersions(archive: 1, header: 2)
        guard case .unavailable(let text) = fixture.provider.state() else {
            Issue.record("expected unavailable")
            return
        }
        #expect(text.contains("rebuild it (scripts/build-opbridge.zsh build)"))
        #expect(await outcome { try await fixture.provider.candidates(for: loginOrigin) }.failure == .unavailable(text))
        #expect(fixture.bridge.calls.isEmpty)
    }

    /// The provider the app constructs, over the real bridge: only `state()` is called, which reads the file, the
    /// archive's API version (`opbridge_api_version`), whether 1Password's library exists, and the lock. No operation
    /// is called, so no client is created and 1Password is never contacted.
    @Test("the app's provider over the real bridge reports its state without a client")
    func liveProviderStateOnly() throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: "offstage-1p-live-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let events = EventLog()
        let provider = OnePasswordProvider(stateFolder: folder, appVersion: "test", events: { events.record($0) })
        #expect(provider.state().name == "not_configured")
        try Data(Fixture.standardConfig.utf8).write(to: CredentialsConfigFile(stateFolder: folder).url)
        let state = provider.state()
        let expected: Set<String> = OnePasswordProvider.libraryInstalled() ? ["needs_approval", "locked"] : ["unavailable"]
        #expect(expected.contains(state.name), "\(state)")
        #expect(provider.clientsCreated == 0)
        #expect(events.all.isEmpty)
    }

    // MARK: Pieces

    @Test("item ids encode the vault and item, and only ids of that shape decode")
    func itemReferences() {
        let reference = ItemReference(vaultID: "abc123", itemID: "XYZ9")
        #expect(reference.id.rawValue == "abc123.XYZ9")
        #expect(ItemReference(reference.id) == reference)
        #expect(ItemReference(CredentialItemID(rawValue: String(repeating: "a", count: 65) + ".b")) == nil)
    }

    @Test("deadlines become whole bridge milliseconds within the bridge's range")
    func bridgeMilliseconds() {
        #expect(OnePasswordBridge.milliseconds(.seconds(15)) == 15_000)
        #expect(OnePasswordBridge.milliseconds(.milliseconds(1500)) == 1_500)
        #expect(OnePasswordBridge.milliseconds(.microseconds(1)) == 1)
        #expect(OnePasswordBridge.milliseconds(.zero) == 1)
        #expect(OnePasswordBridge.milliseconds(.seconds(3_600)) == 600_000)
    }

    @Test("the state folder path shows under ~")
    func displayPath() {
        let home = FileManager.default.homeDirectoryForCurrentUser
        #expect(OnePasswordProvider.displayPath(home.appending(path: "Library/Application Support/Offstage/credentials.json"))
            == "~/Library/Application Support/Offstage/credentials.json")
        #expect(OnePasswordProvider.displayPath(URL(fileURLWithPath: "/tmp/x.json")) == "/tmp/x.json")
    }
}

/// The watchdog on its own.
@Suite("Deadline runner")
struct DeadlineRunnerTests {
    @Test("a call that returns in time is delivered and nothing goes to late")
    func finishes() async {
        let clock = ManualClock()
        let runner = DeadlineRunner(clock: clock)
        let late = EventLog()
        let outcome = await runner.run(deadline: .seconds(5), { 42 }, late: { late.record("\(String(describing: $0))") })
        guard case .finished(42) = outcome else {
            Issue.record("expected finished(42), got \(outcome)")
            return
        }
        await settle()
        #expect(late.all.isEmpty)
    }

    @Test("a task canceled before the call starts never runs it, and late hears nil")
    func canceledBeforeStart() async {
        let clock = ManualClock()
        let runner = DeadlineRunner(clock: clock)
        let late = EventLog()
        let ran = Flag()
        let task = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return await runner.run(deadline: .seconds(5), { ran.set(); return 1 }, late: { late.record(String(describing: $0)) })
        }
        guard case .canceled = await task.value else {
            Issue.record("expected canceled")
            return
        }
        await settle()
        #expect(!ran.isSet)
        #expect(late.all == ["nil"])
    }
}
