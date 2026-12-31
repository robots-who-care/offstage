import Foundation
import MCP
import MCPTools
import OffstageEngine
import Testing
@testable import MCPHost

/// The tabs tool through the real registry: list, new, select, close, popups and the current tab.
@Suite("tabs tool")
struct TabsToolTests {
    private struct Rig {
        let fixture = RegistryFixture()
        let caller: CallerIdentity
        let tool: TabsTool

        init() {
            caller = fixture.attach("claude-tabs")
            tool = TabsTool(engine: fixture.engine, tabs: fixture.registry)
        }

        func call(_ arguments: [String: Value]) async throws -> ToolReply {
            try await tool.run(ToolCall(tool: .tabs, arguments: arguments, caller: caller))
        }

        func ids() async throws -> [String] { try await fixture.registry.listTabs(for: caller).map(\.id) }
        func current() async throws -> String? { try await fixture.registry.listTabs(for: caller).first(where: \.isCurrent)?.id }
    }

    @Test("an empty session lists no tabs, and new opens one that is current")
    func emptyThenNew() async throws {
        let rig = Rig()
        #expect(try await rig.call([:]).outcome.hasPrefix("There are no open tabs"))

        let reply = try await rig.call(["action": .string("new")])
        let ids = try await rig.ids()

        #expect(ids.count == 1)
        #expect(reply.outcome == "\(ids[0]): opened this tab and made it current. Pass this id as tab on your calls.")
        #expect(try await rig.current() == ids[0])
    }

    @Test("with three tabs, list reports every id and the current one; select and close work")
    func threeTabs() async throws {
        let rig = Rig()
        for _ in 0..<3 { _ = try await rig.call(["action": .string("new")]) }
        let ids = try await rig.ids()
        #expect(ids.count == 3)

        let list = try await rig.call(["action": .string("list")])
        #expect(list.outcome == "3 open tabs. Current: \(ids[2]).")
        for id in ids { #expect(list.page?.body?.contains(id) == true) }

        let select = try await rig.call(["action": .string("select"), "tab": .string(ids[0])])
        #expect(select.outcome == "Tab \(ids[0]) is now current.")
        #expect(try await rig.current() == ids[0])
        #expect(try await rig.fixture.registry.currentTab(of: rig.caller)?.rawValue == ids[0])
        // Three agent tabs: a call that names none is refused rather than sent to the current one (ofs-5uz.28).
        await #expect(throws: TabRequiredRefusal.self) { try await rig.fixture.registry.resolveTab(for: rig.caller, requested: nil) }

        let close = try await rig.call(["action": .string("close"), "tab": .string(ids[0])])
        #expect(close.outcome == "Closed tab \(ids[0]). Tab \(ids[2]) is current.")
        #expect(try await rig.ids() == [ids[1], ids[2]])
    }

    @Test("a tab that is not the caller's is refused, and select and close need a tab")
    func refusals() async throws {
        let rig = Rig()
        _ = try await rig.call(["action": .string("new")])
        await #expect(throws: EngineError.self) { try await rig.call(["action": .string("select"), "tab": .string("nope")]) }
        await #expect(throws: EngineError.self) { try await rig.call(["action": .string("close")]) }
        await #expect(throws: EngineError.self) { try await rig.call(["action": .string("explode")]) }
    }

    @Test("a popup is listed with its opener but does not take over; closing it returns to the opener")
    func popupDoesNotStealCurrent() async throws {
        let rig = Rig()
        _ = try await rig.call(["action": .string("new")])
        let opener = try #require(try await rig.ids().first)
        let session = try await rig.fixture.registry.engineSession(for: rig.caller)

        let popup = await rig.fixture.engine.openPopup(in: session, openedBy: TabID(opener))
        #expect(await rig.fixture.eventually { rig.fixture.record("claude-tabs")?.tabs.count == 2 })

        let list = try await rig.call([:])
        #expect(list.page?.body?.contains("\(popup.rawValue) (opened by \(opener))") == true)
        #expect(try await rig.current() == opener)

        _ = try await rig.call(["action": .string("select"), "tab": .string(popup.rawValue)])
        #expect(try await rig.current() == popup.rawValue)
        await rig.fixture.engine.emit(.tabClosed(popup), in: session)
        #expect(await rig.fixture.eventually { rig.fixture.record("claude-tabs")?.currentTab == TabID(opener) })
    }

    @Test("a popup whose event has not arrived is found by asking the engine")
    func unannouncedPopup() async throws {
        let rig = Rig()
        _ = try await rig.call(["action": .string("new")])
        let opener = try #require(try await rig.ids().first)
        let session = try await rig.fixture.registry.engineSession(for: rig.caller)
        let popup = await rig.fixture.engine.openPopup(in: session, openedBy: TabID(opener), announce: false)

        let target = try await rig.fixture.registry.resolveTab(for: rig.caller, requested: popup.rawValue)

        #expect(target.tab == popup)
        #expect(try await rig.ids().contains(popup.rawValue))
    }

    @Test("a reconnect (the same session id on a new connection) lists the same ids, URLs, titles and current tab (ofs-5mq.4)")
    func reconnectKeepsTabs() async throws {
        let rig = Rig()
        for _ in 0..<2 { _ = try await rig.call(["action": .string("new")]) }
        let ids = try await rig.ids()
        let session = try await rig.fixture.registry.engineSession(for: rig.caller)
        let pages = ["http://127.0.0.1:18461/cookie-login.html", "http://127.0.0.1:18461/nav-target.html?reconnect=1"]
        for (id, page) in zip(ids, pages) {
            await rig.fixture.engine.emit(.navigationFinished(TabID(id), url: URL(string: page)), in: session)
            await rig.fixture.engine.emit(.titleChanged(TabID(id), title: "title of \(id)"), in: session)
        }
        #expect(await rig.fixture.eventually { rig.fixture.record("claude-tabs")?.tabs.compactMap(\.title).count == 2 })
        _ = try await rig.call(["action": .string("select"), "tab": .string(ids[0])])
        let before = try await rig.fixture.registry.listTabs(for: rig.caller)

        rig.fixture.detach(rig.caller)
        #expect(rig.fixture.record("claude-tabs")?.state == .detached)
        let again = rig.fixture.attach("claude-tabs")
        #expect(again.connectionID != rig.caller.connectionID)

        let after = try await rig.fixture.registry.listTabs(for: again)
        #expect(after == before)
        #expect(after.map(\.url) == pages)
        #expect(after.map(\.title) == ids.map { "title of \($0)" })
        #expect(after.first(where: \.isCurrent)?.id == ids[0])
        let list = try await rig.tool.run(ToolCall(tool: .tabs, arguments: [:], caller: again))
        #expect(list.outcome == "2 open tabs. Current: \(ids[0]).")
        // Still two agent tabs: a call that names none is refused, and a named one resolves to its tab in the same browser.
        await #expect(throws: TabRequiredRefusal.self) { try await rig.fixture.registry.resolveTab(for: again, requested: nil) }
        let target = try await rig.fixture.registry.resolveTab(for: again, requested: ids[1])
        #expect(target.session == session && target.tab == TabID(ids[1]))
        #expect(await rig.fixture.engine.createdOptions.count == 1)
        #expect(rig.fixture.record("claude-tabs")?.attachCount == 2)
    }

    @Test("closing the current tab with no opener falls back to the newest remaining tab")
    func closeCurrentFallsBack() async throws {
        let rig = Rig()
        for _ in 0..<3 { _ = try await rig.call(["action": .string("new")]) }
        let ids = try await rig.ids()
        _ = try await rig.call(["action": .string("close"), "tab": .string(ids[2])])
        #expect(try await rig.current() == ids[1])
        for id in ids.prefix(2) { _ = try await rig.call(["action": .string("close"), "tab": .string(id)]) }
        #expect(try await rig.call([:]).outcome.hasPrefix("There are no open tabs"))
    }
}
