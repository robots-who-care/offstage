import Foundation
import HostShell
import MCPHost
import RelayWire
import Testing

@testable import Offstage

/// `dev-idle=` (ofs-3jg.4): the hook behind `offstage-mcp --dev-idle`, which gives one session its own idle timeouts.
@MainActor
@Suite("Dev idle command")
struct DevIdleCommandTests {
    /// Records what the command routed to the registry.
    private final class Routed: @unchecked Sendable {
        private let lock = NSLock()
        private var calls: [String] = []
        func record(_ call: String) { lock.withLock { calls.append(call) } }
        var all: [String] { lock.withLock { calls } }
    }

    private struct HookFailure: Error, CustomStringConvertible { var description: String }

    private nonisolated static let dueAt = Date(timeIntervalSince1970: 1_800_000_003)

    private func commands(hooksAreEnabled: Bool, routed: Routed, failure: String? = nil) -> AppHostCommands {
        AppHostCommands(
            shell: HostShell(stateDirectory: StateDirectory(root: URL(fileURLWithPath: "/nonexistent-offstage-test")), version: "test"),
            version: "test", hooksAreEnabled: { hooksAreEnabled },
            sessionHooks: AppHostCommands.SessionHooks(
                useStore: { _, _ in }, endSession: { _ in },
                idle: { request, session in
                    routed.record("\(request) \(session)")
                    if let failure { throw HookFailure(description: failure) }
                    return SessionIdleStatus(
                        state: .running, idleSince: Date(timeIntervalSince1970: 1_800_000_000), nextTier: 1, dueAt: Self.dueAt,
                        timeouts: SessionIdleStatus.Timeouts(tier1Seconds: 3, tier2Seconds: 1_800, tier3Seconds: 28_800, source: "dev"))
                }))
    }

    @Test("dev-idle fails closed when the build is not Apple Development signed, and routes nothing")
    func refusedWithoutDevHooks() {
        let routed = Routed()
        let answer = commands(hooksAreEnabled: false, routed: routed).answer(command: "dev-idle=3:claude-1")
        #expect(answer == #"{"error":"dev hooks are disabled in this build"}"#)
        #expect(routed.all.isEmpty)
    }

    @Test("dev-idle routes the parsed request and the Claude session id, and answers with the idle state in ISO 8601 dates")
    func routes() throws {
        let routed = Routed()
        let target = commands(hooksAreEnabled: true, routed: routed)
        let answer = try #require(target.answer(command: "dev-idle=3:id:with:colons"))
        let object = try #require(try JSONSerialization.jsonObject(with: Data(answer.utf8)) as? [String: Any])
        let idle = try #require(object["idle"] as? [String: Any], "\(answer)")
        #expect(idle["state"] as? String == "running" && idle["next_tier"] as? Int == 1)
        #expect(idle["due_at"] as? String == ISO8601DateFormatter().string(from: Self.dueAt), "\(answer)")
        #expect((idle["timeouts"] as? [String: Any])?["tier1_s"] as? Double == 3)
        _ = target.answer(command: "dev-idle=default:claude-1")
        _ = target.answer(command: "dev-idle=status:claude-1")
        _ = target.answer(command: "dev-idle=1,2,3:claude-1")
        #expect(routed.all.count == 4)
        #expect(routed.all[0].hasSuffix(" id:with:colons") && routed.all[0].hasPrefix("set("))
        #expect(routed.all[1] == "standard claude-1" && routed.all[2] == "status claude-1")
    }

    @Test("a bad value or a missing session id is an error and routes nothing")
    func malformed() {
        let routed = Routed()
        let target = commands(hooksAreEnabled: true, routed: routed)
        for command in ["dev-idle=", "dev-idle=3", "dev-idle=3:", "dev-idle=0:claude-1", "dev-idle=5,4:claude-1", "dev-idle=soon:claude-1",
                        "dev-idle=86401:claude-1", "dev-idle=1,2,3,4:claude-1", "dev-idle=cap=0:claude-1", "dev-idle=cap=101:claude-1",
                        "dev-idle=cap=many:claude-1"] {
            #expect(target.answer(command: command)?.contains("dev-idle needs") == true, "\(command)")
        }
        #expect(routed.all.isEmpty)
    }

    @Test("dev-idle routes the loaded-session cap and its default (ofs-3jg.8)")
    func routesCap() {
        let routed = Routed()
        let target = commands(hooksAreEnabled: true, routed: routed)
        #expect(target.answer(command: "dev-idle=cap=2:claude-1")?.contains("\"idle\"") == true)
        _ = target.answer(command: "dev-idle=cap=default:claude-1")
        #expect(routed.all == ["cap(Optional(2)) claude-1", "cap(nil) claude-1"])
    }

    @Test("dev-idle routes unload, the menu's Unload Now (ofs-3jg.10), and a refusal comes back as an error")
    func routesUnload() {
        let routed = Routed()
        #expect(commands(hooksAreEnabled: true, routed: routed).answer(command: "dev-idle=unload:claude-1")?.contains("\"idle\"") == true)
        #expect(routed.all == ["unloadNow claude-1"])
        let refused = commands(hooksAreEnabled: true, routed: Routed(), failure: "Unload Now was refused: a call is running")
            .answer(command: "dev-idle=unload:claude-1")
        #expect(refused == #"{"error":"Unload Now was refused: a call is running"}"#)
    }

    @Test("a failed request comes back as an error with the reason")
    func failure() {
        let answer = commands(hooksAreEnabled: true, routed: Routed(), failure: "no Offstage session").answer(command: "dev-idle=status:claude-1")
        #expect(answer == #"{"error":"no Offstage session"}"#)
    }
}
