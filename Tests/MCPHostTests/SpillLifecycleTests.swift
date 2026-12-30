import Foundation
import HostShell
import MCP
import MCPTools
import RelayWire
import Synchronization
import Testing
import ToolSpill
@testable import MCPHost

/// Answers every call with a page body over the spill limit, so the contract writes it to the caller's spill folder.
private struct OversizedRunner: ToolRunning {
    static let body = String(repeating: "page text, line after line\n", count: 400)
    func run(_ call: ToolCall) async throws -> ToolReply {
        .content("Read the page as text.", url: "https://example.com/", title: "Example", body: Self.body)
    }
}

/// A registry over a `RecordingEngine` with a manual clock, the real spill store and pruner in a scratch state folder of
/// the test's own, and a sentinel file beside `spill` that nothing may touch.
private struct SpillFixture {
    let engine = RecordingEngine()
    let clock = TestClock()
    let state: StateDirectory
    let registry: SessionRegistry
    let handler: ContractToolHandler
    let pruner: StateSpillPruner
    let sentinel: URL

    init() throws {
        let base = FileManager.default.temporaryDirectory.appending(path: "offstage-spill-lifecycle-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        state = StateDirectory(root: base.appending(path: "Offstage", directoryHint: .isDirectory))
        try state.prepare()
        sentinel = state.root.appending(path: "sentinel.txt")
        try Data("keep".utf8).write(to: sentinel)
        let clock = clock
        pruner = StateSpillPruner(state: state)
        registry = SessionRegistry(engine: engine, ledger: AttachmentLedger(now: { clock.now }), spill: pruner)
        handler = ContractToolHandler(
            runner: OversizedRunner(),
            contract: ResponseContract(redaction: RedactionSet(), spillStore: StateSpillStore(state: state)))
    }

    var spill: URL { state.root.appending(path: StateSpillStore.folderName) }

    func folder(_ key: String) -> URL { spill.appending(path: key) }

    @discardableResult
    func attach(_ id: String?, reconnect: Bool = false) -> CallerIdentity {
        let attachment = registry.ledger.attach(.fake(session: id, reconnect: reconnect))
        return CallerIdentity(claudeSessionID: id, projectDirectory: "/work/project", connectionID: attachment.connectionID)
    }

    func detach(_ caller: CallerIdentity) { registry.ledger.detach(connectionID: caller.connectionID) }

    /// Runs one call whose reply spills and returns the path the reply names.
    func spilledPath(for caller: CallerIdentity) async throws -> String {
        let result = try await handler.handle(ToolCall(tool: .read, arguments: [:], caller: caller))
        let text = result.content.compactMap { if case .text(let text, _, _) = $0 { text } else { nil } }.joined(separator: "\n")
        return try #require(text.split(separator: "\n").first { $0.hasPrefix("file: ") }.map { String($0.dropFirst(6)) })
    }

    func exists(_ path: String) -> Bool { FileManager.default.fileExists(atPath: path) }

    func expectSentinel(sourceLocation: SourceLocation = #_sourceLocation) {
        #expect(exists(sentinel.path), "the sentinel beside spill", sourceLocation: sourceLocation)
    }
}

@Suite("Spill folders over the session lifecycle")
struct SpillLifecycleTests {
    @Test("ending a session, as close does, deletes its spill folder and no other")
    func endDeletes() async throws {
        let fixture = try SpillFixture()
        let a = fixture.attach("claude-a")
        let b = fixture.attach("claude-b")
        _ = try await fixture.registry.engineSession(for: a)
        let pathA = try await fixture.spilledPath(for: a)
        let pathB = try await fixture.spilledPath(for: b)
        #expect(pathA.hasPrefix(fixture.folder("claude-a").path + "/"))

        await fixture.registry.end(claudeSessionID: "claude-a")

        #expect(!fixture.exists(pathA) && !fixture.exists(fixture.folder("claude-a").path))
        #expect(fixture.exists(pathB))
        #expect(await fixture.engine.unloaded.count == 1, "the browser is unloaded as before")
        fixture.expectSentinel()
    }

    @Test("a detached session keeps its folder and its reply's path still reads; a reattach keeps it too")
    func detachAndReattachKeep() async throws {
        let fixture = try SpillFixture()
        let first = fixture.attach("claude-a")
        let path = try await fixture.spilledPath(for: first)
        #expect(try String(contentsOfFile: path, encoding: .utf8) == OversizedRunner.body)

        fixture.detach(first)
        await fixture.registry.connectionEnded(first.connectionID)
        #expect(try String(contentsOfFile: path, encoding: .utf8) == OversizedRunner.body, "detached: the path still reads")

        let second = fixture.attach("claude-a", reconnect: true)
        #expect(try String(contentsOfFile: path, encoding: .utf8) == OversizedRunner.body, "reattached: the path still reads")
        let later = try await fixture.spilledPath(for: second)
        #expect(fixture.exists(path) && fixture.exists(later))
        #expect(URL(fileURLWithPath: later).deletingLastPathComponent() == URL(fileURLWithPath: path).deletingLastPathComponent())
        fixture.expectSentinel()
    }

    @Test("a detached session's folder goes when the session expires, not before")
    func expiryDeletes() async throws {
        let fixture = try SpillFixture()
        let caller = fixture.attach("claude-a")
        let path = try await fixture.spilledPath(for: caller)
        fixture.detach(caller)

        fixture.clock.advance(by: SessionRegistry.defaultDetachedRetention - 1)
        #expect(await fixture.registry.endExpiredSessions().isEmpty)
        #expect(fixture.exists(path))

        fixture.clock.advance(by: 2)
        #expect(await fixture.registry.endExpiredSessions() == ["claude-a"])
        #expect(!fixture.exists(fixture.folder("claude-a").path))
        fixture.expectSentinel()
    }

    @Test("the dev end-session hook deletes the folder")
    func endKnownSessionDeletes() async throws {
        let fixture = try SpillFixture()
        let caller = fixture.attach("claude-a")
        let path = try await fixture.spilledPath(for: caller)

        try await fixture.registry.endKnownSession("claude-a")

        #expect(!fixture.exists(path) && !fixture.exists(fixture.folder("claude-a").path))
        fixture.expectSentinel()
    }

    @Test("a connection without a session id loses its folder when it ends; a session's folder stays at its detach")
    func connectionFolder() async throws {
        let fixture = try SpillFixture()
        let anonymous = fixture.attach(nil)
        let session = fixture.attach("claude-a")
        let anonymousPath = try await fixture.spilledPath(for: anonymous)
        let sessionPath = try await fixture.spilledPath(for: session)
        #expect(anonymousPath.hasPrefix(fixture.folder("connection-\(anonymous.connectionID)").path + "/"))

        fixture.detach(anonymous)
        await fixture.registry.connectionEnded(anonymous.connectionID)
        fixture.detach(session)
        await fixture.registry.connectionEnded(session.connectionID)

        #expect(!fixture.exists(fixture.folder("connection-\(anonymous.connectionID)").path))
        #expect(fixture.exists(sessionPath))
        fixture.expectSentinel()
    }

    @Test("the active keys are every session record, attached or detached, and every live connection")
    func activeKeys() async throws {
        let fixture = try SpillFixture()
        let attached = fixture.attach("claude-a")
        let detached = fixture.attach("claude-b")
        let anonymous = fixture.attach(nil)
        fixture.detach(detached)
        #expect(fixture.registry.activeSpillKeys() == [
            "claude-a", "claude-b", "connection-\(attached.connectionID)", "connection-\(anonymous.connectionID)",
        ])
        await fixture.registry.end(claudeSessionID: "claude-b")
        fixture.detach(anonymous)
        #expect(fixture.registry.activeSpillKeys() == ["claude-a", "connection-\(attached.connectionID)"])
    }

    @Test("the launch age-out keeps the folders of attached and detached sessions and live connections, even empty")
    func ageOutKeepsActiveFolders() async throws {
        let fixture = try SpillFixture()
        let attached = fixture.attach("claude-a")
        let detached = fixture.attach("claude-b")
        let anonymous = fixture.attach(nil)
        fixture.detach(detached)
        let oldAttached = try await fixture.spilledPath(for: attached)
        let newAttached = try await fixture.spilledPath(for: attached)
        try FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(-8 * 86_400)], ofItemAtPath: oldAttached)
        let connectionKey = "connection-\(anonymous.connectionID)"
        for key in ["claude-b", connectionKey, "claude-gone"] {
            try FileManager.default.createDirectory(at: fixture.folder(key), withIntermediateDirectories: true)
        }

        let report = fixture.pruner.ageOut(activeKeys: { fixture.registry.activeSpillKeys() })

        #expect(report.removedFiles == 1 && report.removedFolders == 1 && report.keptFiles == 1)
        #expect(!fixture.exists(oldAttached) && fixture.exists(newAttached))
        #expect(fixture.exists(fixture.folder("claude-b").path) && fixture.exists(fixture.folder(connectionKey).path))
        #expect(!fixture.exists(fixture.folder("claude-gone").path))
        fixture.expectSentinel()
    }

    @Test("a registry without a pruner deletes nothing")
    func noPrunerNoDeletion() async throws {
        let fixture = try SpillFixture()
        let registry = SessionRegistry(engine: RecordingEngine(), ledger: AttachmentLedger())
        let attachment = registry.ledger.attach(.fake(session: "claude-a"))
        let path = try await fixture.spilledPath(for: CallerIdentity(
            claudeSessionID: "claude-a", projectDirectory: nil, connectionID: attachment.connectionID))
        await registry.end(claudeSessionID: "claude-a")
        #expect(fixture.exists(path))
    }
}

@Suite("Helper connection: the end of a connection")
struct ConnectionEndHookTests {
    @Test("a helper going away reports its connection's end after the ledger records the detach")
    func reportsConnectionEnd() async throws {
        let ended = Mutex<[(id: Int, liveAtCall: Int)]>([])
        let box = Mutex<AttachmentLedger?>(nil)
        let fixture = HostFixture(connectionEnded: { id in
            let live = box.withLock { $0?.snapshot().liveConnections ?? -1 }
            ended.withLock { $0.append((id, live)) }
        })
        box.withLock { $0 = fixture.ledger }
        let helper = fixture.connectHelper()
        #expect(await helper.sayHello(.fake(session: nil, helperPID: 1)) != nil)
        let connectionID = try #require(fixture.ledger.state.withLock { $0.liveConnections.first })

        helper.disconnect()
        #expect(await fixture.waitForLedger { _ in ended.withLock { !$0.isEmpty } })
        let calls = ended.withLock { $0 }
        #expect(calls.count == 1 && calls.first?.id == connectionID && calls.first?.liveAtCall == 0)
    }
}
