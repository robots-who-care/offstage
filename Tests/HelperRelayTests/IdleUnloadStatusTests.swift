import Foundation
import RelayWire
import Testing

@testable import HelperRelay

@Suite("status and --dev-idle: idle tier 2 and the loaded-session cap (ofs-3jg.8, ofs-3jg.11)")
struct IdleUnloadStatusTests {
    private static let at = Date(timeIntervalSince1970: 1_797_508_800)
    private static let standard = SessionIdleStatus.Timeouts(tier1Seconds: 60, tier2Seconds: 1_800, tier3Seconds: 28_800, source: "standard")

    @Test("--dev-idle takes cap=<n> and cap=default, and nothing else that starts with cap=")
    func capCommand() {
        #expect(HelperCommands.idleCommand(value: "cap=2", sessionID: "abc") == "dev-idle=cap=2:abc")
        #expect(HelperCommands.idleCommand(value: "cap=default", sessionID: "abc") == "dev-idle=cap=default:abc")
        for value in ["cap=", "cap=0", "cap=-1", "cap=two", "cap=1.5", "cap"] {
            #expect(HelperCommands.idleCommand(value: value, sessionID: "abc") == nil, "\(value)")
        }
    }

    @Test("the app-wide section and a session's last tier 2 and restore round-trip under snake_case keys, and an app without them invents nothing")
    func roundTrips() throws {
        let unload = IdleUnloadStatus(
            loadedSessionCap: 10, capSource: "standard", loadedSessions: 3, unloadedSessions: 1,
            restores: .init(count: 4, p50Milliseconds: 120, p95Milliseconds: 310, lastMilliseconds: 90),
            lastCapRelease: .init(at: Self.at, released: "abc", loading: "def", reason: "the reason"), recordsProblem: nil)
        let json = StatusJSON.string(from: unload)
        for key in ["loaded_session_cap", "cap_source", "loaded_sessions", "unloaded_sessions", "p50_ms", "p95_ms", "last_ms", "last_cap_release"] {
            #expect(json.contains("\"\(key)\""), "missing \(key)")
        }
        #expect(try StatusJSON.decode(IdleUnloadStatus.self, from: json) == unload)

        let idle = SessionIdleStatus(
            state: .done, idleSince: Self.at, timeouts: Self.standard, unloaded: true,
            lastTier2: .init(at: Self.at, cause: "idle", idleSeconds: 1_800, released: ["t1"], kept: [.init(tab: "t2", reason: "a confirm is held")],
                             elapsedMilliseconds: 12),
            lastRestore: .init(at: Self.at, elapsedMilliseconds: 140, tabs: [.init(tab: "t1", outcome: "history")]))
        let idleJSON = StatusJSON.string(from: idle)
        for key in ["unloaded", "last_tier2", "last_restore", "elapsed_ms", "idle_seconds"] {
            #expect(idleJSON.contains("\"\(key)\""), "missing \(key)")
        }
        #expect(try StatusJSON.decode(SessionIdleStatus.self, from: idleJSON) == idle)
        let plain = SessionIdleStatus(state: .notStarted, timeouts: Self.standard)
        let plainJSON = StatusJSON.string(from: plain)
        #expect(!plainJSON.contains("unloaded") && !plainJSON.contains("last_tier2") && !plainJSON.contains("last_restore"))
    }

    @Test("the listing shows the cap, the restore times, the last cap choice, and a session's unload, tier 2 and restore")
    func listing() {
        let unload = IdleUnloadStatus(
            loadedSessionCap: 2, capSource: "dev", loadedSessions: 2, unloadedSessions: 1,
            restores: .init(count: 4, p50Milliseconds: 120, p95Milliseconds: 310, lastMilliseconds: 90),
            lastCapRelease: .init(at: Self.at, released: "abc", loading: "def", reason: "2 other sessions have pages loaded"))
        #expect(StatusRenderer.idleUnloadLines(of: unload) == [
            "Idle unload: 2 session(s) loaded of a cap of 2 (dev), 1 unloaded; restores 4, p50 120 ms, p95 310 ms, last 90 ms",
            "  last cap choice: 2 other sessions have pages loaded",
        ])
        let idle = SessionIdleStatus(
            state: .done, idleSince: Self.at, timeouts: Self.standard, unloaded: true,
            lastTier2: .init(at: Self.at, cause: "idle", idleSeconds: 1_800, released: ["t1"], kept: [.init(tab: "t2", reason: "a confirm is held")],
                             elapsedMilliseconds: 12),
            lastRestore: .init(at: Self.at, elapsedMilliseconds: 140, tabs: [
                .init(tab: "t1", outcome: "history"), .init(tab: "t3", outcome: "failed", problem: "its page did not load (it took too long)"),
            ]))
        let lines = StatusRenderer.idleLines(of: idle)
        #expect(lines.contains("  unloaded by idle tier 2: the next call restores its tabs"), "\(lines)")
        #expect(lines.contains("  last idle tier 2: 2026-12-17T12:00:00Z after 1800.0 s idle, 1 tab(s) recorded and released in 12 ms, 1 kept"), "\(lines)")
        #expect(lines.contains("    tab t2 kept: a confirm is held"), "\(lines)")
        #expect(lines.contains("  last restore: 2026-12-17T12:00:00Z, 1 of 2 tab(s) in 140 ms"), "\(lines)")
        #expect(lines.contains("    tab t3 failed: its page did not load (it took too long)"), "\(lines)")
        #expect(!lines.contains { $0.contains("tab t1 history") }, "a tab that came back whole is not listed: \(lines)")
    }
}
