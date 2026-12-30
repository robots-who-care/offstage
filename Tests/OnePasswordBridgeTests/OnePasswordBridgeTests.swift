import COnePasswordBridge
import CryptoKit
import Foundation
import Testing
@testable import OnePasswordBridge

/// The 1Password SDK bridge through its Swift module and its C API. Nothing here creates an SDK client or contacts
/// 1Password: the calls read the archive's build information, compile a tiny WebAssembly module offline, and drive the
/// client and item calls only through requests Go refuses before the SDK runs (OnePasswordBridgeClientTests.swift).
///
/// Serialized, and the only suite in its target (so in its own process): the leak checks count the bridge's live
/// strings, which any concurrent bridge call would change.
@Suite(.serialized)
struct OnePasswordBridgeTests {
    /// The bridge's Go module, read from the repository by path.
    static let goModule = URL(filePath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        .deletingLastPathComponent().appending(path: "Sources/OnePasswordBridge/go")
    static let archive = URL(filePath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        .deletingLastPathComponent().appending(path: "build/opbridge/libopbridge.a")
    static let sdkModule = "github.com/1password/onepassword-sdk-go"

    /// The versions go.mod requires, by module path.
    static func requiredVersions() throws -> [String: String] {
        let text = try String(contentsOf: goModule.appending(path: "go.mod"), encoding: .utf8)
        var versions: [String: String] = [:]
        for line in text.split(separator: "\n") {
            let words = line.replacing(/^require\s+/, with: "").split(whereSeparator: \.isWhitespace)
            if words.count >= 2, words[1].hasPrefix("v"), words[0].contains(".") {
                versions[String(words[0])] = String(words[1])
            }
        }
        return versions
    }

    /// The repository, read by path.
    static let repository = URL(filePath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    static let vendoredSDK = repository.appending(path: "build/opbridge/vendor/github.com/1password/onepassword-sdk-go/internal")

    /// Runs `scripts/build-opbridge.zsh check-patches <vendor>` (read-only: it greps the vendored files) and answers its
    /// exit status and output.
    static func checkPatches(_ vendor: URL) throws -> (status: Int32, output: String) {
        let process = Process()
        process.executableURL = URL(filePath: "/bin/zsh")
        process.arguments = [repository.appending(path: "scripts/build-opbridge.zsh").path, "check-patches", vendor.path]
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = pipe
        try process.run()
        let output = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return (process.terminationStatus, String(decoding: output, as: UTF8.self))
    }

    /// The SDK pins the first account a process names unless the accounts patch is in (ofs-o8t): the check passes on the
    /// vendored tree, and fails on a copy with the patch taken out or with the requests changed back.
    @Test(.enabled(if: FileManager.default.fileExists(atPath: vendoredSDK.appending(path: "shared_lib_core.go").path),
                   "nothing vendored yet (scripts/build-opbridge.zsh fetch)"))
    func accountsPatchIsChecked() throws {
        #expect(try Self.checkPatches(Self.repository.appending(path: "build/opbridge/vendor")).status == 0)
        let scratch = FileManager.default.temporaryDirectory.appending(path: "offstage-patch-check-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: scratch) }
        let internalFolder = scratch.appending(path: "github.com/1password/onepassword-sdk-go/internal")
        try FileManager.default.createDirectory(at: internalFolder, withIntermediateDirectories: true)
        for name in ["extism_core.go", "shared_lib_core.go"] {
            try FileManager.default.copyItem(at: Self.vendoredSDK.appending(path: name), to: internalFolder.appending(path: name))
        }
        let copy = try Self.checkPatches(scratch)
        #expect(copy.status == 0, "\(copy.output)")
        #expect(copy.output.contains("patched lines present"))

        // The requests changed back to the pin: each names the loaded core's account.
        let shared = internalFolder.appending(path: "shared_lib_core.go")
        let patched = try String(contentsOf: shared, encoding: .utf8)
        try patched.replacingOccurrences(of: "\t\tAccountName: accountName,\n", with: "\t\tAccountName: slc.accountName,\n")
            .write(to: shared, atomically: true, encoding: .utf8)
        let changed = try Self.checkPatches(scratch)
        #expect(changed.status != 0)
        #expect(changed.output.contains("still pins one account per process"), "\(changed.output)")

        // The patch taken out: the SDK as published.
        try patched.write(to: shared, atomically: true, encoding: .utf8)
        let reverse = Process()
        reverse.executableURL = URL(filePath: "/usr/bin/patch")
        reverse.arguments = ["-R", "-p1", "-F0", "-s", "--no-backup-if-mismatch", "-d", scratch.path,
                             "-i", Self.goModule.appending(path: "patches/onepassword-sdk-go-accounts.patch").path]
        try reverse.run()
        reverse.waitUntilExit()
        #expect(reverse.terminationStatus == 0)
        let pristine = try Self.checkPatches(scratch)
        #expect(pristine.status != 0)
        #expect(pristine.output.contains("still pins one account per process"), "\(pristine.output)")
        #expect(pristine.output.contains("coreLibMutex"))
    }

    @Test func archiveAPIVersionMatchesTheHeader() {
        #expect(OnePasswordBridge.archiveAPIVersion == OnePasswordBridge.headerAPIVersion)
        #expect(OnePasswordBridge.headerAPIVersion == 2)
    }

    @Test func sdkVersionIsTheOneGoSumPins() throws {
        let version = try OnePasswordBridge.sdkVersion
        let goSum = try String(contentsOf: Self.goModule.appending(path: "go.sum"), encoding: .utf8)
        var pinned: [String] = []
        for line in goSum.split(separator: "\n") {
            let fields = line.split(separator: " ").map(String.init)
            if fields.count == 3, fields[0] == Self.sdkModule, !fields[1].hasSuffix("/go.mod") {
                pinned.append(fields[1])
            }
        }
        #expect(pinned == [version], "go.sum pins \(pinned), the archive carries \(version)")
        #expect(try Self.requiredVersions()[Self.sdkModule] == version)
        #expect(version == "v0.5.0")
    }

    @Test func buildInfoNamesTheBridgeAndOnlyModulesGoModRequires() throws {
        let info = try OnePasswordBridge.buildInfo()
        #expect(info.apiVersion == Int(OnePasswordBridge.headerAPIVersion))
        #expect(info.bridgeModule == "github.com/robots-who-care/offstage/Sources/OnePasswordBridge/go")
        #expect(info.goVersion.hasPrefix("go1."))
        #expect(info.sdk == OnePasswordBridge.Module(path: Self.sdkModule, version: try OnePasswordBridge.sdkVersion))
        let required = try Self.requiredVersions()
        let paths = info.modules.map(\.path)
        for module in ["github.com/extism/go-sdk", "github.com/tetratelabs/wazero", Self.sdkModule] {
            #expect(paths.contains(module), "\(module) is not linked")
        }
        for module in info.modules {
            #expect(required[module.path] == module.version, "\(module.path) \(module.version) is not what go.mod requires")
        }
    }

    /// The C target's stamp is the SHA-256 of the archive on disk: this binary links the archive the build script
    /// last wrote, not a stale one (opbridge-link.c includes the stamp so SwiftPM relinks when the archive changes).
    @Test func linksTheArchiveOnDisk() throws {
        let bytes = try Data(contentsOf: Self.archive, options: .mappedIfSafe)
        let digest = SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
        #expect(OnePasswordBridge.linkedArchiveSHA256 == digest)
    }

    @Test func everyResponseIsFreedOnce() async throws {
        let before = OnePasswordBridge.liveStrings
        for _ in 0..<500 {
            _ = try OnePasswordBridge.buildInfo()
        }
        #expect(OnePasswordBridge.liveStrings == before)

        // From many threads at once.
        try await withThrowingTaskGroup(of: Void.self) { group in
            for _ in 0..<8 {
                group.addTask {
                    for _ in 0..<100 { _ = try OnePasswordBridge.buildInfo() }
                }
            }
            try await group.waitForAll()
        }
        #expect(OnePasswordBridge.liveStrings == before)

        // Error responses are freed too.
        for _ in 0..<50 {
            #expect(throws: OnePasswordBridge.BridgeError.self) { try OnePasswordBridge.call(#"{"runtime":"nope"}"#) { opbridge_wasm_self_test($0, $1) } }
        }
        #expect(OnePasswordBridge.liveStrings == before)
    }

    /// The C contract directly: a response is live until freed, a second free is refused, NULL is accepted.
    @Test func freeRefusesWhatIsNotALiveBridgeString() {
        let before = OnePasswordBridge.liveStrings
        var response: UnsafeMutablePointer<CChar>?
        #expect(opbridge_build_info(nil, &response) == OPBRIDGE_OK)
        #expect(response != nil)
        #expect(OnePasswordBridge.liveStrings == before + 1)
        #expect(opbridge_free_string(response) == OPBRIDGE_OK)
        #expect(OnePasswordBridge.liveStrings == before)
        #expect(opbridge_free_string(response) == OPBRIDGE_BAD_REQUEST)
        #expect(opbridge_free_string(nil) == OPBRIDGE_OK)
        let foreign = strdup("not the bridge's")
        #expect(opbridge_free_string(foreign) == OPBRIDGE_BAD_REQUEST)
        free(foreign)
        #expect(OnePasswordBridge.liveStrings == before)
    }

    @Test(arguments: [
        (#"{"runtime":"jit"}"#, "unknown runtime"),
        (#"{"runtime":"sdk-default"}"#, "unknown runtime"),
        (#"{"runtime":"interpreter","extra":1}"#, "unknown field"),
        (#"["interpreter"]"#, "not a valid object"),
        (#"{"runtime":"interpreter"} {}"#, "data after its object"),
        ("{", "not a valid object"),
    ])
    func badRequestsComeBackAsErrorObjects(request: String, fragment: String) throws {
        let error = try #require(throws: OnePasswordBridge.BridgeError.self) {
            try OnePasswordBridge.call(request) { opbridge_wasm_self_test($0, $1) }
        }
        #expect(error.status == OPBRIDGE_BAD_REQUEST)
        #expect(error.code == "bad-request")
        #expect(error.message.contains(fragment), "\(error.message)")
    }

    /// The interpreter runs under every signing, so this test is safe in any process.
    @Test func wasmSelfTestRunsInTheInterpreter() throws {
        let result = try OnePasswordBridge.wasmSelfTest(runtime: .interpreter)
        #expect(result.runtime == "interpreter")
        #expect(result.result == 5)
    }

    @Test func processSigningStatusIsReadable() {
        #expect(OnePasswordBridge.processRunsHardened() != nil)
    }

    /// The SDK's own core through its own loader, patched to the interpreter: safe in any process, hardened or not.
    /// The default runtime. Its result is the core's return code for releasing a client that never existed, so only
    /// the timings are checked. scripts/check-opbridge-hardened.zsh runs the same call in a hardened, signed process.
    @Test func wasmSelfTestRunsTheSDKCore() throws {
        let result = try OnePasswordBridge.wasmSelfTest()
        #expect(result.runtime == "sdk-core")
        #expect(result.coreError != nil)
        #expect(result.compileMilliseconds > 0 && result.callMilliseconds >= 0)
    }

    /// wazero's compiler (what the unpatched SDK used) executes code from anonymous memory, which gets a hardened
    /// process without allow-unsigned-executable-memory killed. swiftpm-testing-helper is not hardened (codesign -dv:
    /// flags=0x0(none), 2026-12-27); the trait re-checks the running process and skips rather than risk the kill.
    @Test(.enabled(if: OnePasswordBridge.processRunsHardened() == false,
                   "the test process runs with hardened runtime (or its status is unreadable): wazero's compiler would get it killed"))
    func wasmSelfTestRunsWithTheCompiler() throws {
        let result = try OnePasswordBridge.wasmSelfTest(runtime: .compiler)
        #expect(result.runtime == "compiler")
        #expect(result.result == 5)
        #expect(result.compileMilliseconds >= 0 && result.callMilliseconds >= 0)
    }
}
