import CryptoKit
import Foundation
import Synchronization

/// The account a passkey is for, as the relying party named it when it was created (`user` in the creation options).
public struct PasskeyAccount: Equatable, Sendable {
    /// The relying party's opaque user handle (`user.id`), 1 to 64 bytes. Returned with every assertion.
    public var userHandle: Data
    /// `user.name`, such as an email address.
    public var name: String
    /// `user.displayName`.
    public var displayName: String

    public init(userHandle: Data, name: String, displayName: String) {
        self.userHandle = userHandle
        self.name = name
        self.displayName = displayName
    }
}

/// One stored passkey, as a key store describes it: everything but the private key, which never leaves the store.
public struct PasskeyRecord: Equatable, Sendable {
    /// The credential ID the relying party knows the passkey by.
    public var credentialID: Data
    /// The relying party ID the passkey is scoped to (`RelyingPartyID`): it signs for that ID only.
    public var relyingPartyID: String
    public var account: PasskeyAccount
    /// The P-256 public key, ANSI X9.63 uncompressed (`0x04 || x || y`).
    public var publicKey: Data
    /// The signature counter: 0 when created, then the value of the latest assertion.
    public var signCount: UInt32
    public var created: Date
    /// The latest creation or assertion.
    public var lastUsed: Date

    public init(credentialID: Data, relyingPartyID: String, account: PasskeyAccount, publicKey: Data, signCount: UInt32,
                created: Date, lastUsed: Date) {
        self.credentialID = credentialID
        self.relyingPartyID = relyingPartyID
        self.account = account
        self.publicKey = publicKey
        self.signCount = signCount
        self.created = created
        self.lastUsed = lastUsed
    }
}

/// A signature a key store made, and the sign count it covers.
public struct PasskeySignature: Equatable, Sendable {
    /// ECDSA over P-256 with SHA-256, DER-encoded, as WebAuthn's ES256 (-7) expects.
    public var signature: Data
    /// The counter value the signed message carries.
    public var signCount: UInt32

    public init(signature: Data, signCount: UInt32) {
        self.signature = signature
        self.signCount = signCount
    }
}

/// Why a key store could not answer.
public enum PasskeyStoreError: Error, Equatable, Sendable, CustomStringConvertible {
    /// No credential with that ID for that relying party (it was removed, or never existed).
    case unknownCredential
    /// The store could not be read or written; the text says why and names no key material.
    case unavailable(String)
    /// The Mac is locked: the persistent store makes and uses keys only while it is unlocked (ofs-ub8). Its own check
    /// says so before a key is touched, and the Keychain's and the Secure Enclave's refusal while locked
    /// (`errSecInteractionNotAllowed`) reads the same.
    case locked

    public var description: String {
        switch self {
        case .unknownCredential: "no such passkey is stored"
        case .unavailable(let reason): reason
        case .locked: "the Mac is locked; Offstage's passkeys sign only while it is unlocked"
        }
    }
}

/// Where agent-owned passkeys live (ofs-0y0.18 defines it; ofs-0y0.19 adds the persistent store, `PersistentPasskeyKeyStore`).
///
/// A store makes and keeps P-256 key pairs and signs with them; the private key never crosses this interface, so a
/// store may keep keys wherever it likes (in memory for tests, the Keychain or the Secure Enclave for the app). Every
/// call names the relying party ID, and a store answers for that ID only: a credential of one site is never listed,
/// used or removed under another's ID. The authenticator (`PasskeyAuthenticator`) validated the ID against the calling
/// frame's origin before it asks.
public protocol PasskeyKeyStore: Sendable {
    /// Makes a new key pair for `account` at `relyingPartyID`, keeps it with a new random credential ID and sign count 0,
    /// and describes it. A credential the store holds for the same relying party and user handle is replaced, as a
    /// platform authenticator replaces a discoverable credential for the same account.
    func createCredential(relyingPartyID: String, account: PasskeyAccount) async throws(PasskeyStoreError) -> PasskeyRecord

    /// The credentials kept for `relyingPartyID`, most recently used first.
    func credentials(relyingPartyID: String) async throws(PasskeyStoreError) -> [PasskeyRecord]

    /// Advances the credential's sign count by one, signs `message(newCount)` with its private key, and keeps the new
    /// count and the time, all as one step: two signatures never carry the same count.
    func sign(credentialID: Data, relyingPartyID: String,
              message: @escaping @Sendable (_ signCount: UInt32) -> Data) async throws(PasskeyStoreError) -> PasskeySignature

    /// Removes the credential. Removing one the store does not hold is `unknownCredential`.
    func removeCredential(credentialID: Data, relyingPartyID: String) async throws(PasskeyStoreError)
}

/// A key store in memory: keys live as long as the object, and nothing touches the disk or the Keychain. For tests, and
/// for a non-persistent session, whose passkeys go when the session does (ofs-0y0.19).
public final class InMemoryPasskeyKeyStore: PasskeyKeyStore {
    private struct Entry {
        var record: PasskeyRecord
        let key: P256.Signing.PrivateKey
    }

    private let entries = Mutex<[Entry]>([])
    private let now: @Sendable () -> Date

    /// `now` dates records; tests pass a fixed clock.
    public init(now: @escaping @Sendable () -> Date = { Date() }) {
        self.now = now
    }

    /// Every record in the store, for tests.
    public var allRecords: [PasskeyRecord] {
        entries.withLock { $0.map(\.record) }
    }

    public func createCredential(relyingPartyID: String, account: PasskeyAccount) async throws(PasskeyStoreError) -> PasskeyRecord {
        let key = P256.Signing.PrivateKey()
        var generator = SystemRandomNumberGenerator()
        let credentialID = Data((0..<32).map { _ in UInt8.random(in: .min ... .max, using: &generator) })
        let date = now()
        let record = PasskeyRecord(credentialID: credentialID, relyingPartyID: relyingPartyID, account: account,
                                   publicKey: key.publicKey.x963Representation, signCount: 0, created: date, lastUsed: date)
        entries.withLock { entries in
            entries.removeAll { $0.record.relyingPartyID == relyingPartyID && $0.record.account.userHandle == account.userHandle }
            entries.append(Entry(record: record, key: key))
        }
        return record
    }

    public func credentials(relyingPartyID: String) async throws(PasskeyStoreError) -> [PasskeyRecord] {
        entries.withLock { entries in
            entries.map(\.record).filter { $0.relyingPartyID == relyingPartyID }.sorted { $0.lastUsed > $1.lastUsed }
        }
    }

    public func sign(credentialID: Data, relyingPartyID: String,
                     message: @escaping @Sendable (_ signCount: UInt32) -> Data) async throws(PasskeyStoreError) -> PasskeySignature {
        let date = now()
        let result: Result<PasskeySignature, PasskeyStoreError> = entries.withLock { entries in
            guard let index = entries.firstIndex(where: {
                $0.record.credentialID == credentialID && $0.record.relyingPartyID == relyingPartyID
            }) else { return .failure(.unknownCredential) }
            let count = entries[index].record.signCount &+ 1
            do {
                let signature = try entries[index].key.signature(for: message(count))
                entries[index].record.signCount = count
                entries[index].record.lastUsed = date
                return .success(PasskeySignature(signature: signature.derRepresentation, signCount: count))
            } catch {
                return .failure(.unavailable("signing failed"))
            }
        }
        return try result.get()
    }

    public func removeCredential(credentialID: Data, relyingPartyID: String) async throws(PasskeyStoreError) {
        let removed = entries.withLock { entries in
            let before = entries.count
            entries.removeAll { $0.record.credentialID == credentialID && $0.record.relyingPartyID == relyingPartyID }
            return before != entries.count
        }
        guard removed else { throw .unknownCredential }
    }
}
