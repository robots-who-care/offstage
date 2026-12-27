import Foundation
import MCP
import MCPTools
import RelayWire
import Testing
@testable import MCPHost

private func event(_ session: String, source: String = "clear", ancestors: [Int] = [4001, 4000]) -> SessionStartEvent {
    SessionStartEvent(sessionID: session, source: source, currentDirectory: "/work/project", transcriptPath: nil, ancestorPIDs: ancestors)
}

@Suite("SessionStart hook: matching a hook event to a live helper")
struct SessionStartMatchingTests {
    @Test("same Claude pid: the old session is detached and a new one is created")
    func clearMovesTheHelper() {
        let ledger = AttachmentLedger()
        let attachment = ledger.attach(.fake(session: "old"))

        let answer = ledger.applySessionStart(event("new"))

        #expect(answer == SessionEventAcknowledgement(outcome: .rebound, previousSessionID: "old", sessionID: "new"))
        #expect(ledger.sessionID(ofConnection: attachment.connectionID) == "new")
        let old = ledger.record(for: "old")
        #expect(old?.state == .detached && old?.detachCount == 1 && old?.keepUntil != nil)
        let fresh = ledger.record(for: "new")
        #expect(fresh?.state == .attached && fresh?.tabs.isEmpty == true && fresh?.engineSessionID == nil)
        #expect(fresh?.projectDirectory == "/work/project")
    }

    @Test("an unknown pid is ignored and changes nothing")
    func unknownPID() {
        let ledger = AttachmentLedger()
        ledger.attach(.fake(session: "old"))

        let answer = ledger.applySessionStart(event("new", ancestors: [7777, 8888]))

        #expect(answer.outcome == .unmatched)
        #expect(ledger.record(for: "new") == nil)
        #expect(ledger.record(for: "old")?.state == .attached)
    }

    @Test("a hook that reports the session the helper already has changes nothing")
    func unchanged() {
        let ledger = AttachmentLedger()
        ledger.attach(.fake(session: "same"))

        let answer = ledger.applySessionStart(event("same", source: "startup"))

        #expect(answer.outcome == .unchanged)
        #expect(ledger.record(for: "same")?.attachCount == 1 && ledger.record(for: "same")?.detachCount == 0)
    }

    @Test("the nearest ancestor that parents a helper wins, so a nested Claude moves only its own helper")
    func nearestAncestorWins() {
        let ledger = AttachmentLedger()
        let outer = ledger.attach(.fake(session: "outer", helperPID: 5000, parentPID: 3000))
        let inner = ledger.attach(.fake(session: "inner", helperPID: 5001, parentPID: 4000))

        _ = ledger.applySessionStart(event("inner-2", ancestors: [4001, 4000, 3500, 3000]))

        #expect(ledger.sessionID(ofConnection: inner.connectionID) == "inner-2")
        #expect(ledger.sessionID(ofConnection: outer.connectionID) == "outer")
    }

    @Test("resume to a session that was detached before reattaches it")
    func resumeReattaches() {
        let ledger = AttachmentLedger()
        let first = ledger.attach(.fake(session: "a"))
        _ = ledger.applySessionStart(event("b"))
        _ = ledger.applySessionStart(event("a", source: "resume"))

        #expect(ledger.sessionID(ofConnection: first.connectionID) == "a")
        #expect(ledger.record(for: "a")?.state == .attached && ledger.record(for: "a")?.attachCount == 2)
        #expect(ledger.record(for: "b")?.state == .detached)
    }

    @Test("a helper without a session id adopts the hook's session")
    func anonymousHelperAdopts() {
        let ledger = AttachmentLedger()
        let anonymous = ledger.attach(.fake(session: nil))

        let answer = ledger.applySessionStart(event("first", source: "startup"))

        #expect(answer.outcome == .rebound && answer.previousSessionID == nil)
        #expect(ledger.sessionID(ofConnection: anonymous.connectionID) == "first")
    }

    @Test("a detached helper's pid no longer matches")
    func endedConnectionIgnored() {
        let ledger = AttachmentLedger()
        let attachment = ledger.attach(.fake(session: "old"))
        ledger.detach(connectionID: attachment.connectionID)

        #expect(ledger.applySessionStart(event("new")).outcome == .unmatched)
    }
}

@Suite("SessionStart hook: fallback without the hook")
struct SessionStartFallbackTests {
    @Test("no hook: the helper keeps one session and is reported as missing its hook")
    func missingHook() {
        let ledger = AttachmentLedger()
        let withSession = ledger.attach(.fake(session: "s"))
        let anonymous = ledger.attach(.fake(session: nil, parentPID: 4100))

        #expect(ledger.isMissingHook(connectionID: withSession.connectionID))
        #expect(!ledger.isMissingHook(connectionID: anonymous.connectionID))
        #expect(ledger.sessionID(ofConnection: withSession.connectionID) == "s")
    }

    @Test("a matched hook clears the missing-hook state, and an ended connection is never reported")
    func hookSeen() {
        let ledger = AttachmentLedger()
        let hooked = ledger.attach(.fake(session: "s"))
        let ended = ledger.attach(.fake(session: "t", helperPID: 5002, parentPID: 4200))
        ledger.detach(connectionID: ended.connectionID)

        _ = ledger.applySessionStart(event("s", source: "startup"))

        #expect(!ledger.isMissingHook(connectionID: hooked.connectionID))
        #expect(!ledger.isMissingHook(connectionID: ended.connectionID))
    }
}

@Suite("SessionStart hook over XPC")
struct SessionStartWireTests {
    private let params = #"{"protocolVersion":"2025-11-25","capabilities":{},"clientInfo":{"name":"fake-claude","version":"1"}}"#

    @Test("after the event, tool calls on the same connection carry the new session id")
    func callsFollowTheNewSession() async throws {
        let fixture = HostFixture(handler: CallerEcho())
        let helper = fixture.connectHelper()
        _ = await helper.sayHello(.fake(session: "before"))
        _ = try await helper.request(id: 0, method: "initialize", params: params)
        helper.send(#"{"jsonrpc":"2.0","method":"notifications/initialized"}"#)
        let first = try await helper.request(id: 1, method: "tools/call", params: #"{"name":"read","arguments":{}}"#)

        let answer = await helper.sendSessionEvent(event("after"))
        let second = try await helper.request(id: 2, method: "tools/call", params: #"{"name":"read","arguments":{}}"#)

        #expect(answer == SessionEventAcknowledgement(outcome: .rebound, previousSessionID: "before", sessionID: "after"))
        #expect(text(first) == "before")
        #expect(text(second) == "after")
        let sessions = Dictionary(uniqueKeysWithValues: fixture.ledger.snapshot().sessions.map { ($0.claudeSessionID, $0) })
        #expect(sessions["before"]?.state == .detached && sessions["before"]?.calls == ["read": 1])
        #expect(sessions["after"]?.state == .attached && sessions["after"]?.calls == ["read": 1])
    }

    @Test("an event from a process with no helper is answered unmatched")
    func unmatchedOverTheWire() async {
        let fixture = HostFixture()
        let helper = fixture.connectHelper()

        let answer = await helper.sendSessionEvent(event("x", ancestors: [1234]))

        #expect(answer?.outcome == .unmatched)
    }

    private func text(_ response: JSONFrame) -> String {
        let result = response.object["result"] as? [String: Any]
        return ((result?["content"] as? [[String: Any]])?.first?["text"] as? String) ?? "no text"
    }
}

private struct CallerEcho: ToolHandling {
    func handle(_ call: ToolCall) async throws -> CallTool.Result { .text(call.caller.claudeSessionID ?? "none") }
}
