import Foundation
import MCPTools
import OffstageIdentity
import RelayWire
import Testing
@testable import MCPHost

@Suite("Helper transport round trip")
struct TransportRoundTripTests {
    private let handshakeParams = #"{"protocolVersion":"2025-11-25","capabilities":{},"clientInfo":{"name":"fake-claude","version":"1"}}"#
    private let statelessMeta = #"{"_meta":{"io.modelcontextprotocol/protocolVersion":"2026-07-28","io.modelcontextprotocol/clientInfo":{"name":"fake-claude","version":"1"},"io.modelcontextprotocol/clientCapabilities":{}}}"#

    private func toolNames(in response: JSONFrame) -> [String] {
        let result = response.object["result"] as? [String: Any]
        return (result?["tools"] as? [[String: Any]])?.compactMap { $0["name"] as? String } ?? []
    }

    @Test("initialize then tools/list through a fake helper shows the 16 v1 tools")
    func handshakeRoundTrip() async throws {
        let fixture = HostFixture()
        let helper = fixture.connectHelper()
        let acknowledgement = await helper.sayHello(.fake(session: "alpha"))
        #expect(acknowledgement?.attach == .new)

        let initialize = try await helper.request(id: 0, method: "initialize", params: handshakeParams)
        let serverInfo = (initialize.object["result"] as? [String: Any])?["serverInfo"] as? [String: Any]
        #expect(serverInfo?["name"] as? String == "offstage")
        helper.send(#"{"jsonrpc":"2.0","method":"notifications/initialized"}"#)

        let list = try await helper.request(id: 1, method: "tools/list")
        #expect(toolNames(in: list) == V1Tool.allCases.map(\.rawValue))
    }

    @Test("at protocol 2026-07-28 the same helper link answers server/discover and tools/list")
    func statelessRoundTrip() async throws {
        let fixture = HostFixture()
        let helper = fixture.connectHelper()
        _ = await helper.sayHello(.fake(session: "beta"))

        let discover = try await helper.request(id: 0, method: "server/discover", params: statelessMeta)
        #expect(discover.object["error"] == nil)
        let list = try await helper.request(id: 1, method: "tools/list", params: statelessMeta)
        #expect(toolNames(in: list).count == 16)
    }

    @Test("a tool call answers 'not implemented yet' as a tool error the agent can read")
    func notImplemented() async throws {
        let fixture = HostFixture()
        let helper = fixture.connectHelper()
        _ = await helper.sayHello(.fake(session: "gamma"))
        _ = try await helper.request(id: 0, method: "initialize", params: handshakeParams)
        helper.send(#"{"jsonrpc":"2.0","method":"notifications/initialized"}"#)

        let call = try await helper.request(id: 1, method: "tools/call", params: #"{"name":"navigate","arguments":{"url":"https://example.com"}}"#)
        let result = try #require(call.object["result"] as? [String: Any])
        #expect(result["isError"] as? Bool == true)
        let text = ((result["content"] as? [[String: Any]])?.first?["text"] as? String) ?? ""
        #expect(text.contains("not implemented yet"))
    }

    @Test("the hello is recorded, and the helper going away is a detach that keeps the session")
    func detachKeepsTheSession() async throws {
        let fixture = HostFixture()
        let first = fixture.connectHelper()
        #expect(await first.sayHello(.fake(session: "delta", helperPID: 1)) != nil)
        var snapshot = fixture.ledger.snapshot()
        #expect(snapshot.sessions.map(\.claudeSessionID) == ["delta"])
        #expect(snapshot.sessions[0].state == .attached)
        #expect(snapshot.sessions[0].projectDirectory == "/work/project")

        first.disconnect()
        #expect(await fixture.waitForLedger { $0.snapshot().sessions.first?.state == .detached })
        snapshot = fixture.ledger.snapshot()
        #expect(snapshot.sessions.count == 1)
        #expect(snapshot.sessions[0].detachCount == 1)
        #expect(snapshot.liveConnections == 0)

        let second = fixture.connectHelper()
        #expect(await second.sayHello(.fake(session: "delta", helperPID: 2))?.attach == .reattach)
        #expect(fixture.ledger.snapshot().sessions[0].state == .attached)
        #expect(fixture.ledger.snapshot().sessions[0].attachCount == 2)
    }

    @Test("a peer that fails the code-signing requirement is refused, counted, and cannot list sessions")
    func refusedPeer() async throws {
        let requirement = PeerRequirement(team: "NOSUCHTEAM", identifiers: ["no.such.helper"])
        let fixture = HostFixture(requirement: requirement)
        let intruder = fixture.connectHelper()
        #expect(await intruder.ask("status") == nil)
        #expect(await intruder.sayHello(.fake(session: "intruder")) == nil)
        #expect(await fixture.waitForLedger { $0.snapshot().refusals > 0 })
        #expect(fixture.ledger.snapshot().sessions.isEmpty)
    }

    @Test("a requirement pinning this process's identifier and cdhash admits it over real XPC; another cdhash refuses it")
    func cdhashPin() async throws {
        let own = try CodeSignature.ownIdentity().get()
        let pinned = PeerRequirement(team: nil, peers: [.init(identifier: own.identifier, cdhash: own.cdhash)])
        #expect(!pinned.isWeak)
        let admitted = HostFixture(requirement: pinned)
        let helper = admitted.connectHelper()
        #expect(await helper.sayHello(.fake(session: "pinned"))?.attach == .new)
        #expect(admitted.ledger.snapshot().refusals == 0)

        // The same identifier with a different, well-formed hash: what a re-signed stand-in binary looks like.
        let flipped = String(own.cdhash.dropLast()) + (own.cdhash.hasSuffix("0") ? "1" : "0")
        let other = PeerRequirement(team: nil, peers: [.init(identifier: own.identifier, cdhash: flipped)])
        #expect(!other.isWeak)
        let refusing = HostFixture(requirement: other)
        let intruder = refusing.connectHelper()
        #expect(await intruder.sayHello(.fake(session: "stand-in")) == nil)
        #expect(await intruder.ask("status") == nil)
        #expect(await refusing.waitForLedger { $0.snapshot().refusals > 0 })
        #expect(refusing.ledger.snapshot().sessions.isEmpty)
    }

    @Test("a ping-only peer (the app's own identity) gets ping answered and everything else refused")
    func pingOnlyPeer() async throws {
        let fixture = HostFixture(access: .pingOnly)
        let client = fixture.connectHelper()
        #expect(await client.ping() == Int64(getpid()))
        let refusedStatus = try #require(await client.ask("status"))
        #expect(refusedStatus.contains("may only ping"))
        #expect(!refusedStatus.contains("sessions"))
        #expect(await client.sayHello(.fake(session: "app-identity")) == nil)
        #expect(fixture.ledger.snapshot().sessions.isEmpty)
    }

    @Test("a full-access peer is unchanged: ping, status and hello all work")
    func fullAccessPeer() async throws {
        let fixture = HostFixture(access: .full)
        let helper = fixture.connectHelper()
        #expect(await helper.sayHello(.fake(session: "helper"))?.attach == .new)
        #expect(await helper.ping() == Int64(getpid()))
        #expect(try #require(await helper.ask("status")).contains("helper"))
    }

    @Test("the status command lists sessions for an accepted peer")
    func statusListing() async throws {
        let fixture = HostFixture()
        let helper = fixture.connectHelper()
        _ = await helper.sayHello(.fake(session: "epsilon"))
        let json = try #require(await helper.ask("status"))
        let status = try JSONDecoder.iso8601.decode(HostStatus.self, from: Data(json.utf8))
        #expect(status.sessions.map(\.claudeSessionID) == ["epsilon"])
        #expect(status.liveConnections == 1)
    }
}

extension JSONDecoder {
    static var iso8601: JSONDecoder {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return decoder
    }
}
