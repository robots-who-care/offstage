import COnePasswordBridge
import Foundation
import Testing
@testable import OnePasswordBridge

/// The client and item calls (ofs-57v.2), on the real archive, through their bad-request paths only. Each request
/// here fails in Go before any SDK function runs (client.go: `newClient` checks `out_handle`, decodes and checks the
/// request before `pinAccount` and `onepassword.NewClient`; every item call decodes and checks its request, then
/// `lookupClient` refuses handle 0 and every handle, since this process never creates a client). No test sends
/// `opbridge_client_new` a request that passes its checks.
///
/// An extension of the serialized suite, so these run one at a time with its leak checks.
extension OnePasswordBridgeTests {
    /// Calls an entry point with a request and returns its status and error object, checking that the response was
    /// set and that freeing it balances the live-string count.
    static func refusal(_ request: String?, _ entry: (UnsafePointer<CChar>?, UnsafeMutablePointer<UnsafeMutablePointer<CChar>?>) -> opbridge_status)
        -> (status: opbridge_status, code: String, message: String)
    {
        let before = opbridge_live_strings()
        var response: UnsafeMutablePointer<CChar>?
        let status = if let request { request.withCString { entry($0, &response) } } else { entry(nil, &response) }
        guard let response else {
            Issue.record("the bridge set no response")
            return (status, "", "")
        }
        #expect(opbridge_live_strings() == before + 1)
        let text = String(cString: response)
        #expect(opbridge_free_string(response) == OPBRIDGE_OK)
        #expect(opbridge_live_strings() == before)
        struct ErrorObject: Decodable {
            struct Body: Decodable { var code: String; var message: String }
            var error: Body
        }
        guard let object = try? JSONDecoder().decode(ErrorObject.self, from: Data(text.utf8)) else {
            Issue.record("not an error object: \(text.count) characters")
            return (status, "", "")
        }
        return (status, object.error.code, object.error.message)
    }

    static let account = "placeholder-account"
    static let validClientFields = #""account":"placeholder-account","integrationName":"Offstage","integrationVersion":"1.0""#

    /// Every request fails its checks: none has all three fields valid and a deadline in range.
    @Test(arguments: [
        (nil, "account is required"),
        ("", "account is required"),
        ("{", "not a valid object"),
        (#"{"account":"a","extra":1}"#, "unknown field"),
        (#"{"account":"a"} {}"#, "data after its object"),
        (#"{"account":"","integrationName":"Offstage","integrationVersion":"1.0","deadlineMilliseconds":1000}"#, "account is required"),
        (#"{"account":" placeholder","integrationName":"Offstage","integrationVersion":"1.0","deadlineMilliseconds":1000}"#, "account has white space at an end"),
        (#"{"account":"place\u0007holder","integrationName":"Offstage","integrationVersion":"1.0","deadlineMilliseconds":1000}"#, "account has a control character"),
        (#"{"account":"placeholder","integrationVersion":"1.0","deadlineMilliseconds":1000}"#, "integrationName is required"),
        (#"{"account":"placeholder","integrationName":"Offstage","deadlineMilliseconds":1000}"#, "integrationVersion is required"),
        (#"{"account":"placeholder","integrationName":"Offstage","integrationVersion":"1.0"}"#, "deadlineMilliseconds is required"),
        (#"{"account":"placeholder","integrationName":"Offstage","integrationVersion":"1.0","deadlineMilliseconds":0}"#, "deadlineMilliseconds must be between 1 and 600000"),
        (#"{"account":"placeholder","integrationName":"Offstage","integrationVersion":"1.0","deadlineMilliseconds":600001}"#, "deadlineMilliseconds must be between 1 and 600000"),
        (#"{"account":"placeholder","integrationName":"Offstage","integrationVersion":"1.0","deadlineMilliseconds":"1000"}"#, "not a valid object"),
    ] as [(String?, String)])
    func clientNewRefusesBadRequests(request: String?, fragment: String) {
        var handle: opbridge_handle = 99
        let refused = Self.refusal(request) { opbridge_client_new($0, &handle, $1) }
        #expect(refused.status == OPBRIDGE_BAD_REQUEST)
        #expect(refused.code == "bad-request")
        #expect(refused.message.contains(fragment), "\(refused.message)")
        #expect(!refused.message.contains("placeholder"), "the account is never echoed")
        #expect(handle == 0, "out_handle is zeroed on every refusal")
    }

    @Test func clientNewRefusesANullOutHandleFirst() {
        // Missing its deadline as well, so the request could not reach the SDK even if the order of checks changed.
        let refused = Self.refusal("{\(Self.validClientFields)}") { opbridge_client_new($0, nil, $1) }
        #expect(refused.status == OPBRIDGE_BAD_REQUEST)
        #expect(refused.message == "out_handle is NULL")
    }

    @Test func overlongClientFieldsAreRefused() {
        let long = String(repeating: "a", count: 257)
        var handle: opbridge_handle = 0
        let refused = Self.refusal(#"{"account":"\#(long)","integrationName":"Offstage","integrationVersion":"1.0","deadlineMilliseconds":1000}"#) {
            opbridge_client_new($0, &handle, $1)
        }
        #expect(refused.message == "account is longer than 256 characters")
        let name = String(repeating: "n", count: 65)
        let refusedName = Self.refusal(#"{"account":"a","integrationName":"\#(name)","integrationVersion":"1.0","deadlineMilliseconds":1000}"#) {
            opbridge_client_new($0, &handle, $1)
        }
        #expect(refusedName.message == "integrationName is longer than 64 characters")
    }

    @Test func releaseRefusesHandlesItDoesNotHold() {
        let before = opbridge_live_strings()
        #expect(opbridge_client_release(0) == OPBRIDGE_BAD_REQUEST)
        #expect(opbridge_client_release(1) == OPBRIDGE_BAD_REQUEST)
        #expect(opbridge_client_release(.max) == OPBRIDGE_BAD_REQUEST)
        #expect(OnePasswordBridge.releaseClient(42) == OPBRIDGE_BAD_REQUEST)
        #expect(opbridge_live_strings() == before)
    }

    /// The item calls' requests: each fails decoding or its checks, or names a handle the bridge does not hold.
    @Test(arguments: [
        (nil, 1, "deadlineMilliseconds is required"),
        ("{", 1, "not a valid object"),
        (#"{"deadlineMilliseconds":1000,"extra":true}"#, 1, "unknown field"),
        (#"{"deadlineMilliseconds":0}"#, 1, "deadlineMilliseconds must be between 1 and 600000"),
        (#"{"deadlineMilliseconds":-5}"#, 1, "deadlineMilliseconds must be between 1 and 600000"),
        (#"{"deadlineMilliseconds":1000}"#, 0, "handle 0 is never a client"),
        (#"{"deadlineMilliseconds":1000}"#, 7, "no client with handle 7"),
    ] as [(String?, UInt64, String)])
    func itemsListRefusesBadRequests(request: String?, handle: UInt64, fragment: String) {
        let refused = Self.refusal(request) { opbridge_items_list(handle, $0, $1) }
        #expect(refused.status == OPBRIDGE_BAD_REQUEST)
        #expect(refused.message.contains(fragment), "\(refused.message)")
    }

    static let itemRefusals: [(String?, UInt64, String)] = [
        (nil, 1, "vaultId is required"),
        (#"{"vaultId":"v1","itemId":"i1"}"#, 1, "deadlineMilliseconds is required"),
        (#"{"vaultId":"v/1","itemId":"i1","deadlineMilliseconds":1000}"#, 1, "vaultId must be ASCII letters and digits"),
        (#"{"vaultId":"v1","itemId":"i.1","deadlineMilliseconds":1000}"#, 1, "itemId must be ASCII letters and digits"),
        (#"{"vaultId":"v1","itemId":"","deadlineMilliseconds":1000}"#, 1, "itemId is required"),
        (#"{"vaultId":"\#(String(repeating: "v", count: 65))","itemId":"i1","deadlineMilliseconds":1000}"#, 1, "vaultId is longer than 64 characters"),
        (#"{"vaultId":"v1","itemId":"i1","deadlineMilliseconds":1000}"#, 0, "handle 0 is never a client"),
        (#"{"vaultId":"v1","itemId":"i1","deadlineMilliseconds":1000}"#, 3, "no client with handle 3"),
    ]

    @Test(arguments: OnePasswordBridgeTests.itemRefusals)
    func itemDetailsRefusesBadRequests(request: String?, handle: UInt64, fragment: String) {
        let refused = Self.refusal(request) { opbridge_item_details(handle, $0, $1) }
        #expect(refused.status == OPBRIDGE_BAD_REQUEST)
        #expect(refused.message.contains(fragment), "\(refused.message)")
    }

    @Test(arguments: OnePasswordBridgeTests.itemRefusals)
    func itemTOTPRefusesBadRequests(request: String?, handle: UInt64, fragment: String) {
        let refused = Self.refusal(request) { opbridge_item_totp(handle, $0, $1) }
        #expect(refused.status == OPBRIDGE_BAD_REQUEST)
        #expect(refused.message.contains(fragment), "\(refused.message)")
    }

    @Test(arguments: [
        (#"{"vaultId":"v1","itemId":"i1","deadlineMilliseconds":1000}"#, 1, "field must be \"password\""),
        (#"{"vaultId":"v1","itemId":"i1","field":"username","deadlineMilliseconds":1000}"#, 1, "field must be \"password\""),
        (#"{"vaultId":"v1","itemId":"i1","field":"password"}"#, 1, "deadlineMilliseconds is required"),
        (#"{"vaultId":"v1","itemId":"i 1","field":"password","deadlineMilliseconds":1000}"#, 1, "itemId must be ASCII letters and digits"),
        (#"{"vaultId":"v1","itemId":"i1","field":"password","deadlineMilliseconds":1000}"#, 0, "handle 0 is never a client"),
        (#"{"vaultId":"v1","itemId":"i1","field":"password","deadlineMilliseconds":1000}"#, 12, "no client with handle 12"),
    ] as [(String?, UInt64, String)])
    func itemSecretRefusesBadRequests(request: String?, handle: UInt64, fragment: String) {
        let refused = Self.refusal(request) { opbridge_item_secret(handle, $0, $1) }
        #expect(refused.status == OPBRIDGE_BAD_REQUEST)
        #expect(refused.message.contains(fragment), "\(refused.message)")
    }

    /// The typed Swift calls surface the same refusals as `BridgeError`s and leave no string live.
    @Test func typedCallsThrowBadRequests() throws {
        let before = OnePasswordBridge.liveStrings
        let invalidClient = OnePasswordBridge.ClientRequest(account: "", integrationName: "Offstage", integrationVersion: "1.0", deadlineMilliseconds: 1000)
        let clientError = try #require(throws: OnePasswordBridge.BridgeError.self) { try OnePasswordBridge.newClient(invalidClient) }
        #expect(clientError.isBadRequest && clientError.message == "account is required")
        let listError = try #require(throws: OnePasswordBridge.BridgeError.self) { try OnePasswordBridge.listItems(client: 0, deadlineMilliseconds: 1000) }
        #expect(listError.isBadRequest && listError.message == "handle 0 is never a client")
        let detailsError = try #require(throws: OnePasswordBridge.BridgeError.self) {
            try OnePasswordBridge.itemDetails(client: 5, vaultID: "v1", itemID: "i1", deadlineMilliseconds: 1000)
        }
        #expect(detailsError.isBadRequest)
        let passwordError = try #require(throws: OnePasswordBridge.BridgeError.self) {
            try OnePasswordBridge.itemPassword(client: 5, vaultID: "v1", itemID: "i1", deadlineMilliseconds: 1000) { $0.count }
        }
        #expect(passwordError.isBadRequest && passwordError.message.contains("no client with handle 5"))
        let codeError = try #require(throws: OnePasswordBridge.BridgeError.self) {
            try OnePasswordBridge.itemTOTP(client: 5, vaultID: "v1", itemID: "bad/id", deadlineMilliseconds: 1000) { $0.count }
        }
        #expect(codeError.isBadRequest && codeError.message == "itemId must be ASCII letters and digits")
        #expect(OnePasswordBridge.liveStrings == before)
    }

    /// The hand-written header and the one cgo generates from the Go exports declare the same functions with the same
    /// C types, read with the build script's own normalization (it also refuses to build when they differ).
    @Test func headerDeclarationsMatchCgo() throws {
        let root = Self.goModule.deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        func prototypes(_ header: String) throws -> [String] {
            let process = Process()
            process.executableURL = URL(filePath: "/bin/zsh")
            process.arguments = [root.appending(path: "scripts/build-opbridge.zsh").path, "prototypes", root.appending(path: header).path]
            let output = Pipe()
            process.standardOutput = output
            process.standardError = FileHandle.nullDevice
            try process.run()
            let data = output.fileHandleForReading.readDataToEndOfFile()
            process.waitUntilExit()
            #expect(process.terminationStatus == 0)
            return String(decoding: data, as: UTF8.self).split(separator: "\n").map(String.init)
        }
        let hand = try prototypes("Sources/COnePasswordBridge/include/opbridge.h")
        let cgo = try prototypes("build/opbridge/libopbridge.h")
        #expect(hand == cgo)
        for expected in [
            "int32_t opbridge_client_new(char*,uint64_t*,char**)",
            "int32_t opbridge_client_release(uint64_t)",
            "int32_t opbridge_items_list(uint64_t,char*,char**)",
            "int32_t opbridge_item_details(uint64_t,char*,char**)",
            "int32_t opbridge_item_secret(uint64_t,char*,char**)",
            "int32_t opbridge_item_totp(uint64_t,char*,char**)",
        ] {
            #expect(hand.contains(expected), "\(expected) is not declared")
        }
        #expect(hand.count == 11)
    }

    /// The dev hook's report: the SDK core's self-test in this process, which contacts nothing.
    @Test func sdkCoreSelfTestReportCarriesTheSelfTest() throws {
        let before = OnePasswordBridge.liveStrings
        let report = OnePasswordBridge.sdkCoreSelfTestReport()
        let object = try #require(try JSONSerialization.jsonObject(with: Data(report.utf8)) as? [String: Any])
        #expect(object["status"] as? Int == Int(OPBRIDGE_OK))
        #expect(object["archive_api_version"] as? Int == 2)
        #expect(object["header_api_version"] as? Int == 2)
        #expect(object["linked_archive_sha256"] as? String == OnePasswordBridge.linkedArchiveSHA256)
        let selfTest = try #require(object["self_test"] as? [String: Any])
        #expect(selfTest["runtime"] as? String == "sdk-core")
        #expect(OnePasswordBridge.liveStrings == before)
    }
}
