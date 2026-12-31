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
    @MainActor func revealNote() {
        var waiting = facts()
        waiting.revealNote = .waitingForStep
        #expect(row(waiting).subtitle == "Waiting for the agent's current step…")
        #expect(row(waiting).accessibilityLabel == "shop · 9f3c1a · work, Waiting for the agent's current step…, idle")
        var failed = facts()
        failed.revealNote = .couldNotShow(reason: SessionRevealNote.stepStillRunningReason)
        failed.isReadOnly = true
        #expect(row(failed).subtitle == "Could not show: the agent's step is still running", "the note is the whole subtitle")
        #expect(row(failed).accessibilityLabel.contains("Could not show: the agent's step is still running"))
        #expect(row(facts()).subtitle == "Checkout" && row(facts()).revealNote == nil)
        #expect(row(facts()).accessibilityLabel == "shop · 9f3c1a · work, Checkout, idle")
        // The menu item: the subtitle, and the label that matches it (an ordinary row sets none).
        let items = SessionMenuItems.items(for: [row(waiting)])
        #expect(items.first?.subtitle == "Waiting for the agent's current step…")
        #expect(items.first?.accessibilityLabel() == row(waiting).accessibilityLabel)
    }

    @Test("a row carries its Claude session id, and can be chosen when the session has a page or is shown (ofs-ml8.3)")
    func revealFacts() {
        #expect(row(facts()).claudeSessionID == "9f3c1a7e-0000-4000-8000-000000000000")
        #expect(row(facts()).canReveal == false)
        #expect(row(facts(canReveal: true)).canReveal == true)
        #expect(row(facts(canReveal: false, revealed: true)).canReveal == true, "a shown session can always be brought forward")
    }

    @Test("the label is project folder, six-character id and profile; the tab title sits beneath")
    func label() {
        let row = row(facts())
        #expect(row.title == "shop · 9f3c1a · work")
        #expect(row.subtitle == "Checkout")
        #expect(row.badge == .idle)
    }

    @Test("a named session's title is only its name, with the tab title beneath and folder, id and profile in the tooltip")
    func named() {
        let row = row(facts(name: "Checkout bug"))
        #expect(row.title == "Checkout bug")
        #expect(row.subtitle == "Checkout")
        #expect(row.toolTip == "shop · 9f3c1a · work")
        #expect(row.badge == .idle)
    }

    @Test("an unnamed session keeps the old label and has no tooltip, which would only repeat it")
    func unnamedTooltip() {
        #expect(row(facts()).toolTip == nil)
        #expect(row(facts(name: "")).title == "shop · 9f3c1a · work")
        #expect(row(facts(name: "")).toolTip == nil)
    }

    @Test("a detached named session keeps its name, with the keep-until beneath")
    func namedDetached() {
        let today = now.addingTimeInterval(3 * 3600)
        let detached = facts(name: "Checkout bug", isDetached: true, keepUntil: today)
        #expect(row(detached).title == "Checkout bug")
        #expect(subtitle(detached) == "Checkout · kept until 3:00 PM")
        #expect(row(detached).badge == .detached)
        #expect(row(detached).toolTip == "shop · 9f3c1a · work")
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

    @Test("each row becomes an item with its title, subtitle, badge and tooltip")
    func itemsCarryTheRow() throws {
        let menu = menu(for: [
            SessionMenuRow(title: "shop · 9f3c1a · work", subtitle: "Checkout", badge: .driving),
            SessionMenuRow(title: "notes · 0b2d44 · default", subtitle: nil, badge: .detached),
            SessionMenuRow(title: "Checkout bug", subtitle: "Cart", badge: .idle, toolTip: "shop · 7a7a7a · work"),
        ])
        #expect(menu.items.map(\.title) == ["shop · 9f3c1a · work", "notes · 0b2d44 · default", "Checkout bug"])
        #expect(menu.items.map(\.subtitle) == ["Checkout", nil, "Cart"])
        #expect(menu.items.map { $0.badge?.stringValue } == ["driving", "detached", "idle"])
        #expect(menu.items.map(\.toolTip) == [nil, nil, "shop · 7a7a7a · work"])
        #expect(menu.items.allSatisfy { $0.action == nil && !$0.isSeparatorItem })
    }

    @Test("an empty list shows a disabled placeholder")
    func placeholder() throws {
        let menu = menu(for: [])
        #expect(menu.items.map(\.title) == ["No sessions"])
        #expect(try #require(menu.items.first).isEnabled == false)
    }

    @Test("with a reveal handler each row is an action naming its session, dimmed while the session has no page (ofs-ml8.3)")
    func rowsReveal() throws {
        _ = NSApplication.shared
        var chosen: [String] = []
        let items = SessionMenuItems.items(for: [
            SessionMenuRow(title: "Checkout bug", subtitle: "Cart", badge: .idle, claudeSessionID: "claude-a", canReveal: true),
            SessionMenuRow(title: "notes · 0b2d44 · default", subtitle: nil, badge: .idle, claudeSessionID: "claude-b", canReveal: false),
        ], choose: { chosen.append($0) })
        #expect(items.map(\.isEnabled) == [true, false])
        #expect(items.allSatisfy { $0.action != nil && $0.target != nil })
        for item in items { _ = NSApp.sendAction(try #require(item.action), to: item.target, from: item) }
        #expect(chosen == ["claude-a", "claude-b"], "the item's own action names its session; the menu dims the second")
        let entries = items.map(StatusMenuEntry.entry(for:))
        #expect(entries.map(\.kind) == [.action, .action])
        #expect(entries.map(\.isEnabled) == [true, false])
    }

    @Test("a read-only row has an indented Turn Off Read-Only item under it that names its session, only with a handler (ofs-5uz.32)")
    func readOnlyTurnOffItem() throws {
        _ = NSApplication.shared
        let rows = [
            SessionMenuRow(title: "Checkout bug", subtitle: "Read-only · Cart", badge: .idle, claudeSessionID: "claude-a", canReveal: true,
                           isReadOnly: true),
            SessionMenuRow(title: "notes · 0b2d44 · default", subtitle: nil, badge: .idle, claudeSessionID: "claude-b", canReveal: true),
        ]
        #expect(SessionMenuItems.items(for: rows).map(\.title) == ["Checkout bug", "notes · 0b2d44 · default"],
                "without a handler there is no turn-off item")
        var turnedOff: [String] = []
        let items = SessionMenuItems.items(for: rows, choose: { _ in }, turnOffReadOnly: { turnedOff.append($0) })
        #expect(items.map(\.title) == ["Checkout bug", "Turn Off Read-Only", "notes · 0b2d44 · default"])
        let turnOff = items[1]
        #expect(turnOff.indentationLevel == 1 && turnOff.isEnabled && turnOff.badge == nil)
        #expect(turnOff.toolTip == "Let this session's pages write again (POST, PUT, PATCH, DELETE). Only you can turn read-only off.")
        _ = NSApp.sendAction(try #require(turnOff.action), to: turnOff.target, from: turnOff)
        #expect(turnedOff == ["claude-a"])

        let menu = StatusMenu()
        menu.showSessions(rows)
        #expect(menu.sessionTitles == ["Checkout bug", "notes · 0b2d44 · default"])
        var fromMenu: [String] = []
        menu.onTurnOffReadOnly = { fromMenu.append($0) }
        #expect(menu.sessionTitles == ["Checkout bug", "Turn Off Read-Only", "notes · 0b2d44 · default"])
        let item = try #require(menu.menu.items.first { $0.title == "Turn Off Read-Only" })
        _ = NSApp.sendAction(try #require(item.action), to: item.target, from: item)
        #expect(fromMenu == ["claude-a"])
    }

    @Test("the status menu's rows send the reveal handler set at any time, with the chosen row's session (ofs-ml8.3)")
    func statusMenuRevealHandler() throws {
        _ = NSApplication.shared
        let menu = StatusMenu()
        menu.showSessions([SessionMenuRow(title: "Checkout bug", subtitle: nil, badge: .idle, claudeSessionID: "claude-a", canReveal: true)])
        let before = try #require(menu.menu.items.first)
        #expect(before.action == nil, "no handler yet: the row is text")
        var chosen: [String] = []
        menu.onRevealSession = { chosen.append($0) }
        let row = try #require(menu.menu.items.first)
        #expect(row.title == "Checkout bug" && row.isEnabled)
        _ = NSApp.sendAction(try #require(row.action), to: row.target, from: row)
        #expect(chosen == ["claude-a"])
        menu.showSessions([SessionMenuRow(title: "Checkout bug", subtitle: nil, badge: .shown, claudeSessionID: "claude-a", canReveal: true)])
        #expect(menu.menu.items.first?.badge?.stringValue == "shown")
    }
}
