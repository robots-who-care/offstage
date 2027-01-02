import CryptoKit
import Foundation
import Security

/// How an agent-owned passkey's private key is held (ofs-0y0.19).
public enum PasskeyKeyKind: String, Codable, Sendable {
    /// A P-256 key made inside this Mac's Secure Enclave: the private key never exists outside it, and what is stored is
    /// the enclave's wrapped form, which only this Mac's enclave can use, and only while the Mac is unlocked.
    case secureEnclave = "secure-enclave"
    /// A P-256 key made in software: what is stored is the private scalar itself. For a Mac without a Secure Enclave (a
    /// virtual machine) and for tests.
    case software
}

/// A new key pair: its kind, its public key and what the store keeps of its private key.
public struct MadePasskeyKey: Sendable {
    public var kind: PasskeyKeyKind
    /// ANSI X9.63 uncompressed (`0x04 || x || y`).
    public var publicKey: Data
    /// The Secure Enclave's wrapped key, or the software key's raw scalar. Goes into the item's secret and nowhere else.
    public var secret: Data

    public init(kind: PasskeyKeyKind, publicKey: Data, secret: Data) {
        self.kind = kind
        self.publicKey = publicKey
        self.secret = secret
    }
}

/// Makes the persistent store's key pairs and signs with them. The secret it hands back goes straight into a
/// `PasskeyItemStorage` item; nothing else keeps it.
public protocol PasskeyKeyMaking: Sendable {
    func makeKey() throws(PasskeyStoreError) -> MadePasskeyKey
    /// ECDSA over P-256 with SHA-256, DER-encoded, of `message`, with the key `secret` holds.
    func sign(_ message: Data, kind: PasskeyKeyKind, secret: Data) throws(PasskeyStoreError) -> Data
}

/// The app's keys: in the Secure Enclave whenever the Mac has one, else in software. Either kind signs.
///
/// A Secure Enclave key is made with `kSecAttrAccessibleWhenUnlockedThisDeviceOnly` and private key usage only: it signs
/// only on this Mac, only while it is unlocked, and asks the person nothing (no Touch ID or password; the person's approval
/// in Offstage's menu comes first). CryptoKit makes it without a Keychain item and without any entitlement; its wrapped
/// form is what the store keeps.
public struct PasskeyKeys: PasskeyKeyMaking {
    /// Whether new keys go into the Secure Enclave.
    public let makesSecureEnclaveKeys: Bool

    /// Software keys only: tests, so no test uses the Secure Enclave.
    public static let software = PasskeyKeys(makesSecureEnclaveKeys: false)

    /// The Secure Enclave when this Mac has one.
    public static var system: PasskeyKeys { PasskeyKeys(makesSecureEnclaveKeys: SecureEnclave.isAvailable) }

    public init(makesSecureEnclaveKeys: Bool) {
        self.makesSecureEnclaveKeys = makesSecureEnclaveKeys
    }

    public func makeKey() throws(PasskeyStoreError) -> MadePasskeyKey {
        guard makesSecureEnclaveKeys else {
            let key = P256.Signing.PrivateKey()
            return MadePasskeyKey(kind: .software, publicKey: key.publicKey.x963Representation, secret: key.rawRepresentation)
        }
        do {
            var failure: Unmanaged<CFError>?
            guard let access = SecAccessControlCreateWithFlags(nil, kSecAttrAccessibleWhenUnlockedThisDeviceOnly, .privateKeyUsage, &failure) else {
                throw PasskeyStoreError.unavailable("the Secure Enclave key's access control could not be made")
            }
            let key = try SecureEnclave.P256.Signing.PrivateKey(accessControl: access)
            return MadePasskeyKey(kind: .secureEnclave, publicKey: key.publicKey.x963Representation, secret: key.dataRepresentation)
        } catch let error as PasskeyStoreError {
            throw error
        } catch {
            throw Self.failure(error, "the Secure Enclave could not make a key")
        }
    }

    public func sign(_ message: Data, kind: PasskeyKeyKind, secret: Data) throws(PasskeyStoreError) -> Data {
        do {
            switch kind {
            case .software:
                return try P256.Signing.PrivateKey(rawRepresentation: secret).signature(for: message).derRepresentation
            case .secureEnclave:
                return try SecureEnclave.P256.Signing.PrivateKey(dataRepresentation: secret).signature(for: message).derRepresentation
            }
        } catch {
            throw Self.failure(error, "the \(kind == .secureEnclave ? "Secure Enclave" : "software") key could not sign")
        }
    }

    /// A key error as the store's (ofs-ub8): `locked` when the Secure Enclave refused because the Mac is locked, else
    /// `unavailable`, `what` failed, with the error's domain and code, which name no key material.
    static func failure(_ error: any Error, _ what: String) -> PasskeyStoreError {
        isLockRefusal(error) ? .locked : .unavailable("\(what) (\(reason(error)))")
    }

    /// Whether `error` is the refusal of a key whose access control allows it only while the Mac is unlocked:
    /// `errSecInteractionNotAllowed` (-25308) in the OSStatus domain, as the error itself or one under it, which is what
    /// the Secure Enclave answers while the screen is locked (on macOS 27, with an `AKSError` in the user info), or
    /// CryptoKit's wrapping of that status.
    static func isLockRefusal(_ error: any Error) -> Bool {
        if case .underlyingCoreCryptoError(let status)? = error as? CryptoKitError, status == errSecInteractionNotAllowed { return true }
        var next: NSError? = error as NSError
        for _ in 0..<8 {
            guard let current = next else { break }
            if current.domain == NSOSStatusErrorDomain, current.code == Int(errSecInteractionNotAllowed) { return true }
            next = current.userInfo[NSUnderlyingErrorKey] as? NSError
        }
        return false
    }

    /// An error in words that name no key material: its domain and code.
    static func reason(_ error: any Error) -> String {
        let error = error as NSError
        return "\(error.domain) \(error.code)"
    }
}
