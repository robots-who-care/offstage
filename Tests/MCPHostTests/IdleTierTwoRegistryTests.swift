import Foundation
import MCPTools
import OffstageEngine
import RelayWire
import Synchronization
import Testing
@testable import MCPHost

/// Idle tier 2, the loaded-session cap, the restore and the session records (ofs-3jg.8, ofs-3jg.11) in the registry, over a
/// `RecordingEngine` with a hand-moved clock and a hand-fired wake: no test waits for a tier in real time. The records go to
/// a scratch folder of the test's own, deleted at the end.
@Suite("Idle tier 2 in the registry (ofs-3jg.8, ofs-3jg.11)")
struct IdleTierTwoRegistryTests {
    private final class Wake: IdleWakeScheduling {
        private let wake = Mutex<(@Sendable () -> Void)?>(nil)

        func arm(at date: Date?, _ wake: @escaping @Sendable () -> Void) {
            self.wake.withLock { $0 = date == nil ? nil : wake }
        }

        func fire() {
            let wake = wake.withLock { $0 }
            wake?()
        }
    }

    private final class Lines: Sendable {
        private let lines = Mutex<[String]>([])
        var all: [String] { lines.withLock { $0 } }
        func add(_ line: String) { lines.withLock { $0.append(line) } }
    }

    /// A scratch folder for the records file, removed by `stop`.
    private struct Scratch {
        let folder: URL
        var file: URL { folder.appending(path: SessionRecordsFile.fileName) }

        init() throws {
            folder = FileManager.default.temporaryDirectory.appending(path: "offstage-idle-tier-two-\(UUID().uuidString)")
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        }

        func records() -> SessionRecordsFile {
            let file = file
            return SessionRecordsFile(file: file) { data in try data.write(to: file, options: .atomic) }
        }

        /// The file as JSON, for the checks on what was written.
        func json() throws -> [String: Any] {
            try JSONSerialization.jsonObject(with: Data(contentsOf: file)) as? [String: Any] ?? [:]
        }

        func sessions() throws -> [[String: Any]] { try json()["sessions"] as? [[String: Any]] ?? [] }

        func remove() { try? FileManager.default.removeItem(at: folder) }
    }

    private struct Rig {
        let engine = RecordingEngine()
        let time = TestClock()
        let wake = Wake()
        let lines = Lines()
        let idle: SessionIdleClock
        let registry: SessionRegistry
        let scratch: Scratch

        init() throws {
            let time = time, lines = lines
            idle = SessionIdleClock(now: { time.now }, wake: wake, log: { lines.add($0) })
            registry = SessionRegistry(engine: engine, ledger: AttachmentLedger(now: { time.now }), idle: idle)
            registry.startIdleClock()
            scratch = try Scratch()
            registry.keepSessionRecords(in: scratch.records())
        }

        func attach(_ id: String) -> CallerIdentity {
            let attachment = registry.ledger.attach(.fake(session: id))
            return CallerIdentity(claudeSessionID: id, projectDirectory: "/work/project", connectionID: attachment.connectionID)
        }

        /// A call of the session begins and ends now, as the host's activity tells the clock.
        func call(_ id: String) {
            idle.callBegan(id)
            idle.callEnded(id)
        }

        /// A call of the session that runs `body`.
        func call(_ id: String, _ body: () async throws -> Void) async rethrows {
            idle.callBegan(id)
            defer { idle.callEnded(id) }
            try await body()
        }

        func advance(by seconds: TimeInterval) async {
            time.advance(by: seconds)
            wake.fire()
            await idle.tierActionsFinished()
        }

        func record(_ id: String) -> AttachmentLedger.SessionRecord? { registry.ledger.record(for: id) }

        func status(_ id: String) -> SessionIdleStatus? { registry.idleStatus(ofClaudeSession: id) }
    }

    @Test("at tier 2 the session's tabs are recorded and its views released; the session stays listed with the same tabs; status shows it unloaded with the pass")
    func tierTwoReleases() async throws {
        let rig = try Rig()
        defer { rig.scratch.remove() }
        let caller = rig.attach("claude-a")
        let (first, second) = try await (rig.registry.openTab(for: caller), rig.registry.openTab(for: caller))
        await rig.engine.markSecret(second)
        rig.call("claude-a")
        await rig.advance(by: 1799)
        #expect(await rig.engine.releases.isEmpty, "nothing before 30 min")
        await rig.advance(by: 1)
        let session = try #require(rig.record("claude-a")?.engineSessionID)
        #expect(await rig.engine.releases == [session])
        let record = try #require(rig.record("claude-a"))
        #expect(record.tabs.map(\.tab) == [first, second], "the ledger still lists every tab")
        #expect(record.currentTab == second)
        #expect(record.isIdleUnloaded && !record.hasLoadedPages)
        #expect(record.tabs.map(\.url) == [first, second].map { URL(string: "https://example.test/\($0.rawValue)") })
        let status = try #require(rig.status("claude-a"))
        #expect(status.unloaded == true)
        let last = try #require(status.lastTier2)
        #expect(last.cause == "idle" && last.idleSeconds == 1800 && last.released == [first.rawValue, second.rawValue] && last.kept.isEmpty)
        #expect(status.reached?.map(\.tier) == [1, 2])
        let line = try #require(rig.lines.all.first { $0.hasPrefix("idle: tier 2 after 1800 s") })
        #expect(line.contains("2 tab(s) recorded and released") && line.contains("0 kept loaded") && !line.contains("claude-a"), "\(line)")
        let unload = rig.registry.idleUnloadStatus()
        #expect(unload.loadedSessions == 0 && unload.unloadedSessions == 1 && unload.loadedSessionCap == 10 && unload.capSource == "standard")

        // The record on disk: tier 2, both tabs with address and title, the front tab, the history state only for the tab no
        // secret went into.
        let stored = try #require(try rig.scratch.sessions().first)
        #expect(try rig.scratch.json()["version"] as? Int == 1)
        #expect(stored["claude_session_id"] as? String == "claude-a" && stored["tier"] as? Int == 2)
        #expect(stored["front_tab"] as? String == second.rawValue && stored["named_by_agent"] as? Bool == false)
        #expect(stored["project_directory"] as? String == "/work/project")
        let tabs = stored["tabs"] as? [[String: Any]] ?? []
        #expect(tabs.map { $0["id"] as? String } == [first.rawValue, second.rawValue])
        #expect(tabs.first?["interaction_state"] as? String == Data("history-\(first.rawValue)".utf8).base64EncodedString())
        #expect(tabs.last?["interaction_state"] == nil, "a tab a secret went into keeps no history state on disk")
        #expect(tabs.last?["url"] as? String == "https://example.test/\(second.rawValue)")
        #expect(tabs.last?["title"] as? String == "Title \(second.rawValue)")
    }

    @Test("the next call restores the tabs first, with the same ids and the same current tab; its reply starts with the note once; the time goes into status and the log")
    func callRestores() async throws {
        let rig = try Rig()
        defer { rig.scratch.remove() }
        let caller = rig.attach("claude-a")
        let (first, second) = try await (rig.registry.openTab(for: caller), rig.registry.openTab(for: caller))
        _ = try await rig.registry.selectTab(first.rawValue, for: caller)
        rig.call("claude-a")
        await rig.advance(by: 1800)
        #expect(rig.record("claude-a")?.isIdleUnloaded == true)

        var target: TabTarget?
        try await rig.call("claude-a") { target = try await rig.registry.resolveTab(for: caller, requested: second.rawValue) }
        #expect(target?.tab == second)
        #expect(rig.record("claude-a")?.currentTab == first, "the current tab stays current")
        #expect(await rig.engine.restores == [[first, second]])
        let session = try #require(rig.record("claude-a")?.engineSessionID)
        #expect(try await rig.engine.tabs(in: session).map(\.tab) == [first, second])
        #expect(rig.record("claude-a")?.isIdleUnloaded == false)
        let leading = await rig.registry.takeLeadingNotices(for: caller)
        #expect(leading.count == 1)
        let note = try #require(leading.first)
        #expect(note.hasPrefix("Offstage had unloaded this session's pages after 30 min with no call to save memory, and reloaded its 2 tabs"), "\(note)")
        #expect(note.contains("same tab ids, same addresses, same logins, with back and forward history"))
        #expect(note.contains("script state, a single-page app's in-memory route, text typed into form fields"))
        #expect(await rig.registry.takeLeadingNotices(for: caller).isEmpty, "the note is said once")
        let status = try #require(rig.status("claude-a"))
        #expect(status.unloaded == nil)
        #expect(status.lastRestore?.tabs.map(\.outcome) == ["history", "history"])
        let times = try #require(rig.registry.idleUnloadStatus().restores)
        #expect(times.count == 1 && times.p50Milliseconds == times.lastMilliseconds && times.p95Milliseconds == times.lastMilliseconds)
        #expect(rig.lines.all.contains { $0.hasPrefix("idle: restore of browser ") && $0.contains("2 of 2 tab(s) reopened") && $0.contains("p95") },
                "\(rig.lines.all)")
        let stored = try #require(try rig.scratch.sessions().first)
        #expect(stored["tier"] as? Int == 0)
        #expect((stored["tabs"] as? [[String: Any]] ?? []).allSatisfy { $0["interaction_state"] == nil }, "a stale history state is dropped")

        // A second call runs as any other.
        try await rig.call("claude-a") { _ = try await rig.registry.resolveTab(for: caller, requested: first.rawValue) }
        #expect(await rig.engine.restores.count == 1)
    }

    @Test("tabs list on an unloaded session restores first; a tab whose page does not load says so in the note; the gate puts the note first")
    func listRestoresAndFailureNoted() async throws {
        let rig = try Rig()
        defer { rig.scratch.remove() }
        let caller = rig.attach("claude-a")
        let (first, second) = try await (rig.registry.openTab(for: caller), rig.registry.openTab(for: caller))
        await rig.engine.failRestore(of: second)
        rig.call("claude-a")
        await rig.advance(by: 1800)
        var entries: [TabEntry] = []
        try await rig.call("claude-a") { entries = try await rig.registry.listTabs(for: caller) }
        #expect(entries.map(\.id) == [first.rawValue, second.rawValue])
        #expect(await rig.engine.restores.count == 1)
        let note = try #require(await rig.registry.takeLeadingNotices(for: caller).first)
        #expect(note.contains("Tab \(second.rawValue) is open but its page did not load: its page did not load (a network or load error)."),
                "\(note)")

        // Through the call handler: the note is the first detail line, here right after the outcome (a tabs reply has no
        // pageChanged or input fact).
        rig.call("claude-a")
        await rig.advance(by: 1800)
        let handler = ContractToolHandler(runner: TabsListRunner(registry: rig.registry),
                                          contract: ResponseContract(redaction: RedactionSet()), gate: rig.registry)
        let result = try await handler.handle(ToolCall(tool: .tabs, arguments: [:], caller: caller))
        let text = result.content.compactMap { if case .text(let text, _, _) = $0 { text } else { nil } }.joined()
        let lines = text.split(separator: "\n").map(String.init)
        #expect(lines.count >= 2 && lines[0] == "listed" && lines[1].hasPrefix("Offstage had unloaded this session's pages"), "\(text)")
    }

    @Test("a tab the engine cannot release stays loaded with its reason; the session counts as loaded; the next call restores only the released ones")
    func keptTab() async throws {
        let rig = try Rig()
        defer { rig.scratch.remove() }
        let caller = rig.attach("claude-a")
        let (first, second) = try await (rig.registry.openTab(for: caller), rig.registry.openTab(for: caller))
        await rig.engine.keepAtRelease(first, because: "a confirm is held on the page")
        rig.call("claude-a")
        await rig.advance(by: 1800)
        let last = try #require(rig.status("claude-a")?.lastTier2)
        #expect(last.released == [second.rawValue] && last.kept.map(\.tab) == [first.rawValue])
        #expect(last.kept.first?.reason == "a confirm is held on the page")
        #expect(rig.record("claude-a")?.hasLoadedPages == true, "a kept tab keeps the session loaded")
        #expect(rig.lines.all.contains { $0.contains("tab \(first.rawValue) kept: a confirm is held on the page") })
        try await rig.call("claude-a") { _ = try await rig.registry.resolveTab(for: caller, requested: first.rawValue) }
        #expect(await rig.engine.restores == [[second]])
    }

    @Test("a call that begins while the release waits skips it: nothing is released and the log says so")
    func callDuringReleaseSkips() async throws {
        let rig = try Rig()
        defer { rig.scratch.remove() }
        let caller = rig.attach("claude-a")
        _ = try await rig.registry.openTab(for: caller)
        await rig.engine.pauseReleases(at: .beforeIdleCheck)
        rig.call("claude-a")
        rig.time.advance(by: 1800)
        rig.wake.fire()
        // The clock's tier 2 reached the engine, which waits before its `stillIdle` check; the call begins now.
        await rig.engine.releasePaused()
        rig.idle.callBegan("claude-a")
        await rig.engine.resumeRelease()
        await rig.idle.tierActionsFinished()
        rig.idle.callEnded("claude-a")
        #expect(await rig.engine.releases.isEmpty)
        #expect(rig.record("claude-a")?.isIdleUnloaded == false)
        #expect(rig.lines.all.contains { $0.contains("tier 2 after 1800 s skipped") }, "\(rig.lines.all)")
    }

    @Test("a call that arrives while the release runs waits for it, then restores before it goes on")
    func callWaitsForRelease() async throws {
        let rig = try Rig()
        defer { rig.scratch.remove() }
        let caller = rig.attach("claude-a")
        let tab = try await rig.registry.openTab(for: caller)
        rig.call("claude-a")
        await rig.advance(by: 1799)
        // Tier 2 reaches the engine with the session idle and stops after its `stillIdle` check, as the real engine's views
        // go right after it; the ledger has not heard of the release yet, but a call must restore first all the same.
        await rig.engine.pauseReleases(at: .afterIdleCheck)
        rig.time.advance(by: 1)
        rig.wake.fire()
        await rig.engine.releasePaused()
        #expect(rig.record("claude-a")?.isIdleUnloaded == false)
        #expect(await rig.registry.needsIdleRestore("claude-a"), "a release in flight must make the next call restore")
        let ended = Lines()
        let call = Task { () -> TabTarget in
            rig.idle.callBegan("claude-a")
            defer {
                rig.idle.callEnded("claude-a")
                ended.add("call")
            }
            return try await rig.registry.resolveTab(for: caller, requested: nil)
        }
        // A moment for the call to reach the registry before the release goes on; it passes in either order.
        try await Task.sleep(for: .milliseconds(20))
        #expect(ended.all.isEmpty, "the call went on while the release was still running")
        await rig.engine.resumeRelease()
        let target = try await call.value
        await rig.idle.tierActionsFinished()
        #expect(target.tab == tab)
        #expect(await rig.engine.releases.count == 1, "the release ran")
        #expect(await rig.engine.restores == [[tab]], "the call restored the released tab before using it")
        #expect(rig.record("claude-a")?.isIdleUnloaded == false)
    }

    @Test("the person's reveal while a release is finishing waits for it, then restores the tab before the engine is asked to show it")
    func revealWaitsForRelease() async throws {
        let rig = try Rig()
        defer { rig.scratch.remove() }
        let caller = rig.attach("claude-a")
        let tab = try await rig.registry.openTab(for: caller)
        rig.call("claude-a")
        await rig.advance(by: 1799)
        await rig.engine.pauseReleases(at: .afterIdleCheck)
        rig.time.advance(by: 1)
        rig.wake.fire()
        await rig.engine.releasePaused()
        // The reveal's target comes from the ledger, which still lists the tab as loaded.
        #expect(rig.record("claude-a")?.isIdleUnloaded == false)
        let ended = Lines()
        let reveal = Task {
            await rig.registry.restoreReleasedTabs(holding: tab)
            ended.add("reveal")
        }
        // A moment for the reveal to reach the registry before the release goes on; it passes in either order.
        try await Task.sleep(for: .milliseconds(20))
        #expect(ended.all.isEmpty, "the reveal went on to the engine while the release was still running")
        await rig.engine.resumeRelease()
        await reveal.value
        await rig.idle.tierActionsFinished()
        #expect(await rig.engine.releases.count == 1, "the release ran")
        #expect(await rig.engine.restores == [[tab]], "the reveal restored the released tab first")
        let session = try #require(rig.record("claude-a")?.engineSessionID)
        #expect(try await rig.engine.tabs(in: session).map(\.tab) == [tab], "the engine has the tab open for the reveal")
        #expect(rig.record("claude-a")?.isIdleUnloaded == false)
    }

    @Test("a tab a secret went into keeps its history off disk after a restore too: the next tier 2 writes none for it, and the restore hands the engine the mark")
    func secretMarkSurvivesRestore() async throws {
        let rig = try Rig()
        defer { rig.scratch.remove() }
        let caller = rig.attach("claude-a")
        let (first, second) = try await (rig.registry.openTab(for: caller), rig.registry.openTab(for: caller))
        await rig.engine.markSecret(second)
        rig.call("claude-a")
        await rig.advance(by: 1800)
        #expect(rig.record("claude-a")?.isIdleUnloaded == true)
        try await rig.call("claude-a") { _ = try await rig.registry.resolveTab(for: caller, requested: first.rawValue) }
        #expect(await rig.engine.restoredWithSecret == [second], "the restore told the engine which history may hold a secret")
        #expect(rig.record("claude-a")?.tabs.map(\.historyHoldsSecret) == [false, true])

        // The restored tab is a new one in the engine, its count at zero (RecordingEngine drops its mark), so the second tier
        // 2 reports no secret for it: only the ledger remembers.
        await rig.advance(by: 1800)
        #expect(await rig.engine.releases.count == 2)
        #expect(rig.record("claude-a")?.idleUnload?.released.map(\.historyHoldsSecret) == [false, true],
                "the next restore gets the mark again")
        let stored = try #require(try rig.scratch.sessions().first)
        #expect(stored["tier"] as? Int == 2)
        let tabs = stored["tabs"] as? [[String: Any]] ?? []
        #expect(tabs.map { $0["id"] as? String } == [first.rawValue, second.rawValue])
        #expect(tabs.first?["interaction_state"] as? String == Data("history-\(first.rawValue)".utf8).base64EncodedString())
        #expect(tabs.last?["interaction_state"] == nil, "the second tier 2 wrote the history of a tab a secret went into")
    }

    @Test("tabs released over two passes come back in their places; a later pass that releases nothing leaves status listing the released tab")
    func laterPassKeepsPlaces() async throws {
        let rig = try Rig()
        defer { rig.scratch.remove() }
        let caller = rig.attach("claude-a")
        let (first, second) = try await (rig.registry.openTab(for: caller), rig.registry.openTab(for: caller))
        await rig.engine.keepAtRelease(second, because: "a confirm is held on the page")
        rig.call("claude-a")
        await rig.advance(by: 1800)
        #expect(rig.status("claude-a")?.lastTier2?.released == [first.rawValue])

        // A later pass with the second tab still kept releases nothing; status still lists the first tab as released.
        await rig.registry.releaseViews(of: "claude-a", cause: .loadedSessionCap, idleFor: .seconds(1810), stillIdle: { true })
        let unchanged = try #require(rig.status("claude-a")?.lastTier2)
        #expect(unchanged.cause == "loaded_session_cap" && unchanged.released == [first.rawValue], "\(unchanged)")
        #expect(unchanged.kept.map(\.tab) == [second.rawValue] && rig.status("claude-a")?.unloaded == true)

        // The dialog goes, and the next pass releases the second tab too: the engine numbers it among the tabs still loaded
        // (0), and the ledger puts it at its place in the whole list (1).
        await rig.engine.stopKeeping(second)
        await rig.registry.releaseViews(of: "claude-a", cause: .loadedSessionCap, idleFor: .seconds(1820), stillIdle: { true })
        let record = try #require(rig.record("claude-a"))
        #expect(record.idleUnload?.released.map(\.tab) == [first, second])
        #expect(record.idleUnload?.released.map(\.index) == [0, 1])
        #expect(!record.hasLoadedPages)
        let last = try #require(rig.status("claude-a")?.lastTier2)
        #expect(last.released == [first.rawValue, second.rawValue] && last.kept.isEmpty, "\(last)")
        try await rig.call("claude-a") { _ = try await rig.registry.resolveTab(for: caller, requested: first.rawValue) }
        let session = try #require(record.engineSessionID)
        #expect(try await rig.engine.tabs(in: session).map(\.tab) == [first, second], "each tab back in its place")
    }

    @Test("a session the cap released before its tier 1 stays recorded at tier 2 when its tier 1 comes")
    func recordStaysAtTierTwo() async throws {
        let rig = try Rig()
        defer { rig.scratch.remove() }
        let caller = rig.attach("claude-a")
        _ = try await rig.registry.openTab(for: caller)
        rig.call("claude-a")
        await rig.advance(by: 10)
        await rig.registry.releaseViews(of: "claude-a", cause: .loadedSessionCap, idleFor: .seconds(10), stillIdle: { true })
        #expect(try rig.scratch.sessions().first?["tier"] as? Int == 2)
        await rig.advance(by: 50)
        #expect(rig.status("claude-a")?.reached?.map(\.tier) == [1], "tier 1 came")
        #expect(try rig.scratch.sessions().first?["tier"] as? Int == 2, "tier 1 wrote tier 1 over a session at tier 2")
    }

    @Test("when one more session loads at the cap, the least recently used idle session goes to tier 2 first, and the log says why")
    func capReleasesLeastRecentlyUsed() async throws {
        let rig = try Rig()
        defer { rig.scratch.remove() }
        _ = try await rig.registry.applyIdleRequest(.cap(2), ofClaudeSession: rig.attach("claude-a").claudeSessionID!)
        #expect(rig.registry.idleUnloads.cap == 2)
        let a = rig.attach("claude-a"), b = rig.attach("claude-b"), c = rig.attach("claude-c")
        try await rig.call("claude-a") { _ = try await rig.registry.openTab(for: a) }
        rig.time.advance(by: 10)
        try await rig.call("claude-b") { _ = try await rig.registry.openTab(for: b) }
        rig.time.advance(by: 10)
        try await rig.call("claude-c") { _ = try await rig.registry.openTab(for: c) }
        let aSession = try #require(rig.record("claude-a")?.engineSessionID)
        #expect(await rig.engine.releases == [aSession], "the session idle longest went first")
        #expect(rig.record("claude-a")?.isIdleUnloaded == true && rig.record("claude-b")?.isIdleUnloaded == false)
        #expect(rig.status("claude-a")?.lastTier2?.cause == "loaded_session_cap")
        let capLine = try #require(rig.lines.all.first { $0.hasPrefix("idle: loaded-session cap: ") })
        #expect(capLine.contains("2 other sessions have pages loaded (the cap is 2)") && capLine.contains("least recently used"), "\(capLine)")
        #expect(!capLine.contains("claude-"), "the log names browsers, not Claude sessions: \(capLine)")
        let unload = rig.registry.idleUnloadStatus()
        #expect(unload.capSource == "dev" && unload.loadedSessions == 2 && unload.unloadedSessions == 1)
        #expect(unload.lastCapRelease?.released == "claude-a" && unload.lastCapRelease?.loading == "claude-c")

        // A's next call restores it, and at the cap again the least recently used idle session, now B, goes first.
        rig.time.advance(by: 10)
        try await rig.call("claude-a") { _ = try await rig.registry.resolveTab(for: a, requested: nil) }
        let bSession = try #require(rig.record("claude-b")?.engineSessionID)
        #expect(await rig.engine.releases == [aSession, bSession])
        #expect(rig.record("claude-a")?.isIdleUnloaded == false)
        _ = try await rig.registry.applyIdleRequest(.cap(nil), ofClaudeSession: "claude-a")
        #expect(rig.registry.idleUnloads.cap == IdleTimeouts.loadedSessionCap)
    }

    @Test("at the cap with no idle session, the new session loads over the cap and the log says so")
    func capWithoutIdleSession() async throws {
        let rig = try Rig()
        defer { rig.scratch.remove() }
        rig.registry.idleUnloads.setCap(1)
        let a = rig.attach("claude-a"), b = rig.attach("claude-b")
        rig.idle.callBegan("claude-a")
        _ = try await rig.registry.openTab(for: a)
        try await rig.call("claude-b") { _ = try await rig.registry.openTab(for: b) }
        rig.idle.callEnded("claude-a")
        #expect(await rig.engine.releases.isEmpty)
        #expect(rig.lines.all.contains { $0.contains("none is idle") && $0.contains("loads over the cap") }, "\(rig.lines.all)")
        #expect(rig.registry.idleUnloadStatus().lastCapRelease?.released == nil)
    }

    @Test("at the cap, an idle session whose pages all stay loaded is not named as released, and the new session loads over the cap saying so")
    func capVictimKeptItsPages() async throws {
        let rig = try Rig()
        defer { rig.scratch.remove() }
        rig.registry.idleUnloads.setCap(1)
        let a = rig.attach("claude-a"), b = rig.attach("claude-b")
        var held: TabID?
        try await rig.call("claude-a") { held = try await rig.registry.openTab(for: a) }
        await rig.engine.keepAtRelease(try #require(held), because: "a confirm is held on the page")
        rig.time.advance(by: 10)
        try await rig.call("claude-b") { _ = try await rig.registry.openTab(for: b) }
        #expect(await rig.engine.releases.count == 1, "the idle session was sent to tier 2")
        #expect(rig.record("claude-a")?.hasLoadedPages == true)
        let cap = try #require(rig.registry.idleUnloadStatus().lastCapRelease)
        #expect(cap.released == nil && cap.loading == "claude-b", "\(cap)")
        #expect(cap.reason.contains("1 other session has pages loaded (the cap is 1)"), "\(cap.reason)")
        #expect(cap.reason.contains("the idle one was sent to tier 2 but kept its pages loaded") && cap.reason.contains("loads over the cap"),
                "\(cap.reason)")
        #expect(!cap.reason.contains("none is idle"), "\(cap.reason)")
        #expect(rig.lines.all.contains { $0.hasPrefix("idle: loaded-session cap: ") && $0.contains("its pages stayed loaded") },
                "\(rig.lines.all)")
        #expect(!rig.lines.all.contains { $0.contains("went to tier 2 first") }, "\(rig.lines.all)")
    }

    @Test("a session's record is written at tier 1, pruned when the session ends, and stale records of unknown sessions go at launch")
    func recordsWrittenAndPruned() async throws {
        let rig = try Rig()
        defer { rig.scratch.remove() }
        let caller = rig.attach("claude-a")
        _ = try await rig.registry.openTab(for: caller)
        _ = rig.registry.ledger.assignName(try #require(SessionName(sanitizing: "checkout")), to: "claude-a")
        rig.call("claude-a")
        await rig.advance(by: 60)
        let stored = try #require(try rig.scratch.sessions().first)
        #expect(stored["tier"] as? Int == 1 && stored["session_name"] as? String == "checkout" && stored["named_by_agent"] as? Bool == true)
        await rig.registry.end(claudeSessionID: "claude-a")
        #expect(try rig.scratch.sessions().isEmpty, "the ended session's record is gone")

        // A launch prunes a record of a session it does not know once its keep time passed or a day after it was recorded,
        // and keeps a recent one and one of a session it knows.
        let now = rig.time.now
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        func make(_ id: String, recorded: Date, keepUntil: Date? = nil) -> SessionRecordsFile.Stored {
            SessionRecordsFile.Stored(claudeSessionID: id, sessionName: nil, namedByAgent: false, profile: nil, projectDirectory: nil,
                                      tabs: [], frontTab: nil, recordedAt: recorded, tier: 2, keepUntil: keepUntil)
        }
        let file = rig.scratch.records()
        file.put(make("claude-old", recorded: now.addingTimeInterval(-2 * 86_400)))
        file.put(make("claude-expired", recorded: now.addingTimeInterval(-3600), keepUntil: now.addingTimeInterval(-60)))
        file.put(make("claude-recent", recorded: now.addingTimeInterval(-3600)))
        file.put(make("claude-known", recorded: now.addingTimeInterval(-3 * 86_400)))
        _ = rig.attach("claude-known")
        rig.registry.keepSessionRecords(in: rig.scratch.records())
        #expect(try rig.scratch.sessions().compactMap { $0["claude_session_id"] as? String }.sorted() == ["claude-known", "claude-recent"])
        #expect(rig.lines.all.contains { $0 == "idle: pruned 2 session record(s) of sessions that ended before this launch" })
    }

    @Test("a record of a session from before the launch goes at a keep-time pass once it is a day old, however long the app runs (the session it brought back ends then)")
    func recordsPrunedAtSweep() async throws {
        let rig = try Rig()
        defer { rig.scratch.remove() }
        let earlier = SessionRecordsFile.Stored(claudeSessionID: "claude-earlier", sessionName: nil, namedByAgent: false, profile: nil,
                                                projectDirectory: nil, tabs: [], frontTab: nil,
                                                recordedAt: rig.time.now.addingTimeInterval(-3600), tier: 2, keepUntil: nil)
        rig.scratch.records().put(earlier)
        rig.registry.keepSessionRecords(in: rig.scratch.records())
        func ids() throws -> [String] { try rig.scratch.sessions().compactMap { $0["claude_session_id"] as? String } }
        #expect(try ids() == ["claude-earlier"], "a launch keeps a recent record")
        rig.time.advance(by: 22 * 3600)
        _ = await rig.registry.sweepExpiredSessions()
        #expect(try ids() == ["claude-earlier"], "kept while under a day old")
        rig.time.advance(by: 3600 + 1)
        _ = await rig.registry.sweepExpiredSessions()
        #expect(try ids().isEmpty, "a day after it was recorded, the pass dropped it")
        // The launch brought the session back (ofs-3jg.19), so the pass ended it at its keep time, and its record went with it.
        #expect(rig.registry.ledger.record(for: "claude-earlier") == nil)
    }

    // MARK: The close tool (ofs-3jg.12)

    @Test("close after tier 2 drops the released tabs without restoring them, removes the record on disk and counts them as idle's")
    func closeAfterTierTwo() async throws {
        let rig = try Rig()
        defer { rig.scratch.remove() }
        let caller = rig.attach("claude-a")
        _ = try await (rig.registry.openTab(for: caller), rig.registry.openTab(for: caller))
        rig.call("claude-a")
        await rig.advance(by: 1800)
        let session = try #require(rig.record("claude-a")?.engineSessionID)
        #expect(rig.record("claude-a")?.isIdleUnloaded == true)
        #expect(try rig.scratch.sessions().count == 1)

        var outcome: SessionCloseOutcome?
        try await rig.call("claude-a") { outcome = try await rig.registry.closeSession(for: caller) }

        guard case .closed(let result) = try #require(outcome) else {
            Issue.record("close was refused: \(String(describing: outcome))")
            return
        }
        #expect(result.tabs == 2 && result.idleUnloadedTabs == 2 && result.hadBrowser)
        #expect(await rig.engine.restores.isEmpty, "nothing is restored first")
        #expect(await rig.engine.unloaded == [session])
        let record = try #require(rig.record("claude-a"), "the Claude session stays")
        #expect(record.engineSessionID == nil && record.tabs.isEmpty && !record.isIdleUnloaded)
        #expect(try rig.scratch.sessions().isEmpty, "the record on disk is gone")
        #expect(rig.registry.idleUnloadStatus().unloadedSessions == 0)
        await rig.advance(by: 60)
        #expect(try rig.scratch.sessions().isEmpty, "a session with no browser is not recorded again at its next tier 1")
    }

    @Test("a tab tier 2 kept loaded is released by close, and only the others count as idle's")
    func closeAfterPartialTierTwo() async throws {
        let rig = try Rig()
        defer { rig.scratch.remove() }
        let caller = rig.attach("claude-a")
        let (first, _) = try await (rig.registry.openTab(for: caller), rig.registry.openTab(for: caller))
        await rig.engine.keepAtRelease(first, because: "a confirm is held on the page")
        rig.call("claude-a")
        await rig.advance(by: 1800)
        #expect(rig.record("claude-a")?.hasLoadedPages == true && rig.record("claude-a")?.isIdleUnloaded == true)

        let outcome = try await rig.registry.closeSession(for: caller)

        #expect(outcome == .closed(SessionCloseResult(tabs: 2, idleUnloadedTabs: 1, keptLogins: false)))
        #expect(await rig.engine.unloaded.count == 1)
        #expect(await rig.engine.restores.isEmpty)
    }

    @Test("close that arrives while a tier 2 release runs waits for it, then closes: nothing restored, nothing left marked unloaded")
    func closeWaitsForRelease() async throws {
        let rig = try Rig()
        defer { rig.scratch.remove() }
        let caller = rig.attach("claude-a")
        _ = try await rig.registry.openTab(for: caller)
        rig.call("claude-a")
        await rig.advance(by: 1799)
        await rig.engine.pauseReleases(at: .afterIdleCheck)
        rig.time.advance(by: 1)
        rig.wake.fire()
        await rig.engine.releasePaused()
        let session = try #require(rig.record("claude-a")?.engineSessionID)
        let ended = Lines()
        let close = Task { () -> SessionCloseOutcome in
            rig.idle.callBegan("claude-a")
            defer {
                rig.idle.callEnded("claude-a")
                ended.add("close")
            }
            return try await rig.registry.closeSession(for: caller)
        }
        // A moment for close to reach the registry before the release goes on; it passes in either order.
        try await Task.sleep(for: .milliseconds(20))
        #expect(ended.all.isEmpty, "close went on while the release was still running")
        #expect(await rig.engine.unloaded.isEmpty)

        await rig.engine.resumeRelease()
        let outcome = try await close.value
        await rig.idle.tierActionsFinished()

        #expect(outcome == .closed(SessionCloseResult(tabs: 1, idleUnloadedTabs: 1, keptLogins: false)))
        #expect(await rig.engine.releases == [session])
        #expect(await rig.engine.restores.isEmpty)
        #expect(await rig.engine.unloaded == [session])
        let record = try #require(rig.record("claude-a"))
        #expect(record.engineSessionID == nil && !record.isIdleUnloaded && record.tabs.isEmpty)
        #expect(try rig.scratch.sessions().isEmpty, "the release's record is not left behind")
    }

    @Test("a call that begins while close waits for a release holds it off: nothing is closed, and the call restores and keeps its tab")
    func callDuringCloseWaitHoldsItOff() async throws {
        let rig = try Rig()
        defer { rig.scratch.remove() }
        let caller = rig.attach("claude-a")
        let tab = try await rig.registry.openTab(for: caller)
        rig.call("claude-a")
        await rig.advance(by: 1799)
        await rig.engine.pauseReleases(at: .afterIdleCheck)
        rig.time.advance(by: 1)
        rig.wake.fire()
        await rig.engine.releasePaused()
        let close = Task { try await rig.registry.closeSession(for: caller) }
        // A moment for close to reach the registry and wait on the release; it passes in either order.
        try await Task.sleep(for: .milliseconds(20))
        // Another call of the session begins, counted by the host as it arrives.
        let finished = rig.registry.runningCalls.began("claude-a")
        await rig.engine.resumeRelease()

        #expect(try await close.value == .refused(runningCalls: 1))
        let target = try await rig.registry.resolveTab(for: caller, requested: nil)
        finished()
        await rig.idle.tierActionsFinished()
        #expect(target.tab == tab)
        #expect(await rig.engine.unloaded.isEmpty, "the call's browser was not ended under it")
        #expect(await rig.engine.restores == [[tab]])
        #expect(rig.record("claude-a")?.engineSessionID == target.session)

        // Once the call ended, close goes on.
        #expect(try await rig.registry.closeSession(for: caller) == .closed(SessionCloseResult(tabs: 1, keptLogins: false)))
    }

    @Test("close keeps the session's idle clock: its own call still holds it, the dev timeouts stay, and its end starts a new period")
    func closeKeepsIdleClock() async throws {
        let rig = try Rig()
        defer { rig.scratch.remove() }
        let caller = rig.attach("claude-a")
        _ = try await rig.registry.openTab(for: caller)
        rig.idle.setTimeouts(IdleTimeouts(tierOne: .seconds(3), tierTwo: .seconds(1_800), tierThree: .seconds(28_800)), for: "claude-a")

        rig.idle.callBegan("claude-a")
        _ = try await rig.registry.closeSession(for: caller)
        let held = try #require(rig.status("claude-a"))
        #expect(held.state == .paused && held.pausedBecause == [.call], "\(held)")
        #expect(held.timeouts.source == "dev")
        rig.idle.callEnded("claude-a")

        let after = try #require(rig.status("claude-a"))
        #expect(after.state == .running && after.timeouts.source == "dev" && after.nextTier == 1, "\(after)")
    }

    @Test("the percentiles are nearest-rank over the app's run")
    func percentiles() {
        let times = IdleUnloadBook.times((1...20).map(Double.init))
        #expect(times?.p50Milliseconds == 10 && times?.p95Milliseconds == 19 && times?.count == 20 && times?.lastMilliseconds == 20)
        #expect(IdleUnloadBook.times([]) == nil)
        #expect(IdleUnloadBook.times([7])?.p95Milliseconds == 7)
    }

    @Test("the dev request parses the cap: cap=<1 to 100> and cap=default, nothing else")
    func devCap() {
        #expect(IdleDevRequest("cap=3") == .cap(3))
        #expect(IdleDevRequest("cap=default") == .cap(nil))
        #expect(IdleDevRequest("cap=0") == nil && IdleDevRequest("cap=101") == nil && IdleDevRequest("cap=x") == nil)
    }
}

/// A tool runner whose reply is `listed` after the registry's tab list, for the gate's note placement.
private struct TabsListRunner: ToolRunning {
    let registry: SessionRegistry

    func run(_ call: ToolCall) async throws -> ToolReply {
        _ = try await registry.listTabs(for: call.caller)
        return ToolReply(outcome: "listed")
    }
}
