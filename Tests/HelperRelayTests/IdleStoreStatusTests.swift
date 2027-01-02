import Foundation
import RelayWire
import Testing

@testable import HelperRelay

@Suite("status and --dev-idle: idle tier 3, Unload Now and the relaunch restore (ofs-3jg.10, ofs-3jg.19)")
struct IdleStoreStatusTests {
    private static let at = Date(timeIntervalSince1970: 1_797_508_800)
    private static let standard = SessionIdleStatus.Timeouts(tier1Seconds: 60, tier2Seconds: 1_800, tier3Seconds: 28_800, source: "standard")

    @Test("--dev-idle takes unload, which the app runs as the menu's Unload Now")
    func unloadCommand() {
        #expect(HelperCommands.idleCommand(value: "unload", sessionID: "abc") == "dev-idle=unload:abc")
        #expect(HelperCommands.idleCommand(value: "unload", sessionID: nil) == nil)
        #expect(HelperCommands.idleCommand(value: "unload=now", sessionID: "abc") == nil)
    }

    @Test("a session's store release and last tier 3, and the app's counts, round-trip under snake_case keys; an app without them invents nothing")
    func roundTrips() throws {
        let idle = SessionIdleStatus(
            state: .done, idleSince: Self.at, timeouts: Self.standard, unloaded: true, storeReleased: true,
            lastTier3: .init(at: Self.at, cause: "idle", idleSeconds: 28_800, storeReleased: true, releasedNow: ["t2"],
                             storeShared: true, networkProcess: "kept_for_other_sessions", elapsedMilliseconds: 40))
        let json = StatusJSON.string(from: idle)
        for key in ["store_released", "last_tier3", "released_now", "store_shared", "network_process", "elapsed_ms"] {
            #expect(json.contains("\"\(key)\""), "missing \(key)")
        }
        #expect(try StatusJSON.decode(SessionIdleStatus.self, from: json) == idle)
        let plain = StatusJSON.string(from: SessionIdleStatus(state: .notStarted, timeouts: Self.standard))
        #expect(!plain.contains("store_released") && !plain.contains("last_tier3"))

        let unload = IdleUnloadStatus(loadedSessionCap: 10, capSource: "standard", loadedSessions: 0, unloadedSessions: 2,
                                      storeReleasedSessions: 2, sessionsRestoredAtLaunch: 1)
        let unloadJSON = StatusJSON.string(from: unload)
        #expect(unloadJSON.contains("\"store_released_sessions\"") && unloadJSON.contains("\"sessions_restored_at_launch\""))
        #expect(try StatusJSON.decode(IdleUnloadStatus.self, from: unloadJSON) == unload)
        #expect(!StatusJSON.string(from: IdleUnloadStatus(loadedSessionCap: 10, capSource: "standard", loadedSessions: 0,
                                                          unloadedSessions: 0)).contains("store_released_sessions"))
    }

    @Test("the listing says a session's store is released, how its last tier 3 went, and the app's counts")
    func listing() {
        let idle = SessionIdleStatus(
            state: .done, idleSince: Self.at, timeouts: Self.standard, unloaded: true, storeReleased: true,
            lastTier3: .init(at: Self.at, cause: "unload_now", idleSeconds: 0, storeReleased: true, releasedNow: ["t1", "t2"],
                             networkProcess: "ended", elapsedMilliseconds: 40))
        let lines = StatusRenderer.idleLines(of: idle)
        #expect(lines.contains("  store released (idle tier 3): the next call opens a new browser and restores its tabs"), "\(lines)")
        #expect(!lines.contains { $0.contains("unloaded by idle tier 2") }, "\(lines)")
        #expect(lines.contains("  last idle tier 3: 2026-12-17T12:00:00Z by Unload Now, store released, network process ended, 2 tab(s) released then, in 40 ms"),
                "\(lines)")
        let kept = SessionIdleStatus(
            state: .done, timeouts: Self.standard,
            lastTier3: .init(at: Self.at, cause: "idle", idleSeconds: 28_800, storeReleased: false, kept: [.init(tab: "t1", reason: "it is playing audio")],
                             problem: "a tab had to stay loaded, so the session's store stays with them"))
        let keptLines = StatusRenderer.idleLines(of: kept)
        #expect(keptLines.contains { $0.hasPrefix("  last idle tier 3: 2026-12-17T12:00:00Z after 28800.0 s idle, store kept: a tab had to stay loaded") },
                "\(keptLines)")
        #expect(keptLines.contains("    tab t1 kept: it is playing audio"), "\(keptLines)")

        // The pages tier 3 or Unload Now released are a tier 2 pass with that cause, not an idle one of 0 s.
        let tierTwo = { (cause: String, idleSeconds: Double) in
            StatusRenderer.idleLines(of: SessionIdleStatus(
                state: .done, timeouts: Self.standard,
                lastTier2: .init(at: Self.at, cause: cause, idleSeconds: idleSeconds, released: ["t1"], kept: [], elapsedMilliseconds: 5)))
        }
        #expect(tierTwo("unload_now", 0).contains("  last idle tier 2: 2026-12-17T12:00:00Z by Unload Now, 1 tab(s) recorded and released in 5 ms, 0 kept"),
                "\(tierTwo("unload_now", 0))")
        #expect(tierTwo("tier3", 28_800).contains { $0.hasPrefix("  last idle tier 2: 2026-12-17T12:00:00Z at idle tier 3, after 28800.0 s idle,") },
                "\(tierTwo("tier3", 28_800))")
        #expect(tierTwo("loaded_session_cap", 60).contains { $0.contains(" for the loaded-session cap,") })

        let unload = IdleUnloadStatus(loadedSessionCap: 10, capSource: "standard", loadedSessions: 1, unloadedSessions: 2,
                                      storeReleasedSessions: 2, sessionsRestoredAtLaunch: 1)
        #expect(StatusRenderer.idleUnloadLines(of: unload) == [
            "Idle unload: 1 session(s) loaded of a cap of 10, 2 unloaded",
            "  2 session(s) with their store released (idle tier 3)",
            "  1 session(s) brought back from their records at launch",
        ])
    }
}
