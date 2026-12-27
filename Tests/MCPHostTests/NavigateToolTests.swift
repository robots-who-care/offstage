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
