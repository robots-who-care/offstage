import AppKit
import Foundation
import Testing

@testable import HostShell

/// Unload Now in a session's submenu (ofs-3jg.10): when the row offers it, when it is dimmed, and what choosing it sends.
/// Built in memory; no menu is opened and no window is shown.
@MainActor
@Suite("Status menu: Unload Now (ofs-3jg.10)")
struct SessionMenuUnloadNowTests {
    private func facts(_ change: (inout SessionMenuFacts) -> Void = { _ in }) -> SessionMenuFacts {
        var facts = SessionMenuFacts(claudeSessionID: "claude-a", projectFolder: "shop", profile: "work", canUnload: true)
        change(&facts)
        return facts
    }

    private func row(_ id: String = "claude-a", unloadNow: SessionUnloadNow) -> SessionMenuRow {
        SessionMenuRow(title: "Checkout", subtitle: nil, badge: .idle, claudeSessionID: id, canReveal: true, unloadNow: unloadNow)
    }

    private func submenu(_ items: [NSMenuItem], row index: Int = 0) -> NSMenu? {
        items.filter { $0.tag == SessionMenuItems.sessionRowTag }[index].submenu
    }

    private func send(_ item: NSMenuItem) throws {
        _ = NSApp.sendAction(try #require(item.action), to: item.target, from: item)
    }

    @Test("the row offers Unload Now while the session has a browser loaded and is attached; a call, a wait for the person, a reveal or a held page dims it")
    func state() {
        #expect(SessionMenuRow(facts()).unloadNow == .available)
        #expect(SessionMenuRow(facts { $0.canUnload = false }).unloadNow == .hidden, "nothing loaded to unload")
        #expect(SessionMenuRow(facts { $0.isDetached = true }).unloadNow == .hidden, "a detached row has no submenu")
        #expect(SessionMenuRow(facts { $0.callsWorking = 1 }).unloadNow == .busy)
        #expect(SessionMenuRow(facts { $0.callsWaitingForHuman = 1 }).unloadNow == .busy)
        #expect(SessionMenuRow(facts { $0.isRevealed = true }).unloadNow == .busy)
        #expect(SessionMenuRow(facts { $0.heldPage = SessionHeldPage(since: Date()) }).unloadNow == .busy)
        #expect(SessionMenuRow(facts { $0.handoff = SessionHandoffRow(reason: "Sign in") }).unloadNow == .busy)
        #expect(SessionMenuRow(facts { $0.approvals = [SessionApprovalRow(id: 1, prompt: "Use the login?")] }).unloadNow == .busy)
        #expect(SessionMenuRow(SessionMenuFacts(claudeSessionID: "claude-a", projectFolder: "shop", profile: "work")).unloadNow == .hidden,
                "facts made without it offer none")
    }

    @Test("Unload Now sits with the session's items, before End Session, and sends its Claude session id; it opens nothing")
    func item() throws {
        _ = NSApplication.shared
        var unloaded: [String] = []
        let handlers = SessionMenuHandlers(choose: { _ in }, endSession: { _ in }, unloadNow: { unloaded.append($0) })
        let items = SessionMenuItems.items(for: [row(unloadNow: .available), row("claude-b", unloadNow: .available)], handlers: handlers)
        #expect(menuTitles(submenu(items)) == ["Show Session", "Unload Now", "-", "End Session"])
        let unload = try #require(submenu(items)?.items.first { $0.title == "Unload Now" })
        #expect(unload.isEnabled && unload.toolTip == MenuStrings().unloadNowToolTip && unload.image != nil)
        try send(unload)
        try send(try #require(submenu(items, row: 1)?.items.first { $0.title == "Unload Now" }))
        #expect(unloaded == ["claude-a", "claude-b"])
        #expect(NSApp.windows.allSatisfy { !$0.isVisible }, "choosing it shows no window")
    }

    @Test("a busy session's Unload Now is dimmed with a tooltip saying when it can be chosen; a hidden one and a missing handler give no item")
    func dimmedAndHidden() throws {
        _ = NSApplication.shared
        let handlers = SessionMenuHandlers(endSession: { _ in }, unloadNow: { _ in })
        let busy = try #require(submenu(SessionMenuItems.items(for: [row(unloadNow: .busy)], handlers: handlers))?.items
            .first { $0.title == "Unload Now" })
        #expect(!busy.isEnabled && busy.toolTip == MenuStrings().unloadNowBusyToolTip)
        #expect(menuTitles(submenu(SessionMenuItems.items(for: [row(unloadNow: .hidden)], handlers: handlers))) == ["End Session"])
        let noHandler = SessionMenuItems.items(for: [row(unloadNow: .available)], endSession: { _ in })
        #expect(menuTitles(submenu(noHandler)) == ["End Session"])
    }

    @Test("the status menu follows an Unload Now handler set at any time")
    func statusMenuWiring() throws {
        _ = NSApplication.shared
        let menu = StatusMenu()
        menu.showSessions([row(unloadNow: .available)])
        var unloaded: [String] = []
        menu.onUnloadNow = { unloaded.append($0) }
        let submenu = try #require(menu.submenu(ofRow: "Checkout"))
        try send(try #require(submenu.items.first { $0.title == "Unload Now" }))
        #expect(unloaded == ["claude-a"])
    }

    @Test("its words come from the Menu table")
    func words() {
        let strings = MenuStrings()
        #expect(strings.unloadNow == "Unload Now")
        #expect(strings.unloadNowToolTip.contains("reopens the same tabs"))
        #expect(!strings.unloadNowBusyToolTip.isEmpty && strings.unloadNowBusyToolTip != "menu.unloadNow.busyToolTip")
    }
}
