import Foundation
import RelayWire
import Synchronization
import Testing
@preconcurrency import XPC
@testable import MCPHost

/// ofs-y16: the hand-over of a person's launch on the app's private channel. The listener is an anonymous, in-process
/// one; no test looks up the real Mach service.
@Suite("Hand-over on the app's channel (ofs-y16)")
struct HandOverTransportTests {
    /// The requests the host's hand-over handler got, with the peer's process.
    private final class Received: Sendable {
        private let items = Mutex<[(request: HandOverRequest, pid: Int)]>([])
        var all: [(request: HandOverRequest, pid: Int)] { items.withLock { $0 } }

        var handler: HandOverHandler {
            { request, pid in
                self.items.withLock { $0.append((request, pid)) }
                return HandOverAcknowledgment(accepted: true, appProcessID: 4242)
            }
        }
    }

    private let request = HandOverRequest(action: .links, links: ["offstage://pause"], linkSender: "Shortcuts (pid 3)",
                                          processID: 77, sentAt: 12.5, answerWithin: 5)

    private func acknowledgment(_ json: String?) -> HandOverAcknowledgment? {
        json.flatMap { try? JSONDecoder().decode(HandOverAcknowledgment.self, from: Data($0.utf8)) }
    }

    @Test("the app's own identity may hand over: the handler gets the request and the peer's process, and its answer goes back")
    func ownAppHandsOver() async throws {
        let received = Received()
        let fixture = HostFixture(access: .ownApp, handOver: received.handler)
        let copy = fixture.connectHelper()
        let answer = try #require(acknowledgment(await copy.handOver(request)))
        #expect(answer == HandOverAcknowledgment(accepted: true, appProcessID: 4242))
        #expect(received.all.map(\.request) == [request])
        #expect(received.all.map(\.pid) == [Int(getpid())])
        #expect(await copy.ping() == Int64(getpid()), "and ping, as the launch check")
    }

    @Test("the app's own identity gets nothing else: no status, no hello, no session")
    func ownAppNothingElse() async throws {
        let fixture = HostFixture(access: .ownApp, handOver: Received().handler)
        let copy = fixture.connectHelper()
        let status = try #require(await copy.ask("status"))
        #expect(status.contains("may only ping or hand over"))
        #expect(!status.contains("sessions"))
        #expect(await copy.sayHello(.fake(session: "a-copy")) == nil)
        #expect(fixture.ledger.snapshot().sessions.isEmpty)
    }

    @Test("the helper may not hand over, and a ping-only peer may not either; the handler never runs")
    func othersRefused() async throws {
        for (access, refusal) in [(PeerAccess.full, "only Offstage itself hands over a launch"), (.pingOnly, "this peer may only ping")] {
            let received = Received()
            let fixture = HostFixture(access: access, handOver: received.handler)
            let peer = fixture.connectHelper()
            let answer = try #require(await peer.handOver(request))
            #expect(answer.contains(refusal), "\(access): \(answer)")
            #expect(acknowledgment(answer) == nil)
            #expect(received.all.isEmpty)
        }
    }

    @Test("a host that takes no hand-over refuses it, so the copy handing over keeps running")
    func noHandler() async throws {
        let fixture = HostFixture(access: .ownApp)
        let answer = try #require(acknowledgment(await fixture.connectHelper().handOver(request)))
        #expect(!answer.accepted)
        #expect(answer.reason == "this host takes no hand-over")
    }

    @Test("the access rules, message by message")
    func refusalTable() {
        let hello = WireMessage.hello(.fake(session: "s"))
        let handOver = WireMessage.handOver(request)
        #expect(HelperConnection.refusal(of: hello, access: .full) == nil)
        #expect(HelperConnection.refusal(of: .command("status"), access: .full) == nil)
        #expect(HelperConnection.refusal(of: handOver, access: .full) != nil)
        #expect(HelperConnection.refusal(of: .command("ping"), access: .ownApp) == nil)
        #expect(HelperConnection.refusal(of: handOver, access: .ownApp) == nil)
        for message in [hello, .command("status"), .data(Data("{}".utf8)), .goodbye] {
            #expect(HelperConnection.refusal(of: message, access: .ownApp) != nil, "\(message)")
        }
        #expect(HelperConnection.refusal(of: .command("ping"), access: .pingOnly) == nil)
        #expect(HelperConnection.refusal(of: handOver, access: .pingOnly) != nil)
    }
}

@Suite("Hand-over wire format (ofs-y16)")
struct HandOverWireTests {
    @Test("a hand-over survives the XPC dictionary, with snake_case keys on the wire")
    func roundTrip() throws {
        let request = HandOverRequest(action: .links, links: ["offstage://settings?pane=about"], linkSender: "Shortcuts (pid 3)",
                                      processID: 77, sentAt: 12.5, answerWithin: 5)
        #expect(try WireMessage(xpc: WireMessage.handOver(request).xpcMessage()) == .handOver(request))
        let json = WireMessage.encode(request)
        #expect(json == #"{"action":"links","answer_within":5,"link_sender":"Shortcuts (pid 3)","links":["offstage://settings?pane=about"],"pid":77,"sent_at":12.5}"#)
        let answer = HandOverAcknowledgment(accepted: false, appProcessID: 4242, reason: "why")
        #expect(WireMessage.encode(answer) == #"{"accepted":false,"app_pid":4242,"reason":"why"}"#)
    }

    @Test("an unreadable hand-over is a decoding error, not a message")
    func unreadable() {
        let message = xpc_dictionary_create(nil, nil, 0)
        xpc_dictionary_set_string(message, "type", "hand-over")
        xpc_dictionary_set_string(message, "json", #"{"action":"resume"}"#)
        #expect(throws: WireMessage.DecodingError.self) { try WireMessage(xpc: message) }
    }

    @Test("the bounds: links only with a links action, at most 16, each at most 2048 bytes, a short sender")
    func bounds() {
        #expect(HandOverRequest(action: .reopen, processID: 1).problem == nil)
        #expect(HandOverRequest(action: .none, processID: 1).problem == nil)
        #expect(HandOverRequest(action: .links, links: ["offstage://pause"], processID: 1).problem == nil)
        #expect(HandOverRequest(action: .links, processID: 1).problem != nil)
        #expect(HandOverRequest(action: .reopen, links: ["offstage://pause"], processID: 1).problem != nil)
        #expect(HandOverRequest(action: .links, links: Array(repeating: "offstage://pause", count: 17), processID: 1).problem != nil)
        #expect(HandOverRequest(action: .links, links: [String(repeating: "a", count: 2049)], processID: 1).problem != nil)
        #expect(HandOverRequest(action: .reopen, linkSender: String(repeating: "a", count: 201), processID: 1).problem != nil)
    }

    @Test("a request is still awaited only within its sender's wait, less the margin, on the shared clock")
    func awaited() {
        let request = HandOverRequest(action: .reopen, processID: 1, sentAt: 100, answerWithin: 5)
        #expect(request.isStillAwaited(now: 100, margin: 0.25))
        #expect(request.isStillAwaited(now: 104.75, margin: 0.25))
        #expect(!request.isStillAwaited(now: 104.9, margin: 0.25))
        #expect(!request.isStillAwaited(now: 99, margin: 0.25), "a send time in the future is not trusted")
    }
}
