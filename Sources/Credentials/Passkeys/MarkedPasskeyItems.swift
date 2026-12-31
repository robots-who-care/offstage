import Foundation

/// Item storage that lists nothing until a passkey has been made (ofs-0y0.19): the app's Keychain items behind a marker
/// file in Offstage's state folder, so `status` and Settings never query the login keychain on a Mac where the agent has
/// never made a passkey.
///
/// The marker is written before the first item is added, and its write failing refuses the add, so no passkey can exist
/// without it (a passkey the listing could not see could not sign either). It holds no site, account or key. Removing the
/// last passkey leaves it, which costs one attribute-only listing per launch. If the state folder is deleted, the items
/// stay in the Keychain and the listing stops seeing them until the next passkey is made.
public struct MarkedPasskeyItems: PasskeyItemStorage {
    private let wrapped: any PasskeyItemStorage
    private let marker: URL

    public init(wrapping wrapped: any PasskeyItemStorage, marker: URL) {
        self.wrapped = wrapped
        self.marker = marker
    }

    /// Whether a passkey has ever been made here.
    public var hasMadeAny: Bool { FileManager.default.fileExists(atPath: marker.path) }

    public func add(_ item: PasskeyItem) throws(PasskeyStoreError) {
        if !hasMadeAny {
            let made = FileManager.default.createFile(atPath: marker.path, contents: Data(), attributes: [.posixPermissions: 0o600])
            guard made else { throw .unavailable("the passkey record in Offstage's state folder could not be written") }
        }
        try wrapped.add(item)
    }

    public func summaries() throws(PasskeyStoreError) -> [PasskeyItemSummary] {
        guard hasMadeAny else { return [] }
        return try wrapped.summaries()
    }

    public func secret(account: String) throws(PasskeyStoreError) -> Data {
        try wrapped.secret(account: account)
    }

    public func updateMetadata(_ metadata: Data, account: String) throws(PasskeyStoreError) {
        try wrapped.updateMetadata(metadata, account: account)
    }

    public func delete(account: String) throws(PasskeyStoreError) {
        try wrapped.delete(account: account)
    }
}
