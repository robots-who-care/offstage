import Foundation
import MCP
import MCPTools
import OffstageEngine
import Testing
@testable import MCPHost

/// The navigate tool through the real registry over scripted pages.
@Suite("navigate tool")
struct NavigateToolTests {
    private let first = PageEngine.Page(url: URL(string: "https://a.test/one")!, title: "One", text: "first")
    private let second = PageEngine.Page(url: URL(string: "https://a.test/two")!, title: "Two", text: "second")

    private struct Rig {
        let engine = PageEngine()
        let registry: SessionRegistry
        let caller: CallerIdentity
        let tool: NavigateTool

        init() {
            let ledger = AttachmentLedger()
            registry = SessionRegistry(engine: engine, ledger: ledger)
            let attachment = ledger.attach(.fake(session: "claude-nav", reconnect: false))
            caller = CallerIdentity(claudeSessionID: "claude-nav", projectDirectory: "/work", connectionID: attachment.connectionID)
            tool = NavigateTool(engine: engine, tabs: registry)
        }

        func call(_ arguments: [String: Value]) async throws -> ToolReply {
            try await tool.run(ToolCall(tool: .navigate, arguments: arguments, caller: caller))
        }
    }

    @Test("opening a URL returns the final URL, the title and pageChanged")
    func opensURL() async throws {
        let rig = Rig()
        await rig.engine.serve(first)

        let reply = try await rig.call(["url": .string("https://a.test/one")])

        #expect(reply.page == PageContent(url: "https://a.test/one", title: "One"))
        #expect(reply.pageChanged == true)
        #expect(reply.outcome == "Opened the page.")
        #expect(!reply.isError)
    }

    @Test("the page block is the page as it stands after the settle, not as the load left it")
    func pageAfterSettle() async throws {
        let rig = Rig()
        await rig.engine.serve(first)
        await rig.engine.retitleDuringNextSettle("One, loaded")

        let reply = try await rig.call(["url": .string("https://a.test/one")])

        #expect(reply.page == PageContent(url: "https://a.test/one", title: "One, loaded"))
        #expect(reply.details == ["settled in 600 ms"])
    }

    @Test("tabs new with an address settles after the load, like navigate")
    func tabsNewSettles() async throws {
        let rig = Rig()
        await rig.engine.serve(first)
        await rig.engine.retitleDuringNextSettle("One, loaded")
        let tabs = TabsTool(engine: rig.engine, tabs: rig.registry)

        let reply = try await tabs.run(ToolCall(tool: .tabs, arguments: ["action": .string("new"), "url": .string("https://a.test/one")],
                                                caller: rig.caller))

        #expect(await rig.engine.settleRequests == [SettleAfterAction.request])
        #expect(reply.details == ["settled in 600 ms"])
        #expect(reply.page == PageContent(url: "https://a.test/one", title: "One, loaded"))
        let tab = try #require(try await rig.registry.listTabs(for: rig.caller).last?.id)
        #expect(reply.outcome == "\(tab): opened this tab and made it current. Pass this id as tab on your calls." && !reply.isError)
    }

    @Test("redirects are named in the outcome and the final URL is the page's")
    func redirects() async throws {
        let rig = Rig()
        var landing = first
        landing.redirectedFrom = [URL(string: "https://a.test/hop1")!, URL(string: "https://a.test/hop2")!]
        await rig.engine.serve(landing, at: URL(string: "https://a.test/hop1")!)

        let reply = try await rig.call(["url": .string("https://a.test/hop1")])

        #expect(reply.outcome == "Opened the page. Followed 2 redirects.")
        #expect(reply.page?.url == "https://a.test/one")
    }

    @Test("back and forward move through history; reload reports pageChanged by the text")
    func historyAndReload() async throws {
        let rig = Rig()
        var reloading = second
        reloading.textAfterReload = "second, changed"
        await rig.engine.serve(first)
        await rig.engine.serve(reloading)
        _ = try await rig.call(["url": .string("https://a.test/one")])
        _ = try await rig.call(["url": .string("https://a.test/two")])

        let back = try await rig.call(["action": .string("back")])
        #expect(back.page?.url == "https://a.test/one" && back.pageChanged == true && back.outcome == "Went back.")
        let forward = try await rig.call(["action": .string("forward")])
        #expect(forward.page?.url == "https://a.test/two" && forward.outcome == "Went forward.")

        let changedReload = try await rig.call(["action": .string("reload")])
        #expect(changedReload.pageChanged == true)
        let steadyReload = try await rig.call(["action": .string("reload")])
        #expect(steadyReload.pageChanged == false)
        #expect(steadyReload.page?.title == "Two")
    }

    @Test("after the load, the tab settles with the decided request, and the reply carries the settle line after pageChanged")
    func settlesAfterLoad() async throws {
        let rig = Rig()
        await rig.engine.serve(first)
        let handler = ContractToolHandler(runner: rig.tool, contract: ResponseContract(redaction: RedactionSet()))

        let result = try await handler.handle(ToolCall(tool: .navigate, arguments: ["url": .string("https://a.test/one")], caller: rig.caller))

        let tab = try await rig.registry.resolveTab(for: rig.caller, requested: nil).tab
        #expect(await rig.engine.settles.map(\.tab) == [tab])
        #expect(await rig.engine.settleRequests == [SettleRequest.decided])
        guard case .text(let text, _, _)? = result.content.first else { Issue.record("no text"); return }
        #expect(text.hasPrefix("Opened the page.\npageChanged: true\nsettled in 600 ms\n<untrusted-page-content>\n"), "\(text)")
        #expect(result.isError != true)
    }

    @Test("a page that had not settled at the cap is still a success, and the reply says why")
    func cappedSettleIsSuccess() async throws {
        let rig = Rig()
        await rig.engine.serve(first)
        let capped = SettleOutcome(reason: .cap, request: SettleAfterAction.request, met: [.navigation, .network], elapsed: .milliseconds(10_400),
                                   sinceLastMutation: .milliseconds(90), domReads: 11)
        await rig.engine.queueSettles([.success(capped)])

        let reply = try await rig.call(["url": .string("https://a.test/one")])

        #expect(!reply.isError && reply.outcome == "Opened the page." && reply.pageChanged == true)
        #expect(reply.details == ["not settled after 10 s: the page's content kept changing. The action itself went through; read the page, or wait for what you expect."])
    }

    @Test("a dialog the page opens after its load ends the settle at once; the reply says so and the notices list the dialog")
    func dialogDuringSettle() async throws {
        let rig = Rig()
        await rig.engine.serve(first)
        let dialog = PageDialog(id: 2, tab: TabID("tab-2"), kind: .confirm, message: "fx-leave?", origin: "https://a.test", isMainFrame: true)
        await rig.engine.queueSettles([.failure(.blockedByDialog(dialog))])

        let reply = try await rig.call(["url": .string("https://a.test/one")])

        #expect(!reply.isError && reply.outcome == "Opened the page.")
        #expect(reply.details == ["not settled: dialog 2 paused the page during the wait (see its line below)"])
    }

    @Test("a tab that closes before or during the settle: the reply says so, and the load's own outcome stands")
    func tabClosedDuringSettle() async throws {
        let rig = Rig()
        await rig.engine.serve(first)
        await rig.engine.queueSettles([.failure(.unknownTab(TabID("tab-2")))])

        let reply = try await rig.call(["url": .string("https://a.test/one")])

        #expect(!reply.isError && reply.outcome == "Opened the page." && reply.page?.url == "https://a.test/one")
        #expect(reply.details == ["not settled: the tab closed during the wait"])
    }

    @Test("a load still running at its timeout: a settle that followed it drops the still-loading sentence; one cut short keeps it")
    func stillLoadingAndSettle() async throws {
        let rig = Rig()
        var slow = first
        slow.stillLoadingAtTimeout = true
        await rig.engine.serve(slow)

        let settled = try await rig.call(["url": .string("https://a.test/one")])
        #expect(settled.outcome == "Opened the page." && settled.details == ["settled in 600 ms"], "the settle saw the load finish")

        let capped = SettleOutcome(reason: .cap, request: SettleAfterAction.request, met: [.network, .dom], elapsed: .seconds(10), isLoading: true)
        await rig.engine.queueSettles([.success(capped)])
        let stillGoing = try await rig.call(["url": .string("https://a.test/one")])
        #expect(stillGoing.outcome == "Opened the page.", "the settle line says it was still loading")
        #expect(stillGoing.details == ["not settled after 10 s: the page was still loading. The action itself went through; read the page, or wait for what you expect."])

        await rig.engine.queueSettles([.failure(.unknownTab(TabID("tab-2")))])
        let cut = try await rig.call(["url": .string("https://a.test/one")])
        #expect(cut.outcome == "Opened the page. The page is usable but was still loading when the wait ended.")
    }

    @Test("a failed navigation does not settle: the error is the reply")
    func failedNavigationDoesNotSettle() async throws {
        let rig = Rig()
        let reply = try await rig.call(["url": .string("https://nowhere.test/")])
        #expect(reply.isError && reply.details.isEmpty)
        #expect(await rig.engine.settles.isEmpty)
    }

    @Test("a request must give exactly one of url and action, and only http or https")
    func rejectsBadRequests() async throws {
        let rig = Rig()
        let bad: [[String: Value]] = [
            [:],
            ["url": .string("https://a.test/one"), "action": .string("back")],
            ["action": .string("sideways")],
            ["url": .string("file:///etc/hosts")],
            ["url": .string("javascript:alert(1)")],
            ["url": .string("not an address")],
            ["url": .int(3)],
        ]
        for arguments in bad {
            await #expect(throws: EngineError.self, "\(arguments)") { try await rig.call(arguments) }
        }
        #expect(await rig.engine.tabsOpened == 0, "a refused call must not open a tab")
    }

    @Test("a failed navigation reaches the agent as an error result with a hint")
    func failureBecomesErrorResult() async throws {
        let rig = Rig()
        let handler = ContractToolHandler(runner: rig.tool, contract: ResponseContract())

        let result = try await handler.handle(ToolCall(
            tool: .navigate, arguments: ["url": .string("https://nowhere.test/")], caller: rig.caller))

        #expect(result.isError == true)
        guard case .text(let text, _, _)? = result.content.first else { Issue.record("no text"); return }
        #expect(text.contains("host name could not be resolved"))
        #expect(text.contains("Check the URL"))
    }

    @Test("a tab id that is not the caller's is refused")
    func unknownTab() async throws {
        let rig = Rig()
        await rig.engine.serve(first)
        await #expect(throws: EngineError.unknownTab(TabID("tab-from-elsewhere"))) {
            try await rig.call(["url": .string("https://a.test/one"), "tab": .string("tab-from-elsewhere")])
        }
    }

    @Test("two calls racing on a session with no tab open one tab, not two")
    func firstTabIsShared() async throws {
        let rig = Rig()
        await rig.engine.serve(first)
        await rig.engine.serve(second)

        async let one = rig.call(["url": .string("https://a.test/one")])
        async let two = rig.call(["url": .string("https://a.test/two")])
        _ = try await (one, two)

        #expect(await rig.engine.tabsOpened == 1)
    }

    @Test("a caller with no Claude session gets an error, not a tab")
    func anonymousCaller() async throws {
        let rig = Rig()
        let anonymous = CallerIdentity(claudeSessionID: nil, projectDirectory: nil, connectionID: 99)
        await #expect(throws: EngineError.self) {
            try await rig.tool.run(ToolCall(tool: .navigate, arguments: ["url": .string("https://a.test/one")], caller: anonymous))
        }
    }
}

@Suite("registry: early tab state")
struct EarlyTabStateTests {
    @Test("a tab that already shows a page when openTab returns is recorded with that page")
    func initialSnapshot() async throws {
        let engine = PageEngine()
        await engine.preload(PageEngine.Page(url: URL(string: "https://a.test/restored")!, title: "Restored", text: "x"))
        let ledger = AttachmentLedger()
        let registry = SessionRegistry(engine: engine, ledger: ledger)
        let attachment = ledger.attach(.fake(session: "claude-early", reconnect: false))
        let caller = CallerIdentity(claudeSessionID: "claude-early", projectDirectory: "/work", connectionID: attachment.connectionID)

        let tab = try await registry.openTab(for: caller)

        let recorded = ledger.record(for: "claude-early")?.tabs.first
        #expect(recorded?.tab == tab)
        #expect(recorded?.url == URL(string: "https://a.test/restored"))
        #expect(recorded?.title == "Restored")
    }
}
