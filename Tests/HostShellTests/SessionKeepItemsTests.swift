import AppKit
import Foundation
import Testing

@testable import HostShell

/// A detached session's Keep submenu (ofs-3jg.17), built offscreen: the menu is never opened, the items' actions are sent
/// by hand.
@MainActor
@Suite("Session menu: Keep")
struct SessionKeepItemsTests {
    private let detached = SessionMenuRow(title: "research", subtitle: nil, badge: .detached, claudeSessionID: "claude-a", canReveal: true,
                                          keptUntil: "Jan 2, 2027 at 12:00 PM")

    @Test("a Recent Sessions row opens a submenu of Show Session and Keep (day, week, month) only with a Keep handler")
    func keepSubmenu() throws {
        _ = NSApplication.shared
        var shown: [String] = []
        var none = SessionMenuHandlers()
        none.choose = { shown.append($0) }
        let plain = SessionMenuItems.recentItem(for: [detached], handlers: none)
        #expect(plain.submenu?.items.first?.submenu == nil, "no handler, the row keeps its one action")

        var chosen: [(String, SessionKeepChoice)] = []
        var handlers = none
        handlers.keepSession = { chosen.append(($0, $1)) }
        let recent = SessionMenuItems.recentItem(for: [detached], handlers: handlers)
        let row = try #require(recent.submenu?.items.first)
        #expect(menuTitles(row.submenu) == ["Show Session", "Keep"])
        let show = try #require(row.submenu?.items.first)
        _ = NSApp.sendAction(try #require(show.action), to: show.target, from: show)
        #expect(shown == ["claude-a"])
        let keep = try #require(row.submenu?.items.last)
        #expect(menuTitles(keep.submenu) == ["For a Day", "For a Week", "For a Month"])
        for item in try #require(keep.submenu?.items) { _ = NSApp.sendAction(try #require(item.action), to: item.target, from: item) }
        #expect(chosen.map(\.0) == ["claude-a", "claude-a", "claude-a"])
        #expect(chosen.map(\.1) == [.day, .week, .month])
    }

    @Test("the Keep item carries no tooltip, which would cover its submenu, and gives VoiceOver the text; the row's submenu ends with the session's identity")
    func noToolTipAndIdentity() throws {
        _ = NSApplication.shared
        let row = SessionMenuRow(title: "research", subtitle: nil, badge: .detached, toolTip: "project · claude-a · project",
                                 claudeSessionID: "claude-a", canReveal: true, keptUntil: "Jan 2, 2027 at 12:00 PM")
        var handlers = SessionMenuHandlers()
        handlers.choose = { _ in }
        handlers.keepSession = { _, _ in }
        let recent = SessionMenuItems.recentItem(for: [row], handlers: handlers)
        let submenu = try #require(recent.submenu?.items.first?.submenu)
        #expect(menuTitles(submenu) == ["Show Session", "Keep", "-", "project · claude-a · project"])
        let keep = try #require(submenu.items.first { $0.title == "Keep" })
        #expect(keep.toolTip == nil)
        #expect(keep.accessibilityHelp() == "Keep this session open longer than usual. The row shows when it ends.")
        let identity = try #require(submenu.items.last)
        #expect(identity.tag == SessionMenuItems.identityItemTag && !identity.isEnabled && identity.action == nil)
    }

    @Test("the choices run from now for 1, 7 and 30 days")
    func choiceDates() {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        #expect(SessionKeepChoice.allCases.map { $0.until(from: now).timeIntervalSince(now) } == [86_400, 7 * 86_400, 30 * 86_400])
    }

    @Test("the status menu passes its Keep handler to the submenu of a detached row")
    func statusMenuHandler() throws {
        _ = NSApplication.shared
        let menu = StatusMenu()
        menu.showSessions([detached])
        menu.onRevealSession = { _ in }
        var fromMenu: [(String, SessionKeepChoice)] = []
        menu.onKeepSession = { fromMenu.append(($0, $1)) }
        let recent = try #require(menu.menu.items.first { $0.title == "Recent Sessions" })
        let row = try #require(recent.submenu?.items.first)
        let keep = try #require(row.submenu?.items.first { $0.title == "Keep" })
        let week = try #require(keep.submenu?.items.first { $0.title == "For a Week" })
        _ = NSApp.sendAction(try #require(week.action), to: week.target, from: week)
        #expect(fromMenu.map(\.0) == ["claude-a"] && fromMenu.map(\.1) == [.week])
    }
}
