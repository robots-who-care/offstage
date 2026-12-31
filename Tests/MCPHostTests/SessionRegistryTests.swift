import Foundation
import MCPTools
import OffstageEngine
import RelayWire
import Synchronization
import Testing
@testable import MCPHost

/// A clock a test moves by hand.
final class TestClock: Sendable {
    private let moment = Mutex(Date(timeIntervalSince1970: 1_800_000_000))
    var now: Date { moment.withLock { $0 } }
    func advance(by seconds: TimeInterval) { moment.withLock { $0 = $0.addingTimeInterval(seconds) } }
}

/// A registry over a `RecordingEngine`, with a manual clock, and a way to play a helper.
struct RegistryFixture {
    let engine = RecordingEngine()
    let clock = TestClock()
    let registry: SessionRegistry

    init() {
        let clock = clock
        registry = SessionRegistry(engine: engine, ledger: AttachmentLedger(now: { clock.now }))
    }

    /// Plays one helper's hello; returns the caller identity the tool calls would carry.
    @discardableResult
    func attach(_ id: String?, reconnect: Bool = false) -> CallerIdentity {
        let attachment = registry.ledger.attach(.fake(session: id, reconnect: reconnect))
        return CallerIdentity(claudeSessionID: id, projectDirectory: "/work/project", connectionID: attachment.connectionID)
    }

    func detach(_ caller: CallerIdentity) { registry.ledger.detach(connectionID: caller.connectionID) }

    func record(_ id: String) -> AttachmentLedger.SessionRecord? { registry.ledger.record(for: id) }

    /// Polls until `condition` holds; events reach the ledger on a task of their own.
    func eventually(_ condition: () -> Bool) async -> Bool {
        for _ in 0..<200 {
            if condition() { return true }
            try? await Task.sleep(for: .milliseconds(10))
        }
        return condition()
    }
}

@Suite("Session registry: attach, detach, reattach")
struct SessionRegistryAttachTests {
    @Test("the same id gets the same session and the same tab ids after a detach")
    func sameIDSameSession() async throws {
        let fixture = RegistryFixture()
        let first = fixture.attach("claude-a")
        let session = try await fixture.registry.engineSession(for: first)
        let tab = try await fixture.registry.openTab(for: first)
        fixture.detach(first)

        let second = fixture.attach("claude-a")
        #expect(try await fixture.registry.engineSession(for: second) == session)
        #expect(fixture.record("claude-a")?.tabs.map(\.tab) == [tab])
        #expect(try await fixture.registry.openTab(for: second) != tab)
        #expect(fixture.record("claude-a")?.attachCount == 2)
        #expect(await fixture.engine.createdOptions.count == 1)
    }

    @Test("a new id gets a fresh session with its own tabs")
    func newIDNewSession() async throws {
        let fixture = RegistryFixture()
        let a = fixture.attach("claude-a")
        let b = fixture.attach("claude-b")
        let sessionA = try await fixture.registry.engineSession(for: a)
        let sessionB = try await fixture.registry.engineSession(for: b)
        let tabA = try await fixture.registry.openTab(for: a)

        #expect(sessionA != sessionB)
        #expect(fixture.record("claude-b")?.tabs.isEmpty == true)
        #expect(fixture.record("claude-a")?.tabs.map(\.tab) == [tabA])
    }

    @Test("callers racing the first call create one engine session")
    func concurrentFirstCalls() async throws {
        let fixture = RegistryFixture()
        await fixture.engine.setCreationDelay(.milliseconds(50))
        let caller = fixture.attach("claude-a")
        let sessions = try await withThrowingTaskGroup(of: SessionID.self) { group in
            for _ in 0..<5 { group.addTask { try await fixture.registry.engineSession(for: caller) } }
            return try await group.reduce(into: Set<SessionID>()) { $0.insert($1) }
        }
        #expect(sessions.count == 1)
        #expect(await fixture.engine.createdOptions.count == 1)
    }

    @Test("an engine session leads back to the Claude session that owns it; an unknown one to none (ofs-0y0.19)")
    func claudeSessionOfEngineSession() async throws {
        let fixture = RegistryFixture()
        let a = fixture.attach("claude-a")
        let b = fixture.attach("claude-b")
        let sessionA = try await fixture.registry.engineSession(for: a)
        let sessionB = try await fixture.registry.engineSession(for: b)
        #expect(fixture.registry.claudeSession(ofEngineSession: sessionA) == "claude-a")
        #expect(fixture.registry.claudeSession(ofEngineSession: sessionB) == "claude-b")
        #expect(fixture.registry.claudeSession(ofEngineSession: SessionID("no-such-session")) == nil)
    }

    @Test("no engine session exists until a call needs one")
    func lazyCreation() async {
        let fixture = RegistryFixture()
        fixture.attach("claude-a")
        #expect(fixture.record("claude-a")?.engineSessionID == nil)
        #expect(await fixture.engine.createdOptions.isEmpty)
    }

    @Test("a caller with no session id, or one that never attached, is refused clearly")
    func refusals() async {
        let fixture = RegistryFixture()
        let anonymous = fixture.attach(nil)
        await #expect(throws: SessionRegistryError.anonymousCaller) { try await fixture.registry.openTab(for: anonymous) }
        let stranger = CallerIdentity(claudeSessionID: "ghost", projectDirectory: nil, connectionID: 99)
        await #expect(throws: SessionRegistryError.unknownSession("ghost")) {
            try await fixture.registry.engineSession(for: stranger)
        }
    }
}

@Suite("Session registry: profile and storage")
struct SessionRegistryProfileTests {
    @Test("with no flag, variable or map the profile is the project folder's own, and the store is non-persistent")
    func defaults() async throws {
        let fixture = RegistryFixture()
        let caller = fixture.attach("claude-a")
        let folderProfile = try #require(CanonicalFolder.canonical("/work/project")).folderProfileName
        #expect(fixture.record("claude-a")?.profile == folderProfile, "chosen at attach, before any browser")
        _ = try await fixture.registry.engineSession(for: caller)

        let record = fixture.record("claude-a")
        #expect(record?.profile == folderProfile && folderProfile.hasPrefix("project~"))
        #expect(record?.isPersistent == false)
        #expect(await fixture.engine.createdOptions == [SessionOptions(storage: .ephemeral)])
    }
}

@Suite("Session registry: tab changes")
struct SessionRegistryTabTests {
    @Test("URLs, redirects and titles are recorded when the engine reports them; closed tabs vanish")
    func recordsChanges() async throws {
        let fixture = RegistryFixture()
        let caller = fixture.attach("claude-a")
        let session = try await fixture.registry.engineSession(for: caller)
        let tab = try await fixture.registry.openTab(for: caller)
        let start = URL(string: "https://example.com/a")!
        let landing = URL(string: "https://example.com/b")!

        await fixture.engine.emit(.navigationCommitted(tab, url: start), in: session)
        await fixture.engine.emit(.redirected(tab, from: start, to: landing), in: session)
        await fixture.engine.emit(.titleChanged(tab, title: "Landing"), in: session)
        #expect(await fixture.eventually { fixture.record("claude-a")?.tabs.first?.title == "Landing" })
        #expect(fixture.record("claude-a")?.tabs.first?.url == landing)

        await fixture.engine.emit(.tabClosed(tab), in: session)
        #expect(await fixture.eventually { fixture.record("claude-a")?.tabs.isEmpty == true })
    }

    @Test("closing a tab through the registry closes it in the engine and forgets it")
    func closeTab() async throws {
        let fixture = RegistryFixture()
        let caller = fixture.attach("claude-a")
        let session = try await fixture.registry.engineSession(for: caller)
        let tab = try await fixture.registry.openTab(for: caller)
        try await fixture.registry.closeTab(tab, for: caller)

        #expect(fixture.record("claude-a")?.tabs.isEmpty == true)
        #expect(try await fixture.engine.tabs(in: session).isEmpty)
    }
}

@Suite("Session registry: detached retention")
struct SessionRegistryRetentionTests {
    private let day: TimeInterval = 24 * 60 * 60

    @Test("a detach records detachedAt and keeps the session 24 hours")
    func defaultRetention() async throws {
        let fixture = RegistryFixture()
        let caller = fixture.attach("claude-a")
        let detachedAt = fixture.clock.now
        fixture.detach(caller)

        #expect(fixture.record("claude-a")?.lastDetachedAt == detachedAt)
        #expect(fixture.record("claude-a")?.keepUntil == detachedAt.addingTimeInterval(day))
    }

    @Test("the sweep ends only detached sessions past keep-until, unloading their engine session")
    func sweep() async throws {
        let fixture = RegistryFixture()
        let old = fixture.attach("old")
        let live = fixture.attach("live")
        let oldSession = try await fixture.registry.engineSession(for: old)
        _ = try await fixture.registry.engineSession(for: live)
        fixture.detach(old)

        fixture.clock.advance(by: day - 1)
        #expect(await fixture.registry.endExpiredSessions().isEmpty)
        fixture.clock.advance(by: 2)
        #expect(await fixture.registry.endExpiredSessions() == ["old"])

        #expect(fixture.record("old") == nil)
        #expect(fixture.record("live")?.state == .attached)
        #expect(await fixture.engine.unloaded == [oldSession])
    }

    @Test("an extension holds the session longer and a later detach never shortens it")
    func extendedKeep() async throws {
        let fixture = RegistryFixture()
        let caller = fixture.attach("claude-a")
        let extended = fixture.clock.now.addingTimeInterval(3 * day)
        #expect(try await fixture.registry.extendKeep(until: extended, for: caller) == extended)
        #expect(try await fixture.registry.extendKeep(until: fixture.clock.now, for: caller) == extended)
        fixture.detach(caller)
        #expect(fixture.record("claude-a")?.keepUntil == extended)

        fixture.clock.advance(by: 2 * day)
        #expect(await fixture.registry.endExpiredSessions().isEmpty)
        fixture.clock.advance(by: 2 * day)
        #expect(await fixture.registry.endExpiredSessions() == ["claude-a"])
    }

    @Test("after a session ends, the same id starts fresh")
    func freshAfterEnd() async throws {
        let fixture = RegistryFixture()
        let first = fixture.attach("claude-a")
        let oldSession = try await fixture.registry.engineSession(for: first)
        await fixture.registry.end(claudeSessionID: "claude-a")

        let second = fixture.attach("claude-a")
        let newSession = try await fixture.registry.engineSession(for: second)
        #expect(newSession != oldSession)
        #expect(fixture.record("claude-a")?.attachCount == 1)
    }
}

@Suite("Session registry: one snapshot, no files")
struct SessionRegistrySnapshotTests {
    @Test("the snapshot carries profile, tabs and keep-until, and encodes as JSON for status")
    func snapshot() async throws {
        let fixture = RegistryFixture()
        let caller = fixture.attach("claude-a")
        let tab = try await fixture.registry.openTab(for: caller)
        fixture.detach(caller)

        let snapshot = fixture.registry.snapshot()
        let record = try #require(snapshot.sessions.first)
        #expect(record.tabs.map(\.tab) == [tab])
        #expect(record.state == .detached)
        let status = HostStatus(appPID: 1, liveConnections: snapshot.liveConnections, refusals: 0, sessions: snapshot.sessions)
        let decoded = try JSONDecoder.iso8601.decode(HostStatus.self, from: Data(status.jsonString().utf8))
        #expect(decoded == status)
    }

    @Test("the registry sources use no file API, so nothing is written anywhere")
    func writesNothing() throws {
        let directory = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent().appending(path: "Sources/MCPHost")
        let sources = ["SessionRegistry", "SessionRecord", "SessionProfile", "AttachmentLedger", "AttachmentLedger+Registry"]
        let forbidden = ["FileManager", "FileHandle", "fileURLWithPath", ".write(to", "UserDefaults", "fopen", "NSTemporaryDirectory"]
        for name in sources {
            let text = try String(contentsOf: directory.appending(path: "\(name).swift"), encoding: .utf8)
            for token in forbidden { #expect(!text.contains(token), "\(name).swift uses \(token)") }
        }
    }
}
