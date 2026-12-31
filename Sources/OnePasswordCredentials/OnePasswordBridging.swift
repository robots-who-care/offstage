import Credentials
import Foundation
import OnePasswordBridge

/// A bridge call that failed: the bridge's error code, message and detail (opbridge.h lists the codes). Never carries a
/// secret value.
struct BridgeFailure: Error, Equatable, Sendable {
    var code: String
    var message: String
    /// True when the bridge refused the request before the SDK ran (`OPBRIDGE_BAD_REQUEST`).
    var isBadRequest: Bool
    /// The bridge's description of an SDK error without its text (`BridgeError.detail`); nil when it gave none.
    var detail: String?

    init(code: String, message: String, isBadRequest: Bool = false, detail: String? = nil) {
        self.code = code
        self.message = message
        self.isBadRequest = isBadRequest
        self.detail = detail
    }

    /// What logs and the dev probe may say about this failure: the bridge's code, whether the bridge refused the request
    /// itself, and the bridge's detail with every character outside a narrow set dropped (it is built from fixed words,
    /// Go type names and numbers; never the message, which may name an item, a vault, an account or a website). At most
    /// 300 characters.
    var scrubbedDetail: String {
        var words = ["bridge=" + Self.scrub(code)]
        if isBadRequest { words.append("bad_request") }
        if let detail, !detail.isEmpty { words.append(Self.scrub(detail)) }
        return String(words.joined(separator: " ").prefix(300))
    }

    /// `text` with only ASCII letters, digits, spaces and `_ - = . * > / , :` kept.
    static func scrub(_ text: String) -> String {
        String(String.UnicodeScalarView(text.unicodeScalars.filter { scalar in
            scalar.isASCII && (CharacterSet.alphanumerics.contains(scalar) || " _-=.*>/,:".unicodeScalars.contains(scalar))
        }))
    }

    /// The codes the bridge's SDK calls return.
    static let needsApproval = "needs-approval"
    static let unavailable = "unavailable"
    static let timeout = "timeout"
    static let rateLimited = "rate-limited"
    static let notFound = "not-found"
    static let totpFailed = "totp-failed"

    /// The client behind the call can no longer be used: its approval lapsed or was revoked, or 1Password went away.
    var retiresClient: Bool { code == Self.needsApproval || code == Self.unavailable || code == Self.timeout }
}

/// A 1Password item by its vault and item ids, encoded as `<vault>.<item>` (what the item overview cache keeps; a
/// candidate's id also names the account, `QualifiedItemID`).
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

/// An item id as candidates give it (ofs-o8t): the account's token, then the item, `<token>.<vault>.<item>`
/// (`a1.vault1.itemA`). The token is the provider's for the account (`a` and a number, given the first time the account is
/// listed in this process), so `resolve` and `oneTimeCode` reach the account the item is in, and the id never carries
/// the account's name.
struct QualifiedItemID: Equatable, Sendable {
    var token: String
    var reference: ItemReference

    init(token: String, reference: ItemReference) {
        self.token = token
        self.reference = reference
    }

    /// Nil unless the id is a token (`a` and 1 to 9 digits), a dot, and an `ItemReference`.
    init?(_ id: CredentialItemID) {
        guard let dot = id.rawValue.firstIndex(of: ".") else { return nil }
        let token = String(id.rawValue[..<dot])
        guard Self.isToken(token), let reference = ItemReference(CredentialItemID(rawValue: String(id.rawValue[id.rawValue.index(after: dot)...]))) else {
            return nil
        }
        self.token = token
        self.reference = reference
    }

    var id: CredentialItemID { CredentialItemID(rawValue: "\(token).\(reference.id.rawValue)") }

    static func isToken(_ text: String) -> Bool {
        guard text.first == "a" else { return false }
        let digits = text.dropFirst()
        return (1...9).contains(digits.count) && digits.allSatisfy { $0.isASCII && $0.isNumber }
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
            return .failure(BridgeFailure(code: error.code, message: error.message, isBadRequest: error.isBadRequest, detail: error.detail))
        } catch {
            return .failure(BridgeFailure(code: "failed", message: "the bridge call failed: \(error)"))
        }
    }
}
