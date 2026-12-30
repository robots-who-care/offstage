import Foundation
import MCPTools
import RelayWire
import Synchronization
import Testing
@testable import MCPHost

/// Detached sessions end when their keep time runs out (ofs-0uj): the pass the app runs every minute and when the keep time
/// changes, over a registry with a hand-moved clock and a keep time the test changes.
private final class Keep: Sendable {
    private let seconds = Mutex<TimeInterval>(3_600)
    var current: TimeInterval { seconds.withLock { $0 } }
    func set(_ new: TimeInterval) { seconds.withLock { $0 = new } }
}

private final class RemovedFolders: SpillPruning {
    private let keys = Mutex<[String]>([])
    var removed: [String] { keys.withLock { $0 } }
    func removeSessionFolder(forKey key: String, activeKeys: Set<String>) { keys.withLock { $0.append(key) } }
}

private final class Shown: Sendable {
    private let ids = Mutex<Set<String>>([])
    func set(_ id: String, _ shown: Bool) { ids.withLock { if shown { $0.insert(id) } else { $0.remove(id) } } }
    func contains(_ id: String) -> Bool { ids.withLock { $0.contains(id) } }
}

private final class Lines: Sendable {
    private let all = Mutex<[String]>([])
    var lines: [String] { all.withLock { $0 } }
    func add(_ line: String) { all.withLock { $0.append(line) } }
}

private struct SweepRig {
    let engine = RecordingEngine()
    let clock = TestClock()
    let keep = Keep()
    let shown = Shown()
    let spill = RemovedFolders()
    let log = Lines()
    let registry: SessionRegistry
    let sweeper: DetachedSessionSweeper

    init() {
        let clock = clock, keep = keep, shown = shown, log = log
        let spill = spill
        registry = SessionRegistry(
            engine: engine, ledger: AttachmentLedger(detachedRetention: { keep.current }, now: { clock.now }), spill: spill)
        sweeper = DetachedSessionSweeper(registry: registry, isShown: { shown.contains($0) }, log: { log.add($0) })
    }

    @discardableResult
    func attach(_ id: String, reconnect: Bool = false) -> CallerIdentity {
        let attachment = registry.ledger.attach(.fake(session: id, reconnect: reconnect))
        return CallerIdentity(claudeSessionID: id, projectDirectory: "/work/project", connectionID: attachment.connectionID)
    }

    func detach(_ caller: CallerIdentity) { registry.ledger.detach(connectionID: caller.connectionID) }
    func record(_ id: String) -> AttachmentLedger.SessionRecord? { registry.ledger.record(for: id) }
}

@Suite("Detached sessions end after the keep time (ofs-0uj)")
struct DetachedSessionSweeperTests {
    @Test("a detached session ends once the keep time has passed, unloading its browser and pruning its spill folder")
    func endsAfterKeepTime() async throws {
        let rig = SweepRig()
        let caller = rig.attach("claude-a")
        let session = try await rig.registry.engineSession(for: caller)
        rig.detach(caller)

        rig.clock.advance(by: 3_599)
        #expect(await rig.sweeper.sweep().ended.isEmpty)
        #expect(rig.record("claude-a") != nil)
        rig.clock.advance(by: 1)
        let sweep = await rig.sweeper.sweep()
        #expect(sweep.ended == ["claude-a"] && sweep.kept == 0)
        #expect(rig.record("claude-a") == nil)
        #expect(await rig.engine.unloaded == [session])
        #expect(rig.spill.removed == ["claude-a"])
    }

    @Test("an attached session is never ended, and a reattach before the time keeps the session for a new keep time")
    func reattachKeeps() async throws {
        let rig = SweepRig()
        rig.attach("claude-live")
        let first = rig.attach("claude-back")
        rig.detach(first)
        rig.clock.advance(by: 3_000)
        let second = rig.attach("claude-back", reconnect: true)
        rig.clock.advance(by: 3_000)
        #expect(await rig.sweeper.sweep().ended.isEmpty, "attached sessions are past the time and stay")
        #expect(rig.record("claude-live")?.state == .attached && rig.record("claude-back")?.state == .attached)

        // Detached again: the keep time counts from this detach, not the first.
        rig.detach(second)
        rig.clock.advance(by: 3_599)
        #expect(await rig.sweeper.sweep().ended.isEmpty)
        rig.clock.advance(by: 1)
        #expect(await rig.sweeper.sweep().ended == ["claude-back"])
        #expect(rig.record("claude-live") != nil)
    }

    @Test("a session shown in a reveal window is not ended until it is hidden")
    func shownSessionWaits() async throws {
        let rig = SweepRig()
        let caller = rig.attach("claude-a")
        rig.detach(caller)
        rig.shown.set("claude-a", true)
        rig.clock.advance(by: 7_200)

        let held = await rig.sweeper.sweep()
        #expect(held.ended.isEmpty && held.skippedShown == 1 && held.kept == 1)
        #expect(rig.record("claude-a") != nil)
        rig.shown.set("claude-a", false)
        #expect(await rig.sweeper.sweep().ended == ["claude-a"])
        #expect(rig.record("claude-a") == nil)
    }

    @Test("a changed keep time applies to sessions already detached: shorter ends them, longer holds them; an extension is never cut")
    func settingChangeTakesEffect() async throws {
        let rig = SweepRig()
        let a = rig.attach("claude-a")
        let b = rig.attach("claude-b")
        let c = rig.attach("claude-c")
        let extended = rig.clock.now.addingTimeInterval(10_000)
        _ = try await rig.registry.extendKeep(until: extended, for: c)
        for caller in [a, b, c] { rig.detach(caller) }

        rig.clock.advance(by: 1_800)
        rig.keep.set(1_200)
        let shorter = await rig.sweeper.keepTimeChanged()
        #expect(Set(shorter.ended) == ["claude-a", "claude-b"], "detached 1800 s ago, kept for 1200 s now")
        #expect(rig.record("claude-c") != nil, "the extension stands")
        #expect(rig.record("claude-c")?.keepUntil == extended)

        let d = rig.attach("claude-d")
        rig.detach(d)
        rig.clock.advance(by: 1_000)
        rig.keep.set(86_400)
        let longer = await rig.sweeper.keepTimeChanged()
        #expect(longer.ended.isEmpty)
        #expect(rig.record("claude-d")?.keepUntil == rig.clock.now.addingTimeInterval(-1_000 + 86_400))
        rig.clock.advance(by: 3_600)
        #expect(await rig.sweeper.sweep().ended.isEmpty, "the longer time holds it past the old one")
    }

    @Test("the log carries counts only, and a quiet pass says nothing")
    func logsCountsOnly() async throws {
        let rig = SweepRig()
        let caller = rig.attach("claude-secret-name")
        rig.detach(caller)
        await rig.sweeper.sweep()
        #expect(rig.log.lines.isEmpty)
        rig.clock.advance(by: 4_000)
        await rig.sweeper.sweep()
        #expect(rig.log.lines == ["sessions: keep time pass ended 1, left 0 shown, 0 still kept"])
        await rig.sweeper.keepTimeChanged()
        #expect(rig.log.lines.last == "sessions: keep time pass ended 0, left 0 shown, 0 still kept, 0 end dates changed")
        #expect(!rig.log.lines.joined().contains("claude-secret-name"))
    }

    @Test("the status report gives each detached session's end date, and none for an attached one")
    func statusReportField() async throws {
        let rig = SweepRig()
        let attached = rig.attach("claude-live")
        let gone = rig.attach("claude-gone")
        let detachedAt = rig.clock.now
        rig.detach(gone)
        _ = attached

        let report = await StatusReporter(ledger: rig.registry.ledger, registry: rig.registry, commands: nil).report(includeWindows: false)
        let byID = Dictionary(uniqueKeysWithValues: report.sessions.map { ($0.claudeSessionId, $0) })
        #expect(byID["claude-live"]?.endsAt == nil)
        #expect(byID["claude-gone"]?.endsAt == detachedAt.addingTimeInterval(3_600))
        let decoded = try StatusJSON.decode(StatusReport.self, from: report.jsonString())
        #expect(decoded.sessions.first { $0.claudeSessionId == "claude-gone" }?.endsAt?.timeIntervalSince1970
                == detachedAt.addingTimeInterval(3_600).timeIntervalSince1970.rounded(.down))
        #expect(report.jsonString().contains(#""ends_at":""#))

        rig.keep.set(7_200)
        rig.registry.ledger.reapplyRetention()
        let later = await StatusReporter(ledger: rig.registry.ledger, registry: rig.registry, commands: nil).report(includeWindows: false)
        #expect(later.sessions.first { $0.claudeSessionId == "claude-gone" }?.endsAt == detachedAt.addingTimeInterval(7_200))
    }
}
