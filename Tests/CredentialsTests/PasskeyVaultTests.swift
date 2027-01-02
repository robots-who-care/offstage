import CryptoKit
import Foundation
import Synchronization
import Testing
@testable import Credentials

/// The persistent passkey store (ofs-0y0.19) over in-memory items and software keys: no test here touches the Keychain
/// or the Secure Enclave. A second vault over the same items stands for a relaunch. Covers scoping by profile storage
/// and relying party ID, sign counts that persist and never repeat, replacement, removal by credential and by site,
/// listing without reading a secret, failures, and that no key material reaches a record, a site, an error or the
/// metadata.
@Suite("Passkey vault")
struct PasskeyVaultTests {
    static let origin = CredentialOrigin(scheme: "https", host: "login.example.com", port: nil)!
    static let work = "0f6b2c8e-1111-4a5b-9c3d-000000000001"
    static let home = "8c1d93a0-2222-4a5b-9c3d-000000000002"

    static func account(_ user: UInt8 = 1) -> PasskeyAccount {
        PasskeyAccount(userHandle: Data([user, 2, 3]), name: "agent\(user)@example.com", displayName: "Agent \(user)")
    }

    /// A clock tests move by hand.
    final class Clock: Sendable {
        private let seconds = Mutex<TimeInterval>(1_800_000_000)
        var now: Date { seconds.withLock { Date(timeIntervalSince1970: $0) } }
        func advance(_ by: TimeInterval) { seconds.withLock { $0 += by } }
    }

    /// A lock state the test sets, never the session's own: the Mac may be locked while tests run. Each answer in
    /// `script` is given once, in order, before the steady `locked` value.
    final class Lock: ScreenLockChecking, Sendable {
        private let state: Mutex<(locked: Bool, script: [Bool], reads: Int)>
        init(locked: Bool = false, script: [Bool] = []) { state = Mutex((locked, script, 0)) }
        func isScreenLocked() -> Bool {
            state.withLock { state in
                state.reads += 1
                return state.script.isEmpty ? state.locked : state.script.removeFirst()
            }
        }
        func set(_ locked: Bool) { state.withLock { $0.locked = locked } }
        var reads: Int { state.withLock { $0.reads } }
    }

    static func vault(_ items: InMemoryPasskeyItems, clock: Clock = Clock(), lock: Lock = Lock()) -> PasskeyVault {
        PasskeyVault(items: items, keys: PasskeyKeys.software, screenLock: lock, now: { clock.now })
    }

    /// Every byte string a stored key could show up as, for scans: the raw scalar, its base64 and base64url.
    static func secretSpellings(_ items: InMemoryPasskeyItems) -> [String] {
        items.items.values.flatMap { item in
            [item.secret.base64EncodedString(), WebAuthnEncoding.base64URL(item.secret), item.secret.map { String(format: "%02x", $0) }.joined()]
        }
    }

    // MARK: Create, list, sign

    @Test("a created passkey is listed, signs with the key it was made with, and its count advances by one per signature")
    func createListSign() async throws {
        let items = InMemoryPasskeyItems()
        let store = Self.vault(items).store(scope: Self.work)
        let record = try await store.createCredential(relyingPartyID: "example.com", account: Self.account())
        #expect(record.signCount == 0 && record.credentialID.count == 32 && record.relyingPartyID == "example.com")
        #expect(try await store.credentials(relyingPartyID: "example.com") == [record])
        let key = try P256.Signing.PublicKey(x963Representation: record.publicKey)
        for expected in UInt32(1)...3 {
            // The message is built from the count the store gives it, so a valid signature over it shows which count it got.
            let signature = try await store.sign(credentialID: record.credentialID, relyingPartyID: "example.com") { count in
                Data("message \(count)".utf8)
            }
            #expect(signature.signCount == expected)
            #expect(key.isValidSignature(try P256.Signing.ECDSASignature(derRepresentation: signature.signature),
                                         for: Data("message \(expected)".utf8)))
        }
        #expect(try await store.credentials(relyingPartyID: "example.com").first?.signCount == 3)
        #expect(items.items.count == 1)
        let item = try #require(items.items.values.first)
        #expect(item.label == "Offstage agent passkey for example.com")
        #expect(item.account == "\(Self.work).\(WebAuthnEncoding.base64URL(record.credentialID))")
        #expect(item.secret.count == 32, "a software key's scalar")
    }

    @Test("passkeys and their sign counts survive a relaunch: a new vault over the same items lists and signs on")
    func survivesRelaunch() async throws {
        let items = InMemoryPasskeyItems()
        let clock = Clock()
        let first = Self.vault(items, clock: clock).store(scope: Self.work)
        let record = try await first.createCredential(relyingPartyID: "example.com", account: Self.account())
        _ = try await first.sign(credentialID: record.credentialID, relyingPartyID: "example.com") { _ in Data([1]) }
        _ = try await first.sign(credentialID: record.credentialID, relyingPartyID: "example.com") { _ in Data([2]) }

        clock.advance(60)
        let relaunched = Self.vault(items, clock: clock)
        let listed = try await relaunched.store(scope: Self.work).credentials(relyingPartyID: "example.com")
        #expect(listed.count == 1 && listed.first?.signCount == 2 && listed.first?.account == Self.account())
        let third = try await relaunched.store(scope: Self.work).sign(credentialID: record.credentialID, relyingPartyID: "example.com") { _ in Data([3]) }
        #expect(third.signCount == 3)
        #expect(try relaunched.sites() == [PasskeySite(scope: Self.work, relyingPartyID: "example.com", count: 1, lastUsed: clock.now)])
    }

    @Test("concurrent signatures with one passkey, from stores made for different sessions, never share a count")
    func concurrentCountsAreUnique() async throws {
        let items = InMemoryPasskeyItems()
        let vault = Self.vault(items)
        let record = try await vault.store(scope: Self.work).createCredential(relyingPartyID: "example.com", account: Self.account())
        let counts = try await withThrowingTaskGroup(of: UInt32.self) { group in
            for _ in 0..<20 {
                group.addTask {
                    try await vault.store(scope: Self.work).sign(credentialID: record.credentialID, relyingPartyID: "example.com") { _ in Data() }.signCount
                }
            }
            return try await group.reduce(into: [UInt32]()) { $0.append($1) }
        }
        #expect(counts.sorted() == Array(1...20))
        #expect(try await vault.store(scope: Self.work).credentials(relyingPartyID: "example.com").first?.signCount == 20)
    }

    // MARK: Scope

    @Test("a profile storage sees, signs with and removes its own passkeys only, and a relying party its own only")
    func scoped() async throws {
        let items = InMemoryPasskeyItems()
        let vault = Self.vault(items)
        let work = vault.store(scope: Self.work)
        let home = vault.store(scope: Self.home)
        let workKey = try await work.createCredential(relyingPartyID: "example.com", account: Self.account())
        let homeKey = try await home.createCredential(relyingPartyID: "example.com", account: Self.account())
        let other = try await work.createCredential(relyingPartyID: "other.com", account: Self.account())
        #expect(try await work.credentials(relyingPartyID: "example.com") == [workKey])
        #expect(try await home.credentials(relyingPartyID: "example.com") == [homeKey])
        #expect(try await work.credentials(relyingPartyID: "other.com") == [other])
        #expect(try await home.credentials(relyingPartyID: "other.com").isEmpty)

        await #expect(throws: PasskeyStoreError.unknownCredential) {
            try await home.sign(credentialID: workKey.credentialID, relyingPartyID: "example.com") { _ in Data() }
        }
        await #expect(throws: PasskeyStoreError.unknownCredential) {
            try await work.sign(credentialID: workKey.credentialID, relyingPartyID: "other.com") { _ in Data() }
        }
        await #expect(throws: PasskeyStoreError.unknownCredential) {
            try await home.removeCredential(credentialID: workKey.credentialID, relyingPartyID: "example.com")
        }
        #expect(items.items.count == 3)
        #expect(try vault.sites().map { "\($0.relyingPartyID) \($0.scope) \($0.count)" }
            == ["example.com \(Self.work) 1", "example.com \(Self.home) 1", "other.com \(Self.work) 1"].sorted())
    }

    @Test("registering the same user handle again at a relying party replaces the passkey; another user handle adds one")
    func replacement() async throws {
        let items = InMemoryPasskeyItems()
        let clock = Clock()
        let store = Self.vault(items, clock: clock).store(scope: Self.work)
        let first = try await store.createCredential(relyingPartyID: "example.com", account: Self.account(1))
        clock.advance(1)
        let second = try await store.createCredential(relyingPartyID: "example.com", account: Self.account(2))
        clock.advance(1)
        let again = try await store.createCredential(relyingPartyID: "example.com", account: Self.account(1))
        let listed = try await store.credentials(relyingPartyID: "example.com")
        #expect(listed.map(\.credentialID) == [again.credentialID, second.credentialID], "most recently used first")
        #expect(!listed.contains { $0.credentialID == first.credentialID })
        #expect(items.items.count == 2)
        await #expect(throws: PasskeyStoreError.unknownCredential) {
            try await store.sign(credentialID: first.credentialID, relyingPartyID: "example.com") { _ in Data() }
        }
    }

    @Test("a failed add keeps the passkey it would have replaced")
    func failedReplacementKeepsOld() async throws {
        let items = InMemoryPasskeyItems()
        let store = Self.vault(items).store(scope: Self.work)
        let first = try await store.createCredential(relyingPartyID: "example.com", account: Self.account())
        items.setFailure(.unavailable("full"), for: .add)
        await #expect(throws: PasskeyStoreError.unavailable("full")) {
            try await store.createCredential(relyingPartyID: "example.com", account: Self.account())
        }
        #expect(try await store.credentials(relyingPartyID: "example.com") == [first])
    }

    // MARK: A locked Mac (ofs-ub8)

    @Test("while the Mac is locked a create and a signature are locked before any item or key is touched; listing still works; unlocked, it signs")
    func lockedRefusesBeforeTouching() async throws {
        let items = InMemoryPasskeyItems()
        let lock = Lock()
        let vault = Self.vault(items, lock: lock)
        let store = vault.store(scope: Self.work)
        let record = try await store.createCredential(relyingPartyID: "example.com", account: Self.account())
        let before = items.items

        lock.set(true)
        await #expect(throws: PasskeyStoreError.locked) {
            try await store.createCredential(relyingPartyID: "example.com", account: Self.account(2))
        }
        await #expect(throws: PasskeyStoreError.locked) {
            try await store.sign(credentialID: record.credentialID, relyingPartyID: "example.com") { _ in Data([1]) }
        }
        #expect(items.secretReads == 0, "no key read while locked")
        #expect(items.items == before, "nothing added or written while locked")
        #expect(try await store.credentials(relyingPartyID: "example.com") == [record], "listing reads no key, so it works while locked")
        #expect(try vault.sites().count == 1)

        lock.set(false)
        let signature = try await store.sign(credentialID: record.credentialID, relyingPartyID: "example.com") { _ in Data([1]) }
        #expect(signature.signCount == 1)
    }

    @Test("a key step that fails while the check says locked is locked, whatever the store answered; unlocked, the failure stands")
    func failureWhileLockedIsLocked() async throws {
        let items = InMemoryPasskeyItems()
        let store = Self.vault(items).store(scope: Self.work)
        let record = try await store.createCredential(relyingPartyID: "example.com", account: Self.account())
        items.setFailure(.unavailable("the Keychain could not read a passkey's key: -25293"), for: .secret)
        // Unlocked when the step starts, locked by the time it failed: the lock is why.
        let lockedDuring = Self.vault(items, lock: Lock(script: [false, true])).store(scope: Self.work)
        await #expect(throws: PasskeyStoreError.locked) {
            try await lockedDuring.sign(credentialID: record.credentialID, relyingPartyID: "example.com") { _ in Data() }
        }
        await #expect(throws: PasskeyStoreError.unavailable("the Keychain could not read a passkey's key: -25293")) {
            try await store.sign(credentialID: record.credentialID, relyingPartyID: "example.com") { _ in Data() }
        }
        items.setFailure(nil, for: .secret)
        await #expect(throws: PasskeyStoreError.unknownCredential, "an unknown passkey is not blamed on the lock") {
            try await Self.vault(items, lock: Lock(script: [false, true])).store(scope: Self.work)
                .sign(credentialID: Data([9]), relyingPartyID: "example.com") { _ in Data() }
        }
    }

    @Test("the authenticator over a locked vault: NotAllowedError naming the lock, the observer hears locked, the log has the lock line")
    func authenticatorWhileLocked() async throws {
        let items = InMemoryPasskeyItems()
        let lock = Lock()
        let lines = Mutex<[String]>([])
        let heard = Mutex<[PasskeyProgress]>([])
        let authenticator = PasskeyAuthenticator(store: Self.vault(items, lock: lock).store(scope: Self.work), approval: AutomaticPasskeyApproval(),
                                                 log: { line in lines.withLock { $0.append(line) } })
        let caller = PasskeyCaller(origin: Self.origin)
        _ = try await authenticator.register(PasskeyAuthenticatorTests.creation(), caller: caller)
        lock.set(true)
        await #expect(throws: PasskeyError.notAllowed("The Mac is locked; Offstage's passkeys sign only while it is unlocked.")) {
            try await authenticator.authenticate(PasskeyAuthenticatorTests.request(), caller: caller) { step in heard.withLock { $0.append(step) } }
        }
        #expect(heard.withLock { $0 }.last == .finished(.signIn, relyingPartyID: "example.com", .locked))
        #expect(lines.withLock { $0 } == ["passkey: a sign-in was refused: the Mac is locked; Offstage's passkeys sign only while it is unlocked"])
        await #expect(throws: PasskeyError.notAllowed(PasskeyAuthenticator.lockedMessage)) {
            try await authenticator.register(PasskeyAuthenticatorTests.creation(), caller: caller)
        }
        #expect(lines.withLock { $0 }.allSatisfy { !$0.contains("example.com") }, "the log names no site")
        #expect(items.secretReads == 0)
    }

    // MARK: Removal

    @Test("a removed passkey is gone from the list and the items and no longer signs; removing it again is unknown")
    func removeCredential() async throws {
        let items = InMemoryPasskeyItems()
        let vault = Self.vault(items)
        let store = vault.store(scope: Self.work)
        let record = try await store.createCredential(relyingPartyID: "example.com", account: Self.account())
        try await store.removeCredential(credentialID: record.credentialID, relyingPartyID: "example.com")
        #expect(try await store.credentials(relyingPartyID: "example.com").isEmpty)
        #expect(items.items.isEmpty)
        await #expect(throws: PasskeyStoreError.unknownCredential) {
            try await store.sign(credentialID: record.credentialID, relyingPartyID: "example.com") { _ in Data() }
        }
        await #expect(throws: PasskeyStoreError.unknownCredential) {
            try await store.removeCredential(credentialID: record.credentialID, relyingPartyID: "example.com")
        }
        #expect(try vault.sites().isEmpty)
    }

    @Test("removing a site takes every passkey of that site in that profile storage, and nothing else")
    func removeSite() async throws {
        let items = InMemoryPasskeyItems()
        let vault = Self.vault(items)
        let work = vault.store(scope: Self.work)
        let home = vault.store(scope: Self.home)
        let a = try await work.createCredential(relyingPartyID: "example.com", account: Self.account(1))
        _ = try await work.createCredential(relyingPartyID: "example.com", account: Self.account(2))
        let kept = try await work.createCredential(relyingPartyID: "other.com", account: Self.account(1))
        let homeKey = try await home.createCredential(relyingPartyID: "example.com", account: Self.account(1))
        #expect(try vault.sites().first { $0.scope == Self.work && $0.relyingPartyID == "example.com" }?.count == 2)

        #expect(try await vault.removeSite("example.com", scope: Self.work) == 2)
        #expect(try await work.credentials(relyingPartyID: "example.com").isEmpty)
        #expect(try await work.credentials(relyingPartyID: "other.com") == [kept])
        #expect(try await home.credentials(relyingPartyID: "example.com") == [homeKey])
        await #expect(throws: PasskeyStoreError.unknownCredential) {
            try await work.sign(credentialID: a.credentialID, relyingPartyID: "example.com") { _ in Data() }
        }
        #expect(try await vault.removeSite("example.com", scope: Self.work) == 0)
        #expect(items.items.count == 2)
        // A relaunch agrees.
        #expect(try Self.vault(items).sites().map(\.relyingPartyID).sorted() == ["example.com", "other.com"])
    }

    @Test("an item removed outside Offstage (in Keychain Access) is forgotten when it fails to sign")
    func removedOutside() async throws {
        let items = InMemoryPasskeyItems()
        let vault = Self.vault(items)
        let store = vault.store(scope: Self.work)
        let record = try await store.createCredential(relyingPartyID: "example.com", account: Self.account())
        try items.delete(account: PasskeyVault.account(scope: Self.work, credentialID: record.credentialID))
        await #expect(throws: PasskeyStoreError.unknownCredential) {
            try await store.sign(credentialID: record.credentialID, relyingPartyID: "example.com") { _ in Data() }
        }
        #expect(try vault.sites().isEmpty)
    }

    // MARK: Failures

    @Test("a sign count that cannot be kept drops the signature, and the count is not used")
    func countWriteFailure() async throws {
        let items = InMemoryPasskeyItems()
        let store = Self.vault(items).store(scope: Self.work)
        let record = try await store.createCredential(relyingPartyID: "example.com", account: Self.account())
        items.setFailure(.unavailable("read-only"), for: .updateMetadata)
        await #expect(throws: PasskeyStoreError.unavailable("read-only")) {
            try await store.sign(credentialID: record.credentialID, relyingPartyID: "example.com") { _ in Data() }
        }
        items.setFailure(nil, for: .updateMetadata)
        let next = try await store.sign(credentialID: record.credentialID, relyingPartyID: "example.com") { _ in Data() }
        #expect(next.signCount == 1)
        #expect(try await Self.vault(items).store(scope: Self.work).credentials(relyingPartyID: "example.com").first?.signCount == 1)
    }

    @Test("a store that cannot be listed or read says so, and a later listing reads the items again")
    func listingFailures() async throws {
        let items = InMemoryPasskeyItems()
        let vault = Self.vault(items)
        items.setFailure(.unavailable("the Keychain is locked"), for: .summaries)
        #expect(throws: PasskeyStoreError.unavailable("the Keychain is locked")) { try vault.sites() }
        await #expect(throws: PasskeyStoreError.unavailable("the Keychain is locked")) {
            try await vault.store(scope: Self.work).credentials(relyingPartyID: "example.com")
        }
        items.setFailure(nil, for: .summaries)
        #expect(try vault.sites().isEmpty)
        let record = try await vault.store(scope: Self.work).createCredential(relyingPartyID: "example.com", account: Self.account())
        items.setFailure(.unavailable("denied"), for: .secret)
        await #expect(throws: PasskeyStoreError.unavailable("denied")) {
            try await vault.store(scope: Self.work).sign(credentialID: record.credentialID, relyingPartyID: "example.com") { _ in Data() }
        }
    }

    @Test("items whose metadata is not a passkey record of this version, or names another item, are never listed")
    func foreignItemsIgnored() async throws {
        let items = InMemoryPasskeyItems()
        let vault = Self.vault(items)
        let record = try await vault.store(scope: Self.work).createCredential(relyingPartyID: "example.com", account: Self.account())
        let real = try #require(items.items.values.first)
        items.overwrite(PasskeyItem(account: "junk", label: "x", metadata: Data("not json".utf8), secret: Data([1])))
        items.overwrite(PasskeyItem(account: "\(Self.home).copied", label: "x", metadata: real.metadata, secret: real.secret))
        var future = try #require(StoredPasskey.decoded(real.metadata))
        future.version = 2
        items.overwrite(PasskeyItem(account: "\(Self.work).future", label: "x", metadata: future.encoded, secret: real.secret))
        vault.reload()
        #expect(try vault.sites() == [PasskeySite(scope: Self.work, relyingPartyID: "example.com", count: 1, lastUsed: record.lastUsed)])
    }

    // MARK: No key material

    @Test("listing reads no secret, and no key material is in a record, a site, the metadata, a label or an account")
    func noKeyMaterialOutsideTheSecret() async throws {
        let items = InMemoryPasskeyItems()
        let vault = Self.vault(items)
        let store = vault.store(scope: Self.work)
        let record = try await store.createCredential(relyingPartyID: "example.com", account: Self.account())
        _ = try await store.sign(credentialID: record.credentialID, relyingPartyID: "example.com") { _ in Data() }
        let readsAfterSigning = items.secretReads
        vault.reload()
        let sites = try vault.sites()
        let listed = try await store.credentials(relyingPartyID: "example.com")
        #expect(items.secretReads == readsAfterSigning, "listing read a secret")

        let spellings = Self.secretSpellings(items)
        #expect(!spellings.isEmpty)
        let item = try #require(items.items.values.first)
        let visible = [String(describing: record), String(describing: listed), String(describing: sites), item.label, item.account,
                       String(decoding: item.metadata, as: UTF8.self)]
        for text in visible {
            #expect(!spellings.contains { text.contains($0) }, "key material in \(text.prefix(80))")
        }
    }

    @Test("software keys sign and verify, a Secure Enclave kind cannot be signed by a software secret, and errors name no key")
    func keyMaker() throws {
        let made = try PasskeyKeys.software.makeKey()
        #expect(made.kind == .software && made.publicKey.count == 65 && made.secret.count == 32)
        let signature = try PasskeyKeys.software.sign(Data("m".utf8), kind: .software, secret: made.secret)
        let key = try P256.Signing.PublicKey(x963Representation: made.publicKey)
        #expect(key.isValidSignature(try P256.Signing.ECDSASignature(derRepresentation: signature), for: Data("m".utf8)))
        let error = #expect(throws: PasskeyStoreError.self) { try PasskeyKeys.software.sign(Data(), kind: .software, secret: Data([1, 2])) }
        if case .unavailable(let reason)? = error {
            #expect(!reason.contains("AQI") && !reason.contains("0102"), "\(reason)")
        }
    }

    @Test("a key refused while the Mac is locked is locked: errSecInteractionNotAllowed as the Secure Enclave answers it, under another error, or in CryptoKit's wrapping (ofs-ub8)")
    func keyLockRefusal() {
        let interaction = Int(errSecInteractionNotAllowed)
        // As the Secure Enclave answered a key made while this Mac's screen was locked (macOS 27).
        let enclave = NSError(domain: NSOSStatusErrorDomain, code: interaction,
                              userInfo: [NSDebugDescriptionErrorKey: "unable to generate key", "AKSError": -536_870_174])
        let wrapped = NSError(domain: "CryptoTokenKit", code: -9, userInfo: [NSUnderlyingErrorKey: enclave])
        for error in [enclave as any Error, wrapped, CryptoKitError.underlyingCoreCryptoError(error: errSecInteractionNotAllowed)] {
            #expect(PasskeyKeys.isLockRefusal(error), "\(error)")
            #expect(PasskeyKeys.failure(error, "the Secure Enclave key could not sign") == .locked)
        }
        for error in [NSError(domain: NSOSStatusErrorDomain, code: Int(errSecItemNotFound)) as any Error, NSError(domain: "CryptoTokenKit", code: -3),
                      CryptoKitError.incorrectKeySize, CryptoKitError.underlyingCoreCryptoError(error: -1)] {
            #expect(!PasskeyKeys.isLockRefusal(error), "\(error)")
            guard case .unavailable(let reason) = PasskeyKeys.failure(error, "the Secure Enclave key could not sign") else {
                Issue.record("\(error) is not unavailable")
                continue
            }
            #expect(reason.hasPrefix("the Secure Enclave key could not sign (") && !reason.contains("locked"), "\(reason)")
        }
        #expect(PasskeyStoreError.locked.description == "the Mac is locked; Offstage's passkeys sign only while it is unlocked")
    }

    // MARK: Through the authenticator

    @Test("the authenticator registers on the persistent store and signs in after a relaunch, verified as a relying party checks it")
    func authenticatorOverVault() async throws {
        let items = InMemoryPasskeyItems()
        let caller = PasskeyCaller(origin: Self.origin)
        let first = PasskeyAuthenticator(store: Self.vault(items).store(scope: Self.work), approval: AutomaticPasskeyApproval())
        let registration = try await first.register(PasskeyAuthenticatorTests.creation(), caller: caller)
        let verified = try TestRelyingParty.verifyRegistration(registration, rpID: "example.com", challenge: Data(repeating: 7, count: 32),
                                                               origin: "https://login.example.com")
        let relaunched = PasskeyAuthenticator(store: Self.vault(items).store(scope: Self.work), approval: AutomaticPasskeyApproval())
        let assertion = try await relaunched.authenticate(PasskeyAuthenticatorTests.request(), caller: caller)
        let count = try TestRelyingParty.verifyAssertion(assertion, publicKey: verified.publicKey, rpID: "example.com",
                                                         challenge: Data(repeating: 9, count: 32), origin: "https://login.example.com")
        #expect(count == 1 && assertion.userHandle == Data([1, 2, 3]))
        let other = PasskeyAuthenticator(store: Self.vault(items).store(scope: Self.home), approval: AutomaticPasskeyApproval())
        await #expect(throws: PasskeyError.self) { try await other.authenticate(PasskeyAuthenticatorTests.request(), caller: caller) }
    }
}

/// The Keychain adapter's queries, built and read without calling the Keychain: no test calls a Keychain function.
@Suite("Passkey Keychain queries")
struct KeychainPasskeyQueryTests {
    static let items = KeychainPasskeyItems(service: "test.offstage.passkeys")

    @Test("every query names the generic password class and Offstage's passkey service, and an item's account")
    func scopedQueries() {
        let queries = [Self.items.baseQuery(), Self.items.itemQuery(account: "a"), Self.items.summariesQuery(), Self.items.secretQuery(account: "a"),
                       Self.items.addQuery(PasskeyItem(account: "a", label: "l", metadata: Data([1]), secret: Data([2])))]
        for query in queries {
            #expect(query[kSecClass as String] as? String == kSecClassGenericPassword as String)
            #expect(query[kSecAttrService as String] as? String == "test.offstage.passkeys")
        }
        for query in queries.dropFirst().filter({ $0[kSecMatchLimit as String] as? String != kSecMatchLimitAll as String }) {
            #expect(query[kSecAttrAccount as String] as? String == "a")
        }
    }

    @Test("listing asks for attributes only, every item, and never for the person's interaction; reading a secret asks for one item's data")
    func listingAndSecret() {
        let listing = Self.items.summariesQuery()
        #expect(listing[kSecReturnAttributes as String] as? Bool == true)
        #expect(listing[kSecReturnData as String] == nil)
        #expect(listing[kSecMatchLimit as String] as? String == kSecMatchLimitAll as String)
        #expect(listing[kSecUseAuthenticationUI as String] != nil)
        let secret = Self.items.secretQuery(account: "a")
        #expect(secret[kSecReturnData as String] as? Bool == true)
        #expect(secret[kSecMatchLimit as String] as? String == kSecMatchLimitOne as String)
        #expect(secret[kSecReturnAttributes as String] == nil)
    }

    @Test("errSecInteractionNotAllowed from a request's add, key read or count write is locked; from the list it says the Keychain is locked (ofs-ub8)")
    func interactionNotAllowed() {
        #expect(KeychainPasskeyItems.requestFailure(errSecInteractionNotAllowed, "read a passkey's key") == .locked)
        #expect(KeychainPasskeyItems.requestFailure(errSecInteractionNotAllowed, "add a passkey") == .locked)
        guard case .unavailable(let listing) = KeychainPasskeyItems.failure(errSecInteractionNotAllowed, "list the passkeys"),
              case .unavailable(let other) = KeychainPasskeyItems.requestFailure(errSecDuplicateItem, "add a passkey") else {
            Issue.record("not unavailable")
            return
        }
        #expect(listing.hasPrefix("the Keychain is locked, so Offstage could not list the passkeys without asking"))
        #expect(other.hasPrefix("the Keychain could not add a passkey:") && other.hasSuffix("(\(errSecDuplicateItem))"))
    }

    @Test("an added item carries its label, metadata and secret where they belong, and is never synchronizable")
    func addQuery() {
        let query = Self.items.addQuery(PasskeyItem(account: "a", label: "Offstage agent passkey for example.com", metadata: Data([1]), secret: Data([2])))
        #expect(query[kSecAttrLabel as String] as? String == "Offstage agent passkey for example.com")
        #expect(query[kSecAttrGeneric as String] as? Data == Data([1]))
        #expect(query[kSecValueData as String] as? Data == Data([2]))
        #expect(query[kSecAttrSynchronizable as String] == nil)
        #expect(query[kSecUseDataProtectionKeychain as String] == nil)
    }
}
