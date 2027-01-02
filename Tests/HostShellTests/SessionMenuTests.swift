import AppKit
import Foundation
import Testing

@testable import HostShell

@Suite("Session menu rows")
struct SessionMenuRowTests {
    private let utc = TimeZone(identifier: "UTC")!
    private let english = Locale(identifier: "en_US")
    /// 2026-12-17 12:00 UTC.
    private let now = Date(timeIntervalSince1970: 1_797_508_800)

    private func row(_ facts: SessionMenuFacts) -> SessionMenuRow {
        SessionMenuRow(facts, now: now, locale: english, timeZone: utc)
    }

    /// The subtitle with the narrow no-break space the formatter puts before AM/PM made plain.
    private func subtitle(_ facts: SessionMenuFacts) -> String? {
        row(facts).subtitle?.replacingOccurrences(of: "\u{202F}", with: " ")
    }

    private func facts(
        name: String? = nil, tabTitle: String? = "Checkout", isDetached: Bool = false, keepUntil: Date? = nil,
        working: Int = 0, waiting: Int = 0, paused: Bool = false, canReveal: Bool = false, revealed: Bool = false
    ) -> SessionMenuFacts {
        SessionMenuFacts(
            claudeSessionID: "9f3c1a7e-0000-4000-8000-000000000000", sessionName: name, projectFolder: "shop", profile: "work",
            tabTitle: tabTitle, isDetached: isDetached, keepUntil: keepUntil, callsWorking: working, callsWaitingForHuman: waiting,
            isPaused: paused, canReveal: canReveal, isRevealed: revealed)
    }

    @Test("a shown session says shown over idle, driving and paused; needs you and detached stay (ofs-ml8.3)")
    func shownBadge() {
        #expect(row(facts(revealed: true)).badge == .shown)
        #expect(row(facts(working: 1, revealed: true)).badge == .shown)
        #expect(row(facts(paused: true, revealed: true)).badge == .shown)
        #expect(row(facts(waiting: 1, revealed: true)).badge == .needsYou)
        #expect(row(facts(isDetached: true, revealed: true)).badge == .detached)
        #expect(row(facts(revealed: false)).badge == .idle)
    }

    @Test("a read-only session says so first in its subtitle, before the tab title and the keep-until (ofs-5uz.32)")
    func readOnlyRow() {
        func readOnly(tabTitle: String? = "Checkout", isDetached: Bool = false, keepUntil: Date? = nil) -> SessionMenuFacts {
            var facts = facts(tabTitle: tabTitle, isDetached: isDetached, keepUntil: keepUntil)
            facts.isReadOnly = true
            return facts
        }
        #expect(row(readOnly()).subtitle == "Read-only · Checkout")
        #expect(row(readOnly()).isReadOnly)
        #expect(row(readOnly(tabTitle: nil)).subtitle == "Read-only")
        #expect(subtitle(readOnly(isDetached: true, keepUntil: now.addingTimeInterval(3600))) == "Read-only · Checkout · kept until 1:00 PM")
        #expect(row(readOnly()).badge == .idle, "read-only is not a badge: the badge still says what the session is doing")
        #expect(row(facts()).subtitle == "Checkout" && !row(facts()).isReadOnly)
    }

    @Test("a reveal's note is the row's subtitle while it shows, with the VoiceOver label to match, and the item carries it (ofs-2wl)")
    @MainActor func revealNote() throws {
        var waiting = facts()
        waiting.revealNote = .waitingForStep
        #expect(row(waiting).subtitle == "Waiting for the agent's current step…")
        #expect(row(waiting).menuSubtitle == "Waiting for the agent's current step…")
        #expect(row(waiting).accessibilityLabel == "shop, Waiting for the agent's current step…")
        var failed = facts()
        failed.revealNote = .couldNotShow(reason: SessionRevealNote.stepStillRunningReason)
        failed.isReadOnly = true
        #expect(row(failed).subtitle == "Could not show: the agent's step is still running", "the note is the whole subtitle")
        #expect(row(failed).accessibilityLabel.contains("Could not show: the agent's step is still running"))
        #expect(row(facts()).subtitle == "Checkout" && row(facts()).revealNote == nil)
        #expect(row(facts()).accessibilityLabel == "shop, Idle · Checkout")
        // The menu item: the line, and the label that matches it.
        let item = try #require(SessionMenuItems.items(for: [row(waiting)]).first { $0.tag == SessionMenuItems.sessionRowTag })
        #expect(item.subtitle == "Waiting for the agent's current step…")
        #expect(item.accessibilityLabel() == row(waiting).accessibilityLabel)
    }

    @Test("a row carries its Claude session id, and can be chosen when the session has a page or is shown (ofs-ml8.3)")
    func revealFacts() {
        #expect(row(facts()).claudeSessionID == "9f3c1a7e-0000-4000-8000-000000000000")
        #expect(row(facts()).canReveal == false)
        #expect(row(facts(canReveal: true)).canReveal == true)
        #expect(row(facts(canReveal: false, revealed: true)).canReveal == true, "a shown session can always be brought forward")
    }

    @Test("an unnamed session's title is its project folder; folder, six-character id and profile are in the tooltip (ofs-4jv)")
    func label() {
        let row = row(facts())
        #expect(row.title == "shop")
        #expect(row.toolTip == "shop · 9f3c1a · work")
        #expect(row.subtitle == "Checkout")
        #expect(row.badge == .idle && !row.isNamed)
    }

    @Test("a named session's title is only its name, with the tab title beneath and folder, id and profile in the tooltip")
    func named() {
        let row = row(facts(name: "Checkout bug"))
        #expect(row.title == "Checkout bug" && row.isNamed)
        #expect(row.subtitle == "Checkout")
        #expect(row.toolTip == "shop · 9f3c1a · work")
        #expect(row.badge == .idle)
    }

    @Test("an empty name reads as no name; an empty folder leaves the short id as the title")
    func unnamedEdges() {
        #expect(row(facts(name: "")).title == "shop")
        #expect(row(facts(name: "")).toolTip == "shop · 9f3c1a · work")
        let noFolder = SessionMenuFacts(claudeSessionID: "9f3c1a7e-0000", projectFolder: "  ", profile: "work")
        #expect(SessionMenuRow(noFolder).title == "9f3c1a")
    }

    @Test("a folder profile's internal id never shows: not in the title, not in the tooltip (ofs-4jv)")
    func noProfileID() {
        let folder = SessionMenuFacts(claudeSessionID: "e2e-c7deea16fd8b-0000", projectFolder: "e2e-c7deea16fd8b",
                                      profile: "e2e-c7deea16fd8b~98e286fae31d", tabTitle: "Fixture signed in")
        let row = SessionMenuRow(folder)
        #expect(row.title == "e2e-c7deea16fd8b")
        #expect(row.toolTip == "e2e-c7deea16fd8b · e2e-c7 · e2e-c7deea16fd8b")
        for text in [row.title, row.toolTip ?? "", row.menuSubtitle ?? "", row.accessibilityLabel] {
            #expect(!text.contains("~") && !text.contains("98e286fae31d"), "\(text)")
        }
        #expect(SessionMenuRow.shownProfile("site~3f9a2c1d5e6b") == "site")
        #expect(SessionMenuRow.shownProfile("work") == "work")
        #expect(SessionMenuRow.shownProfile("~odd") == "~odd", "a name that starts with ~ is left whole")
    }

    @Test("two rows that would read the same get the start of the session id, as long as it takes; unique titles stay (ofs-4jv)")
    func distinguished() {
        func unnamed(_ id: String, _ folder: String = "shop") -> SessionMenuRow {
            SessionMenuRow(SessionMenuFacts(claudeSessionID: id, projectFolder: folder, profile: "shop~3f9a2c1d5e6b"))
        }
        func named(_ id: String, _ name: String) -> SessionMenuRow {
            SessionMenuRow(SessionMenuFacts(claudeSessionID: id, sessionName: name, projectFolder: "shop", profile: "work"))
        }
        #expect(SessionMenuRow.distinguished([unnamed("9f3c1a7e-1"), unnamed("0b2d44aa-2"), unnamed("77aa00bb", "docs")]).map(\.title)
            == ["shop · 9f3c1a", "shop · 0b2d44", "docs"])
        #expect(SessionMenuRow.distinguished([unnamed("9f3c1a7e-1"), unnamed("9f3c1a7f-2")]).map(\.title)
            == ["shop · 9f3c1a7e", "shop · 9f3c1a7f"], "six characters at least, more until they differ")
        #expect(SessionMenuRow.distinguished([named("aaaaaa-1", "shop"), unnamed("bbbbbb-2")]).map(\.title)
            == ["shop", "shop · bbbbbb"], "a name the agent chose keeps its words")
        #expect(SessionMenuRow.distinguished([named("aaaaaa-1", "Fix"), named("bbbbbb-2", "Fix")]).map(\.title)
            == ["Fix · aaaaaa", "Fix · bbbbbb"])
        #expect(SessionMenuRow.distinguished([named("aaaaaa-1", "Fix"), named("bbbbbb-2", "Fix"), unnamed("cccccc-3", "Fix")]).map(\.title)
            == ["Fix · aaaaaa", "Fix · bbbbbb", "Fix · cccccc"])
        #expect(SessionMenuRow.distinguished([unnamed("9f3c1a7e-1")]).map(\.title) == ["shop"])
    }

    @Test("a detached named session keeps its name, with the keep-until beneath")
    func namedDetached() {
        let today = now.addingTimeInterval(3 * 3600)
        let detached = facts(name: "Checkout bug", isDetached: true, keepUntil: today)
        #expect(row(detached).title == "Checkout bug")
        #expect(subtitle(detached) == "Checkout · kept until 3:00 PM")
        #expect(row(detached).menuSubtitle?.replacingOccurrences(of: "\u{202F}", with: " ") == "Claude session ended · kept until 3:00 PM")
        #expect(row(detached).badge == .detached)
        #expect(row(detached).toolTip == "shop · 9f3c1a · work")
    }

    @Test("the menu's line says the state in words, then the tab title, or the question for a waiting session")
    func menuSubtitle() {
        #expect(row(facts()).menuSubtitle == "Idle · Checkout")
        #expect(row(facts(working: 1)).menuSubtitle == "Acting · Checkout")
        #expect(row(facts(paused: true)).menuSubtitle == "Paused · Checkout")
        #expect(row(facts(revealed: true)).menuSubtitle == "Shown · Checkout")
        #expect(row(facts(tabTitle: nil)).menuSubtitle == "Idle")
        #expect(row(facts(waiting: 1)).menuSubtitle == "Needs you · Checkout", "a wait with no question of its own")
        var asked = facts()
        asked.approvals = [SessionApprovalRow(id: 1, prompt: "Use the login?")]
        #expect(row(asked).menuSubtitle == "Needs you · Use the login?")
        var handoff = facts()
        handoff.handoff = SessionHandoffRow()
        #expect(row(handoff).badge == .needsYou && row(handoff).isWaiting)
        #expect(row(handoff).menuSubtitle == "Needs you · Waiting for you to take over")
        var readOnly = facts()
        readOnly.isReadOnly = true
        #expect(row(readOnly).menuSubtitle == "Read-only · Checkout")
        readOnly.callsWorking = 1
        #expect(row(readOnly).menuSubtitle == "Acting · Read-only · Checkout")
        var detachedHandoff = facts(isDetached: true)
        detachedHandoff.handoff = SessionHandoffRow()
        #expect(row(detachedHandoff).handoff == nil && row(detachedHandoff).badge == .detached)
    }

    @Test("a row's due time is the soonest of its questions' and its handoff's")
    func dueDate() {
        var asked = facts()
        asked.approvals = [SessionApprovalRow(id: 1, prompt: "A", deadline: now.addingTimeInterval(90)),
                           SessionApprovalRow(id: 2, prompt: "B", deadline: now.addingTimeInterval(30))]
        asked.handoff = SessionHandoffRow(deadline: now.addingTimeInterval(60))
        #expect(row(asked).dueDate == now.addingTimeInterval(30))
        #expect(row(facts()).dueDate == nil)
    }

    @Test("a working call is driving; a call waiting for the human needs you and outranks driving")
    func badges() {
        #expect(row(facts(working: 1)).badge == .driving)
        #expect(row(facts(working: 2, waiting: 1)).badge == .needsYou)
    }

    @Test("while every session is paused an attached session says paused, over idle and driving; needs you and detached stay (ofs-ml8.13)")
    func pausedBadge() {
        var paused = facts()
        paused.isPaused = true
        #expect(row(paused).badge == .paused)
        paused.callsWorking = 1
        #expect(row(paused).badge == .paused, "a call still finishing does not hide the pause")
        paused.callsWaitingForHuman = 1
        #expect(row(paused).badge == .needsYou, "a session waiting for the person still says so")
        var detached = facts(isDetached: true)
        detached.isPaused = true
        #expect(row(detached).badge == .detached)
        #expect(row(facts()).badge == .idle, "not paused by default")
    }

    @Test("a detached session says so and shows its keep-until, the time alone when it is today")
    func detached() {
        let today = now.addingTimeInterval(3 * 3600)
        let tomorrow = now.addingTimeInterval(24 * 3600)
        #expect(subtitle(facts(isDetached: true, keepUntil: today)) == "Checkout · kept until 3:00 PM")
        #expect(row(facts(isDetached: true, keepUntil: today)).badge == .detached)
        #expect(subtitle(facts(tabTitle: nil, isDetached: true, keepUntil: tomorrow)) == "kept until Dec 18, 2026 at 12:00 PM")
        // A work badge never overrides detached: nothing is running without a helper.
        #expect(row(facts(isDetached: true, working: 1)).badge == .detached)
    }

    @Test("no tab and no keep-until leaves the subtitle empty; the keep-until is ignored while attached")
    func emptySubtitle() {
        #expect(row(facts(tabTitle: nil)).subtitle == nil)
        #expect(row(facts(tabTitle: nil, keepUntil: now)).subtitle == nil)
    }

    @Test("every badge has its wording")
    func badgeWords() {
        #expect(SessionBadge.allCases.map(\.rawValue) == [
            "driving", "idle", "suspended", "unloaded", "needs you", "waiting for approval", "opted out", "detached", "paused",
            "shown",
        ])
    }
}

/// The titles of a menu's items, separators as "-".
@MainActor
func menuTitles(_ menu: NSMenu?) -> [String] {
    (menu?.items ?? []).map { $0.isSeparatorItem ? "-" : $0.title }
}

@MainActor
@Suite("Session menu items")
struct SessionMenuItemTests {
    /// The menu as the status item builds it, without a status item: nothing appears in the menubar.
    private func menu(for rows: [SessionMenuRow]) -> NSMenu {
        let menu = NSMenu(title: "Offstage")
        menu.autoenablesItems = false
        for item in SessionMenuItems.items(for: rows) { menu.addItem(item) }
        return menu
    }

    @Test("each attached session becomes a standard row under Sessions: title, state line and state icon, no tooltip, no badge, no action")
    func itemsCarryTheRow() throws {
        let menu = menu(for: [
            SessionMenuRow(title: "shop", subtitle: "Checkout", badge: .driving, toolTip: "shop · 9f3c1a · work"),
            SessionMenuRow(title: "Checkout bug", subtitle: "Cart", badge: .idle, toolTip: "shop · 7a7a7a · work"),
        ])
        #expect(menuTitles(menu) == ["Sessions", "shop", "Checkout bug"])
        #expect(try #require(menu.items.first).isSectionHeader)
        let rows = Array(menu.items.dropFirst())
        #expect(rows.map(\.subtitle) == ["Acting · Checkout", "Idle · Cart"])
        #expect(rows.allSatisfy { $0.badge == nil && $0.action == nil && $0.tag == SessionMenuItems.sessionRowTag && $0.image != nil })
        #expect(rows.allSatisfy { $0.toolTip == nil }, "a row's tooltip would cover its submenu (ofs-d7w)")
        #expect(rows.map { $0.accessibilityHelp() } == ["shop · 9f3c1a · work", "shop · 7a7a7a · work"], "VoiceOver keeps the identity")
        #expect(rows.map { $0.accessibilityLabel() } == ["shop, Acting · Checkout", "Checkout bug, Idle · Cart"])
        #expect(rows.allSatisfy { $0.submenu == nil }, "without handlers or questions there is nothing to open")
    }

    @Test("each state has an icon of its own shape")
    func stateIcons() {
        func symbol(_ badge: SessionBadge, readOnly: Bool = false) -> String? {
            SessionMenuItems.stateSymbol(for: SessionMenuRow(title: "a", subtitle: nil, badge: badge, isReadOnly: readOnly))
        }
        let shapes = [symbol(.needsYou), symbol(.driving), symbol(.idle), symbol(.idle, readOnly: true), symbol(.paused), symbol(.shown)]
        #expect(shapes == ["exclamationmark.circle", "waveform", "moon", "pencil.slash", "pause.circle", "eye"],
                "read-only is a crossed pencil: a padlock means a secure connection")
        #expect(Set(shapes.compactMap { $0 }).count == shapes.count)
        #expect(shapes.allSatisfy { NSImage(systemSymbolName: $0 ?? "", accessibilityDescription: nil) != nil })
    }

    @Test("an empty list shows a disabled placeholder")
    func placeholder() throws {
        let menu = menu(for: [])
        #expect(menu.items.map(\.title) == ["No sessions"])
        #expect(try #require(menu.items.first).isEnabled == false)
    }

    @Test("with a reveal handler each row's submenu starts with Show Session, naming its session, dimmed while it has no page (ofs-ml8.3)")
    func rowsReveal() throws {
        _ = NSApplication.shared
        var chosen: [String] = []
        let items = SessionMenuItems.items(for: [
            SessionMenuRow(title: "Checkout bug", subtitle: "Cart", badge: .idle, claudeSessionID: "claude-a", canReveal: true),
            SessionMenuRow(title: "notes", subtitle: nil, badge: .idle, claudeSessionID: "claude-b", canReveal: false),
        ], choose: { chosen.append($0) })
        let rows = items.filter { $0.tag == SessionMenuItems.sessionRowTag }
        #expect(rows.allSatisfy { !($0.target is MenuClosureAction) }, "a row only opens its submenu")
        let shows = try rows.map { try #require($0.submenu?.items.first) }
        #expect(shows.map(\.title) == ["Show Session", "Show Session"])
        #expect(shows.map(\.isEnabled) == [true, false])
        #expect(shows.allSatisfy { $0.toolTip == SessionMenuItems.showSessionToolTip })
        for item in shows { _ = NSApp.sendAction(try #require(item.action), to: item.target, from: item) }
        #expect(chosen == ["claude-a", "claude-b"], "the item's own action names its session; the menu dims the second")
        let entries = rows.map(StatusMenuEntry.entry(for:))
        #expect(entries.map(\.kind) == [.submenu, .submenu])
        #expect(entries.map { $0.children.map(\.title) } == [["Show Session"], ["Show Session"]])
    }

    @Test("a read-only row's submenu has Turn Off Read-Only after Show Session, only with a handler (ofs-5uz.32)")
    func readOnlyTurnOffItem() throws {
        _ = NSApplication.shared
        let rows = [
            SessionMenuRow(title: "Checkout bug", subtitle: "Cart", badge: .idle, claudeSessionID: "claude-a", canReveal: true,
                           isReadOnly: true),
            SessionMenuRow(title: "notes", subtitle: nil, badge: .idle, claudeSessionID: "claude-b", canReveal: true),
        ]
        #expect(SessionMenuItems.items(for: rows).allSatisfy { $0.submenu == nil }, "without a handler there is no turn-off item")
        var turnedOff: [String] = []
        let items = SessionMenuItems.items(for: rows, choose: { _ in }, turnOffReadOnly: { turnedOff.append($0) })
        let readOnly = try #require(items.first { $0.title == "Checkout bug" })
        #expect(readOnly.subtitle == "Read-only · Cart")
        #expect(menuTitles(readOnly.submenu) == ["Show Session", "Turn Off Read-Only"])
        #expect(menuTitles(items.first { $0.title == "notes" }?.submenu) == ["Show Session"])
        let turnOff = try #require(readOnly.submenu?.items.last)
        #expect(turnOff.isEnabled && turnOff.badge == nil && turnOff.indentationLevel == 0)
        #expect(turnOff.toolTip == "Let this session's pages write again (POST, PUT, PATCH, DELETE). Only you can turn read-only off.")
        _ = NSApp.sendAction(try #require(turnOff.action), to: turnOff.target, from: turnOff)
        #expect(turnedOff == ["claude-a"])

        let menu = StatusMenu()
        menu.showSessions(rows)
        #expect(menu.sessionTitles == ["Checkout bug", "notes"])
        var fromMenu: [String] = []
        menu.onTurnOffReadOnly = { fromMenu.append($0) }
        #expect(menu.sessionTitles == ["Checkout bug", "notes"], "the items are in the submenus, not among the rows")
        let item = try #require(menu.submenu(ofRow: "Checkout bug")?.items.first { $0.title == "Turn Off Read-Only" })
        _ = NSApp.sendAction(try #require(item.action), to: item.target, from: item)
        #expect(fromMenu == ["claude-a"])
    }

    @Test("the status menu's Show Session sends the reveal handler set at any time, with the row's session (ofs-ml8.3)")
    func statusMenuRevealHandler() throws {
        _ = NSApplication.shared
        let menu = StatusMenu()
        menu.showSessions([SessionMenuRow(title: "Checkout bug", subtitle: nil, badge: .idle, claudeSessionID: "claude-a", canReveal: true)])
        #expect(menu.submenu(ofRow: "Checkout bug") == nil, "no handler yet: nothing to open")
        var chosen: [String] = []
        menu.onRevealSession = { chosen.append($0) }
        let show = try #require(menu.submenu(ofRow: "Checkout bug")?.items.first)
        #expect(show.title == "Show Session" && show.isEnabled)
        _ = NSApp.sendAction(try #require(show.action), to: show.target, from: show)
        #expect(chosen == ["claude-a"])
        menu.showSessions([SessionMenuRow(title: "Checkout bug", subtitle: nil, badge: .shown, claudeSessionID: "claude-a", canReveal: true)])
        #expect(menu.menu.items.first { $0.title == "Checkout bug" }?.subtitle == "Shown")
    }
}
