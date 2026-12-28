import Foundation
import OffstageIdentity
import Testing

/// What a cdhash pin does with real code: two different tiny programs, built here and signed ad hoc with the same
/// identifier, as a helper re-signed by someone else would be. The pin to the first's hash accepts the first and
/// refuses the second, on disk and as a running process (ofs-7cz.17). Everything lives in a temporary folder that is
/// removed afterwards; the only process started is this test's own child, stopped by its pid.
@Suite("Code hash pinning", .enabled(if: CodeFixtures.isAvailable, "needs the developer tools' clang and /usr/bin/codesign"))
struct CodePinningTests {
    private static let identifier = "test.offstage.peer-pin"

    /// Builds the two programs: `first` sleeps for a few seconds when given an argument, `second` only exits.
    private func buildPair(in root: TemporaryDirectory, identifier: String = CodePinningTests.identifier) throws -> (first: URL, second: URL) {
        let first = try CodeFixtures.program(named: "first", in: root.url, identifier: identifier, source: """
            #include <unistd.h>
            int main(int argc, char **argv) { if (argc > 1) sleep(10); return 0; }
            """)
        let second = try CodeFixtures.program(named: "second", in: root.url, identifier: identifier, source: """
            int main(void) { return 1; }
            """)
        return (first, second)
    }

    @Test("the cdhash read through Security is the CDHash codesign prints, the value bundle.zsh records")
    func readsWhatCodesignPrints() throws {
        let root = try TemporaryDirectory()
        let (first, _) = try buildPair(in: root)
        let identity = try CodeFixtures.unwrap(CodeSignature.identity(ofCodeAt: first))
        #expect(identity.identifier == Self.identifier)
        #expect(identity.team == nil)
        #expect(identity.cdhash == (try CodeFixtures.codesignCDHash(of: first)))
    }

    @Test("on disk, the pin to the first program's hash accepts it and refuses the second, same identifier and all")
    func staticSemantics() throws {
        let root = try TemporaryDirectory()
        let (first, second) = try buildPair(in: root)
        let firstHash = try CodeFixtures.unwrap(CodeSignature.identity(ofCodeAt: first)).cdhash
        let secondHash = try CodeFixtures.unwrap(CodeSignature.identity(ofCodeAt: second)).cdhash
        #expect(firstHash != secondHash)

        let pinned = PeerRequirement(team: nil, peers: [.init(identifier: Self.identifier, cdhash: firstHash)])
        #expect(!pinned.isWeak)
        #expect(pinned.isSatisfied(byCodeAt: first))
        #expect(!pinned.isSatisfied(byCodeAt: second))

        // Identifiers alone, the weak fallback, cannot tell them apart.
        let weak = PeerRequirement(team: nil, identifiers: [Self.identifier])
        #expect(weak.isSatisfied(byCodeAt: first))
        #expect(weak.isSatisfied(byCodeAt: second))
    }

    @Test("a running process is checked against the pin by pid: the first program passes, the second's pin refuses it")
    func liveSemantics() throws {
        let root = try TemporaryDirectory()
        let (first, second) = try buildPair(in: root)
        let firstHash = try CodeFixtures.unwrap(CodeSignature.identity(ofCodeAt: first)).cdhash
        let secondHash = try CodeFixtures.unwrap(CodeSignature.identity(ofCodeAt: second)).cdhash

        let child = Process()
        child.executableURL = first
        child.arguments = ["sleep"]
        child.standardOutput = FileHandle.nullDevice
        child.standardError = FileHandle.nullDevice
        try child.run()
        defer {
            if child.isRunning { kill(child.processIdentifier, SIGKILL) }
            child.waitUntilExit()
        }
        let pid = Int(child.processIdentifier)
        #expect(PeerRequirement(team: nil, peers: [.init(identifier: Self.identifier, cdhash: firstHash)]).isSatisfied(byProcess: pid))
        #expect(!PeerRequirement(team: nil, peers: [.init(identifier: Self.identifier, cdhash: secondHash)]).isSatisfied(byProcess: pid))
        #expect(!PeerRequirement(team: nil, peers: [.init(identifier: "test.offstage.other", cdhash: firstHash)]).isSatisfied(byProcess: pid))
    }

    @Test("the app's reader with real binaries: the recorded helper passes, a same-identifier stand-in is caught")
    func readerWithRealHelper() throws {
        let root = try TemporaryDirectory()
        let (first, second) = try buildPair(in: root, identifier: OffstageIdentity.helperIdentifier)
        let bundle = root.url.appendingPathComponent("Fixture")
        let macOS = bundle.appendingPathComponent("Contents/MacOS")
        let resources = bundle.appendingPathComponent("Contents/Resources")
        try FileManager.default.createDirectory(at: macOS, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: resources, withIntermediateDirectories: true)
        let helperURL = macOS.appendingPathComponent(OffstageIdentity.helperExecutableName)
        try FileManager.default.copyItem(at: first, to: helperURL)
        let recorded = try CodeFixtures.codesignCDHash(of: helperURL)
        try Data(#"{"identifier": "\#(OffstageIdentity.helperIdentifier)", "cdhash": "\#(recorded)", "team": null, "signing": "adhoc", "buildNumber": "1"}"#.utf8)
            .write(to: resources.appendingPathComponent("helper-signature.json"))
        let ownHash = "8ceaa7820bb4b1242ad5f007de30c066c4efca9a"
        let sources = AppPeerRequirements.Sources(
            team: nil, bundleURL: bundle,
            ownIdentity: { .success(.init(identifier: OffstageIdentity.bundleIdentifier, cdhash: ownHash)) },
            codeIdentity: { CodeSignature.identity(ofCodeAt: $0, requiring: "identifier \"\(OffstageIdentity.helperIdentifier)\"") })

        let good = AppPeerRequirements.make(from: sources)
        #expect(good.problems.isEmpty)
        #expect(!good.fullAccess.isWeak)
        #expect(good.fullAccess.isSatisfied(byCodeAt: helperURL))
        #expect(!good.fullAccess.isSatisfied(byCodeAt: second))

        try FileManager.default.removeItem(at: helperURL)
        try FileManager.default.copyItem(at: second, to: helperURL)
        let swapped = AppPeerRequirements.make(from: sources)
        #expect(swapped.problems.count == 1)
        #expect(swapped.problems.first?.contains("helper-signature.json records \(recorded)") == true)
        #expect(swapped.fullAccess.isWeak)
    }
}

/// Builds and signs throwaway programs for the pinning tests.
enum CodeFixtures {
    static let codesign = "/usr/bin/codesign"

    /// True when the developer tools are installed with clang, checked without running `/usr/bin/clang` (which
    /// offers to install them, on screen, when they are missing).
    static let isAvailable: Bool = {
        guard FileManager.default.isExecutableFile(atPath: codesign),
              let developer = try? run("/usr/bin/xcode-select", ["-p"]).trimmingCharacters(in: .whitespacesAndNewlines),
              !developer.isEmpty else { return false }
        return [developer + "/usr/bin/clang", developer + "/Toolchains/XcodeDefault.xctoolchain/usr/bin/clang"]
            .contains { FileManager.default.isExecutableFile(atPath: $0) }
    }()

    struct Failure: Error, CustomStringConvertible {
        var description: String
    }

    /// Compiles `source` for arm64 into `<directory>/<name>` and signs it ad hoc with hardened runtime as `identifier`.
    static func program(named name: String, in directory: URL, identifier: String, source: String) throws -> URL {
        let sourceURL = directory.appendingPathComponent("\(name).c")
        let binary = directory.appendingPathComponent(name)
        try Data(source.utf8).write(to: sourceURL)
        _ = try run("/usr/bin/clang", ["-arch", "arm64", "-O0", "-o", binary.path, sourceURL.path])
        _ = try run(codesign, ["--force", "--sign", "-", "--identifier", identifier, "--options", "runtime", binary.path])
        return binary
    }

    /// The `CDHash=` line of `codesign -dvvv`.
    static func codesignCDHash(of url: URL) throws -> String {
        let output = try run(codesign, ["-dvvv", url.path])
        guard let line = output.split(separator: "\n").first(where: { $0.hasPrefix("CDHash=") }) else {
            throw Failure(description: "codesign printed no CDHash for \(url.lastPathComponent)")
        }
        return String(line.dropFirst("CDHash=".count))
    }

    static func unwrap<Value>(_ result: Result<Value, CodeSignature.Failure>) throws -> Value {
        try result.get()
    }

    /// Runs a tool to completion and returns its stdout and stderr together; throws when it fails.
    @discardableResult
    static func run(_ tool: String, _ arguments: [String]) throws -> String {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: tool)
        process.arguments = arguments
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = pipe
        try process.run()
        let output = String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        process.waitUntilExit()
        guard process.terminationStatus == 0 else {
            throw Failure(description: "\(URL(fileURLWithPath: tool).lastPathComponent) exited \(process.terminationStatus): \(output.prefix(400))")
        }
        return output
    }
}
