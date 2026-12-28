import Credentials
import Foundation
import OnePasswordBridge

/// A bridge call that failed: the bridge's error code and message (opbridge.h lists the codes). Never carries a
/// secret value.
struct BridgeFailure: Error, Equatable, Sendable {
    var code: String
    var message: String
    /// True when the bridge refused the request before the SDK ran (`OPBRIDGE_BAD_REQUEST`).
    var isBadRequest: Bool

    init(code: String, message: String, isBadRequest: Bool = false) {
        self.code = code
        self.message = message
        self.isBadRequest = isBadRequest
    }

    /// The codes the bridge's SDK calls return.
    static let needsApproval = "needs-approval"
    static let unavailable = "unavailable"
    static let timeout = "timeout"
    static let rateLimited = "rate-limited"
    static let notFound = "not-found"
    static let accountChanged = "account-changed"
    static let totpFailed = "totp-failed"

    /// The client behind the call can no longer be used: its approval lapsed or was revoked, or 1Password went away.
    var retiresClient: Bool { code == Self.needsApproval || code == Self.unavailable || code == Self.timeout }
}

/// A 1Password item by its vault and item ids, which the provider's `CredentialItemID` encodes as `<vault>.<item>`.
struct ItemReference: Equatable, Sendable {
    var vaultID: String
    var itemID: String

    init(vaultID: String, itemID: String) {
        self.vaultID = vaultID
        self.itemID = itemID
    }

    /// Nil unless the id is two runs of 1 to 64 ASCII letters and digits joined by one dot (what `id` makes).
    init?(_ id: CredentialItemID) {
        let parts = id.rawValue.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 2, parts.allSatisfy(Self.isIdentifier) else { return nil }
        vaultID = String(parts[0])
        itemID = String(parts[1])
    }

    var id: CredentialItemID { CredentialItemID(rawValue: "\(vaultID).\(itemID)") }

    private static func isIdentifier(_ text: Substring) -> Bool {
        (1...64).contains(text.count) && text.unicodeScalars.allSatisfy { $0.isASCII && CharacterSet.alphanumerics.contains($0) }
    }
}

/// A secret field read with the item's websites, so the provider can check the binding before handing it out.
struct ItemSecret: Sendable {
    var websites: [OnePasswordBridge.Website]
    var value: SecretValue
}

/// A one-time code read with the item's websites.
struct ItemCode: Sendable {
    var websites: [OnePasswordBridge.Website]
    var code: SecretValue
    var periodSeconds: Int
}

/// The bridge calls the provider makes, as a seam: `LiveBridge` calls the Go archive, tests supply a stand-in. Every
/// method blocks its thread until the call returns; the provider runs each one off the caller's thread under a
/// watchdog (`DeadlineRunner`). The deadline also goes into the request, for the Go side's own bound.
protocol OnePasswordBridging: Sendable {
    /// The archive's API version and the one this code was written against; they must be equal.
    var apiVersions: (archive: Int32, header: Int32) { get }
    /// Creates a DesktopAuth client: 1Password asks the person. Returns the handle.
    func createClient(account: String, deadline: Duration) -> Result<UInt64, BridgeFailure>
    /// Drops a client.
    func releaseClient(_ handle: UInt64)
    func listItems(client: UInt64, deadline: Duration) -> Result<[OnePasswordBridge.ItemOverview], BridgeFailure>
    func itemDetails(client: UInt64, item: ItemReference, deadline: Duration) -> Result<OnePasswordBridge.ItemDetails, BridgeFailure>
    func itemPassword(client: UInt64, item: ItemReference, deadline: Duration) -> Result<ItemSecret, BridgeFailure>
    func itemTOTP(client: UInt64, item: ItemReference, deadline: Duration) -> Result<ItemCode, BridgeFailure>
}

/// The real bridge: the Go archive through OnePasswordBridge.
struct LiveBridge: OnePasswordBridging {
    /// What 1Password's approval panel and its logs name: the app.
    let integrationName: String
    let integrationVersion: String

    var apiVersions: (archive: Int32, header: Int32) {
        (OnePasswordBridge.archiveAPIVersion, OnePasswordBridge.headerAPIVersion)
    }

    func createClient(account: String, deadline: Duration) -> Result<UInt64, BridgeFailure> {
        run {
            try OnePasswordBridge.newClient(OnePasswordBridge.ClientRequest(
                account: account, integrationName: integrationName, integrationVersion: integrationVersion,
                deadlineMilliseconds: OnePasswordBridge.milliseconds(deadline)))
        }
    }

    func releaseClient(_ handle: UInt64) {
        OnePasswordBridge.releaseClient(handle)
    }

    func listItems(client: UInt64, deadline: Duration) -> Result<[OnePasswordBridge.ItemOverview], BridgeFailure> {
        run { try OnePasswordBridge.listItems(client: client, deadlineMilliseconds: OnePasswordBridge.milliseconds(deadline)) }
    }

    func itemDetails(client: UInt64, item: ItemReference, deadline: Duration) -> Result<OnePasswordBridge.ItemDetails, BridgeFailure> {
        run {
            try OnePasswordBridge.itemDetails(client: client, vaultID: item.vaultID, itemID: item.itemID,
                                              deadlineMilliseconds: OnePasswordBridge.milliseconds(deadline))
        }
    }

    func itemPassword(client: UInt64, item: ItemReference, deadline: Duration) -> Result<ItemSecret, BridgeFailure> {
        run {
            let read = try OnePasswordBridge.itemPassword(
                client: client, vaultID: item.vaultID, itemID: item.itemID,
                deadlineMilliseconds: OnePasswordBridge.milliseconds(deadline), consume: SecretValue.init(copying:))
            return ItemSecret(websites: read.websites, value: read.value)
        }
    }

    func itemTOTP(client: UInt64, item: ItemReference, deadline: Duration) -> Result<ItemCode, BridgeFailure> {
        run {
            let read = try OnePasswordBridge.itemTOTP(
                client: client, vaultID: item.vaultID, itemID: item.itemID,
                deadlineMilliseconds: OnePasswordBridge.milliseconds(deadline), consume: SecretValue.init(copying:))
            return ItemCode(websites: read.websites, code: read.code, periodSeconds: read.periodSeconds)
        }
    }

    /// Runs a bridge call and turns what it throws into a `BridgeFailure`.
    private func run<Value>(_ body: () throws -> Value) -> Result<Value, BridgeFailure> {
        do {
            return .success(try body())
        } catch let error as OnePasswordBridge.BridgeError {
            return .failure(BridgeFailure(code: error.code, message: error.message, isBadRequest: error.isBadRequest))
        } catch {
            return .failure(BridgeFailure(code: "failed", message: "the bridge call failed: \(error)"))
        }
    }
}
