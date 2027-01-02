import Foundation
import Security

/// The app's passkey items: generic password items in the macOS Keychain under one service name of Offstage's
/// (`OffstageIdentity.passkeyKeychainService`), the only Keychain items Offstage reads or writes (ofs-0y0.19). Every query
/// starts from `baseQuery`, which names the class and the service, so no call here can reach another app's items or the
/// person's passwords.
///
/// - **Which keychain.** The login keychain (the file-based keychain), since the app carries no keychain access group
///   entitlement and the data protection keychain needs one. Items there do not sync. `kSecAttrAccessible` is a data
///   protection attribute, so it is not set: the closest equivalent here is the key itself, a Secure Enclave key made
///   `WhenUnlockedThisDeviceOnly` (`PasskeyKeys`), whose stored form works on no other Mac and on this one only while it
///   is unlocked.
/// - **Who reads it.** An item gets the Keychain's default access: the app that made it reads its secret without a prompt,
///   as long as its code signature still satisfies the item's (stable across builds signed with the same identity). Any
///   other process, or a build signed otherwise, gets the system's Keychain prompt.
/// - **Listing asks nothing.** `summaries` reads attributes only, never a secret, and refuses user interaction, so a
///   locked keychain should answer `unavailable` instead of asking for its password (the SDK documents the no-prompt
///   flags for the data protection keychain only; the real login keychain is checked at a sitting).
/// - **Create and sign may prompt, by design.** `add` and `secret` run only after the person approved the passkey in
///   Offstage's menu, so the person is there to answer the system's prompt for a locked keychain or a build signed
///   otherwise (an unlocked keychain and the same signature never prompt). No test reaches them.
/// - The record goes in the generic attribute (`kSecAttrGeneric`), the key material in the item's data.
///
/// Tests never use this type: they use `InMemoryPasskeyItems`, and the real Keychain is checked at a sitting.
public struct KeychainPasskeyItems: PasskeyItemStorage {
    public let service: String

    public init(service: String) {
        self.service = service
    }

    /// The class and service every query has, and the only place a query is begun.
    func baseQuery() -> [String: Any] {
        [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service]
    }

    func itemQuery(account: String) -> [String: Any] {
        baseQuery().merging([kSecAttrAccount as String: account]) { $1 }
    }

    func addQuery(_ item: PasskeyItem) -> [String: Any] {
        itemQuery(account: item.account).merging([
            kSecAttrLabel as String: item.label,
            kSecAttrDescription as String: "Offstage agent passkey",
            kSecAttrGeneric as String: item.metadata,
            kSecValueData as String: item.secret,
        ]) { $1 }
    }

    /// Attributes only, every item of the service, no user interaction.
    func summariesQuery() -> [String: Any] {
        baseQuery().merging([
            kSecMatchLimit as String: kSecMatchLimitAll,
            kSecReturnAttributes as String: true,
            kSecUseAuthenticationUI as String: kSecUseAuthenticationUIFail,
        ]) { $1 }
    }

    func secretQuery(account: String) -> [String: Any] {
        itemQuery(account: account).merging([kSecReturnData as String: true, kSecMatchLimit as String: kSecMatchLimitOne]) { $1 }
    }

    public func add(_ item: PasskeyItem) throws(PasskeyStoreError) {
        let status = SecItemAdd(addQuery(item) as CFDictionary, nil)
        guard status == errSecSuccess else { throw Self.requestFailure(status, "add a passkey") }
    }

    public func summaries() throws(PasskeyStoreError) -> [PasskeyItemSummary] {
        var result: CFTypeRef?
        let status = SecItemCopyMatching(summariesQuery() as CFDictionary, &result)
        if status == errSecItemNotFound { return [] }
        guard status == errSecSuccess else { throw Self.failure(status, "list the passkeys") }
        let found = result as? [[String: Any]] ?? []
        return found.compactMap { attributes in
            guard let account = attributes[kSecAttrAccount as String] as? String,
                  let metadata = attributes[kSecAttrGeneric as String] as? Data else { return nil }
            return PasskeyItemSummary(account: account, metadata: metadata)
        }
    }

    public func secret(account: String) throws(PasskeyStoreError) -> Data {
        var result: CFTypeRef?
        let status = SecItemCopyMatching(secretQuery(account: account) as CFDictionary, &result)
        if status == errSecItemNotFound { throw .unknownCredential }
        guard status == errSecSuccess, let data = result as? Data else { throw Self.requestFailure(status, "read a passkey's key") }
        return data
    }

    public func updateMetadata(_ metadata: Data, account: String) throws(PasskeyStoreError) {
        let status = SecItemUpdate(itemQuery(account: account) as CFDictionary, [kSecAttrGeneric as String: metadata] as CFDictionary)
        if status == errSecItemNotFound { throw .unknownCredential }
        guard status == errSecSuccess else { throw Self.requestFailure(status, "keep a passkey's sign count") }
    }

    public func delete(account: String) throws(PasskeyStoreError) {
        let status = SecItemDelete(itemQuery(account: account) as CFDictionary)
        if status == errSecItemNotFound { throw .unknownCredential }
        guard status == errSecSuccess else { throw Self.failure(status, "remove a passkey") }
    }

    /// A status from a call a page's request makes once the person has allowed it (the add of a new passkey, the read of
    /// a key, the write of a sign count; none of them refuses interaction): `errSecInteractionNotAllowed` there means the
    /// system could not ask, as while the Mac is locked, so it is `locked` (ofs-ub8). Any other status is `failure`'s.
    static func requestFailure(_ status: OSStatus, _ what: String) -> PasskeyStoreError {
        status == errSecInteractionNotAllowed ? .locked : failure(status, what)
    }

    /// A Keychain status in words: what failed, the code and the system's message (which names no item content). The
    /// list refuses interaction, so `errSecInteractionNotAllowed` there says the keychain is locked.
    static func failure(_ status: OSStatus, _ what: String) -> PasskeyStoreError {
        let message = (SecCopyErrorMessageString(status, nil) as String?) ?? "no message"
        if status == errSecInteractionNotAllowed {
            return .unavailable("the Keychain is locked, so Offstage could not \(what) without asking (\(status))")
        }
        return .unavailable("the Keychain could not \(what): \(message) (\(status))")
    }
}
