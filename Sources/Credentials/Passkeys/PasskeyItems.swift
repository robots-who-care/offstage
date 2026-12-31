import Foundation
import Synchronization

/// One stored agent-owned passkey as a `PasskeyItemStorage` keeps it (ofs-0y0.19): a Keychain item in the app, a value in
/// memory in tests.
public struct PasskeyItem: Equatable, Sendable {
    /// Unique among Offstage's passkey items: `<scope>.<credential ID in base64url>` (`PasskeyVault.account`). It names no
    /// site and holds no key.
    public var account: String
    /// What Keychain Access shows: `Offstage agent passkey for <RP ID>`.
    public var label: String
    /// The passkey's record without its key (`StoredPasskey`, JSON): kept apart from the secret, so listing the passkeys
    /// never reads key material.
    public var metadata: Data
    /// The key material: a Secure Enclave key's wrapped form (usable only by this Mac's Secure Enclave) or a software key's
    /// private scalar. Only `PasskeyItemStorage.secret(account:)` reads it back.
    public var secret: Data

    public init(account: String, label: String, metadata: Data, secret: Data) {
        self.account = account
        self.label = label
        self.metadata = metadata
        self.secret = secret
    }
}

/// An item as a listing sees it: never its secret.
public struct PasskeyItemSummary: Equatable, Sendable {
    public var account: String
    public var metadata: Data

    public init(account: String, metadata: Data) {
        self.account = account
        self.metadata = metadata
    }
}

/// Where the persistent passkey store keeps its items (ofs-0y0.19). The app's is `KeychainPasskeyItems`, the macOS
/// Keychain under one service name of Offstage's; tests use `InMemoryPasskeyItems`, so no test touches the person's
/// Keychain.
///
/// Every call is synchronous and may block (a Keychain call can wait for the person's answer to a system prompt), so
/// `PasskeyVault` makes them on a queue of its own, never on the main thread. The errors name no key material.
public protocol PasskeyItemStorage: Sendable {
    /// Adds a new item. An item with the same account is an error (`unavailable`).
    func add(_ item: PasskeyItem) throws(PasskeyStoreError)
    /// Every item's account and metadata, in no particular order; never a secret. Must not ask the person anything (a
    /// locked Keychain is `unavailable`).
    func summaries() throws(PasskeyStoreError) -> [PasskeyItemSummary]
    /// The item's secret; `unknownCredential` when there is no such item.
    func secret(account: String) throws(PasskeyStoreError) -> Data
    /// Replaces the item's metadata; `unknownCredential` when there is no such item.
    func updateMetadata(_ metadata: Data, account: String) throws(PasskeyStoreError)
    /// Deletes the item; `unknownCredential` when there is no such item.
    func delete(account: String) throws(PasskeyStoreError)
}

/// Passkey items in memory, for tests: a vault over one object survives as many vaults as are made on it, as the
/// Keychain survives a relaunch. It counts secret reads, so a test can show that listing reads none, and can be made to
/// fail.
public final class InMemoryPasskeyItems: PasskeyItemStorage {
    /// What each call does when told to fail.
    public enum Operation: Sendable, Hashable {
        case add, summaries, secret, updateMetadata, delete
    }

    private struct State {
        var items: [String: PasskeyItem] = [:]
        var secretReads = 0
        var failing: [Operation: PasskeyStoreError] = [:]
    }

    private let state = Mutex(State())

    public init() {}

    /// Every item, by account.
    public var items: [String: PasskeyItem] {
        state.withLock { $0.items }
    }

    /// How many times a secret was read.
    public var secretReads: Int {
        state.withLock { $0.secretReads }
    }

    /// Makes `operation` throw `error` from now on; nil makes it work again.
    public func setFailure(_ error: PasskeyStoreError?, for operation: Operation) {
        state.withLock { $0.failing[operation] = error }
    }

    /// Replaces an item's stored metadata as is, for tests of a damaged or foreign item.
    public func overwrite(_ item: PasskeyItem) {
        state.withLock { $0.items[item.account] = item }
    }

    public func add(_ item: PasskeyItem) throws(PasskeyStoreError) {
        try state.withLock { state throws(PasskeyStoreError) in
            if let error = state.failing[.add] { throw error }
            guard state.items[item.account] == nil else { throw .unavailable("an item with that account exists") }
            state.items[item.account] = item
        }
    }

    public func summaries() throws(PasskeyStoreError) -> [PasskeyItemSummary] {
        try state.withLock { state throws(PasskeyStoreError) in
            if let error = state.failing[.summaries] { throw error }
            return state.items.values.map { PasskeyItemSummary(account: $0.account, metadata: $0.metadata) }
        }
    }

    public func secret(account: String) throws(PasskeyStoreError) -> Data {
        try state.withLock { state throws(PasskeyStoreError) in
            if let error = state.failing[.secret] { throw error }
            guard let item = state.items[account] else { throw .unknownCredential }
            state.secretReads += 1
            return item.secret
        }
    }

    public func updateMetadata(_ metadata: Data, account: String) throws(PasskeyStoreError) {
        try state.withLock { state throws(PasskeyStoreError) in
            if let error = state.failing[.updateMetadata] { throw error }
            guard state.items[account] != nil else { throw .unknownCredential }
            state.items[account]?.metadata = metadata
        }
    }

    public func delete(account: String) throws(PasskeyStoreError) {
        try state.withLock { state throws(PasskeyStoreError) in
            if let error = state.failing[.delete] { throw error }
            guard state.items.removeValue(forKey: account) != nil else { throw .unknownCredential }
        }
    }
}
