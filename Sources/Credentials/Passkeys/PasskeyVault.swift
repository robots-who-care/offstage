import CryptoKit
import Foundation
import Synchronization

/// A stored passkey's record as its item's metadata holds it: everything but the key. JSON, so a later version can add
/// fields; an item whose metadata does not read as this is left alone and never listed.
struct StoredPasskey: Codable, Equatable, Sendable {
    static let currentVersion = 1

    var version = StoredPasskey.currentVersion
    /// The profile storage the passkey belongs to (`PasskeyVault.store(scope:)`).
    var scope: String
    var relyingPartyID: String
    /// base64url.
    var credentialID: String
    /// base64url.
    var userHandle: String
    var name: String
    var displayName: String
    /// X9.63, base64url.
    var publicKey: String
    var signCount: UInt32
    var created: Date
    var lastUsed: Date
    var keyKind: PasskeyKeyKind

    init(scope: String, record: PasskeyRecord, keyKind: PasskeyKeyKind) {
        self.scope = scope
        relyingPartyID = record.relyingPartyID
        credentialID = WebAuthnEncoding.base64URL(record.credentialID)
        userHandle = WebAuthnEncoding.base64URL(record.account.userHandle)
        name = record.account.name
        displayName = record.account.displayName
        publicKey = WebAuthnEncoding.base64URL(record.publicKey)
        signCount = record.signCount
        created = record.created
        lastUsed = record.lastUsed
        self.keyKind = keyKind
    }

    /// The record, or nil when a field does not decode.
    var record: PasskeyRecord? {
        guard let credential = WebAuthnEncoding.data(base64URL: credentialID), let handle = WebAuthnEncoding.data(base64URL: userHandle),
              let key = WebAuthnEncoding.data(base64URL: publicKey) else { return nil }
        return PasskeyRecord(credentialID: credential, relyingPartyID: relyingPartyID,
                             account: PasskeyAccount(userHandle: handle, name: name, displayName: displayName),
                             publicKey: key, signCount: signCount, created: created, lastUsed: lastUsed)
    }

    var encoded: Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        encoder.dateEncodingStrategy = .secondsSince1970
        return (try? encoder.encode(self)) ?? Data()
    }

    static func decoded(_ data: Data) -> StoredPasskey? {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .secondsSince1970
        guard let stored = try? decoder.decode(StoredPasskey.self, from: data), stored.version == currentVersion, stored.record != nil else {
            return nil
        }
        return stored
    }
}

/// The agent's stored passkeys of one site in one profile storage, as Settings and `status` list them: counts and dates,
/// never an ID, a user handle or a key.
public struct PasskeySite: Equatable, Sendable {
    /// The profile storage (`PasskeyVault.store(scope:)`): the app's persistent store identifier.
    public var scope: String
    public var relyingPartyID: String
    public var count: Int
    /// The latest creation or signature among them.
    public var lastUsed: Date

    public init(scope: String, relyingPartyID: String, count: Int, lastUsed: Date) {
        self.scope = scope
        self.relyingPartyID = relyingPartyID
        self.count = count
        self.lastUsed = lastUsed
    }
}

/// The persistent home of agent-owned passkeys (ofs-0y0.19): every profile's passkeys, as items of a `PasskeyItemStorage`
/// (the macOS Keychain in the app), with keys from a `PasskeyKeyMaking` (the Secure Enclave when there is one).
///
/// - **Scoped** by profile storage and relying party ID: `store(scope:)` gives one profile's `PasskeyKeyStore`, which
///   lists, signs with and removes its own scope's passkeys only, and within it a relying party's only.
/// - **One step at a time**: every change runs on one serial queue, so a signature's count is read, advanced, used and
///   written back before any other call touches the item, and two signatures never carry the same count, whichever
///   sessions ask. The calls may block on the Keychain, so none runs on the caller's thread.
/// - **Sign counts persist**: a signature is handed out only after its new count is written to the item; a failed write
///   drops the signature.
/// - **Listing reads no key**: records come from the items' metadata, read once and then kept in memory (`sites()` reads
///   the kept list, loading it first if needed); only a signature reads an item's secret.
/// - **No key leaves**: records, sites, errors and logs carry no private key or wrapped key; the secret goes from the key
///   maker into the item and back into the key maker only.
/// - **Only while unlocked** (ofs-ub8): a create or a signature first asks the screen lock check (`SessionScreenLock` in
///   the app) and is `locked` without touching an item or a key while the Mac is locked; a step that then fails while
///   the check says locked is `locked` too, whatever the Keychain or the Secure Enclave answered. Listing and removal
///   work while locked: they read no key.
public final class PasskeyVault: Sendable {
    private let items: any PasskeyItemStorage
    private let keys: any PasskeyKeyMaking
    private let screenLock: any ScreenLockChecking
    private let now: @Sendable () -> Date
    private let queue = DispatchQueue(label: "io.github.robots-who-care.Offstage.passkeys")
    /// The items' metadata by account, once read; nil before the first read and after `reload()`.
    private let index = Mutex<[String: StoredPasskey]?>(nil)

    /// `screenLock` tells whether the Mac is locked, read before each create and signature; `now` dates new passkeys and
    /// signatures. Tests pass a lock state and a clock of their own.
    public init(items: any PasskeyItemStorage, keys: any PasskeyKeyMaking, screenLock: any ScreenLockChecking = SessionScreenLock(),
                now: @escaping @Sendable () -> Date = { Date() }) {
        self.items = items
        self.keys = keys
        self.screenLock = screenLock
        self.now = now
    }

    /// The key store of one profile storage: `scope` is its persistent store identifier.
    public func store(scope: String) -> PersistentPasskeyKeyStore {
        PersistentPasskeyKeyStore(vault: self, scope: scope)
    }

    /// The item account of a passkey: its scope and its credential ID.
    static func account(scope: String, credentialID: Data) -> String {
        scope + "." + WebAuthnEncoding.base64URL(credentialID)
    }

    /// What Keychain Access shows for a passkey's item.
    static func label(relyingPartyID: String) -> String {
        "Offstage agent passkey for \(relyingPartyID)"
    }

    // MARK: Listing

    /// Every scope's passkeys, grouped by scope and relying party ID, sorted by relying party ID then scope. Reads the kept
    /// list, loading it from the items first if it has none; never reads a secret, never waits for a change in progress.
    public func sites() throws(PasskeyStoreError) -> [PasskeySite] {
        let stored = try loadedIndex()
        var sites: [String: PasskeySite] = [:]
        for passkey in stored.values {
            let key = passkey.scope + "\u{0}" + passkey.relyingPartyID
            if var site = sites[key] {
                site.count += 1
                site.lastUsed = max(site.lastUsed, passkey.lastUsed)
                sites[key] = site
            } else {
                sites[key] = PasskeySite(scope: passkey.scope, relyingPartyID: passkey.relyingPartyID, count: 1, lastUsed: passkey.lastUsed)
            }
        }
        return sites.values.sorted { ($0.relyingPartyID, $0.scope) < ($1.relyingPartyID, $1.scope) }
    }

    /// Forgets the kept list, so the next call reads the items again (Settings, when the person comes back to it).
    public func reload() {
        index.withLock { $0 = nil }
    }

    /// Removes every passkey of `relyingPartyID` in `scope` and answers how many went. Runs after any change in progress.
    public func removeSite(_ relyingPartyID: String, scope: String) async throws(PasskeyStoreError) -> Int {
        try await run { () throws(PasskeyStoreError) in
            let doomed = try self.loadedIndex().filter { $0.value.scope == scope && $0.value.relyingPartyID == relyingPartyID }.map(\.key)
            for account in doomed {
                do throws(PasskeyStoreError) {
                    try self.items.delete(account: account)
                } catch .unknownCredential {
                    // Gone already (removed in Keychain Access): forgotten below all the same.
                }
                self.index.withLock { _ = $0?.removeValue(forKey: account) }
            }
            return doomed.count
        }
    }

    // MARK: One scope's store

    func create(scope: String, relyingPartyID: String, account: PasskeyAccount) async throws(PasskeyStoreError) -> PasskeyRecord {
        try await runUnlocked { () throws(PasskeyStoreError) in
            let made = try self.keys.makeKey()
            var generator = SystemRandomNumberGenerator()
            let credentialID = Data((0..<32).map { _ in UInt8.random(in: .min ... .max, using: &generator) })
            let date = self.now()
            let record = PasskeyRecord(credentialID: credentialID, relyingPartyID: relyingPartyID, account: account,
                                       publicKey: made.publicKey, signCount: 0, created: date, lastUsed: date)
            let stored = StoredPasskey(scope: scope, record: record, keyKind: made.kind)
            let replaced = try self.loadedIndex().filter {
                $0.value.scope == scope && $0.value.relyingPartyID == relyingPartyID
                    && $0.value.userHandle == stored.userHandle
            }.map(\.key)
            let itemAccount = Self.account(scope: scope, credentialID: credentialID)
            // The new passkey is in place before the one it replaces goes, so a failure keeps the old one.
            try self.items.add(PasskeyItem(account: itemAccount, label: Self.label(relyingPartyID: relyingPartyID), metadata: stored.encoded,
                                           secret: made.secret))
            self.index.withLock { $0?[itemAccount] = stored }
            for old in replaced {
                try? self.items.delete(account: old)
                self.index.withLock { _ = $0?.removeValue(forKey: old) }
            }
            return record
        }
    }

    func credentials(scope: String, relyingPartyID: String) async throws(PasskeyStoreError) -> [PasskeyRecord] {
        try await run { () throws(PasskeyStoreError) in
            try self.loadedIndex().values.filter { $0.scope == scope && $0.relyingPartyID == relyingPartyID }
                .compactMap(\.record).sorted { $0.lastUsed > $1.lastUsed }
        }
    }

    func sign(scope: String, credentialID: Data, relyingPartyID: String,
              message: @escaping @Sendable (UInt32) -> Data) async throws(PasskeyStoreError) -> PasskeySignature {
        try await runUnlocked { () throws(PasskeyStoreError) in
            let itemAccount = Self.account(scope: scope, credentialID: credentialID)
            guard var stored = try self.loadedIndex()[itemAccount], stored.relyingPartyID == relyingPartyID else {
                throw .unknownCredential
            }
            let secret: Data
            do throws(PasskeyStoreError) {
                secret = try self.items.secret(account: itemAccount)
            } catch .unknownCredential {
                self.index.withLock { _ = $0?.removeValue(forKey: itemAccount) }
                throw .unknownCredential
            }
            let count = stored.signCount &+ 1
            let signature = try self.keys.sign(message(count), kind: stored.keyKind, secret: secret)
            stored.signCount = count
            stored.lastUsed = self.now()
            // The count is kept before the signature is handed out: a failed write drops it.
            try self.items.updateMetadata(stored.encoded, account: itemAccount)
            self.index.withLock { $0?[itemAccount] = stored }
            return PasskeySignature(signature: signature, signCount: count)
        }
    }

    func remove(scope: String, credentialID: Data, relyingPartyID: String) async throws(PasskeyStoreError) {
        try await run { () throws(PasskeyStoreError) in
            let itemAccount = Self.account(scope: scope, credentialID: credentialID)
            guard let stored = try self.loadedIndex()[itemAccount], stored.relyingPartyID == relyingPartyID else {
                throw .unknownCredential
            }
            defer { self.index.withLock { _ = $0?.removeValue(forKey: itemAccount) } }
            try self.items.delete(account: itemAccount)
        }
    }

    // MARK: Pieces

    /// The kept list, read from the items first when there is none. A concurrent first read that finishes later does not
    /// replace a list that changes have already been made to.
    private func loadedIndex() throws(PasskeyStoreError) -> [String: StoredPasskey] {
        if let kept = index.withLock({ $0 }) { return kept }
        var read: [String: StoredPasskey] = [:]
        for summary in try items.summaries() {
            guard let stored = StoredPasskey.decoded(summary.metadata),
                  summary.account == Self.account(scope: stored.scope, credentialID: stored.record?.credentialID ?? Data()) else { continue }
            read[summary.account] = stored
        }
        return index.withLock { kept in
            if let kept { return kept }
            kept = read
            return read
        }
    }

    /// `run` for a step that makes or uses a key, only while the Mac is unlocked (`whileUnlocked`).
    private func runUnlocked<Value: Sendable>(_ body: @escaping @Sendable () throws(PasskeyStoreError) -> Value) async throws(PasskeyStoreError) -> Value {
        try await run { () throws(PasskeyStoreError) in try self.whileUnlocked(body) }
    }

    /// Runs a step that makes or uses a key only while the Mac is unlocked: locked, it is `locked` before anything is
    /// touched; a step that fails (`unavailable`) while the check says locked is `locked` too, since the lock is why.
    private func whileUnlocked<Value>(_ body: () throws(PasskeyStoreError) -> Value) throws(PasskeyStoreError) -> Value {
        if screenLock.isScreenLocked() { throw .locked }
        do throws(PasskeyStoreError) {
            return try body()
        } catch {
            if case .unavailable = error, screenLock.isScreenLocked() { throw .locked }
            throw error
        }
    }

    /// Runs `body` on the vault's queue and waits for it there, off the caller's thread.
    private func run<Value: Sendable>(_ body: @escaping @Sendable () throws(PasskeyStoreError) -> Value) async throws(PasskeyStoreError) -> Value {
        let result: Result<Value, PasskeyStoreError> = await withCheckedContinuation { continuation in
            queue.async {
                do throws(PasskeyStoreError) {
                    continuation.resume(returning: .success(try body()))
                } catch {
                    continuation.resume(returning: .failure(error))
                }
            }
        }
        return try result.get()
    }
}

/// One profile storage's passkeys in a `PasskeyVault`: the persistent `PasskeyKeyStore` (ofs-0y0.19). A value; every
/// call goes through the vault, so stores of one scope made for different sessions share its order and its items.
public struct PersistentPasskeyKeyStore: PasskeyKeyStore {
    let vault: PasskeyVault
    public let scope: String

    public func createCredential(relyingPartyID: String, account: PasskeyAccount) async throws(PasskeyStoreError) -> PasskeyRecord {
        try await vault.create(scope: scope, relyingPartyID: relyingPartyID, account: account)
    }

    public func credentials(relyingPartyID: String) async throws(PasskeyStoreError) -> [PasskeyRecord] {
        try await vault.credentials(scope: scope, relyingPartyID: relyingPartyID)
    }

    public func sign(credentialID: Data, relyingPartyID: String,
                     message: @escaping @Sendable (_ signCount: UInt32) -> Data) async throws(PasskeyStoreError) -> PasskeySignature {
        try await vault.sign(scope: scope, credentialID: credentialID, relyingPartyID: relyingPartyID, message: message)
    }

    public func removeCredential(credentialID: Data, relyingPartyID: String) async throws(PasskeyStoreError) {
        try await vault.remove(scope: scope, credentialID: credentialID, relyingPartyID: relyingPartyID)
    }
}
