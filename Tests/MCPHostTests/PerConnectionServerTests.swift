import Credentials
import Foundation
import MCP
@testable import MCPTools
import RelayWire
import Synchronization
import Testing
@testable import MCPHost

/// Waits for the person's approval, as sign_in does before a login's first fill (ofs-ml8.8), and answers with the outcome.
private struct ApprovingHandler: ToolHandling {
    let approvals: PersonApprovals

    func handle(_ call: ToolCall) async throws -> CallTool.Result {
        let outcome = await approvals.ask(ApprovalRequest(session: call.caller.claudeSessionID ?? "", subject: "login:x", prompt: "?"))
        return .text(outcome == .allowed(.allowForSession) ? "allowed for the session" : "not allowed")
    }
}

/// Waits on the password manager's approval as sign_in and fill_totp do (ofs-ml8.7): an `ApprovalWait` made as those tools
/// make it, so its marks are the ones the server bound for the call, and one span reported for the calling task that lasts
/// until the test lets it end.
private struct PasswordManagerWaitHandler: ToolHandling {
    final class Release: Sendable {
        private let released = Mutex(false)
        func open() { released.withLock { $0 = true } }
        func wait() async {
            let backstop = ContinuousClock.now + .seconds(20)
            while !released.withLock({ $0 }), ContinuousClock.now < backstop { try? await Task.sleep(for: .milliseconds(10)) }
        }
    }

    let release: Release

    func handle(_ call: ToolCall) async throws -> CallTool.Result {
        let wait = ApprovalWait()
        await wait.run { await ApprovalWaitReport.span({ await release.wait() }, end: { .answered }) }
        return .text(wait.line ?? "no wait")
    }
}

/// Reports progress twice, as request_human does while it waits (ofs-ml8.6), then answers.
private struct ProgressingHandler: ToolHandling {
    func handle(_ call: ToolCall) async throws -> CallTool.Result {
        await ToolProgress.report?(15, 600, "first")
        await ToolProgress.report?(30, nil, "second")
        return .text("done")
    }
}

/// Answers with who is calling, after a pause that makes concurrent calls interleave.
private struct WhoAmIHandler: ToolHandling {
    func handle(_ call: ToolCall) async throws -> CallTool.Result {
        try await Task.sleep(for: .milliseconds(Int.random(in: 1...15)))
        let marker = call.arguments["marker"]?.stringValue ?? ""
        return .text("\(call.caller.claudeSessionID ?? "none")|\(call.caller.connectionID)|\(call.tool.rawValue)|\(marker)")
    }
}

@Suite("One server per connection")
struct PerConnectionServerTests {
    private let params = #"{"protocolVersion":"2025-11-25","capabilities":{},"clientInfo":{"name":"fake-claude","version":"1"}}"#

    private func resultText(_ response: JSONFrame) -> String {
        let result = response.object["result"] as? [String: Any]
        return ((result?["content"] as? [[String: Any]])?.first?["text"] as? String) ?? "no text: \(response.object)"
    }

    private func connect(_ fixture: HostFixture, session: String) async throws -> FakeHelper {
        let helper = fixture.connectHelper()
        _ = await helper.sayHello(.fake(session: session))
        _ = try await helper.request(id: 0, method: "initialize", params: params)
        helper.send(#"{"jsonrpc":"2.0","method":"notifications/initialized"}"#)
        return helper
    }

    @Test("two concurrent clients each get their own server and their calls never cross")
    func callsNeverCross() async throws {
        let fixture = HostFixture(handler: WhoAmIHandler())
        let alpha = try await connect(fixture, session: "alpha")
        let bravo = try await connect(fixture, session: "bravo")

        async let alphaResults = calls(from: alpha, session: "alpha", tool: "navigate")
        async let bravoResults = calls(from: bravo, session: "bravo", tool: "read")
        let (fromAlpha, fromBravo) = try await (alphaResults, bravoResults)

        #expect(fromAlpha.count == 25 && fromBravo.count == 25)
        #expect(Set(fromAlpha.map { $0.split(separator: "|")[0] }) == ["alpha"])
        #expect(Set(fromBravo.map { $0.split(separator: "|")[0] }) == ["bravo"])
        #expect(Set(fromAlpha.map { $0.split(separator: "|")[2] }) == ["navigate"])
        #expect(Set(fromBravo.map { $0.split(separator: "|")[2] }) == ["read"])
        let connectionsSeen = Set((fromAlpha + fromBravo).map { $0.split(separator: "|")[1] })
        #expect(connectionsSeen.count == 2)

        let sessions = Dictionary(uniqueKeysWithValues: fixture.ledger.snapshot().sessions.map { ($0.claudeSessionID, $0.calls) })
        #expect(sessions["alpha"] == ["navigate": 25])
        #expect(sessions["bravo"] == ["read": 25])
    }

    /// Sends 25 calls at once and returns each result's text, checked against the marker it carried.
    private func calls(from helper: FakeHelper, session: String, tool: String) async throws -> [String] {
        try await withThrowingTaskGroup(of: String.self) { group in
            for index in 1...25 {
                group.addTask {
                    let marker = "\(session)-\(index)"
                    let response = try await helper.request(
                        id: 100 + index, method: "tools/call",
                        params: #"{"name":"\#(tool)","arguments":{"marker":"\#(marker)"}}"#)
                    let text = resultText(response)
                    #expect(text.hasSuffix("|" + marker))
                    return text
                }
            }
            return try await group.reduce(into: []) { $0.append($1) }
        }
    }

    @Test("a fixed-time wait is counted under wait_fixed instead of wait, so the session's total stays one per call (ofs-vhe.20)")
    func fixedWaitCountedApart() async throws {
        let fixture = HostFixture(handler: WhoAmIHandler())
        let helper = try await connect(fixture, session: "delta")
        _ = try await helper.request(id: 1, method: "tools/call", params: #"{"name":"wait","arguments":{"timeMs":500}}"#)
        _ = try await helper.request(id: 2, method: "tools/call", params: #"{"name":"wait","arguments":{"text":"Saved"}}"#)
        _ = try await helper.request(id: 3, method: "tools/call", params: #"{"name":"wait","arguments":{"timeMs":200,"tab":"tab-1"}}"#)
        let calls = fixture.ledger.snapshot().sessions.first { $0.claudeSessionID == "delta" }?.calls
        #expect(calls == ["wait_fixed": 2, "wait": 1])
        #expect(calls?.values.reduce(0, +) == 3)
    }

    @Test("the activity is held only while a call runs, once however many overlap")
    func activityOnlyDuringCalls() async throws {
        let counter = ActivityCounter()
        let activity = ToolCallActivity(begin: { counter.begin($0) }, end: { counter.end($0) })
        let fixture = HostFixture(handler: WhoAmIHandler(), activity: activity)
        let helper = try await connect(fixture, session: "alpha")
        #expect(counter.snapshot == (began: 0, ended: 0))

        async let first = helper.request(id: 1, method: "tools/call", params: #"{"name":"read","arguments":{}}"#)
        async let second = helper.request(id: 2, method: "tools/call", params: #"{"name":"read","arguments":{}}"#)
        _ = try await (first, second)
        #expect(await waitFor { counter.snapshot.ended == counter.snapshot.began && counter.snapshot.began >= 1 })
        #expect(activity.callsInFlight == 0)
        #expect(counter.reasons.allSatisfy { $0.hasPrefix("Offstage") })
    }

    @Test("a call waiting for the person's approval counts as waiting for the human, which the menu shows as needs you (ofs-ml8.8)")
    func approvalWaitIsHumanWait() async throws {
        let approvals = PersonApprovals()
        let fixture = HostFixture(handler: ApprovingHandler(approvals: approvals))
        let helper = try await connect(fixture, session: "echo")
        async let reply = helper.request(id: 1, method: "tools/call", params: #"{"name":"sign_in","arguments":{}}"#)
        #expect(await waitFor { !approvals.pending().isEmpty })
        #expect(await waitFor { fixture.activity.callsBySession()["echo"]?.waitingForHuman == 1 })
        #expect(fixture.activity.callsBySession()["echo"]?.working == 0)
        let id = try #require(approvals.pending().first).id
        approvals.answer(id, with: .allowForSession)
        #expect(resultText(try await reply) == "allowed for the session")
        #expect(await waitFor { fixture.activity.callsInFlight == 0 })
    }

    @Test("a call waiting on the password manager's approval is counted as such through the server's own bindings, and no longer once the wait ends (ofs-ml8.30)")
    func passwordManagerWaitCounted() async throws {
        let release = PasswordManagerWaitHandler.Release()
        let fixture = HostFixture(handler: PasswordManagerWaitHandler(release: release))
        let helper = try await connect(fixture, session: "foxtrot")
        async let reply = helper.request(id: 1, method: "tools/call", params: #"{"name":"sign_in","arguments":{}}"#)
        // The record's grace (1 s) passes before the wait counts.
        #expect(await waitFor(within: .seconds(10)) { fixture.activity.callsBySession()["foxtrot"]?.waitingForPasswordManager == 1 })
        #expect(fixture.activity.callsBySession()["foxtrot"]?.waitingForHuman == 1, "a password-manager wait is a wait on the person")
        release.open()
        let text = resultText(try await reply)
        #expect(text.hasSuffix("for the person to approve Offstage in the password manager; approved"), "\(text)")
        #expect(await waitFor { fixture.activity.callsInFlight == 0 })
        #expect((fixture.activity.callsBySession()["foxtrot"]?.waitingForPasswordManager ?? 0) == 0)
    }

    @Test("a long call's progress reaches the client as notifications/progress for the request's token, and none without a token (ofs-ml8.6)")
    func progressNotifications() async throws {
        let fixture = HostFixture(handler: ProgressingHandler())
        let helper = try await connect(fixture, session: "progress")
        let reply = try await helper.request(
            id: 1, method: "tools/call", params: #"{"name":"request_human","arguments":{"reason":"r"},"_meta":{"progressToken":"p-1"}}"#)
        #expect(resultText(reply) == "done")
        let progress = helper.notifications.filter { $0.object["method"] as? String == "notifications/progress" }
        let params = progress.compactMap { $0.object["params"] as? [String: Any] }
        #expect(params.count == 2, "\(params)")
        #expect(params.allSatisfy { $0["progressToken"] as? String == "p-1" })
        #expect(params.map { $0["progress"] as? Double } == [15, 30] && params.map { $0["message"] as? String } == ["first", "second"])
        #expect(params.first?["total"] as? Double == 600 && params.last?["total"] == nil)

        let before = helper.notifications.count
        let plain = try await helper.request(id: 2, method: "tools/call", params: #"{"name":"request_human","arguments":{"reason":"r"}}"#)
        #expect(resultText(plain) == "done")
        #expect(helper.notifications.count == before, "no token, no notification")
    }

    private func waitFor(within limit: Duration = .seconds(3), _ condition: () -> Bool) async -> Bool {
        let deadline = ContinuousClock.now + limit
        while ContinuousClock.now < deadline {
            if condition() { return true }
            try? await Task.sleep(for: .milliseconds(10))
        }
        return condition()
    }
}

final class ActivityCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var began = 0
    private var ended = 0
    private(set) var reasons: [String] = []

    func begin(_ reason: String) -> any NSObjectProtocol {
        lock.lock()
        defer { lock.unlock() }
        began += 1
        reasons.append(reason)
        return NSObject()
    }

    func end(_ token: any NSObjectProtocol) {
        lock.lock()
        defer { lock.unlock() }
        ended += 1
    }

    var snapshot: (began: Int, ended: Int) {
        lock.lock()
        defer { lock.unlock() }
        return (began, ended)
    }
}
