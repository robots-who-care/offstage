import Foundation
import RelayWire
import Testing
@testable import HelperRelay

@Suite("Relay core")
struct RelayCoreTests {
    private let initialize = #"{"jsonrpc":"2.0","id":0,"method":"initialize","params":{"protocolVersion":"2025-11-25"}}"#
    private let initialized = #"{"jsonrpc":"2.0","method":"notifications/initialized"}"#
    private let listTools = #"{"jsonrpc":"2.0","id":1,"method":"tools/list"}"#

    /// A relay that has connected to its first app.
    private func connectedHarness() -> Harness {
        let harness = Harness()
        harness.onQueue { harness.link().acknowledge() }
        return harness
    }

    @Test("the hello carries the session, project, cwd and parent, and is not marked a reconnect")
    func firstHello() throws {
        let harness = Harness()
        let hello = try #require(harness.link().hello)
        #expect(hello.claudeSessionID == "session-1")
        #expect(hello.claudeProjectDirectory == "/work/project")
        #expect(hello.currentDirectory == "/work/project")
        #expect(hello.parentProcessID == 100)
        #expect(!hello.isReconnect)
    }

    @Test("frames go both ways byte for byte, awkward spacing and escapes included")
    func byteIdentical() {
        let harness = connectedHarness()
        let toApp = [
            #"{ "jsonrpc" : "2.0","id":3 ,"method":"tools/call","params":{"name":"read","arguments":{"text":"é ✓ \/ é"}}}"#,
            #"{"jsonrpc":"2.0","method":"notifications/cancelled","params":{"requestId":3,"reason":"x"}}"#,
        ]
        let toClaude = [
            #"{"id":3,"jsonrpc":"2.0","result":{"content":[{"type":"text","text":"ok   😀"}]}}"#,
            #"{"jsonrpc":"2.0","method":"notifications/progress","params":{"progressToken":"t","progress":1}}"#,
        ]
        for frame in toApp { harness.claudeSends(frame) }
        harness.onQueue { for frame in toClaude { harness.link().appSends(frame) } }
        #expect(harness.link().sentTexts == toApp)
        #expect(harness.sink.texts == toClaude)
        #expect(harness.link().sent == toApp.map { Data($0.utf8) })
    }

    @Test("requests sent before the first connection wait and go out, in order, once the app answers")
    func heldUntilFirstConnection() {
        let harness = Harness()
        harness.claudeSends(initialize)
        harness.claudeSends(listTools)
        #expect(harness.link().sent.isEmpty)
        #expect(harness.sink.frames.isEmpty)
        harness.onQueue { harness.link().acknowledge() }
        #expect(harness.link().sentTexts == [initialize, listTools])
    }

    @Test("a lost connection fails the waiting requests and answers new ones with a retryable error")
    func retryableWhileAway() throws {
        let harness = connectedHarness()
        harness.claudeSends(#"{"jsonrpc":"2.0","id":5,"method":"tools/call"}"#)
        harness.claudeSends(#"{"jsonrpc":"2.0","id":"listen:0","method":"subscriptions/listen"}"#)
        harness.onQueue { harness.link().appDisappears() }

        // The waiting call is failed; the long-lived subscription is not.
        #expect(harness.sink.frames.count == 1)
        #expect(harness.sink.texts[0].contains(#""id":5"#))
        #expect(harness.sink.texts[0].contains(#""retryable":true"#))

        harness.claudeSends(#"{"jsonrpc":"2.0","id":6,"method":"tools/call"}"#)
        harness.claudeSends(#"{"jsonrpc":"2.0","method":"notifications/cancelled"}"#)
        #expect(harness.sink.frames.count == 2)
        #expect(harness.sink.texts[1].contains(#""id":6"#))
        #expect(harness.exits.exits.isEmpty)
    }

    @Test("a tool call the app had when the link went may have run: its error says so; a listing in flight and a call made while away keep 'Nothing was run' (ofs-faf.29)")
    func inFlightToolCallMayHaveRun() throws {
        let harness = connectedHarness()
        harness.claudeSends(#"{"jsonrpc":"2.0","id":5,"method":"tools/call","params":{"name":"click"}}"#)
        harness.claudeSends(#"{"jsonrpc":"2.0","id":8,"method":"tools/list"}"#)
        harness.onQueue { harness.link().appDisappears() }
        harness.claudeSends(#"{"jsonrpc":"2.0","id":6,"method":"tools/call","params":{"name":"click"}}"#)

        #expect(harness.sink.frames.count == 3)
        let replies = try harness.sink.frames.map(Self.relayError)
        #expect(replies.map(\.id) == [5, 8, 6])

        let lost = replies[0]
        #expect(lost.code == RelayError.appUnavailableCode)
        #expect(lost.message.contains("may have partly run") && lost.message.contains("Read the page"), "\(lost.message)")
        #expect(!lost.message.contains("Nothing was run"))
        #expect(lost.data["reason"] as? String == "in_flight_lost")
        #expect(lost.data["mayHaveRun"] as? Bool == true)
        #expect(lost.data["retryable"] as? Bool == true)
        #expect(lost.data["retryAfterSeconds"] as? Int != nil)

        for other in replies.dropFirst() {
            #expect(other.code == RelayError.appUnavailableCode)
            #expect(other.message.contains("Nothing was run"), "\(other.message)")
            #expect(other.data["reason"] == nil && other.data["mayHaveRun"] == nil, "\(other.data)")
            #expect(other.data["retryable"] as? Bool == true)
        }
    }

    @Test("a tool call held until the first connection is in flight once it is sent: lost after that, it may have run")
    func heldThenSentThenLost() throws {
        let harness = Harness()
        harness.claudeSends(#"{"jsonrpc":"2.0","id":9,"method":"tools/call","params":{"name":"click"}}"#)
        #expect(harness.sink.frames.isEmpty)
        harness.onQueue { harness.link().acknowledge() }
        harness.onQueue { harness.link().appDisappears() }

        #expect(harness.sink.frames.count == 1)
        let reply = try Self.relayError(harness.sink.frames[0])
        #expect(reply.id == 9)
        #expect(reply.data["reason"] as? String == "in_flight_lost")
        #expect(reply.data["mayHaveRun"] as? Bool == true)
    }

    /// The id, code, message and data of a relay error frame.
    static func relayError(_ frame: Data) throws -> (id: Int?, code: Int?, message: String, data: [String: Any]) {
        let reply = try #require(try JSONSerialization.jsonObject(with: frame) as? [String: Any])
        let error = try #require(reply["error"] as? [String: Any])
        return (reply["id"] as? Int, error["code"] as? Int, error["message"] as? String ?? "", error["data"] as? [String: Any] ?? [:])
    }

    @Test("it reconnects at once, says so in the hello, and the next call goes through")
    func reconnects() {
        let harness = connectedHarness()
        harness.onQueue { harness.link().appDisappears() }
        #expect(harness.links.links.count == 2)
        #expect(harness.link(1).hello?.isReconnect == true)
        #expect(harness.link(0).isClosed)

        harness.onQueue { harness.link(1).acknowledge(attach: .reattach) }
        harness.claudeSends(listTools)
        #expect(harness.link(1).sentTexts == [listTools])
        #expect(harness.exits.exits.isEmpty)
    }

    @Test("a failed attempt is retried after the delay until the app is there")
    func retriesFailedAttempts() async {
        let harness = connectedHarness()
        harness.onQueue { harness.link().appDisappears() }
        harness.onQueue { harness.link(1).fail("Connection invalid") }
        #expect(await harness.waitUntil("third link") { harness.links.links.count == 3 })
        harness.onQueue { harness.link(2).acknowledge(attach: .reattach) }
        harness.claudeSends(listTools)
        #expect(harness.link(2).sentTexts == [listTools])
    }

    @Test("a connection that never acknowledges is abandoned and retried")
    func connectTimeout() async {
        let timing = RelayTiming(connectTimeout: .milliseconds(40), retryDelays: [.milliseconds(10)])
        let harness = Harness(timing: timing)
        #expect(await harness.waitUntil("second link") { harness.links.links.count >= 2 })
        #expect(harness.link(0).isClosed)
    }

    @Test("after a restart the client's handshake is replayed and its answer is not forwarded")
    func replaysHandshake() {
        let harness = connectedHarness()
        harness.claudeSends(initialize)
        harness.claudeSends(initialized)
        harness.onQueue { harness.link(0).appSends(#"{"jsonrpc":"2.0","id":0,"result":{"protocolVersion":"2025-11-25"}}"#) }
        #expect(harness.sink.frames.count == 1)

        harness.onQueue { harness.link(0).appDisappears() }
        harness.onQueue { harness.link(1).acknowledge(attach: .reattach) }
        #expect(harness.link(1).sentTexts == [initialize])

        // While the replay is open, calls still get the retryable error.
        harness.claudeSends(listTools)
        #expect(harness.sink.texts.last?.contains("retryable") == true)

        harness.onQueue { harness.link(1).appSends(#"{"jsonrpc":"2.0","id":0,"result":{"protocolVersion":"2025-11-25"}}"#) }
        #expect(harness.link(1).sentTexts == [initialize, initialized])
        let framesBefore = harness.sink.frames.count
        #expect(framesBefore == 2)  // the first answer and the one retryable error; the replay answer was dropped

        harness.claudeSends(listTools)
        #expect(harness.link(1).sentTexts == [initialize, initialized, listTools])
    }

    @Test("a replay the new app never answers still ends, so calls are not refused forever")
    func replayTimeout() async {
        let harness = connectedHarness()
        harness.claudeSends(initialize)
        harness.onQueue { harness.link(0).appDisappears() }
        harness.onQueue { harness.link(1).acknowledge() }
        #expect(await harness.waitUntil("replay gives up") {
            harness.queue.sync {}
            harness.claudeSends(listTools)
            return harness.link(1).sentTexts.contains(listTools)
        })
    }

    @Test("end of input flushes then exits when connected, and exits at once when not")
    func endOfInput() {
        let connected = connectedHarness()
        connected.core.claudeInputEnded()
        connected.settle()
        #expect(connected.exits.exits.first == "0: stdin EOF")

        let waiting = Harness()
        waiting.core.claudeInputEnded()
        waiting.settle()
        #expect(waiting.exits.exits == ["0: stdin EOF"])
    }

    @Test("end of input does not wait for an app that is not draining")
    func endOfInputWithStuckApp() async {
        let harness = connectedHarness()
        harness.link().flushCompletes = false
        harness.core.claudeInputEnded()
        #expect(await harness.waitUntil("flush cap") { !harness.exits.exits.isEmpty })
        #expect(harness.exits.exits == ["0: stdin EOF, flush timed out"])
    }

    @Test("a failed write to Claude Code ends the relay")
    func stdoutGone() {
        final class BrokenSink: FrameSink {
            func write(_ frame: Data) throws { throw POSIXError(.EPIPE) }
        }
        let exits = ExitRecorder()
        let queue = DispatchQueue(label: "broken")
        let factory = FakeLinkFactory()
        let core = RelayCore(queue: queue, links: factory, output: BrokenSink(), log: SilentLog(),
                             makeHello: { _ in HelperHello.forCurrentProcess() }, terminate: { exits.record($0, $1) })
        core.start()
        queue.sync { (factory.links[0]).acknowledge() }
        queue.sync { factory.links[0].appSends(#"{"jsonrpc":"2.0","id":1,"result":{}}"#) }
        #expect(exits.exits.first?.hasPrefix("1: stdout write failed") == true)
    }
}
