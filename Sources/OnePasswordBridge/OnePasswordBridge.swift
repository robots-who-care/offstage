import COnePasswordBridge
import Foundation
import Security

/// The Swift side of the 1Password SDK bridge: the Go c-archive built from `go/` (scripts/build-opbridge.zsh)
/// and declared in `COnePasswordBridge/include/opbridge.h`. What the 1Password provider needs is `package` (visible to
/// the package's modules, and imported only by OnePasswordCredentials: scripts/check-boundaries.zsh); the rest is
/// internal. Nothing here runs a call by itself: the provider (OnePasswordCredentials) decides when a client is
/// created, and only `newClient` asks 1Password for an approval.
///
/// Every call that returns a string goes through `rawCall(_:_:)`, which frees the bridge's response exactly once, so no
/// caller handles a bridge string. Responses are copied into Swift values before they are freed. The two secret reads
/// (`itemSecret`, `itemTOTP`) hand the secret's bytes to a closure and zero the response copy and the decoded bytes
/// afterward (best effort: the JSON decoder's own temporaries are not reachable; ofs-57v.6 owns scrubbing).
package enum OnePasswordBridge {
    /// A failed bridge call: the status (`OPBRIDGE_FAILED`, `OPBRIDGE_BAD_REQUEST` or `OPBRIDGE_PANIC`) and the
    /// error object's code, message and detail. A message never carries a secret value (opbridge.h).
    package struct BridgeError: Error, Equatable, Sendable, CustomStringConvertible {
        package var status: Int32
        package var code: String
        package var message: String
        /// For an error that came from the SDK: space-separated key=value tokens describing it without its text (the
        /// step, the error's Go types, the IPC library's return code, words found), safe for logs; nil otherwise.
        package var detail: String?
        package var description: String { "\(code): \(message) (status \(status))" }

        package init(status: Int32, code: String, message: String, detail: String? = nil) {
            self.status = status
            self.code = code
            self.message = message
            self.detail = detail
        }

        /// The request was refused before anything reached the SDK.
        package var isBadRequest: Bool { status == OPBRIDGE_BAD_REQUEST }
    }

    /// A Go module linked into the archive.
    struct Module: Decodable, Equatable, Sendable {
        var path: String
        var version: String
    }

    /// The archive's Go build information (`opbridge_build_info`).
    struct BuildInfo: Decodable, Equatable, Sendable {
        var apiVersion: Int
        var goVersion: String
        var bridgeModule: String
        var sdk: Module
        var modules: [Module]
    }

    /// The API version this module was written against (`OPBRIDGE_API_VERSION` in the header).
    package static let headerAPIVersion = Int32(OPBRIDGE_API_VERSION)

    /// The API version the linked archive was built with. Allocates nothing.
    package static var archiveAPIVersion: Int32 { opbridge_api_version() }

    /// The SHA-256 of the libopbridge.a this binary was linked against, recorded at build time.
    package static var linkedArchiveSHA256: String { String(cString: copbridge_archive_sha256()) }

    /// How many bridge strings are allocated and not yet freed (the leak check).
    static var liveStrings: Int64 { opbridge_live_strings() }

    /// The archive's build information, read from Go's build info without starting the SDK.
    static func buildInfo() throws -> BuildInfo {
        try decode(BuildInfo.self, from: call(nil) { opbridge_build_info($0, $1) })
    }

    /// The version of github.com/1password/onepassword-sdk-go linked into the archive, as go.mod pins it ("v0.5.0").
    static var sdkVersion: String {
        get throws { try buildInfo().sdk.version }
    }

    /// What the WebAssembly self-test runs.
    enum WasmRuntime: String, Sendable, CaseIterable {
        /// The SDK's own core, loaded by the SDK's loader (patched to use wazero's interpreter), with one call into it
        /// that creates no client and contacts nothing. Runs under every signing.
        case sdkCore = "sdk-core"
        /// A tiny function in wazero's interpreter: runs under every signing.
        case interpreter
        /// A tiny function in wazero's compiler, what the unpatched SDK used: a hardened process without
        /// allow-unsigned-executable-memory is killed for running it.
        case compiler
    }

    /// What a passing self-test reports.
    struct WasmSelfTestResult: Decodable, Equatable, Sendable {
        var runtime: String
        var result: Int
        var compileMilliseconds: Double
        var callMilliseconds: Double
        /// `.sdkCore` only: the core answered the probe with an error of its own (expected for a client id that does
        /// not exist); nil for the other runtimes.
        var coreError: Bool?
    }

    /// Proves this process may run the SDK's WebAssembly core (ofs-1t4.25): by default the SDK's own core through
    /// its own loader; `.interpreter` and `.compiler` run a tiny function instead.
    ///
    /// - Warning: With `.compiler`, a process that runs with hardened runtime and lacks the
    ///   `com.apple.security.cs.allow-unsigned-executable-memory` entitlement (Offstage.app as signed today) is
    ///   killed by the kernel (SIGKILL, Code Signature Invalid) the moment the compiled code runs; this never
    ///   returns an error for it. Call it only from a process that is not hardened (`processRunsHardened()` is
    ///   false: the SwiftPM test runner) or from a signed build whose entitlements are under test.
    static func wasmSelfTest(runtime: WasmRuntime = .sdkCore) throws -> WasmSelfTestResult {
        let request = #"{"runtime":"\#(runtime.rawValue)"}"#
        return try decode(WasmSelfTestResult.self, from: call(request) { opbridge_wasm_self_test($0, $1) })
    }

    /// Whether this process runs with hardened runtime: the kernel's dynamic code-signing status, as Security reports
    /// it (`kSecCodeInfoStatus`, the runtime bit). Nil when the status cannot be read.
    package static func processRunsHardened() -> Bool? {
        var code: SecCode?
        guard SecCodeCopySelf([], &code) == errSecSuccess, let code else { return nil }
        var information: CFDictionary?
        // A SecCode is accepted wherever a SecStaticCode is; the dynamic status needs the running code.
        let staticView = unsafeBitCast(code, to: SecStaticCode.self)
        guard SecCodeCopySigningInformation(staticView, SecCSFlags(rawValue: kSecCSDynamicInformation), &information)
                == errSecSuccess,
              let dictionary = information as? [String: Any],
              let status = dictionary[kSecCodeInfoStatus as String] as? NSNumber else { return nil }
        return status.uint32Value & SecCodeSignatureFlags.runtime.rawValue != 0
    }

    // MARK: Calls

    /// The shape of every JSON entry point: request (NULL means {}), response out, status back.
    typealias EntryPoint = (UnsafePointer<CChar>?, UnsafeMutablePointer<UnsafeMutablePointer<CChar>?>) -> opbridge_status

    private struct ErrorObject: Decodable {
        struct Fields: Decodable {
            var code: String
            var message: String
            var detail: String?
        }
        var error: Fields
    }

    /// Calls an entry point, copies its response and frees it: the status and the response's bytes, whatever the
    /// status. Throws only when the bridge returned no response or did not recognize its own string.
    static func rawCall(_ request: String?, _ entry: EntryPoint) throws -> (status: Int32, data: Data) {
        var response: UnsafeMutablePointer<CChar>?
        let status = if let request {
            request.withCString { entry($0, &response) }
        } else {
            entry(nil, &response)
        }
        guard let response else {
            throw BridgeError(status: status, code: "no-response", message: "the bridge returned no response")
        }
        let data = Data(bytes: response, count: strlen(response))
        let freed = opbridge_free_string(response)
        guard freed == OPBRIDGE_OK else {
            throw BridgeError(status: freed, code: "free", message: "the bridge did not recognize its own response")
        }
        return (status, data)
    }

    /// Calls an entry point, copies its response and frees it. Returns the response's bytes on `OPBRIDGE_OK`, and
    /// throws the error object as a `BridgeError` on any other status.
    static func call(_ request: String?, _ entry: EntryPoint) throws -> Data {
        let (status, data) = try rawCall(request, entry)
        guard status == OPBRIDGE_OK else { throw errorObject(status: status, data: data) }
        return data
    }

    /// Like `call`, for a response that carries a secret: `body` reads the response's bytes, which are zeroed when it
    /// returns (`body` must not keep them).
    static func callScrubbing<Value>(_ request: String?, _ entry: EntryPoint, _ body: (Data) throws -> Value) throws -> Value {
        var (status, data) = try rawCall(request, entry)
        defer { data.resetBytes(in: data.startIndex..<data.endIndex) }
        guard status == OPBRIDGE_OK else { throw errorObject(status: status, data: data) }
        return try body(data)
    }

    private static func errorObject(status: Int32, data: Data) -> BridgeError {
        guard let object = try? JSONDecoder().decode(ErrorObject.self, from: data) else {
            return BridgeError(status: status, code: "unreadable-error", message: "the error response is not an error object")
        }
        return BridgeError(status: status, code: object.error.code, message: object.error.message, detail: object.error.detail)
    }

    static func decode<Value: Decodable>(_ type: Value.Type, from data: Data) throws -> Value {
        do {
            return try JSONDecoder().decode(type, from: data)
        } catch {
            throw BridgeError(status: OPBRIDGE_FAILED, code: "unreadable-response",
                              message: "the response does not match \(Value.self): \(error)")
        }
    }
}
