import COnePasswordBridge
import Foundation

/// The SDK client and its reads (ofs-57v.2), typed. Each function blocks its thread for as long as the bridge call
/// runs, which the Go side bounds by `deadlineMilliseconds` and the provider bounds again with its own watchdog
/// (OnePasswordCredentials). Only `newClient` asks 1Password for an approval; the reads use a client it returned.
extension OnePasswordBridge {
    /// The longest deadline the bridge accepts: ten minutes (`maximumDeadlineMilliseconds` in client.go).
    package static let maximumDeadlineMilliseconds = 600_000

    /// A deadline in the bridge's whole milliseconds, at least 1 and at most `maximumDeadlineMilliseconds`.
    package static func milliseconds(_ duration: Duration) -> Int {
        let (seconds, attoseconds) = duration.components
        let total = Double(seconds) * 1000 + Double(attoseconds) / 1e15
        return Int(min(max(total.rounded(.up), 1), Double(maximumDeadlineMilliseconds)))
    }

    /// What `opbridge_client_new` takes. The account is personal: it never appears in an error or a log.
    package struct ClientRequest: Encodable, Sendable {
        package var account: String
        package var integrationName: String
        package var integrationVersion: String
        package var deadlineMilliseconds: Int

        package init(account: String, integrationName: String, integrationVersion: String, deadlineMilliseconds: Int) {
            self.account = account
            self.integrationName = integrationName
            self.integrationVersion = integrationVersion
            self.deadlineMilliseconds = deadlineMilliseconds
        }
    }

    /// A website of an item, as 1Password stores it.
    package struct Website: Decodable, Equatable, Sendable {
        package var url: String
        package var label: String
        /// `AnywhereOnWebsite`, `ExactDomain` or `Never`.
        package var autofillBehavior: String

        package init(url: String, label: String, autofillBehavior: String) {
            self.url = url
            self.label = label
            self.autofillBehavior = autofillBehavior
        }
    }

    /// A Login or Password item without any secret (`opbridge_items_list`).
    package struct ItemOverview: Decodable, Equatable, Sendable {
        package var vaultId: String
        package var itemId: String
        package var title: String
        package var category: String
        package var websites: [Website]

        package init(vaultId: String, itemId: String, title: String, category: String, websites: [Website]) {
            self.vaultId = vaultId
            self.itemId = itemId
            self.title = title
            self.category = category
            self.websites = websites
        }
    }

    package struct ItemList: Decodable, Equatable, Sendable {
        package var vaults: Int
        package var items: [ItemOverview]
    }

    /// One item's details without any secret (`opbridge_item_details`).
    package struct ItemDetails: Decodable, Equatable, Sendable {
        package var vaultId: String
        package var itemId: String
        package var title: String
        package var category: String
        package var websites: [Website]
        /// The built-in username field; nil when the item has none.
        package var username: String?
        package var hasPassword: Bool
        package var hasTotp: Bool

        package init(vaultId: String, itemId: String, title: String, category: String, websites: [Website], username: String?,
                     hasPassword: Bool, hasTotp: Bool) {
            self.vaultId = vaultId
            self.itemId = itemId
            self.title = title
            self.category = category
            self.websites = websites
            self.username = username
            self.hasPassword = hasPassword
            self.hasTotp = hasTotp
        }
    }

    private struct ItemRequest: Encodable {
        var vaultId: String
        var itemId: String
        var deadlineMilliseconds: Int
    }

    private struct SecretRequest: Encodable {
        var vaultId: String
        var itemId: String
        var field: String
        var deadlineMilliseconds: Int
    }

    private struct DeadlineRequest: Encodable {
        var deadlineMilliseconds: Int
    }

    private struct Handle: Decodable {
        var handle: UInt64
    }

    private struct SecretResponse: Decodable {
        var websites: [Website]
        var value: Data
    }

    private struct CodeResponse: Decodable {
        var websites: [Website]
        var code: Data
        var periodSeconds: Int
    }

    /// Creates a DesktopAuth client: 1Password shows its approval panel and this blocks until the person answers or
    /// the deadline passes. Returns the client's handle (never 0).
    package static func newClient(_ request: ClientRequest) throws -> UInt64 {
        var handle: opbridge_handle = 0
        let data = try call(try json(request)) { opbridge_client_new($0, &handle, $1) }
        let answered = try decode(Handle.self, from: data).handle
        guard handle != 0, handle == answered else {
            throw BridgeError(status: OPBRIDGE_FAILED, code: "unreadable-response", message: "the bridge returned no client handle")
        }
        return handle
    }

    /// Drops the bridge's reference to a client (the SDK releases it inside 1Password when Go collects it). Returns
    /// the status: `OPBRIDGE_BAD_REQUEST` for 0 or a handle the bridge does not hold.
    @discardableResult
    package static func releaseClient(_ handle: UInt64) -> Int32 {
        opbridge_client_release(handle)
    }

    /// The account's Login and Password items, with no secret.
    package static func listItems(client: UInt64, deadlineMilliseconds: Int) throws -> [ItemOverview] {
        let request = try json(DeadlineRequest(deadlineMilliseconds: deadlineMilliseconds))
        return try decode(ItemList.self, from: call(request) { opbridge_items_list(client, $0, $1) }).items
    }

    /// One item's details, with no secret.
    package static func itemDetails(client: UInt64, vaultID: String, itemID: String, deadlineMilliseconds: Int) throws -> ItemDetails {
        let request = try json(ItemRequest(vaultId: vaultID, itemId: itemID, deadlineMilliseconds: deadlineMilliseconds))
        return try decode(ItemDetails.self, from: call(request) { opbridge_item_details(client, $0, $1) })
    }

    /// An item's password: `consume` reads its bytes, which are zeroed when it returns (it must copy what it keeps).
    package static func itemPassword<Value>(
        client: UInt64, vaultID: String, itemID: String, deadlineMilliseconds: Int,
        consume: (UnsafeRawBufferPointer) -> Value
    ) throws -> (websites: [Website], value: Value) {
        let request = try json(SecretRequest(vaultId: vaultID, itemId: itemID, field: "password", deadlineMilliseconds: deadlineMilliseconds))
        return try callScrubbing(request, { opbridge_item_secret(client, $0, $1) }) { data in
            var response = try decode(SecretResponse.self, from: data)
            defer { response.value.resetBytes(in: response.value.startIndex..<response.value.endIndex) }
            return (response.websites, response.value.withUnsafeBytes(consume))
        }
    }

    /// An item's current one-time code: `consume` reads its bytes, which are zeroed when it returns. `period` is the
    /// code's period in seconds (30 unless the item says otherwise).
    package static func itemTOTP<Value>(
        client: UInt64, vaultID: String, itemID: String, deadlineMilliseconds: Int,
        consume: (UnsafeRawBufferPointer) -> Value
    ) throws -> (websites: [Website], periodSeconds: Int, code: Value) {
        let request = try json(ItemRequest(vaultId: vaultID, itemId: itemID, deadlineMilliseconds: deadlineMilliseconds))
        return try callScrubbing(request, { opbridge_item_totp(client, $0, $1) }) { data in
            var response = try decode(CodeResponse.self, from: data)
            defer { response.code.resetBytes(in: response.code.startIndex..<response.code.endIndex) }
            return (response.websites, response.periodSeconds, response.code.withUnsafeBytes(consume))
        }
    }

    /// The self-test of the SDK's core in this process, for the app's dev hook (ofs-57v.2): `opbridge_wasm_self_test`
    /// with `{"runtime":"sdk-core"}`, never another runtime (wazero's compiler would get a hardened app killed). The
    /// bridge's response object (the result, or its error object) under `self_test`, with the call's status, whether
    /// this process runs hardened, the archive's API version and the SHA-256 of the archive this binary linked.
    /// Contacts nothing outside the process.
    package static func sdkCoreSelfTestReport() -> String {
        var report: [String: Any] = [
            "header_api_version": Int(headerAPIVersion),
            "archive_api_version": Int(archiveAPIVersion),
            "linked_archive_sha256": linkedArchiveSHA256,
            "process_hardened": processRunsHardened().map { $0 as Any } ?? NSNull(),
        ]
        do {
            let (status, data) = try rawCall(#"{"runtime":"\#(WasmRuntime.sdkCore.rawValue)"}"#) { opbridge_wasm_self_test($0, $1) }
            report["status"] = Int(status)
            report["self_test"] = (try? JSONSerialization.jsonObject(with: data)) ?? String(decoding: data, as: UTF8.self)
        } catch {
            report["status"] = Int(OPBRIDGE_FAILED)
            report["self_test"] = ["error": ["code": "bridge", "message": "\(error)"]]
        }
        let data = (try? JSONSerialization.data(withJSONObject: report, options: [.sortedKeys, .withoutEscapingSlashes])) ?? Data("{}".utf8)
        return String(decoding: data, as: UTF8.self)
    }

    private static func json(_ value: some Encodable) throws -> String {
        do {
            return String(decoding: try JSONEncoder().encode(value), as: UTF8.self)
        } catch {
            throw BridgeError(status: OPBRIDGE_BAD_REQUEST, code: "encoding", message: "the request could not be encoded")
        }
    }
}
