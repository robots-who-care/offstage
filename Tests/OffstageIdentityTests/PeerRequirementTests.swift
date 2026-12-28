import Foundation
import OffstageIdentity
import Testing

/// The requirement text for team, hash and weak cases, malformed hashes, and the helper's pin of its enclosing app
/// (ofs-7cz.17).
@Suite("Peer requirement pins")
struct PeerRequirementTests {
    private let hashA = "0123456789abcdef0123456789abcdef01234567"
    private let hashB = "89abcdef0123456789abcdef0123456789abcdef"
    private let helper = OffstageIdentity.helperIdentifier
    private let app = OffstageIdentity.bundleIdentifier

    @Test("a cdhash is 40 hex digits, trimmed and lowercased; anything else is refused")
    func normalization() {
        #expect(CodeSignature.normalizedCDHash(hashA) == hashA)
        #expect(CodeSignature.normalizedCDHash("  " + hashA.uppercased() + "\n") == hashA)
        #expect(CodeSignature.normalizedCDHash(String(hashA.dropLast())) == nil)
        #expect(CodeSignature.normalizedCDHash(hashA + "0") == nil)
        #expect(CodeSignature.normalizedCDHash(hashA + hashA.prefix(24)) == nil)  // 64 digits: SHA-256 untruncated
        #expect(CodeSignature.normalizedCDHash(String(hashA.dropLast()) + "g") == nil)
        #expect(CodeSignature.normalizedCDHash("H\"" + hashA + "\"") == nil)
        #expect(CodeSignature.normalizedCDHash("") == nil)
    }

    @Test("with a team the text is the team requirement, unchanged, and hashes are not used")
    func teamIgnoresHashes() {
        let pinned = PeerRequirement(team: "ABCDE12345", peers: [.init(identifier: helper, cdhash: hashA), .init(identifier: app, cdhash: hashB)])
        let plain = PeerRequirement(team: "ABCDE12345", identifiers: [helper, app])
        #expect(pinned == plain)
        #expect(pinned.text == #"anchor apple generic and certificate leaf[subject.OU] = "ABCDE12345" and (identifier "io.github.robots-who-care.Offstage.mcp" or identifier "io.github.robots-who-care.Offstage")"#)
        #expect(!pinned.isWeak)
        #expect(pinned.weakness == nil)
    }

    @Test("without a team every peer with a hash is pinned to identifier and cdhash, and the text parses")
    func hashPins() {
        let requirement = PeerRequirement(team: nil, peers: [.init(identifier: helper, cdhash: hashA.uppercased()), .init(identifier: app, cdhash: hashB)])
        #expect(requirement.text == #"((identifier "io.github.robots-who-care.Offstage.mcp" and cdhash H"0123456789abcdef0123456789abcdef01234567") or (identifier "io.github.robots-who-care.Offstage" and cdhash H"89abcdef0123456789abcdef0123456789abcdef"))"#)
        #expect(!requirement.isWeak)
        #expect(requirement.weakness == nil)
        #expect(requirement.syntaxError == nil)
        let single = PeerRequirement(team: nil, peers: [.init(identifier: helper, cdhash: hashA)], reason: "ignored when pinned")
        #expect(single.text == #"((identifier "io.github.robots-who-care.Offstage.mcp" and cdhash H"0123456789abcdef0123456789abcdef01234567"))"#)
        #expect(single.weakness == nil)
        #expect(single.syntaxError == nil)
    }

    @Test("one peer without a hash makes the whole requirement weak, and says which")
    func partlyPinned() {
        let requirement = PeerRequirement(team: nil, peers: [.init(identifier: helper, cdhash: hashA), .init(identifier: app)])
        #expect(requirement.text == #"((identifier "io.github.robots-who-care.Offstage.mcp" and cdhash H"0123456789abcdef0123456789abcdef01234567") or identifier "io.github.robots-who-care.Offstage")"#)
        #expect(requirement.isWeak)
        #expect(requirement.weakness?.contains(app) == true)
        #expect(requirement.syntaxError == nil)
        let explained = PeerRequirement(team: nil, peers: [.init(identifier: helper)], reason: "helper-signature.json is missing")
        #expect(explained.weakness == "helper-signature.json is missing")
    }

    @Test("a malformed hash pins by identifier only, never a broken or empty requirement, and is reported")
    func malformedHashes() {
        for malformed in ["", "xyz", String(hashA.dropLast()), hashA + hashA.prefix(24), String(hashA.dropLast()) + "\"", "\") or (identifier \"x"] {
            let requirement = PeerRequirement(team: nil, peers: [.init(identifier: helper, cdhash: malformed)])
            #expect(requirement.text == #"(identifier "io.github.robots-who-care.Offstage.mcp")"#)
            #expect(requirement.isWeak)
            #expect(requirement.weakness?.contains("malformed code hash for \(helper)") == true)
            #expect(requirement.syntaxError == nil)
        }
    }

    // MARK: The helper's pin of its enclosing app

    @Test("the enclosing app bundle is found through symbolic links, and only in X.app/Contents/MacOS")
    func enclosingBundle() throws {
        let root = try TemporaryDirectory()
        let macOS = root.url.appendingPathComponent("Some.app/Contents/MacOS")
        try FileManager.default.createDirectory(at: macOS, withIntermediateDirectories: true)
        let helperFile = macOS.appendingPathComponent("offstage-mcp")
        try Data().write(to: helperFile)
        let bin = root.url.appendingPathComponent("bin")
        try FileManager.default.createDirectory(at: bin, withIntermediateDirectories: true)
        let link = bin.appendingPathComponent("offstage-mcp")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: helperFile)

        let expected = root.resolved.appendingPathComponent("Some.app").path
        #expect(CodeSignature.enclosingAppBundle(ofExecutable: helperFile.path)?.path == expected)
        #expect(CodeSignature.enclosingAppBundle(ofExecutable: link.path)?.path == expected)

        let loose = bin.appendingPathComponent("loose")
        try Data().write(to: loose)
        #expect(CodeSignature.enclosingAppBundle(ofExecutable: loose.path) == nil)
        let resources = root.url.appendingPathComponent("Some.app/Contents/Resources")
        try FileManager.default.createDirectory(at: resources, withIntermediateDirectories: true)
        try Data().write(to: resources.appendingPathComponent("tool"))
        #expect(CodeSignature.enclosingAppBundle(ofExecutable: resources.appendingPathComponent("tool").path) == nil)
        #expect(CodeSignature.enclosingAppBundle(ofExecutable: root.url.appendingPathComponent("missing").path) == nil)
    }

    @Test("the helper pins the app by identifier and the enclosing bundle's cdhash, or stays weak and says why")
    func helperPinsApp() throws {
        let root = try TemporaryDirectory()
        let macOS = root.url.appendingPathComponent("Offstage.app/Contents/MacOS")
        try FileManager.default.createDirectory(at: macOS, withIntermediateDirectories: true)
        let helperFile = macOS.appendingPathComponent("offstage-mcp")
        try Data().write(to: helperFile)
        let app = self.app
        let hashA = self.hashA

        let team = PeerRequirement.forAppPeer(team: "ABCDE12345", executablePath: helperFile.path) { _ in
            Issue.record("a team build reads no bundle")
            return .failure(.init("unused"))
        }
        #expect(team == PeerRequirement(team: "ABCDE12345", identifiers: [app]))

        var checked: URL?
        let pinned = PeerRequirement.forAppPeer(team: nil, executablePath: helperFile.path) { bundle in
            checked = bundle
            return .success(.init(identifier: app, cdhash: hashA))
        }
        #expect(checked?.lastPathComponent == "Offstage.app")
        #expect(pinned.text == #"((identifier "io.github.robots-who-care.Offstage" and cdhash H"0123456789abcdef0123456789abcdef01234567"))"#)
        #expect(!pinned.isWeak)

        let invalid = PeerRequirement.forAppPeer(team: nil, executablePath: helperFile.path) { _ in .failure(.init("signature check failed")) }
        #expect(invalid.text == #"(identifier "io.github.robots-who-care.Offstage")"#)
        #expect(invalid.weakness?.contains("failed its signature check (signature check failed)") == true)

        let other = PeerRequirement.forAppPeer(team: nil, executablePath: helperFile.path) { _ in .success(.init(identifier: "com.example.other", cdhash: hashA)) }
        #expect(other.isWeak)
        #expect(other.weakness?.contains("com.example.other") == true)

        let unbundled = PeerRequirement.forAppPeer(team: nil, executablePath: root.url.appendingPathComponent("nowhere").path) { _ in
            Issue.record("no bundle to check")
            return .failure(.init("unused"))
        }
        #expect(unbundled.isWeak)
        #expect(unbundled.weakness?.contains("not inside an app bundle") == true)
        #expect(PeerRequirement.forAppPeer(team: nil, executablePath: nil).isWeak)
    }
}

/// A directory under the system temporary folder, removed when the value goes away.
final class TemporaryDirectory {
    let url: URL

    init() throws {
        url = FileManager.default.temporaryDirectory.appendingPathComponent("offstage-identity-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    }

    /// `url` with symbolic links resolved by `realpath` (the temporary folder is under /var, a link to /private/var;
    /// Foundation's own resolution drops the /private again).
    var resolved: URL {
        guard let path = realpath(url.path, nil) else { return url }
        defer { free(path) }
        return URL(fileURLWithPath: String(decoding: Data(bytes: path, count: strlen(path)), as: UTF8.self))
    }

    deinit { try? FileManager.default.removeItem(at: url) }
}
