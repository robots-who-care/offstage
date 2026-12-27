import Foundation
import Testing
@testable import HelperRelay

@Suite("Relay core after the user quits the app")
struct RelayQuitTests {
    private let toolCall = #"{"jsonrpc":"2.0","id":7,"method":"tools/call","params":{"name":"read"}}"#
    private let listTools = #"{"jsonrpc":"2.0","id":1,"method":"tools/list"}"#
    private let initialize = #"{"jsonrpc":"2.0","id":0,"method":"initialize","params":{}}"#

    private func connectedHarness() -> Harness {
        let harness = Harness()
        harness.onQueue { harness.link().acknowledge() }
        return harness
    }

    @Test("goodbye fails the waiting call with the quit error and opens no new link")
    func standsDown() async throws {
        let harness = connectedHarness()
        harness.claudeSends(toolCall)
        harness.onQueue { harness.link().appSaysGoodbye() }

        #expect(harness.sink.frames.count == 1)
        let reply = try #require(try JSONSerialization.jsonObject(with: harness.sink.frames[0]) as? [String: Any])
        let error = try #require(reply["error"] as? [String: Any])
        #expect(reply["id"] as? Int == 7)
        #expect(error["code"] as? Int == -32050)
        #expect((error["message"] as? String)?.contains("Offstage was quit by the user") == true)
        let details = try #require(error["data"] as? [String: Any])
        #expect(details["retryable"] as? Bool == true)
        #expect(details["reason"] as? String == "quit_by_user")
        // The call was running when the user quit, so it may have acted (ofs-faf.29).
        #expect(details["mayHaveRun"] as? Bool == true)
        #expect((error["message"] as? String)?.contains("may have partly run") == true)
        #expect(harness.link().isClosed)

        // The app exiting after its goodbye must not trigger a reconnect, which would relaunch it.
        harness.onQueue { harness.link().appDisappears() }
        try await Task.sleep(for: .milliseconds(150))
        #expect(harness.links.links.count == 1)
        #expect(harness.exits.exits.isEmpty)
    }

    @Test("the trace records the helper's own replies as h2c and the app's frames as a2c (ofs-faf.31)")
    func helperRepliesAreTraced() throws {
        let trace = TraceRecorder()
        let harness = Harness(log: trace)
        harness.onQueue { harness.link().acknowledge() }
        harness.claudeSends(listTools)
        harness.onQueue { harness.link().appSends(#"{"jsonrpc":"2.0","id":1,"result":{"tools":[]}}"#) }
        harness.claudeSends(toolCall)
        harness.onQueue { harness.link().appSaysGoodbye() }
        harness.claudeSends(listTools.replacingOccurrences(of: "\"id\":1", with: "\"id\":2"))

        #expect(harness.sink.frames.count == 3)
        #expect(trace.lines("c2a").count == 3)
        #expect(trace.lines("a2c") == [#"{"jsonrpc":"2.0","id":1,"result":{"tools":[]}}"#])
        let helperMade = trace.lines("h2c")
        #expect(helperMade.count == 2, "the quit error for the running call and for the listing after the quit: \(helperMade)")
        #expect(helperMade.allSatisfy { $0.contains("-32050") && $0.contains("quit_by_user") }, "\(helperMade)")
        // Every frame Claude got is in the trace, once.
        let written = harness.sink.frames.map { String(decoding: $0, as: UTF8.self) }
        #expect(Set(written) == Set(trace.lines("a2c") + helperMade))
    }

    @Test("a listing waiting at goodbye gets the plain quit error: nothing in it can have changed a page")
    func waitingListingNothingRun() throws {
        let harness = connectedHarness()
        harness.claudeSends(listTools)
        harness.onQueue { harness.link().appSaysGoodbye() }

        #expect(harness.sink.frames.count == 1)
        let reply = try RelayCoreTests.relayError(harness.sink.frames[0])
        #expect(reply.id == 1)
        #expect(reply.message.contains("Nothing was run"), "\(reply.message)")
        #expect(reply.data["reason"] as? String == "quit_by_user")
        #expect(reply.data["mayHaveRun"] == nil)
    }

    @Test("requests other than tool calls get the quit error and never start the app")
    func otherRequestsDoNotRestart() {
        let harness = connectedHarness()
        harness.onQueue { harness.link().appSaysGoodbye() }
        harness.claudeSends(listTools)
        harness.claudeSends(#"{"jsonrpc":"2.0","method":"notifications/cancelled"}"#)

        #expect(harness.sink.frames.count == 1)
        #expect(harness.sink.texts[0].contains("quit by the user"))
        #expect(harness.links.links.count == 1)
    }

    @Test("the next tool call starts the app again, waits for it, and then runs")
    func nextToolCallRestarts() {
        let harness = connectedHarness()
        harness.claudeSends(initialize)
        harness.onQueue { harness.link().appSaysGoodbye() }

        harness.claudeSends(toolCall)
        #expect(harness.links.links.count == 2)
        #expect(harness.link(1).hello?.isReconnect == true)
        #expect(harness.link(1).sent.isEmpty)

        // The restarted app gets the client's handshake first, then the held call.
        harness.onQueue { harness.link(1).acknowledge(attach: .reattach) }
        #expect(harness.link(1).sentTexts == [initialize])
        harness.onQueue {
            harness.link(1).appSends(#"{"jsonrpc":"2.0","id":0,"result":{"protocolVersion":"2025-11-25"}}"#)
        }
        #expect(harness.link(1).sentTexts == [initialize, toolCall])
        // Only the quit error for the unanswered initialize; the replay's answer is not forwarded.
        #expect(harness.sink.frames.count == 1)

        // Back to normal: later requests are forwarded.
        harness.claudeSends(listTools)
        #expect(harness.link(1).sentTexts.last == listTools)
    }

    @Test("a call that arrives after the restart without a handshake to replay goes out at once")
    func restartWithoutHandshake() {
        let harness = connectedHarness()
        harness.onQueue { harness.link().appSaysGoodbye() }
        harness.claudeSends(toolCall)
        harness.onQueue { harness.link(1).acknowledge(attach: .reattach) }
        #expect(harness.link(1).sentTexts == [toolCall])
    }
}
