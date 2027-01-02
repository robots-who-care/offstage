import Foundation
import MCPTools
import OffstageEngine
import RelayWire
import Synchronization
import Testing
@testable import MCPHost

/// WebContent crash recovery in the registry (ofs-3jg.13), over a `RecordingEngine` that reports crashed tabs: the next call
/// that touches the session's tabs reloads them first, and its reply starts with one note.
@Suite("WebContent crash recovery in the registry (ofs-3jg.13)")
struct CrashRecoveryRegistryTests {
    private let engine = RecordingEngine()
    private let registry: SessionRegistry

    init() {
        registry = SessionRegistry(engine: engine, ledger: AttachmentLedger())
    }

    private func attach(_ id: String) -> CallerIdentity {
        let attachment = registry.ledger.attach(.fake(session: id))
        return CallerIdentity(claudeSessionID: id, projectDirectory: "/work/project", connectionID: attachment.connectionID)
    }

    @Test("the next call reloads a crashed tab first and its reply carries the note once, naming the tab and what was lost")
    func noteOnce() async throws {
        let caller = attach("claude-a")
        let tab = try await registry.openTab(for: caller)
        #expect(await registry.takeLeadingNotices(for: caller).isEmpty, "nothing crashed, nothing said")
        await engine.crash(tab)
        let target = try await registry.resolveTab(for: caller, requested: nil)
        #expect(target.tab == tab, "the same tab id")
        let notes = await registry.takeLeadingNotices(for: caller)
        #expect(notes.count == 1)
        let note = try #require(notes.first)
        #expect(note.hasPrefix("The process of this session's tab \(tab.rawValue) ended (a crash, or the system reclaiming its memory)"), "\(note)")
        #expect(note.contains("Offstage reloaded it for this call: same tab id, same address, same logins, with back and forward history"))
        #expect(note.contains("script state, a single-page app's in-memory route, text typed into form fields"))
        #expect(await registry.takeLeadingNotices(for: caller).isEmpty, "said once")
        _ = try await registry.resolveTab(for: caller, requested: nil)
        #expect(await registry.takeLeadingNotices(for: caller).isEmpty, "a call after the recovery says nothing")
    }

    @Test("tabs list reloads a crashed tab too; a tab that did not load or came back without history says so")
    func listAndShortOutcomes() async throws {
        let caller = attach("claude-a")
        let (first, second) = try await (registry.openTab(for: caller), registry.openTab(for: caller))
        await engine.crash(first, recoversAs: .address)
        await engine.crash(second, recoversAs: .failed)
        let entries = try await registry.listTabs(for: caller)
        #expect(entries.map(\.id) == [first.rawValue, second.rawValue])
        let note = try #require(await registry.takeLeadingNotices(for: caller).first)
        #expect(note.contains("this session's tabs \(first.rawValue), \(second.rawValue)"), "\(note)")
        #expect(note.contains("Tab \(first.rawValue) reopened at its address without its back and forward history."))
        #expect(note.contains("Tab \(second.rawValue) is open but its page did not load: its page did not load (a network or load error)."))
    }

    @Test("a session that did not crash is not told anything when another one did")
    func otherSessionsUntouched() async throws {
        let one = attach("claude-a"), two = attach("claude-b")
        let (tabOne, _) = try await (registry.openTab(for: one), registry.openTab(for: two))
        await engine.crash(tabOne)
        _ = try await registry.resolveTab(for: two, requested: nil)
        #expect(await registry.takeLeadingNotices(for: two).isEmpty)
    }

    private final class Lines: Sendable {
        private let lines = Mutex<[String]>([])
        var all: [String] { lines.withLock { $0 } }
        func add(_ line: String) { lines.withLock { $0.append(line) } }
    }

    @Test("a call that arrives while another call's recovery reloads the tab waits for it and shares it: the engine is asked once, and the note comes once")
    func concurrentCallsShareOneRecovery() async throws {
        let caller = attach("claude-a")
        let tab = try await registry.openTab(for: caller)
        await engine.crash(tab)
        await engine.pauseRecoveries()
        let asksBefore = await engine.recoveryAsks
        let first = Task { try await registry.resolveTab(for: caller, requested: nil) }
        // The first call's recovery has taken the tab's mark and stops before its loads end, as the real engine's loads run.
        await engine.recoveryPaused()
        let ended = Lines()
        let second = Task { () -> TabTarget in
            defer { ended.add("second") }
            return try await registry.resolveTab(for: caller, requested: tab.rawValue)
        }
        // A moment for the second call to reach the registry before the recovery goes on; it passes in either order.
        try await Task.sleep(for: .milliseconds(20))
        #expect(ended.all.isEmpty, "the second call went on while the first call's recovery was still reloading the tab")
        await engine.resumeRecovery()
        let (one, two) = try await (first.value, second.value)
        #expect(one.tab == tab && two.tab == tab)
        #expect(await engine.recoveryAsks == asksBefore + 1, "the second call started a recovery of its own")
        let notes = await registry.takeLeadingNotices(for: caller)
        #expect(notes.count == 1 && notes.first?.hasPrefix("The process of this session's tab \(tab.rawValue) ended") == true, "\(notes)")
    }

    @Test("tabs close on a crashed tab closes it without reloading it first, and no note names it")
    func closeSkipsRecovery() async throws {
        let caller = attach("claude-a")
        let (kept, closed) = try await (registry.openTab(for: caller), registry.openTab(for: caller))
        await engine.crash(closed)
        let asksBefore = await engine.recoveryAsks
        try await registry.closeTab(closed.rawValue, for: caller)
        #expect(await engine.recoveryAsks == asksBefore, "the close asked for a recovery")
        #expect(await registry.takeLeadingNotices(for: caller).isEmpty)
        #expect(try await registry.listTabs(for: caller).map(\.id) == [kept.rawValue])
        #expect(await registry.takeLeadingNotices(for: caller).isEmpty, "the closed tab was reloaded later")
    }

    @Test("status counts the page processes that ended on their own")
    func statusCount() {
        let before = registry.idleUnloadStatus().webContentCrashes ?? 0
        WebContentCrashTally.note()
        #expect((registry.idleUnloadStatus().webContentCrashes ?? 0) >= before + 1)
    }
}
