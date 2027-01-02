import Foundation
import RelayWire
import Testing

@testable import HelperRelay

@Suite("offstage-mcp --dev-idle")
struct DevIdleFlagTests {
    @Test("the wire command carries the value and this process's Claude session id")
    func buildsCommand() {
        #expect(HelperCommands.idleCommand(value: "3", sessionID: "abc-123") == "dev-idle=3:abc-123")
        #expect(HelperCommands.idleCommand(value: "2,4.5,9", sessionID: "abc-123") == "dev-idle=2,4.5,9:abc-123")
        #expect(HelperCommands.idleCommand(value: "default", sessionID: "abc-123") == "dev-idle=default:abc-123")
        #expect(HelperCommands.idleCommand(value: "status", sessionID: "abc-123") == "dev-idle=status:abc-123")
    }

    @Test("a value that is not a positive number list, default or status, or a missing session id, builds nothing, and the command exits 64")
    func refusesBadInput() {
        for value in ["", "0", "-3", "soon", "1,,2", "1,2,3,4", "inf", "nan"] {
            #expect(HelperCommands.idleCommand(value: value, sessionID: "abc") == nil, "\(value)")
        }
        #expect(HelperCommands.idleCommand(value: "3", sessionID: nil) == nil)
        #expect(HelperCommands.idleCommand(value: "3", sessionID: "") == nil)
        #expect(HelperCommands.idleForTests("3", environment: [:]) == 64)
    }
}

@Suite("status: a session's idle clock (ofs-3jg.4, ofs-3jg.5)")
struct IdleStatusTests {
    private static let since = Date(timeIntervalSince1970: 1_797_508_800)

    private func session(_ idle: SessionIdleStatus?) -> SessionStatus {
        SessionStatus(claudeSessionId: "abc", projectDirectory: "/work", state: "attached", helperPid: 77, isHelperAlive: true,
                      profile: "default", toolCalls: [:], tabs: [], browser: nil, browserProblem: nil, idle: idle)
    }

    private static let standard = SessionIdleStatus.Timeouts(tier1Seconds: 60, tier2Seconds: 1_800, tier3Seconds: 28_800, source: "standard")

    @Test("the idle state round-trips under snake_case keys, with the last tier 1 and its pages")
    func roundTrips() throws {
        let idle = SessionIdleStatus(
            state: .running, idleSince: Self.since, nextTier: 2, dueAt: Self.since.addingTimeInterval(1_800),
            reached: [.init(tier: 1, at: Self.since.addingTimeInterval(60))], timeouts: Self.standard,
            lastTier1: .init(at: Self.since.addingTimeInterval(60), idleSeconds: 60, tabs: [
                SessionStatus.AutomaticSwitch(tab: "t1", from: "live", to: "hidden", method: "replaced",
                                              reason: "idle tier 1: the session had no call and nothing from the person for 60 s",
                                              willSuspend: true, elapsedMilliseconds: 40),
            ]))
        let json = StatusJSON.string(from: session(idle))
        for key in ["idle_since", "next_tier", "due_at", "tier1_s", "tier2_s", "tier3_s", "last_tier1", "idle_seconds"] {
            #expect(json.contains("\"\(key)\""), "missing \(key)")
        }
        #expect(try StatusJSON.decode(SessionStatus.self, from: json) == session(idle))
        #expect(!StatusJSON.string(from: session(nil)).contains("\"idle\""), "an app without the clock invents nothing")
    }

    @Test("the listing shows each state, the pauses in words, dev timeouts and the last tier 1's pages")
    func listing() {
        let running = SessionIdleStatus(state: .running, idleSince: Self.since, nextTier: 1, dueAt: Self.since.addingTimeInterval(60),
                                        timeouts: Self.standard)
        #expect(StatusRenderer.idleLines(of: running) == ["  idle: since 2026-12-17T12:00:00Z, tier 1 due 2026-12-17T12:01:00Z"])

        let paused = SessionIdleStatus(state: .paused, pausedBecause: [.call, .handoff],
                                       timeouts: .init(tier1Seconds: 3, tier2Seconds: 1_800, tier3Seconds: 28_800, source: "dev"),
                                       lastTier1: .init(at: Self.since, idleSeconds: 3, tabs: [
                                           SessionStatus.AutomaticSwitch(tab: "t1", from: "live", to: "hidden", method: "in-place",
                                                                         reason: nil, willSuspend: false, elapsedMilliseconds: 5),
                                       ]))
        let lines = StatusRenderer.idleLines(of: paused)
        #expect(lines.first?.hasPrefix("  idle: paused (a call in flight, a request_human handoff is open); dev timeouts 3.0 s, 1800.0 s, 28800.0 s") == true, "\(lines)")
        #expect(lines.contains("  last idle tier 1: 2026-12-17T12:00:00Z after 3.0 s idle, 1 page(s) switched"), "\(lines)")
        #expect(lines.contains("    tab t1 live -> hidden in-place, will not suspend"), "\(lines)")

        let notStarted = SessionIdleStatus(state: .notStarted, timeouts: Self.standard)
        #expect(StatusRenderer.idleLines(of: notStarted) == ["  idle: not started (no call has ended yet)"])
        let done = SessionIdleStatus(state: .done, idleSince: Self.since, timeouts: Self.standard)
        #expect(StatusRenderer.idleLines(of: done) == ["  idle: since 2026-12-17T12:00:00Z, every tier reached"])
    }
}
