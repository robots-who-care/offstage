import Foundation
import MCPTools
import OffstageEngine
import RelayWire
import Synchronization
import Testing
@testable import MCPHost

/// The seams the Settings window feeds (ofs-ml8.19): the keep time is read at each detach and the profile policy on each
/// call, so a change applies without a restart; the profile map is listed and rewritten for the Profiles pane.

/// A setting the test changes while the registry runs, as the Settings window changes the stored one.
private final class Changeable<Value: Sendable>: Sendable {
    private let value: Mutex<Value>
    init(_ initial: Value) { value = Mutex(initial) }
    var current: Value { value.withLock { $0 } }
    func set(_ new: Value) { value.withLock { $0 = new } }
}

@Suite("Settings seams: the keep time and the profile policy apply without a restart (ofs-ml8.19)")
struct SettingsSeamTests {
    @Test("the keep time in force at each detach sets that session's keep; sessions already detached keep theirs")
    func keepTimeAtNextDetach() {
        let clock = TestClock()
        let keep = Changeable<TimeInterval>(3_600)
        let ledger = AttachmentLedger(detachedRetention: { keep.current }, now: { clock.now })
        let first = ledger.attach(.fake(session: "claude-first"))
        let second = ledger.attach(.fake(session: "claude-second", helperPID: 5001))
        let start = clock.now
        ledger.detach(connectionID: first.connectionID)
        #expect(ledger.record(for: "claude-first")?.keepUntil == start.addingTimeInterval(3_600))

        keep.set(259_200)
        clock.advance(by: 60)
        ledger.detach(connectionID: second.connectionID)
        #expect(ledger.record(for: "claude-second")?.keepUntil == start.addingTimeInterval(60 + 259_200), "the new time, at the next detach")
        #expect(ledger.record(for: "claude-first")?.keepUntil == start.addingTimeInterval(3_600), "an earlier detach is not changed")

        // Reattaching and detaching again takes the time in force then, but never shortens a keep.
        let again = ledger.attach(.fake(session: "claude-first", reconnect: true))
        keep.set(3_600)
        clock.advance(by: 60)
        ledger.detach(connectionID: again.connectionID)
        #expect(ledger.record(for: "claude-first")?.keepUntil == start.addingTimeInterval(120 + 3_600))
    }

    @Test("the registry's public init passes the keep time through; the default is 24 hours")
    func publicInit() {
        let keep = Changeable<TimeInterval>(28_800)
        let registry = SessionRegistry(engine: RecordingEngine(), detachedRetention: { keep.current })
        #expect(registry.ledger.detachedRetention() == 28_800)
        keep.set(604_800)
        #expect(registry.ledger.detachedRetention() == 604_800)
        #expect(SessionRegistry(engine: RecordingEngine()).ledger.detachedRetention() == 86_400)
        #expect(SessionRegistry.defaultDetachedRetention == 86_400)
    }

    /// Evaluate switched by a value the test changes between calls.
    private struct Switchable: ProfilePolicyProviding {
        let allowed: Changeable<Bool>
        func policy(for profile: ResolvedProfile) -> ProfilePolicy {
            ProfilePolicy(allowsEvaluate: allowed.current, settingsPlace: "Offstage Settings, Profiles, \(profile.name)")
        }
    }

    @Test("a switch changed between two calls applies to the second: evaluate runs, is refused, then runs again")
    func policyAtNextCall() async throws {
        let allowed = Changeable(true)
        let engine = PageEngine()
        let ledger = AttachmentLedger()
        let registry = SessionRegistry(engine: engine, ledger: ledger, policies: Switchable(allowed: allowed))
        let attachment = ledger.attach(.fake(session: "claude-settings", profile: "work"))
        let caller = CallerIdentity(claudeSessionID: "claude-settings", projectDirectory: "/work", connectionID: attachment.connectionID)
        let address = URL(string: "https://a.test/settings")!
        await engine.serve(PageEngine.Page(url: address, title: "Settings", text: "hello"))
        _ = try await NavigateTool(engine: engine, tabs: registry)
            .run(ToolCall(tool: .navigate, arguments: ["url": .string(address.absoluteString)], caller: caller))
        let evaluate = { try await EvaluateTool(engine: engine, tabs: registry, policies: registry)
            .run(ToolCall(tool: .evaluate, arguments: ["script": "return 1"], caller: caller)) }

        await engine.answerEvaluate(with: .success(.number(1)))
        #expect(try await evaluate().isError == false)
        allowed.set(false)
        await #expect(throws: ProfilePolicyRefusal.evaluateOff(profile: "work", settingsPlace: "Offstage Settings, Profiles, work")) {
            _ = try await evaluate()
        }
        allowed.set(true)
        await engine.answerEvaluate(with: .success(.number(1)))
        #expect(try await evaluate().isError == false)
        #expect(await engine.evaluations.count == 2, "the refused call ran nothing")
    }

    @Test("the registry lists the profiles its sessions use, once per identity")
    func knownProfiles() {
        let ledger = AttachmentLedger()
        let registry = SessionRegistry(engine: RecordingEngine(), ledger: ledger)
        ledger.attach(.fake(session: "claude-a", profile: "work"))
        ledger.attach(.fake(session: "claude-b", helperPID: 5001, profile: "Work"))
        ledger.attach(.fake(session: "claude-c", project: "/work/site", helperPID: 5002))
        ledger.attach(.fake(session: "claude-d", helperPID: 5003, profile: "bad name!"))
        let identities = registry.knownProfiles().map(\.identity)
        #expect(identities.count == 2, "two sessions on work count once; a refused session has none")
        #expect(identities.contains(.named("work")))
        #expect(identities.contains { if case .folder = $0 { true } else { false } })
    }
}

@Suite("Profile map listing and editing for the Profiles pane (ofs-ml8.19)")
struct ProfileMapEditingTests {
    @Test("the listing gives every entry as written, ignored ones included, with the map's problems")
    func listing() throws {
        let tree = try TemporaryTree()
        let map = try tree.file("profiles.json", """
            {"version": 1, "folders": {"~/clients/acme": "acme", "relative/path": "x", "/srv/bad": 7}}
            """)
        let listing = try #require(ProfileSelector(mapFile: map, homeDirectory: "/private/var/empty/someone").mapListing())
        #expect(listing.state == .loaded)
        #expect(listing.entries == [
            .init(key: "/srv/bad", profile: nil), .init(key: "relative/path", profile: "x"), .init(key: "~/clients/acme", profile: "acme"),
        ])
        #expect(listing.problems.count == 2)
        #expect(listing.problems.contains { $0.contains("relative/path") })
        #expect(ProfileSelector().mapListing() == nil, "no map file, no listing")
    }

    @Test("no file is an empty map; a file that cannot be used is listed as such and never rewritten")
    func absentAndMalformed() throws {
        let tree = try TemporaryTree()
        let missing = URL(fileURLWithPath: tree.root + "/profiles.json")
        let selector = ProfileSelector(mapFile: missing)
        #expect(selector.mapListing() == ProfileMapListing(state: .absent, entries: [], problems: []))
        let created = try selector.mapFileData(replacingFoldersWith: [.init(key: "/work", profile: "work")])
        let object = try #require(try JSONSerialization.jsonObject(with: created) as? [String: Any])
        #expect(object["version"] as? Int == 1)
        #expect(object["folders"] as? [String: String] == ["/work": "work"])

        let broken = try tree.file("broken.json", "{\"version\": 2, \"folders\": {}}")
        let brokenSelector = ProfileSelector(mapFile: broken)
        guard case .malformed = try #require(brokenSelector.mapListing()).state else {
            Issue.record("a version 2 file must list as malformed")
            return
        }
        #expect(throws: ProfileMapEditError.self) { try brokenSelector.mapFileData(replacingFoldersWith: []) }
        #expect(throws: ProfileMapEditError.noMapFile) { try ProfileSelector().mapFileData(replacingFoldersWith: []) }
    }

    @Test("rewriting keeps the file's other keys and a value the person left alone; the selector then uses the new map")
    func rewriteKeepsTheRest() throws {
        let tree = try TemporaryTree()
        let project = try tree.folder("clients/acme")
        let map = try tree.file("profiles.json", """
            {"version": 1, "later": {"keep": true}, "folders": {"/srv/bad": 7, "/old": "old"}}
            """)
        let selector = ProfileSelector(mapFile: map)
        let data = try selector.mapFileData(replacingFoldersWith: [
            .init(key: "/srv/bad", profile: nil), .init(key: project, profile: "acme"),
        ])
        let object = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        #expect((object["later"] as? [String: Any])?["keep"] as? Bool == true)
        let folders = try #require(object["folders"] as? [String: Any])
        #expect(folders["/srv/bad"] as? Int == 7, "an untouched non-string value is kept")
        #expect(folders[project] as? String == "acme")
        #expect(folders["/old"] == nil, "a removed entry is gone")
        try data.write(to: map)
        let resolution = selector.resolve(ProfileRequest(flag: nil, environment: nil, projectDirectory: project, currentDirectory: "/"))
        #expect(resolution.profile?.name == "acme" && resolution.profile?.source == .map, "read again at the next attach")
    }
}
