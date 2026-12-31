import Foundation
import MCP
import MCPTools
import OffstageEngine
import RelayWire
import Synchronization
import Testing
@testable import MCPHost

/// The read-only switch at the host (ofs-5uz.32): `navigate`'s `read_only` turns it on, never off; the tools it refuses say
/// so before anything reaches a page; status and the tabs list show it; only the person's control turns it off; a profile
/// can start its sessions read-only. Over the scripted `PageEngine`.
@Suite("Read-only switch: tools and registry")
struct ReadOnlyToolTests {
    private static let page = PageEngine.Page(url: URL(string: "https://a.test/one")!, title: "One", text: "first")

    /// Every profile named `profile` starts read-only; the others do not.
    private struct StartsReadOnly: ProfilePolicyProviding {
        let profile: String
        func policy(for profile: ResolvedProfile) -> ProfilePolicy {
            ProfilePolicy(readOnlyByDefault: profile.identity == .named(self.profile))
        }
    }

    private struct Rig {
        let engine = PageEngine()
        let registry: SessionRegistry
        let caller: CallerIdentity
        let menuRefreshes: Count
        /// The password manager stand-in: nothing real, and a read-only session never asks it.
        let provider = SignInToolTests.StandInProvider()

        final class Count: Sendable { let value = Mutex(0) }

        init(policies: any ProfilePolicyProviding = StandardProfilePolicies(), profile: String? = "default") {
            let ledger = AttachmentLedger()
            let count = Count()
            menuRefreshes = count
            registry = SessionRegistry(engine: engine, ledger: ledger, policies: policies, sessionNamed: { count.value.withLock { $0 += 1 } })
            let attachment = ledger.attach(.fake(session: "claude-ro", reconnect: false, profile: profile))
            caller = CallerIdentity(claudeSessionID: "claude-ro", projectDirectory: "/work", connectionID: attachment.connectionID)
        }

        /// The call as the agent sees it: through the contract handler and the registry's gate.
        func rendered(_ tool: V1Tool, _ arguments: [String: Value]) async throws -> (text: String, isError: Bool) {
            let handler = ContractToolHandler(runner: ToolRouter.standard(engine: engine, tabs: registry, credentials: provider),
                                              contract: ResponseContract(redaction: RedactionSet()), gate: registry)
            let result = try await handler.handle(ToolCall(tool: tool, arguments: arguments, caller: caller))
            let text = result.content.compactMap { if case .text(let text, _, _) = $0 { text } else { nil } }.joined(separator: "\n")
            return (text, result.isError == true)
        }

        func navigate(_ arguments: [String: Value]) async throws -> ToolReply {
            try await NavigateTool(engine: engine, tabs: registry).run(ToolCall(tool: .navigate, arguments: arguments, caller: caller))
        }

        var record: AttachmentLedger.SessionRecord? { registry.ledger.record(for: "claude-ro") }
    }

    // MARK: Turning it on

    @Test("navigate's read_only turns the session read-only before the page loads, and the reply says so")
    func navigateTurnsOn() async throws {
        let rig = Rig()
        await rig.engine.serve(Self.page)

        let reply = try await rig.navigate(["url": "https://a.test/one", "read_only": true])

        #expect(!reply.isError)
        #expect(reply.outcome.hasPrefix("Opened the page. This session is read-only now"), "\(reply.outcome)")
        #expect(reply.page == PageContent(url: "https://a.test/one", title: "One"))
        // The browser opened for this call: read-only went on before its first tab.
        #expect(await rig.engine.readOnlyLog == ["on session-1", "open tab read-only"])
        let readOnly = try #require(rig.record?.readOnly)
        #expect(readOnly.source == .agent && readOnly.layers == ReadOnlyLayers(active: ReadOnlyLayer.allCases))
        #expect(rig.menuRefreshes.value.withLock { $0 } >= 1, "the menu was not told")

        let again = try await rig.navigate(["url": "https://a.test/one", "read_only": true])
        #expect(again.outcome.contains("This session is already read-only."), "\(again.outcome)")
        #expect(await rig.engine.readOnlyLog == ["on session-1", "open tab read-only"])
    }

    @Test("read_only on an open browser reports each tab loaded again and any missing layer; alone it loads nothing")
    func turnOnOpenBrowser() async throws {
        let rig = Rig()
        await rig.engine.serve(Self.page)
        _ = try await rig.navigate(["url": "https://a.test/one"])
        await rig.engine.setReadOnlyLayers(ReadOnlyLayers(
            active: [.navigationPolicy, .ruleList, .pageWrapper, .requestObserver],
            missing: [.init(layer: .featureFlags, reason: "network.write-apis-off is unavailable")]))
        let tab = try #require(rig.record?.tabs.first?.tab)

        let reply = try await rig.navigate(["read_only": true])

        #expect(!reply.isError)
        #expect(reply.outcome == "This session is read-only now: writes are refused, evaluate, sign_in and fill_totp too.")
        #expect(reply.page == nil)
        #expect(reply.details == [
            "tab \(tab): its page was loaded again under read-only.",
            "read-only layers missing: feature-flags (network.write-apis-off is unavailable). The others still refuse writes.",
        ])
        #expect(await rig.engine.readOnlyLog == ["open tab writable", "on session-1"])
        #expect(rig.record?.readOnly?.layers?.missing.map(\.layer) == [.featureFlags])
    }

    @Test("read_only false is refused and changes nothing; no agent call turns read-only off")
    func cannotTurnOff() async throws {
        let rig = Rig()
        await rig.engine.serve(Self.page)
        _ = try await rig.navigate(["url": "https://a.test/one", "read_only": true])

        let refused = try await rig.rendered(.navigate, ["url": "https://a.test/one", "read_only": false])
        #expect(refused.isError)
        #expect(refused.text.contains(ReadOnlyText.cannotTurnOff), "\(refused.text)")
        #expect(rig.record?.readOnly != nil)

        // Every other tool call leaves it on.
        for (tool, arguments): (V1Tool, [String: Value]) in [(.navigate, ["url": "https://a.test/one"]), (.read, [:]), (.tabs, [:]),
                                                             (.navigate, ["action": "reload"])] {
            _ = try await rig.rendered(tool, arguments)
            #expect(rig.record?.readOnly != nil, "\(tool) turned read-only off")
        }
        #expect(await rig.engine.readOnlySessions.count == 1)
    }

    @Test("an engine without the switch refuses read_only, and no page loads")
    func engineWithoutSwitch() async throws {
        let fixture = RegistryFixture()
        let caller = fixture.attach("claude-plain")
        let reply = try await NavigateTool(engine: fixture.engine, tabs: fixture.registry)
            .run(ToolCall(tool: .navigate, arguments: ["url": "https://a.test/one", "read_only": true], caller: caller))
        #expect(reply.isError)
        #expect(reply.outcome.contains("no read-only switch"), "\(reply.outcome)")
        #expect(fixture.record("claude-plain")?.readOnly == nil)
        #expect(fixture.record("claude-plain")?.engineSessionID == nil, "a browser was opened")
    }

    // MARK: Refused tools

    @Test("evaluate, sign_in and fill_totp are refused while read-only, before anything reaches the page")
    func refusedTools() async throws {
        let rig = Rig()
        await rig.engine.serve(Self.page)
        _ = try await rig.navigate(["url": "https://a.test/one", "read_only": true])
        let reads = await rig.engine.reads.count

        let evaluate = try await rig.rendered(.evaluate, ["script": "return 1"])
        #expect(evaluate.isError)
        #expect(evaluate.text.contains("read-only refuses the agent's scripts"), "\(evaluate.text)")
        #expect(evaluate.text.contains(ReadOnlyText.offHint), "\(evaluate.text)")
        let signIn = try await rig.rendered(.signIn, [:])
        #expect(signIn.isError && signIn.text.contains("read-only refuses password manager fills"), "\(signIn.text)")
        let totp = try await rig.rendered(.fillTotp, ["ref": "21"])
        #expect(totp.isError && totp.text.contains("read-only refuses password manager fills"), "\(totp.text)")

        #expect(await rig.engine.reads.count == reads, "a refused call read the page")
        #expect(rig.provider.searches == 0, "the password manager was asked")
        #expect(rig.record?.readOnly != nil)
    }

    // MARK: Where it is shown

    @Test("the tabs list and status show read-only, who turned it on and its layers")
    func shown() async throws {
        let rig = Rig()
        await rig.engine.serve(Self.page)
        let tabs = TabsTool(engine: rig.engine, tabs: rig.registry)
        func list() async throws -> ToolReply { try await tabs.run(ToolCall(tool: .tabs, arguments: [:], caller: rig.caller)) }
        #expect(try await list().details.allSatisfy { !$0.contains("read-only") })

        _ = try await rig.navigate(["read_only": true])
        let empty = try await list()
        #expect(empty.details.contains { $0.hasPrefix("This session is read-only (turned on by an agent)") }, "\(empty.details)")
        _ = try await rig.navigate(["url": "https://a.test/one"])
        let listed = try await list()
        #expect(listed.details.contains { $0.hasPrefix("This session is read-only (turned on by an agent)") && $0.contains(ReadOnlyText.offHint) },
                "\(listed.details)")

        let report = await StatusReporter(ledger: rig.registry.ledger, registry: rig.registry, commands: nil).report(includeWindows: false)
        let status = try #require(report.sessions.first?.readOnly)
        #expect(status.turnedOnBy == "agent")
        #expect(status.layers == ReadOnlyLayer.allCases.map(\.rawValue))
        #expect(status.missingLayers == nil)
        let json = report.jsonString()
        #expect(json.contains(#""read_only":{"#) && json.contains(#""turned_on_by":"agent""#), "\(json)")
        let decoded = try StatusJSON.decode(StatusReport.self, from: json)
        #expect(decoded.sessions.first?.readOnly?.layers == status.layers)

        let summary = try #require(MCPHostService.summaries(of: rig.registry.ledger.snapshot().sessions, calls: [:]).first)
        #expect(summary.isReadOnly)
    }

    // MARK: The person's control

    @Test("only the person's control turns read-only off; the session's next reply says so once")
    func personTurnsOff() async throws {
        let rig = Rig()
        await rig.engine.serve(Self.page)
        _ = try await rig.navigate(["url": "https://a.test/one", "read_only": true])
        let refreshes = rig.menuRefreshes.value.withLock { $0 }

        #expect(try await rig.registry.turnOffReadOnly(ofClaudeSession: "claude-ro"))
        #expect(rig.record?.readOnly == nil)
        #expect(await rig.engine.readOnlyLog.last == "off session-1")
        #expect(rig.menuRefreshes.value.withLock { $0 } == refreshes + 1)
        #expect(try await rig.registry.turnOffReadOnly(ofClaudeSession: "claude-ro") == false)

        let next = try await rig.rendered(.tabs, [:])
        #expect(next.text.contains("The person turned read-only off for this session"), "\(next.text)")
        let after = try await rig.rendered(.tabs, [:])
        #expect(!after.text.contains("turned read-only off"), "the notice came twice")
        let evaluate = try await rig.rendered(.evaluate, ["script": "return 1"])
        #expect(!evaluate.text.contains("read-only"), "\(evaluate.text)")

        do {
            _ = try await rig.registry.turnOffReadOnly(ofClaudeSession: "claude-nobody")
            Issue.record("an unknown session was turned off")
        } catch .unknownSession(let id) {
            #expect(id == "claude-nobody")
        }
    }

    @Test("read-only outlives the browser: one opened later starts read-only before its first tab")
    func laterBrowser() async throws {
        let rig = Rig()
        await rig.engine.serve(Self.page)
        _ = try await rig.navigate(["read_only": true])
        #expect(await rig.engine.readOnlyLog.isEmpty, "no browser yet")
        #expect(rig.record?.readOnly?.layers == nil)

        _ = try await rig.navigate(["url": "https://a.test/one"])
        #expect(await rig.engine.readOnlyLog == ["on session-1", "open tab read-only"])
        #expect(rig.record?.readOnly?.layers != nil)
    }

    // MARK: The profile default

    @Test("a profile that starts read-only turns its sessions read-only on their first call, once; the person's turn-off sticks")
    func profileDefault() async throws {
        let rig = Rig(policies: StartsReadOnly(profile: "work"), profile: "work")
        await rig.engine.serve(Self.page)

        let first = try await rig.rendered(.navigate, ["url": "https://a.test/one"])
        #expect(!first.isError, "\(first.text)")
        #expect(rig.record?.readOnly?.source == .profile)
        #expect(await rig.engine.readOnlyLog == ["on session-1", "open tab read-only"])
        let listed = try await rig.rendered(.tabs, [:])
        #expect(listed.text.contains("turned on by its profile's default"), "\(listed.text)")

        #expect(try await rig.registry.turnOffReadOnly(ofClaudeSession: "claude-ro"))
        _ = try await rig.rendered(.navigate, ["url": "https://a.test/one"])
        #expect(rig.record?.readOnly == nil, "the default came back after the person turned it off")

        let other = Rig(policies: StartsReadOnly(profile: "work"), profile: "default")
        await other.engine.serve(Self.page)
        _ = try await other.rendered(.navigate, ["url": "https://a.test/one"])
        #expect(other.record?.readOnly == nil)
    }

    @Test("a profile change that makes the default turn read-only on again says so in the next reply, once")
    func profileChangeReapplies() async throws {
        let rig = Rig(policies: StartsReadOnly(profile: "work"), profile: "default")
        await rig.engine.serve(Self.page)
        _ = try await rig.rendered(.navigate, ["url": "https://a.test/one"])
        #expect(rig.record?.readOnly == nil)

        _ = rig.registry.ledger.attach(.fake(session: "claude-ro", reconnect: false, profile: "work"))
        let next = try await rig.rendered(.navigate, ["url": "https://a.test/one"])
        #expect(rig.record?.readOnly?.source == .profile, "\(next.text)")
        #expect(next.text.contains("new profile starts read-only"), "\(next.text)")
        let after = try await rig.rendered(.tabs, [:])
        #expect(!after.text.contains("new profile starts read-only"), "the notice came twice")
    }

    @Test("unreadable settings start a session read-only: a profile set to start so cannot be told from one that is not")
    func unreadableSettings() {
        let unreadable = ProfilePolicy(unreadableSettings: .init(problem: "settings.json is not a JSON object", place: "Offstage Settings, General"))
        #expect(unreadable.startsReadOnly)
        #expect(!ProfilePolicy.standard.startsReadOnly)
        #expect(ProfilePolicy(readOnlyByDefault: true).startsReadOnly)
    }
}
