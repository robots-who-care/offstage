import Foundation
import OffstageIdentity
import Testing

/// The app's reader of `Contents/Resources/helper-signature.json`, driven through a fixture folder shaped like a
/// bundle and fake signature readers, so no real bundle is needed (ofs-7cz.17).
@Suite("App peer requirements")
struct AppPeerRequirementsTests {
    private static let helperHash = "18c4ab00d465da2a3a47c73958398f2d267613c9"
    private static let ownHash = "8ceaa7820bb4b1242ad5f007de30c066c4efca9a"
    private let helper = OffstageIdentity.helperIdentifier
    private let app = OffstageIdentity.bundleIdentifier

    /// A folder with `Contents/Resources/helper-signature.json` holding `record` (nothing written when nil).
    private func fixtureBundle(_ record: String?) throws -> TemporaryDirectory {
        let root = try TemporaryDirectory()
        let resources = root.url.appendingPathComponent("Contents/Resources")
        try FileManager.default.createDirectory(at: resources, withIntermediateDirectories: true)
        if let record { try Data(record.utf8).write(to: resources.appendingPathComponent("helper-signature.json")) }
        return root
    }

    private func record(identifier: String = OffstageIdentity.helperIdentifier, cdhash: String = AppPeerRequirementsTests.helperHash) -> String {
        #"{"identifier": "\#(identifier)", "cdhash": "\#(cdhash)", "team": null, "signing": "adhoc", "buildNumber": "7"}"#
    }

    private func sources(
        bundle: URL?, team: String? = nil, ownHash: String = AppPeerRequirementsTests.ownHash,
        helperIdentity: Result<CodeSignature.Identity, CodeSignature.Failure> = .success(
            .init(identifier: OffstageIdentity.helperIdentifier, cdhash: AppPeerRequirementsTests.helperHash))
    ) -> AppPeerRequirements.Sources {
        AppPeerRequirements.Sources(
            team: team, bundleURL: bundle,
            ownIdentity: { .success(.init(identifier: OffstageIdentity.bundleIdentifier, cdhash: ownHash)) },
            codeIdentity: { url in
                #expect(url.path.hasSuffix("Contents/MacOS/offstage-mcp"))
                return helperIdentity
            })
    }

    @Test("a good record matching the bundled helper pins the helper and the app's own client by hash")
    func goodRecord() throws {
        let bundle = try fixtureBundle(record(cdhash: Self.helperHash.uppercased()))
        let requirements = AppPeerRequirements.make(from: sources(bundle: bundle.url))
        #expect(requirements.problems.isEmpty)
        #expect(requirements.peer.text == #"((identifier "io.github.robots-who-care.Offstage.mcp" and cdhash H"18c4ab00d465da2a3a47c73958398f2d267613c9") or (identifier "io.github.robots-who-care.Offstage" and cdhash H"8ceaa7820bb4b1242ad5f007de30c066c4efca9a"))"#)
        #expect(requirements.fullAccess.text == #"((identifier "io.github.robots-who-care.Offstage.mcp" and cdhash H"18c4ab00d465da2a3a47c73958398f2d267613c9"))"#)
        #expect(!requirements.peer.isWeak)
        #expect(!requirements.fullAccess.isWeak)
        #expect(requirements.peer.syntaxError == nil)
        #expect(requirements.fullAccess.syntaxError == nil)
        // The app's own clause alone: ping and the hand-over of a person's launch (ofs-y16).
        #expect(requirements.ownApp.text == #"((identifier "io.github.robots-who-care.Offstage" and cdhash H"8ceaa7820bb4b1242ad5f007de30c066c4efca9a"))"#)
        #expect(!requirements.ownApp.isWeak)
        #expect(requirements.ownApp.syntaxError == nil)
    }

    @Test("a missing record falls back to the helper's identifier, keeps the app's own pin, and says why")
    func missingRecord() throws {
        let bundle = try fixtureBundle(nil)
        let requirements = AppPeerRequirements.make(from: sources(bundle: bundle.url))
        #expect(requirements.problems == ["helper not pinned: helper-signature.json is missing from the bundle"])
        #expect(requirements.fullAccess.text == #"(identifier "io.github.robots-who-care.Offstage.mcp")"#)
        #expect(requirements.fullAccess.isWeak)
        #expect(requirements.fullAccess.weakness?.contains("missing") == true)
        #expect(requirements.peer.text.contains(#"(identifier "io.github.robots-who-care.Offstage" and cdhash H"8ceaa7820bb4b1242ad5f007de30c066c4efca9a")"#))
        #expect(requirements.peer.isWeak)
        #expect(requirements.peer.syntaxError == nil)
        #expect(!requirements.ownApp.isWeak, "the helper's missing record does not weaken the app's own pin")
    }

    @Test("records that are not JSON, lack a field, carry a malformed hash or name another identifier are refused")
    func malformedRecords() throws {
        let cases: [(String, String)] = [
            ("{not json", "not JSON"),
            (#"{"identifier": "io.github.robots-who-care.Offstage.mcp"}"#, "not JSON"),
            (#"{"identifier": "io.github.robots-who-care.Offstage.mcp", "cdhash": 12}"#, "not JSON"),
            (record(cdhash: "not-a-hash"), "malformed cdhash"),
            (record(cdhash: Self.helperHash + "00"), "malformed cdhash"),
            (record(cdhash: ""), "malformed cdhash"),
            (record(identifier: "com.example.helper"), "names com.example.helper"),
        ]
        for (text, expected) in cases {
            let bundle = try fixtureBundle(text)
            let requirements = AppPeerRequirements.make(from: sources(bundle: bundle.url))
            #expect(requirements.problems.count == 1, "\(text)")
            #expect(requirements.problems.first?.contains(expected) == true, "\(text): \(requirements.problems)")
            #expect(requirements.fullAccess.text == #"(identifier "io.github.robots-who-care.Offstage.mcp")"#)
            #expect(requirements.fullAccess.isWeak)
            #expect(requirements.peer.syntaxError == nil)
        }
    }

    @Test("a record that does not match the bundled helper binary is refused, as is a helper that cannot be read")
    func mismatchedHelper() throws {
        let bundle = try fixtureBundle(record())
        let otherHash = "ffffffffffffffffffffffffffffffffffffffff"
        let mismatched = AppPeerRequirements.make(from: sources(
            bundle: bundle.url, helperIdentity: .success(.init(identifier: helper, cdhash: otherHash))))
        #expect(mismatched.problems.first?.contains("has cdhash \(otherHash), helper-signature.json records \(Self.helperHash)") == true)
        #expect(mismatched.fullAccess.text == #"(identifier "io.github.robots-who-care.Offstage.mcp")"#)

        let renamed = AppPeerRequirements.make(from: sources(
            bundle: bundle.url, helperIdentity: .success(.init(identifier: "com.example.helper", cdhash: Self.helperHash))))
        #expect(renamed.problems.first?.contains("signed as com.example.helper") == true)
        #expect(renamed.fullAccess.isWeak)

        let unreadable = AppPeerRequirements.make(from: sources(bundle: bundle.url, helperIdentity: .failure(.init("signature check failed"))))
        #expect(unreadable.problems.first?.contains("cannot be checked: signature check failed") == true)
        #expect(unreadable.fullAccess.isWeak)
    }

    @Test("the app's own signature unreadable or under another identifier leaves only its own client unpinned")
    func ownIdentityProblems() throws {
        let bundle = try fixtureBundle(record())
        for own in [Result<CodeSignature.Identity, CodeSignature.Failure>.failure(.init("cannot read the signature")),
                    .success(.init(identifier: "com.example.app", cdhash: Self.ownHash))] {
            let requirements = AppPeerRequirements.make(from: AppPeerRequirements.Sources(
                team: nil, bundleURL: bundle.url, ownIdentity: { own },
                codeIdentity: { _ in .success(.init(identifier: OffstageIdentity.helperIdentifier, cdhash: Self.helperHash)) }))
            #expect(requirements.problems.count == 1)
            #expect(requirements.problems.first?.hasPrefix("own client not pinned") == true)
            #expect(!requirements.fullAccess.isWeak)
            #expect(requirements.peer.isWeak)
            #expect(requirements.peer.text.hasSuffix(#" or identifier "io.github.robots-who-care.Offstage")"#))
        }
    }

    @Test("a build with a team keeps today's team requirements and reads no file")
    func teamBuild() throws {
        let requirements = AppPeerRequirements.make(from: AppPeerRequirements.Sources(
            team: "ABCDE12345", bundleURL: URL(fileURLWithPath: "/nonexistent/Offstage.app"),
            ownIdentity: { Issue.record("a team build reads no hash"); return .failure(.init("unused")) },
            codeIdentity: { _ in Issue.record("a team build reads no helper"); return .failure(.init("unused")) }))
        #expect(requirements.peer == PeerRequirement(team: "ABCDE12345", identifiers: [helper, app]))
        #expect(requirements.fullAccess == PeerRequirement(team: "ABCDE12345", identifiers: [helper]))
        #expect(requirements.ownApp == PeerRequirement(team: "ABCDE12345", identifiers: [app]))
        #expect(requirements.problems.isEmpty)
    }

    @Test("a process not running from an app bundle stays weak, as before, with no problem to report")
    func unbundled() {
        let requirements = AppPeerRequirements.make(from: AppPeerRequirements.Sources(
            team: nil, bundleURL: nil,
            ownIdentity: { Issue.record("unbundled runs pin nothing"); return .failure(.init("unused")) },
            codeIdentity: { _ in Issue.record("unbundled runs pin nothing"); return .failure(.init("unused")) }))
        #expect(requirements.peer.text == #"(identifier "io.github.robots-who-care.Offstage.mcp" or identifier "io.github.robots-who-care.Offstage")"#)
        #expect(requirements.fullAccess.text == #"(identifier "io.github.robots-who-care.Offstage.mcp")"#)
        #expect(requirements.peer.isWeak)
        #expect(requirements.peer.weakness?.contains("not running from an app bundle") == true)
        #expect(requirements.ownApp.text == #"(identifier "io.github.robots-who-care.Offstage")"#)
        #expect(requirements.ownApp.isWeak)
        #expect(requirements.problems.isEmpty)
    }

    @Test("the real sources treat a process outside an .app (the test runner) as unbundled")
    func testRunnerIsUnbundled() {
        #expect(AppPeerRequirements.Sources.runningApp().bundleURL == nil)
    }
}
