import Foundation
import MCP
import MCPTools
import OffstageEngine
import RelayWire
import Synchronization
import Testing
@testable import MCPHost

/// A detached session's keep time (ofs-3jg.17): 24 hours by default, moved later by the agent's `keep_days` or the menu, and
/// kept in the record the next launch reads. The clock is moved by hand.
@Suite("Detached session keep time")
struct SessionKeepTests {
    private static let page = PageEngine.Page(url: URL(string: "https://a.test/one")!, title: "One", text: "first")
    private static let day: TimeInterval = 86_400

    private final class Lines: Sendable {
        private let all = Mutex<[String]>([])
        var lines: [String] { all.withLock { $0 } }
        func add(_ line: String) { all.withLock { $0.append(line) } }
    }

    private struct Rig {
        let engine = PageEngine()
        let clock = TestClock()
        let log = Lines()
        let registry: SessionRegistry
        let sweeper: DetachedSessionSweeper
        let tool: NavigateTool
        let scratch: URL

        init() throws {
            let clock = clock, log = log
            // No keep time given: the ledger's default, as in the app until the person changes it in Settings.
            registry = SessionRegistry(engine: engine, ledger: AttachmentLedger(now: { clock.now }))
            sweeper = DetachedSessionSweeper(registry: registry, log: { log.add($0) })
            tool = NavigateTool(engine: engine, tabs: registry)
            scratch = FileManager.default.temporaryDirectory.appending(path: "offstage-keep-\(UUID().uuidString)")
            try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
        }

        func attach(_ id: String, reconnect: Bool = false) -> CallerIdentity {
            CallerIdentity(claudeSessionID: id, projectDirectory: "/work",
                           connectionID: registry.ledger.attach(.fake(session: id, reconnect: reconnect)).connectionID)
        }

        func detach(_ caller: CallerIdentity) { registry.ledger.detach(connectionID: caller.connectionID) }
        func record(_ id: String) -> AttachmentLedger.SessionRecord? { registry.ledger.record(for: id) }

        func navigate(_ caller: CallerIdentity, _ extra: [String: Value]) async throws -> ToolReply {
            var arguments: [String: Value] = ["url": .string("https://a.test/one")]
            arguments.merge(extra) { $1 }
            return try await tool.run(ToolCall(tool: .navigate, arguments: arguments, caller: caller))
        }

        /// A `navigate` call with exactly these arguments: no url added.
        func navigateOnly(_ caller: CallerIdentity, _ arguments: [String: Value]) async throws -> ToolReply {
            try await tool.run(ToolCall(tool: .navigate, arguments: arguments, caller: caller))
        }

        func recordsFile() -> SessionRecordsFile {
            let file = scratch.appending(path: SessionRecordsFile.fileName)
            return SessionRecordsFile(file: file) { try $0.write(to: file, options: .atomic) }
        }

        func storedKeepUntil(_ id: String) throws -> Date? {
            try SessionKeepTests.storedKeepUntil(id, in: scratch.appending(path: SessionRecordsFile.fileName))
        }

        func remove() { try? FileManager.default.removeItem(at: scratch) }
    }

    /// The record of `id` in the records file at `file`, nil when it has none.
    static func storedRecord(_ id: String, in file: URL) throws -> [String: Any]? {
        let json = try JSONSerialization.jsonObject(with: Data(contentsOf: file)) as? [String: Any]
        let sessions = json?["sessions"] as? [[String: Any]] ?? []
        return sessions.first { $0["claude_session_id"] as? String == id }
    }

    /// The keep on `id`'s record in the records file at `file`: its `keep_until` (a detached session's end), else the keep
    /// asked for while attached (`extended_until`); nil when the record has neither or there is no record.
    static func storedKeepUntil(_ id: String, in file: URL) throws -> Date? {
        let record = try storedRecord(id, in: file)
        guard let text = (record?["keep_until"] ?? record?["extended_until"]) as? String else { return nil }
        return ISO8601DateFormatter().date(from: text)
    }

    @Test("by default a detached session ends 24 hours after it detached, ending it as an end does and logging it")
    func defaultKeep() async throws {
        #expect(SessionRegistry.defaultDetachedRetention == Self.day)
        let rig = try Rig()
        defer { rig.remove() }
        await rig.engine.serve(Self.page)
        let caller = rig.attach("claude-a")
        _ = try await rig.navigate(caller, [:])
        rig.detach(caller)

        rig.clock.advance(by: Self.day - 1)
        #expect(await rig.sweeper.sweep().ended.isEmpty)
        rig.clock.advance(by: 1)
        let sweep = await rig.sweeper.sweep()
        #expect(sweep.ended == ["claude-a"])
        #expect(rig.record("claude-a") == nil)
        #expect(rig.log.lines == ["sessions: keep time pass ended 1, left 0 shown, 0 still kept"])
    }

    @Test("keep_days moves the end later, so the session survives its 24 hours and ends at the later time")
    func keepDaysExtends() async throws {
        let rig = try Rig()
        defer { rig.remove() }
        await rig.engine.serve(Self.page)
        let caller = rig.attach("claude-a")
        let reply = try await rig.navigate(caller, ["keep_days": 7])
        #expect(reply.outcome.contains("kept for 7 days from now"))
        rig.detach(caller)

        rig.clock.advance(by: 2 * Self.day)
        #expect(await rig.sweeper.sweep().ended.isEmpty, "past 24 hours, inside the keep")
        #expect(rig.record("claude-a")?.state == .detached)
        rig.clock.advance(by: 5 * Self.day)
        #expect(await rig.sweeper.sweep().ended == ["claude-a"])
    }

    @Test("a keep_days above the cap is cut to 30 days and the reply says so; below one day it is refused")
    func cap() async throws {
        let rig = try Rig()
        defer { rig.remove() }
        await rig.engine.serve(Self.page)
        let caller = rig.attach("claude-a")
        let start = rig.clock.now
        let reply = try await rig.navigate(caller, ["keep_days": 365])
        #expect(reply.outcome.contains("kept for 30 days from now") && reply.outcome.contains("The longest keep is 30 days."))
        #expect(rig.record("claude-a")?.keepUntil == start.addingTimeInterval(30 * Self.day))

        for bad in [0, -3] {
            do {
                _ = try await rig.navigate(caller, ["keep_days": .int(bad)])
                Issue.record("keep_days \(bad) was accepted")
            } catch let error as EngineError {
                #expect("\(error)".contains("keep_days must be a whole number of days from 1 to 30"))
            }
        }
        await #expect(throws: EngineError.self) { try await rig.navigate(caller, ["keep_days": "soon"]) }
    }

    @Test("a keep never shortens: a shorter one after a longer one changes nothing, and the reply says the session is already kept later")
    func neverShortens() async throws {
        let rig = try Rig()
        defer { rig.remove() }
        await rig.engine.serve(Self.page)
        let caller = rig.attach("claude-a")
        _ = try await rig.navigate(caller, ["keep_days": 10])
        let longer = try #require(rig.record("claude-a")?.keepUntil)
        let reply = try await rig.navigate(caller, ["keep_days": 2])
        #expect(rig.record("claude-a")?.keepUntil == longer)
        #expect(reply.outcome.contains("This browser session is already kept until \(longer.formatted(.iso8601)) if Claude Code disconnects."),
                "\(reply.outcome)")
        #expect(!reply.outcome.contains("2 days"), "\(reply.outcome)")
    }

    @Test("keep_days alone applies the keep and loads no page; alone and not applied, the call fails")
    func keepDaysAlone() async throws {
        let rig = try Rig()
        defer { rig.remove() }
        await rig.engine.serve(Self.page)
        let caller = rig.attach("claude-a")
        let start = rig.clock.now
        let first = try await rig.navigateOnly(caller, ["keep_days": 3])
        #expect(!first.isError && first.outcome.contains("kept for 3 days from now"), "\(first.outcome)")
        #expect(first.page == nil && first.pageChanged == nil)
        #expect(await rig.engine.tabsOpened == 0, "no browser and no tab for a keep alone")
        #expect(rig.record("claude-a")?.extendedUntil == start.addingTimeInterval(3 * Self.day))

        // Mid-session, with a page open: the keep leaves the page alone.
        _ = try await rig.navigate(caller, [:])
        let opened = await rig.engine.tabsOpened
        let later = try await rig.navigateOnly(caller, ["keep_days": 5])
        #expect(!later.isError && later.outcome.contains("kept for 5 days from now") && later.page == nil, "\(later.outcome)")
        #expect(await rig.engine.tabsOpened == opened)

        let unknown = CallerIdentity(claudeSessionID: "claude-missing", projectDirectory: "/work", connectionID: 999)
        let refused = try await rig.navigateOnly(unknown, ["keep_days": 3])
        #expect(refused.isError && refused.outcome.hasPrefix("The keep_days was not applied"), "\(refused.outcome)")
        await #expect(throws: EngineError.self) { try await rig.navigateOnly(caller, [:]) }
    }

    @Test("a reattach before the end keeps the session, and the extension still holds at the next detach")
    func reattachKeeps() async throws {
        let rig = try Rig()
        defer { rig.remove() }
        await rig.engine.serve(Self.page)
        let first = rig.attach("claude-a")
        _ = try await rig.navigate(first, ["keep_days": 3])
        rig.detach(first)
        rig.clock.advance(by: Self.day - 60)
        let second = rig.attach("claude-a", reconnect: true)
        rig.clock.advance(by: 120)
        #expect(await rig.sweeper.sweep().ended.isEmpty, "attached sessions never end")
        rig.detach(second)
        rig.clock.advance(by: 1.5 * Self.day)
        #expect(await rig.sweeper.sweep().ended.isEmpty, "24 hours after this detach have passed, the 3 days from the request have not")
        rig.clock.advance(by: Self.day)
        #expect(await rig.sweeper.sweep().ended == ["claude-a"])
    }

    @Test("the menu's keep extends a detached session and writes keep_until to its record on disk")
    func menuKeepIsRecorded() async throws {
        let rig = try Rig()
        defer { rig.remove() }
        await rig.engine.serve(Self.page)
        rig.registry.keepSessionRecords(in: rig.recordsFile())
        let caller = rig.attach("claude-a")
        _ = try await rig.navigate(caller, [:])
        rig.detach(caller)

        let until = rig.clock.now.addingTimeInterval(7 * Self.day)
        #expect(rig.registry.keepSession(ofClaudeSession: "claude-a", until: until) == until)
        #expect(rig.record("claude-a")?.keepUntil == until)
        let stored = try #require(try rig.storedKeepUntil("claude-a"))
        #expect(abs(stored.timeIntervalSince(until)) < 1)

        rig.clock.advance(by: 3 * Self.day)
        #expect(await rig.sweeper.sweep().ended.isEmpty)
        #expect(rig.registry.keepSession(ofClaudeSession: "missing", until: until) == nil)
    }

    @Test("the status report's ends_at is the extended time once the session detaches, and absent while attached")
    func statusEndsAt() async throws {
        let rig = try Rig()
        defer { rig.remove() }
        await rig.engine.serve(Self.page)
        let caller = rig.attach("claude-a")
        _ = try await rig.navigate(caller, ["keep_days": 5])
        let reporter = StatusReporter(ledger: rig.registry.ledger, registry: rig.registry, commands: nil)
        let attached = await reporter.report(includeWindows: false)
        #expect(attached.sessions.first { $0.claudeSessionId == "claude-a" }?.endsAt == nil)
        rig.detach(caller)
        let detached = await reporter.report(includeWindows: false)
        #expect(detached.sessions.first { $0.claudeSessionId == "claude-a" }?.endsAt == rig.clock.now.addingTimeInterval(5 * Self.day))
    }

    /// The idle clock's wake, fired by hand.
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

    /// A registry with an idle clock over a `RecordingEngine` (which releases views at tier 2), its records in a scratch
    /// folder of the test's own.
    private struct IdleRig {
        let engine = RecordingEngine()
        let time = TestClock()
        let wake = Wake()
        let idle: SessionIdleClock
        let registry: SessionRegistry
        let scratch: URL
        var file: URL { scratch.appending(path: SessionRecordsFile.fileName) }

        init() throws {
            let time = time
            idle = SessionIdleClock(now: { time.now }, wake: wake, log: { _ in })
            registry = SessionRegistry(engine: engine, ledger: AttachmentLedger(now: { time.now }), idle: idle)
            registry.startIdleClock()
            scratch = FileManager.default.temporaryDirectory.appending(path: "offstage-keep-records-\(UUID().uuidString)")
            try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
            registry.keepSessionRecords(in: recordsFile())
        }

        func recordsFile() -> SessionRecordsFile {
            let file = file
            return SessionRecordsFile(file: file) { try $0.write(to: file, options: .atomic) }
        }

        func attach(_ id: String, parentPID: Int = 4000) -> CallerIdentity {
            let attachment = registry.ledger.attach(.fake(session: id, parentPID: parentPID))
            return CallerIdentity(claudeSessionID: id, projectDirectory: "/work/project", connectionID: attachment.connectionID)
        }

        /// A call of the session begins and ends now, as the host's activity tells the clock.
        func call(_ id: String) {
            idle.callBegan(id)
            idle.callEnded(id)
        }

        /// Moves the clock and lets every tier now due run.
        func advance(by seconds: TimeInterval) async {
            time.advance(by: seconds)
            wake.fire()
            await idle.tierActionsFinished()
        }

        func stored(_ id: String) throws -> [String: Any]? { try SessionKeepTests.storedRecord(id, in: file) }
        func storedKeepUntil(_ id: String) throws -> Date? { try SessionKeepTests.storedKeepUntil(id, in: file) }
        func remove() { try? FileManager.default.removeItem(at: scratch) }
    }

    @Test("the agent's keep reaches the record on disk while attached, stays through tiers 1 and 2 and the detach, and survives a relaunch's prune")
    func agentKeepIsRecorded() async throws {
        let rig = try IdleRig()
        defer { rig.remove() }
        let caller = rig.attach("claude-a")
        _ = try await rig.registry.openTab(for: caller)
        let asked = rig.time.now.addingTimeInterval(7 * Self.day)
        let change = try await rig.registry.keepSession(forDays: 7, for: caller)
        #expect(change == SessionKeepChange(until: asked, days: 7, alreadyKeptLater: false))
        #expect(try rig.stored("claude-a")?["tier"] as? Int == 0, "written at the keep, before any tier")
        #expect(try rig.storedKeepUntil("claude-a") == asked)

        rig.call("claude-a")
        await rig.advance(by: 60)
        #expect(try rig.stored("claude-a")?["tier"] as? Int == 1)
        #expect(try rig.storedKeepUntil("claude-a") == asked, "tier 1 keeps the keep")
        await rig.advance(by: 1740)
        #expect(try rig.stored("claude-a")?["tier"] as? Int == 2)
        #expect(try rig.storedKeepUntil("claude-a") == asked, "tier 2 keeps the keep")

        rig.registry.ledger.detach(connectionID: caller.connectionID)
        #expect(rig.registry.ledger.record(for: "claude-a")?.keepUntil == asked)
        #expect(try rig.storedKeepUntil("claude-a") == asked, "7 days out after the detach")
        #expect(try rig.stored("claude-a")?["tier"] as? Int == 2)

        // A relaunch two days later that does not know the session yet keeps its record: its keep time is ahead.
        let relaunch = rig.recordsFile()
        #expect(relaunch.pruneUnknown(known: [], now: rig.time.now.addingTimeInterval(2 * Self.day)) == 0)
        #expect(try rig.stored("claude-a") != nil)
        #expect(relaunch.pruneUnknown(known: [], now: asked.addingTimeInterval(1)) == 1)
        #expect(try rig.stored("claude-a") == nil, "gone once its keep time passed")
    }

    @Test("a detach writes the detached end when the keep time reaches past the keep; a session with no keep is not written at its detach")
    func detachWritesTheEnd() async throws {
        let rig = try IdleRig()
        defer { rig.remove() }
        let kept = rig.attach("claude-kept")
        let plain = rig.attach("claude-plain", parentPID: 4100)
        let start = rig.time.now
        _ = try await rig.registry.keepSession(forDays: 1, for: kept)
        #expect(try rig.storedKeepUntil("claude-kept") == start.addingTimeInterval(Self.day))
        rig.time.advance(by: 20 * 3_600)
        rig.registry.ledger.detach(connectionID: kept.connectionID)
        #expect(try rig.storedKeepUntil("claude-kept") == rig.time.now.addingTimeInterval(Self.day), "the detach plus the keep time, later than the keep")

        rig.registry.ledger.detach(connectionID: plain.connectionID)
        #expect(try rig.stored("claude-plain") == nil, "no keep, nothing written at the detach")
    }

    @Test("a SessionStart hook that moves the helper to a new session writes the old session's record when it has a keep")
    func hookMoveWritesTheEnd() async throws {
        let rig = try IdleRig()
        defer { rig.remove() }
        let caller = rig.attach("claude-old")
        let asked = rig.time.now.addingTimeInterval(3 * Self.day)
        _ = try await rig.registry.keepSession(forDays: 3, for: caller)
        rig.time.advance(by: 60)
        let event = SessionStartEvent(sessionID: "claude-new", source: "clear", currentDirectory: "/work/project", transcriptPath: nil,
                                      ancestorPIDs: [4001, 4000])
        #expect(rig.registry.ledger.applySessionStart(event).outcome == .rebound)
        #expect(rig.registry.ledger.record(for: "claude-old")?.state == .detached)
        #expect(try rig.storedKeepUntil("claude-old") == asked)
        let recorded = try #require(try rig.stored("claude-old")?["recorded_at"] as? String)
        #expect(ISO8601DateFormatter().date(from: recorded) == rig.time.now, "written again at the move")
    }

    @Test("the menu's keep keeps the tier the record has on disk")
    func menuKeepKeepsTier() async throws {
        let rig = try IdleRig()
        defer { rig.remove() }
        let caller = rig.attach("claude-a")
        _ = try await rig.registry.openTab(for: caller)
        rig.call("claude-a")
        await rig.advance(by: 60)
        #expect(try rig.stored("claude-a")?["tier"] as? Int == 1)
        rig.registry.ledger.detach(connectionID: caller.connectionID)
        #expect(try rig.storedKeepUntil("claude-a") == nil, "no keep: the tier 1 record while attached is not rewritten at the detach")
        let until = rig.time.now.addingTimeInterval(7 * Self.day)
        #expect(rig.registry.keepSession(ofClaudeSession: "claude-a", until: until) == until)
        #expect(try rig.stored("claude-a")?["tier"] as? Int == 1, "the keep did not turn tier 1 into 0")
        #expect(try rig.storedKeepUntil("claude-a") == until)
    }

    @Test("navigate takes an optional keep_days, an integer with a one-sentence description; no other tool has it")
    func schema() throws {
        let schema = try #require(V1Tool.navigate.definition.inputSchema.objectValue)
        let property = try #require(schema["properties"]?.objectValue?["keep_days"]?.objectValue)
        #expect(property["type"] == "integer")
        let description = try #require(property["description"]?.stringValue)
        #expect(description == "Only when the person asks to keep this session longer: the days from now, up to 30, to keep it if Claude Code disconnects.")
        #expect(schema["required"] == nil)
        for tool in V1Tool.allCases where tool != .navigate {
            #expect(tool.definition.inputSchema.objectValue?["properties"]?.objectValue?["keep_days"] == nil, "\(tool)")
        }
    }
}
