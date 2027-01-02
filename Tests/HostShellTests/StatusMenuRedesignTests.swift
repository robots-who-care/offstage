import AppKit
import Foundation
import Testing

@testable import HostShell

// The status menu's redesign (ofs-l9d, ofs-g0q, ofs-4jv): one question card under Waiting for You, the sessions as
// standard rows with submenus, Recent Sessions, the card's drawing, the notification's highlight held
// until the pointer moves, and the click guard. Every menu is built in memory; none is opened, no window is ordered in,
// and the pointer is a stand-in.

/// 2026-12-17 12:00 UTC.
private let noon = Date(timeIntervalSince1970: 1_797_508_800)
private let utc = TimeZone(identifier: "UTC")!
private let english = Locale(identifier: "en_US")

/// Text with the narrow no-break space the time formatter puts before AM/PM made plain.
private func plain(_ text: String?) -> String? {
    text?.replacingOccurrences(of: "\u{202F}", with: " ")
}

private let vendorPrompt = "Sign in to login.example.net with the agent's passkey?"
private let vendorDetail = "A page asks to use the agent's passkey for this site. The agent never sees its key."
private let vendorFrame = "It comes from a frame of https://login.example.net inside https://vendor.example."
private let loginPrompt = "Use the login \u{201C}Router\u{201D} on site.example?"
private let loginDetail = "An agent wants to sign in with it. It never sees the password."

private func session(
    _ id: String, name: String? = nil, folder: String = "project", tab: String? = "Tab", working: Int = 0, waiting: Int = 0,
    readOnly: Bool = false, detached: Bool = false, keepUntil: Date? = nil, approvals: [SessionApprovalRow] = [],
    handoff: SessionHandoffRow? = nil, folderPath: String? = nil
) -> SessionMenuRow {
    let logins = folderPath.map {
        SessionProfileLogins(storeKey: "folder:" + $0, name: folder + "~3f9a2c1d5e6b", folder: folder)
    }
    return SessionMenuRow(SessionMenuFacts(
        claudeSessionID: id, sessionName: name, projectFolder: folder, profile: folder + "~3f9a2c1d5e6b", tabTitle: tab,
        isDetached: detached, keepUntil: keepUntil, callsWorking: working, callsWaitingForHuman: waiting, canReveal: true,
        isReadOnly: readOnly, approvals: approvals, profileLogins: logins, handoff: handoff), now: noon, locale: english, timeZone: utc)
}

/// The sessions of the design's first moment: two waiting (the vendor portal's framed passkey question due first), one
/// acting, one idle, one read-only.
private func designRows() -> [SessionMenuRow] {
    [
        session("docs-0001", name: "Docs research", tab: "Apple Developer Documentation", working: 1),
        session("shop-0002", name: "Shop site", tab: "Shop Site"),
        session("checkout-0003", name: "Checkout flow", tab: "Sign in", approvals: [
            SessionApprovalRow(id: 11, prompt: loginPrompt, detail: loginDetail, deadline: noon.addingTimeInterval(180)),
        ], folderPath: "/private/tmp/placeholder-home/Projects/checkout-flow"),
        session("vendor-0004", name: "Vendor portal", tab: "Vendor", approvals: [
            SessionApprovalRow(id: 12, prompt: vendorPrompt, detail: vendorDetail, choices: [.allowOnce, .allowForSession, .deny],
                               frameLine: vendorFrame, deadline: noon.addingTimeInterval(60)),
        ]),
        session("usage-0005", name: "Usage report", tab: "Usage \u{2013} Example Console", readOnly: true),
    ]
}

/// A status menu with every handler set, times in UTC, the home folder a placeholder, and a stand-in pointer.
@MainActor
private func designMenu(
    _ rows: [SessionMenuRow] = designRows(), focus: StatusMenuFocus? = nil, drawing: String? = nil,
    voiceOver: ManualVoiceOverMonitor = ManualVoiceOverMonitor(isRunning: false),
    assistiveTechnology: ManualAssistiveTechnologyMonitor = ManualAssistiveTechnologyMonitor(), chosen: ((String) -> Void)? = nil,
    announced: ((String) -> Void)? = nil
) -> StatusMenu {
    let menu = StatusMenu(voiceOver: voiceOver, assistiveTechnology: assistiveTechnology,
                          defaultsLookup: { $0 == MenuCardDrawing.defaultsKey ? drawing : nil },
                          pointer: { CGPoint(x: 500, y: 800) }, announce: { announced?($0) })
    menu.locale = english
    menu.timeZone = utc
    menu.home = "/private/tmp/placeholder-home"
    menu.onRevealSession = { chosen?($0) }
    menu.onAnswerApproval = { _, _ in }
    menu.onEndSession = { _ in }
    menu.onSetProfileKeepsSavedLogins = { _, _ in }
    menu.onTurnOffReadOnly = { _ in }
    menu.showSessions(rows, focus: focus)
    return menu
}

/// Every item of `menu`, its submenus' included.
@MainActor
private func allItems(_ menu: NSMenu) -> [NSMenuItem] {
    menu.items.flatMap { [$0] + ($0.submenu.map(allItems) ?? []) }
}

/// Runs the main run loop in its default mode, a little at a time, until `done` or about a second has passed.
@MainActor
private func turnRunLoop(until done: () -> Bool) {
    for _ in 0..<100 where !done() {
        _ = CFRunLoopRunInMode(.defaultMode, 0.01, true)
    }
}

@MainActor
@Suite("Status menu redesign: the design's moments (ofs-l9d)")
struct StatusMenuMomentTests {
    @Test("moment 1: one card, the question due soonest, with its frame line and its answers, Deny last; the sessions beneath")
    func oneCard() throws {
        let menu = designMenu()
        #expect(Array(menu.titles.prefix(15)) == [
            "Waiting for You \u{00B7} 2", SessionMenuItems.wrappedTitle("Vendor portal: \(vendorPrompt)"), SessionMenuItems.wrappedTitle(vendorFrame),
            "Allow Once", "Allow for This Session", "Deny", "-", "Sessions", "Vendor portal", "Checkout flow", "Docs research", "Shop site", "Usage report", "-", StatusMenuActionRow.itemTitle,
        ])
        let items = menu.menu.items
        #expect(items[0].isSectionHeader && items[7].isSectionHeader)
        let text = items[1]
        #expect(!text.isEnabled && text.action == nil && text.tag == SessionMenuItems.questionTextTag)
        #expect(plain(text.subtitle) == "Answer by 12:01 PM · \(vendorDetail)", "when it gives up, then the detail")
        #expect(plain(text.toolTip) == "Vendor portal · answer by 12:01 PM")
        #expect(plain(text.accessibilityLabel()) == "Vendor portal · answer by 12:01 PM. \(vendorPrompt). \(vendorDetail)")
        let frame = items[2]
        #expect(!frame.isEnabled && frame.tag == SessionMenuItems.questionTextTag && frame.image != nil)
        let answers = Array(items[3...5])
        #expect(answers.map(\.identifier?.rawValue) == ["offstage.approval.12.allow_once", "offstage.approval.12.allow_for_session",
                                                        "offstage.approval.12.deny"])
        #expect(answers.allSatisfy { $0.isEnabled && $0.action != nil && $0.tag == SessionMenuItems.approvalItemTag && $0.image != nil })
        #expect(answers.map { $0.accessibilityLabel() } == ["Allow Once", "Allow for This Session", "Deny"].map {
            "\($0): \(vendorPrompt) \(vendorFrame)"
        })
        #expect(answers.map(\.toolTip) == [SessionApprovalRow.Choice.allowOnce, .allowForSession, .deny].map(\.toolTip))
        #expect(answers.map { plain($0.accessibilityHelp()) } == [SessionApprovalRow.Choice.allowOnce, .allowForSession, .deny].map {
            "Vendor portal · answer by 12:01 PM. \($0.toolTip)"
        }, "whose question it is and when it gives up, then what the answer does")
        #expect(answers.map { $0.accessibilityUserInputLabels() } == [["Allow Once"], ["Allow for This Session"], ["Deny"]],
                "Voice Control's \u{201C}Click Allow Once\u{201D} names the answer alone")
        #expect(menu.layout.card?.approvalID == 12)
        #expect(menu.shownSessionRows.map(\.title) == ["Vendor portal", "Checkout flow", "Docs research", "Shop site", "Usage report"],
                "waiting sessions first by due time, then the rest in start order")
        let subtitles = menu.menu.items.filter { $0.tag == SessionMenuItems.sessionRowTag }.map(\.subtitle)
        #expect(subtitles == ["Needs you · Sign in to login.example.net with the agent's passkey?",
                              "Needs you · Use the login \u{201C}Router\u{201D} on site.example?",
                              "Acting · Apple Developer Documentation", "Idle · Shop Site", "Read-only · Usage \u{2013} Example Console"]
            .map(SessionMenuItems.rowSubtitle))
        #expect(subtitles.first??.contains("\u{2026}") == true, "the passkey question is cut in the middle")
        #expect(subtitles.dropFirst().first == "Needs you · Use the login \u{201C}Router\u{201D} on site.example?", "the short login question fits whole")
        #expect(subtitles.allSatisfy { MenuText.width($0 ?? "", font: MenuText.subtitleFont) <= MenuText.subtitleWidth },
                "each line fits one line of the 400-point menu (ofs-3e4)")
    }

    @Test("moment 2: every other question waits first in its session's submenu, then the session's items; no identifier repeats")
    func waitingSubmenu() throws {
        let menu = designMenu()
        let submenu = try #require(menu.submenu(ofRow: "Checkout flow"))
        #expect(menuTitles(submenu).map { plain($0) ?? $0 } == [
            "Answer by 12:03 PM", loginPrompt, "-", "Allow for This Session", "Deny", "-", "Show Session",
            "Don't Save Logins for This Folder", "-", "project · checko · project", "End Session",
        ])
        #expect(submenu.items[0].isSectionHeader)
        #expect(submenu.items[1].subtitle == loginDetail && !submenu.items[1].isEnabled)
        #expect(submenu.items[7].subtitle == "~/Projects/checkout-flow", "the folder beneath, home as ~")
        // The card's question is not repeated under its session: only Show Session and End Session there.
        #expect(menuTitles(menu.submenu(ofRow: "Vendor portal")) == ["Show Session", "-", "project · vendor · project", "End Session"])
        // (AppKit names an item without an identifier of its own after its action; only Offstage's count here.)
        let identifiers = allItems(menu.menu).compactMap(\.identifier?.rawValue).filter { $0.hasPrefix("offstage.") }
        #expect(identifiers.count == 5)
        #expect(Set(identifiers).count == identifiers.count, "\(identifiers)")
        let row = try #require(menu.menu.items.first { $0.title == "Checkout flow" })
        #expect(row.accessibilityValue() as? String == SessionMenuItems.waitingValue)
        #expect(row.accessibilityLabel() == "Checkout flow, Needs you · \(loginPrompt)")
    }

    @Test("a clicked question is the card, and its session comes first, whatever is due sooner")
    func focusedQuestion() {
        let menu = designMenu(focus: StatusMenuFocus(claudeSessionID: "checkout-0003", approvalID: 11))
        #expect(menu.layout.card?.approvalID == 11)
        #expect(Array(menu.titles.prefix(5)) == ["Waiting for You \u{00B7} 2", SessionMenuItems.wrappedTitle("Checkout flow: \(loginPrompt)"), "Allow for This Session",
                                                 "Deny", "-"])
        #expect(menu.shownSessionRows.first?.title == "Checkout flow")
        #expect(menuTitles(menu.submenu(ofRow: "Vendor portal")).first.map { plain($0) ?? $0 } == "Answer by 12:01 PM")
    }

    @Test("moment 3: a handoff as the card, opened from its notification: the agent's words, and Show Session, highlighted by its identifier")
    func handoffCard() throws {
        _ = NSApplication.shared
        var rows = designRows()
        rows[0] = session("docs-0001", name: "Docs research", tab: "Apple Developer Documentation",
                          handoff: SessionHandoffRow(reason: "Solve the captcha on the sign-in page.", deadline: noon.addingTimeInterval(840)))
        var chosen: [String] = []
        let menu = designMenu(rows, focus: StatusMenuFocus(claudeSessionID: "docs-0001"), chosen: { chosen.append($0) })
        #expect(Array(menu.titles.prefix(4)) == ["Waiting for You \u{00B7} 3", "Docs research: Waiting for you to take over", "Show Session", "-"])
        let text = menu.menu.items[1]
        #expect(plain(text.subtitle)
            == "Take over by 12:14 PM · The agent says: \u{201C}Solve the captcha on the sign-in page.\u{201D} Close the window to hand the page back.")
        #expect(plain(text.toolTip) == "Docs research · take over by 12:14 PM")
        let show = menu.menu.items[2]
        #expect(show.identifier == SessionMenuItems.handoffShowIdentifier(claudeSessionID: "docs-0001"))
        #expect(show.toolTip == "Show this session's page in a window. Closing the window hands the page back to the agent.")
        #expect(show.accessibilityLabel() == "Show Session: Docs research is waiting for you to take over")
        #expect(plain(show.accessibilityHelp()) == "Docs research · take over by 12:14 PM. \(SessionMenuItems.handoffShowToolTip)")
        #expect(show.accessibilityUserInputLabels() == ["Show Session"])
        #expect(menu.highlightItem(try #require(show.identifier), using: { item, _ in item === show }))
        _ = NSApp.sendAction(try #require(show.action), to: show.target, from: show)
        #expect(chosen == ["docs-0001"])
        #expect(menu.menu.items.first { $0.title == "Docs research" }?.subtitle == "Needs you · Waiting for you to take over")
        // Without the click, the question due first is the card; the handoff waits in its submenu.
        let unfocused = designMenu(rows)
        #expect(unfocused.layout.card?.approvalID == 12)
        #expect(menuTitles(unfocused.submenu(ofRow: "Docs research")).prefix(1) == ["Waiting for you to take over"])
        #expect(MenuAtSession(response: "status_menu", personSpan: true, firstRowSession: "docs-0001", highlightShowSession: true)
            .highlightName == "show_session")
        #expect(MenuAtSession(response: "status_menu", personSpan: true, firstRowSession: nil, highlightChoice: .allowOnce)
            .highlightName == "allow_once")
    }

    @Test("moment 4: a passkey's creation is the card with Allow Once and Deny; the notification's click highlights Allow Once")
    func passkeyCreation() throws {
        let creation = SessionApprovalRow(
            id: 21, prompt: "Create a passkey for login.example.net?", detail: "It stays on this Mac; the agent never sees its key.",
            choices: [.allowOnce, .deny], frameLine: vendorFrame, deadline: noon.addingTimeInterval(120))
        let rows = [session("vendor-0004", name: "Vendor portal", approvals: [creation])]
        let menu = designMenu(rows, focus: StatusMenuFocus(claudeSessionID: "vendor-0004", approvalID: 21))
        #expect(Array(menu.titles.prefix(6)) == ["Waiting for You \u{00B7} 1", SessionMenuItems.wrappedTitle("Vendor portal: \(creation.prompt)"),
                                                 SessionMenuItems.wrappedTitle(vendorFrame), "Allow Once", "Deny", "-"])
        #expect(SessionMenuItems.highlightChoice(in: menu.shownSessionRows, approvalID: 21) == .allowOnce)
        let identifier = SessionMenuItems.approvalChoiceIdentifier(approvalID: 21, choice: .allowOnce)
        var highlighted: [String] = []
        #expect(menu.highlightItem(identifier, using: { item, _ in
            highlighted.append(item.title)
            return true
        }))
        #expect(highlighted == ["Allow Once"])
    }

    @Test("moment 5: nothing waiting and twelve sessions: eight rows, then More Sessions with the other four")
    func moreSessions() throws {
        let rows = (1...12).map { session("s\($0)-0000", name: "Session \($0)") }
        let menu = designMenu(rows)
        #expect(!menu.titles.contains { $0.hasPrefix(SessionMenuItems.waitingHeader) })
        let top = menu.menu.items.filter { $0.tag == SessionMenuItems.sessionRowTag }.map(\.title)
        #expect(top == (1...8).map { "Session \($0)" })
        let more = try #require(menu.menu.items.first { $0.title == "More Sessions" })
        #expect(more.subtitle == "4 more" && more.image != nil)
        #expect(menuTitles(more.submenu) == (9...12).map { "Session \($0)" })
        #expect(menu.sessionTitles == (1...12).map { "Session \($0)" })
        #expect(menu.shownSessionRows.map(\.title) == (1...12).map { "Session \($0)" })
        #expect(menuTitles(menu.submenu(ofRow: "Session 11")).first == "Show Session", "a folded row keeps its submenu")
    }

    @Test("waiting rows never fold: ten waiting and two idle show the ten, the idle two in More Sessions")
    func waitingNeverFolds() throws {
        let rows = (1...2).map { session("idle\($0)-0000", name: "Idle \($0)") }
            + (1...10).map { session("wait\($0)-0000", name: "Waiting \($0)", waiting: 1) }
        let layout = StatusMenuLayout(rows: rows)
        #expect(layout.rows.map(\.title) == (1...10).map { "Waiting \($0)" })
        #expect(layout.foldedRows.map(\.title) == ["Idle 1", "Idle 2"])
    }

    @Test("moment 7: ended sessions are one Recent Sessions submenu, each showing its session, then End All Recent Sessions")
    func recentSessions() throws {
        _ = NSApplication.shared
        var ended: [String] = []
        var shown: [String] = []
        let rows = [
            session("live-0001", name: "Live"),
            session("rel-0002", name: "Release notes", detached: true, keepUntil: noon.addingTimeInterval(43 * 60)),
            session("bill-0003", name: "Billing export", detached: true, keepUntil: noon.addingTimeInterval(49 * 60)),
        ]
        let menu = designMenu(rows, chosen: { shown.append($0) })
        menu.onEndSession = { ended.append($0) }
        #expect(menu.sessionTitles == ["Live"], "ended sessions are not among the rows")
        let recent = try #require(menu.menu.items.first { $0.title == "Recent Sessions" })
        #expect(recent.subtitle == "2 sessions ended" && recent.image != nil)
        let submenu = try #require(recent.submenu)
        #expect(menuTitles(submenu) == ["Release notes", "Billing export", "-", "End All Recent Sessions"])
        #expect(submenu.items.prefix(2).map { plain($0.subtitle) } == ["Claude session ended · kept until 12:43 PM",
                                                                       "Claude session ended · kept until 12:49 PM"])
        #expect(submenu.items.allSatisfy { $0.submenu == nil }, "one level deep")
        let first = submenu.items[0]
        _ = NSApp.sendAction(try #require(first.action), to: first.target, from: first)
        #expect(shown == ["rel-0002"])
        let endAll = try #require(submenu.items.last)
        #expect(endAll.toolTip == SessionMenuItems.endAllRecentToolTip)
        _ = NSApp.sendAction(try #require(endAll.action), to: endAll.target, from: endAll)
        #expect(ended == ["rel-0002", "bill-0003"])
        #expect(Array(menu.titles.suffix(6).prefix(3)) == ["Recent Sessions", "-", StatusMenuActionRow.itemTitle])
        #expect(SessionMenuItems.recentSubtitle(1) == "1 session ended")
    }
}

@MainActor
@Suite("Status menu: no item that opens a submenu carries a tooltip (ofs-d7w)")
struct StatusMenuSubmenuToolTipTests {
    @Test("walking the whole menu, drawn and plain: no item with a submenu has a tooltip; each session's identity is a line above End Session")
    func noToolTipOnSubmenuItems() throws {
        let offered = SessionMenuRow(SessionMenuFacts(
            claudeSessionID: "offer-0020", sessionName: "Storefront", projectFolder: "shop-site", profile: "shop-site~0a1b2c3d4e5f",
            tabTitle: "Shop"), now: noon, locale: english, timeZone: utc)
        var rows = designRows()
        rows[0] = session("docs-0001", name: "Docs research", handoff: SessionHandoffRow(reason: "Solve the captcha.", deadline: nil))
        rows += (1...9).map { session("more\($0)-0000", name: "Session \($0)") }
        rows += [offered, session("rel-0002", name: "Release notes", detached: true, keepUntil: noon.addingTimeInterval(600))]
        for drawing in [nil, "plain"] {
            let menu = designMenu(rows, drawing: drawing)
            // With the app's Keep handler, a Recent Sessions row opens Show Session and Keep, and Keep its choices.
            menu.onKeepSession = { _, _ in }
            let items = allItems(menu.menu)
            let opening = items.filter { $0.submenu != nil }
            #expect(opening.count >= 18, "the sessions' rows, More Sessions and its rows, Recent Sessions, its row and Keep\(drawing.map { ", " + $0 } ?? "")")
            #expect(opening.contains { $0.title == SessionMenuItems.moreSessionsTitle })
            #expect(opening.contains { $0.title == SessionMenuItems.recentSessionsTitle })
            #expect(opening.contains { $0.title == "Keep" })
            for item in opening {
                #expect(item.toolTip == nil, "\(item.title) opens a submenu and has a tooltip")
                #expect(item.view?.toolTip == nil, "\(item.title)")
            }
            // Recent Sessions' rows too, whether or not they open a submenu: their tooltips covered the rows beneath.
            let recent = try #require(menu.menu.items.first { $0.title == SessionMenuItems.recentSessionsTitle }?.submenu)
            #expect(recent.items.filter { $0.tag == SessionMenuItems.sessionRowTag }.allSatisfy { $0.toolTip == nil })
            #expect(recent.items.first?.accessibilityHelp() == "project · rel-00 · project", "VoiceOver keeps the identity")
            // Each session's identity moved into its submenu, a disabled line right above End Session.
            for title in ["Vendor portal", "Session 9", "Storefront"] {
                let submenu = try #require(menu.submenu(ofRow: title), "\(title)")
                let end = try #require(submenu.items.firstIndex { $0.title == SessionMenuItems.endSessionTitle }, "\(title)")
                let identity = submenu.items[end - 1]
                #expect(identity.tag == SessionMenuItems.identityItemTag && !identity.isEnabled && identity.action == nil, "\(title)")
                #expect(submenu.items[end - 2].isSeparatorItem, "\(title)")
            }
            let vendor = try #require(menu.submenu(ofRow: "Vendor portal")?.items.first { $0.tag == SessionMenuItems.identityItemTag })
            #expect(vendor.title == "project · vendor · project" && vendor.subtitle == nil, "a title the row does not cut is not repeated")
            let row = try #require(menu.menu.items.first { $0.title == "Vendor portal" })
            #expect(row.accessibilityLabel()?.hasPrefix("Vendor portal, Needs you · ") == true, "VoiceOver keeps the full text")
        }
    }
}

@MainActor
@Suite("Status menu redesign: order, cutting and labels (ofs-l9d, ofs-4jv)")
struct StatusMenuTextTests {
    @Test("waiting rows sort by due time, those with none after; the rest keep their order; a focus comes first")
    func ordering() {
        let rows = [
            session("a-0001", name: "A"),
            session("b-0002", name: "B", approvals: [SessionApprovalRow(id: 1, prompt: "B?", deadline: noon.addingTimeInterval(60))]),
            session("c-0003", name: "C", approvals: [SessionApprovalRow(id: 2, prompt: "C?", deadline: noon.addingTimeInterval(30))]),
            session("d-0004", name: "D", waiting: 1),
            session("e-0005", name: "E"),
        ]
        #expect(StatusMenuLayout(rows: rows).rows.map(\.title) == ["C", "B", "D", "A", "E"])
        #expect(StatusMenuLayout(rows: rows).card?.approvalID == 2)
        #expect(StatusMenuLayout(rows: rows, focus: StatusMenuFocus(claudeSessionID: "e-0005")).rows.map(\.title) == ["E", "C", "B", "D", "A"])
        #expect(StatusMenuLayout(rows: rows, focus: StatusMenuFocus(claudeSessionID: "b-0002", approvalID: 1)).card?.approvalID == 1)
    }

    @Test("two unnamed sessions of one folder read apart by the start of their ids; the menu never shows a profile's id (ofs-4jv)")
    func unnamedRows() {
        let rows = [session("9f3c1a7e-1", folder: "e2e-c7deea16fd8b"), session("0b2d44aa-2", folder: "e2e-c7deea16fd8b"),
                    session("77aa00bb-3", folder: "docs")]
        let menu = designMenu(rows)
        #expect(menu.sessionTitles == ["e2e-c7deea16fd8b · 9f3c1a", "e2e-c7deea16fd8b · 0b2d44", "docs"])
        #expect(menu.shownSessionRows.map(\.title) == menu.sessionTitles)
        for item in allItems(menu.menu) {
            for text in [item.title, item.subtitle ?? "", item.toolTip ?? "", item.accessibilityLabel() ?? ""] {
                #expect(!text.contains("~3f9a2c1d5e6b"), "\(text)")
            }
        }
    }

    @Test("titles, lines and paths are cut in the middle to their budgets, the full title in the submenu's identity line and the VoiceOver label")
    func cutting() throws {
        #expect(MenuText.middleCut("abcdefghij", limit: 5) == "ab\u{2026}ij")
        #expect(MenuText.middleCut("abcdefghij", limit: 10) == "abcdefghij")
        #expect(MenuText.middleCut("abcdefghijk", limit: 6).count == 6)
        #expect(MenuText.homeRelative("/private/tmp/placeholder-home/Projects/a", home: "/private/tmp/placeholder-home") == "~/Projects/a")
        #expect(MenuText.homeRelative("/private/tmp/Placeholder-Home/a", home: "/private/tmp/placeholder-home") == "~/a")
        #expect(MenuText.homeRelative("/private/tmp/placeholder-homely/a", home: "/private/tmp/placeholder-home") == "/private/tmp/placeholder-homely/a")
        #expect(MenuText.shortPath("~/Projects/archive/old-location/shop-site") == "~/\u{2026}/old-location/shop-site")
        #expect(MenuText.shortPath("~/code/site") == "~/code/site")
        #expect(MenuText.shortPath("/private/tmp/placeholder/archive/old-location/shop-site", limit: 40) == "/private/\u{2026}/old-location/shop-site")
        #expect(MenuText.shortPath("~/a-very-long-folder-name/and-another-long-one-here", limit: 30).count == 30)
        #expect(MenuText.folderPath(ofStoreKey: "folder:/private/tmp/x") == "/private/tmp/x")
        #expect(MenuText.folderPath(ofStoreKey: "name:work") == nil)

        let long = "An unusually long session name that the agent chose for this work"
        let tab = "A page title that goes on and on well past what the menu can show in one line"
        let menu = designMenu([session("long-0001", name: long, tab: tab)])
        let row = try #require(menu.menu.items.first { $0.tag == SessionMenuItems.sessionRowTag })
        #expect(row.title.count == MenuText.titleBudget && row.title.contains("\u{2026}"))
        #expect(row.title.hasPrefix("An unusually") && row.title.hasSuffix("this work"))
        #expect((row.subtitle?.count ?? 0) <= MenuText.subtitleBudget && row.subtitle?.contains("\u{2026}") == true)
        #expect(MenuText.width(row.subtitle ?? "", font: MenuText.subtitleFont) <= MenuText.subtitleWidth, "cut by its width (ofs-3e4)")
        #expect(row.toolTip == nil, "a tooltip would cover the row's submenu (ofs-d7w)")
        let identity = try #require(row.submenu?.items.first { $0.tag == SessionMenuItems.identityItemTag })
        #expect(identity.title == "project · long-0 · project" && identity.subtitle == long && !identity.isEnabled)
        #expect(identity.accessibilityLabel() == "\(long), project · long-0 · project")
        #expect(row.accessibilityLabel() == "\(long), Idle · \(tab)", "VoiceOver reads it whole")
        #expect(row.accessibilityHelp() == "project · long-0 · project")
        #expect(menu.shownSessionRows.first?.title == long, "status reports the whole title")
    }

    @Test("the items' words are never cut: a long question's lines are broken to the menu's width; the card's text shows three lines and offers the whole")
    func questionsWhole() throws {
        let prompt = String(repeating: "Use the login on a site with a very long name? ", count: 4).trimmingCharacters(in: .whitespaces)
        let rows = [session("q-0001", name: "Q", approvals: [SessionApprovalRow(id: 5, prompt: prompt, detail: prompt, frameLine: prompt)])]
        let menu = designMenu(rows, drawing: "plain")
        #expect(Array(menu.titles.prefix(3)) == ["Waiting for You \u{00B7} 1", SessionMenuItems.wrappedTitle("Q: \(prompt)"),
                                                 SessionMenuItems.wrappedTitle(prompt)])
        #expect(SessionMenuItems.fullText(of: menu.menu.items[1]) == "Q: \(prompt)" && SessionMenuItems.fullText(of: menu.menu.items[2]) == prompt)
        #expect(menu.menu.items[1].subtitle == prompt)
        let text = try #require(menu.menu.items[1].view as? QuestionCardTextView)
        #expect(text.isCut, "the card's text holds the question to its lines")
        #expect(menu.menu.items.contains { $0.identifier == SessionMenuItems.fullQuestionIdentifier(approvalID: 5) })
    }
}

@MainActor
@Suite("Status menu redesign: the card's drawing and plain rows (ofs-l9d)")
struct StatusMenuDrawingTests {
    @Test("by default the card is drawn: the text, frame and answer items carry views that only draw; status says cards")
    func cardsByDefault() throws {
        let menu = designMenu()
        #expect(menu.shownDrawing == .cards && menu.shownDrawing.rawValue == "cards")
        let items = menu.menu.items
        let text = try #require(items[1].view as? QuestionCardTextView)
        #expect(text.content.session == "Vendor portal" && plain(text.content.due) == "answer by 12:01 PM")
        #expect(text.content.prompt == vendorPrompt && text.content.details == [vendorDetail] && text.drawing == .cards)
        #expect(items[2].view is QuestionCardFrameView)
        let answers = try items[3...5].map { try #require($0.view as? QuestionCardAnswerView) }
        #expect(answers.map(\.layout) == [
            .init(isFirst: true, gapBefore: false, isLast: false), .init(isFirst: false, gapBefore: false, isLast: false),
            .init(isFirst: false, gapBefore: true, isLast: true),
        ])
        #expect(answers.allSatisfy { $0.pointerGuard === menu.pointerGuard })
        #expect(menu.menu.items.filter { $0.tag == SessionMenuItems.sessionRowTag }.allSatisfy { $0.view == nil }, "rows stay standard")
    }

    @Test("the default set to plain, or VoiceOver running, leaves the same items, the answers as plain rows under the text block; status says plain")
    func plainRows() throws {
        let drawn = designMenu()
        let plainMenu = designMenu(drawing: "plain")
        let voiceOver = designMenu(voiceOver: ManualVoiceOverMonitor(isRunning: true))
        for menu in [plainMenu, voiceOver] {
            #expect(menu.shownDrawing == .plain)
            #expect(!menu.menu.items.contains { $0.view is QuestionCardAnswerView || $0.view is QuestionCardFrameView }, "the answers are standard rows")
            let text = try #require(menu.menu.items[1].view as? QuestionCardTextView, "the text block stays, without the card")
            #expect(text.drawing == .plain && text.frame.height >= StatusMenuCard.minimumTextHeight)
            #expect(menu.titles.filter { !["Settings…", "Quit Offstage", StatusMenuActionRow.itemTitle].contains($0) }
                == drawn.titles.filter { !["Settings…", "Quit Offstage", StatusMenuActionRow.itemTitle].contains($0) })
            #expect(allItems(menu.menu).map(\.identifier) == allItems(drawn.menu).map(\.identifier))
        }
        #expect(MenuCardDrawing.chosen(by: { _ in "plain" }) == .plain)
        #expect(MenuCardDrawing.chosen(by: { _ in "cards" }) == .cards)
        #expect(MenuCardDrawing.chosen(by: { _ in nil }) == .cards)
        #expect(MenuCardDrawing.chosen(by: { _ in "something" }) == .cards)
        #expect(MenuCardDrawing.chosen(by: { _ in 1 }) == .cards)
    }

    @Test("a change of the default takes effect when the menu next opens")
    func defaultReadAtOpen() {
        var drawing: String?
        let menu = StatusMenu(defaultsLookup: { $0 == MenuCardDrawing.defaultsKey ? drawing : nil }, pointer: { .zero })
        menu.showSessions(designRows())
        #expect(menu.shownDrawing == .cards)
        drawing = "plain"
        #expect(menu.shownDrawing == .cards, "nothing rebuilds until the menu opens")
        menu.menuWillOpen()
        #expect(menu.shownDrawing == .plain && !menu.menu.items.contains { $0.view is QuestionCardAnswerView })
        menu.menuDidClose()
        drawing = nil
        menu.menuWillOpen()
        #expect(menu.shownDrawing == .cards)
        menu.menuDidClose()
    }

    @Test("the card's text block is at least its minimum height in either drawing, so the first answer starts 130 points or more below the menu's top")
    func topIsFree() {
        let short = QuestionCardTextView(content: .init(session: "S", due: nil, prompt: "Use?", details: []), drawing: .plain)
        #expect(short.frame.height == StatusMenuCard.minimumTextHeight && short.frame.width == StatusMenuCard.menuWidth)
        #expect(StatusMenuCard.menuTopPadding + StatusMenuCard.sectionHeaderHeight + short.frame.height >= 130)
        let low = QuestionCardTextView(content: .init(session: "S", due: nil, prompt: "Use?", details: []),
                                       minimumHeight: StatusMenuCard.minimumTextHeight)
        #expect(low.frame.height == StatusMenuCard.minimumTextHeight, "a card whose answers start as rows for a notification's click")
        let hugging = QuestionCardTextView(content: .init(session: "S", due: nil, prompt: "Use?", details: []))
        #expect(hugging.frame.height < StatusMenuCard.minimumTextHeight, "a drawn card hugs its text (ofs-3e4)")
        let long = QuestionCardTextView(content: .init(
            session: "Vendor portal", due: "answer by 9:59 AM", prompt: String(repeating: vendorPrompt + " ", count: 4),
            details: [vendorDetail, vendorDetail]))
        #expect(long.frame.height > hugging.frame.height && long.isCut, "a long question grows the card to its line limit")
        #expect(!long.isAccessibilityElement(), "its item carries the label")
        #expect(short.autoresizingMask.contains(.width))
        let plainText = QuestionCardTextView(content: .init(session: "S", due: nil, prompt: "Use?", details: []), drawing: .plain)
        #expect(plainText.frame.height == StatusMenuCard.minimumTextHeight, "the plain drawing keeps the answers as far down")
        #expect(StatusMenuCard.menuTopPadding + StatusMenuCard.sectionHeaderHeight + plainText.frame.height >= 130)
    }

    @Test("the card's views draw offscreen without a window, and answer rows have their heights")
    func drawsOffscreen() throws {
        let views: [NSView] = [
            QuestionCardTextView(content: .init(session: "S", due: "answer by 9:59 AM", prompt: "Use?", details: ["Detail."])),
            QuestionCardTextView(content: .init(session: "S", due: nil, prompt: "Use?", details: []), drawing: .plain),
            QuestionCardFrameView(text: vendorFrame),
            QuestionCardAnswerView(symbolName: "checkmark.shield", layout: .init(isFirst: true, gapBefore: false, isLast: false), pointerGuard: nil),
            QuestionCardAnswerView(symbolName: "xmark", layout: .init(isFirst: false, gapBefore: true, isLast: true), pointerGuard: nil),
        ]
        for view in views {
            let rep = try #require(view.bitmapImageRepForCachingDisplay(in: view.bounds))
            view.cacheDisplay(in: view.bounds, to: rep)
            #expect(view.window == nil)
        }
        #expect(views[3].frame.height == StatusMenuCard.answerHeight + StatusMenuCard.answersTopPadding)
        #expect(views[4].frame.height == StatusMenuCard.answerHeight + StatusMenuCard.denyGap + StatusMenuCard.answersBottomPadding
            + StatusMenuCard.cardBottomMargin)
        // An ended question draws too, in place.
        let ended = try #require(views[0] as? QuestionCardTextView)
        let height = ended.frame.height
        ended.showEnded(SessionMenuItems.questionEndedNote)
        let rep = try #require(ended.bitmapImageRepForCachingDisplay(in: ended.bounds))
        ended.cacheDisplay(in: ended.bounds, to: rep)
        #expect(ended.endedNote == SessionMenuItems.questionEndedNote && ended.frame.height == height)
    }

    @Test("the reopen fallback window keeps the card's question and answers, view items or not, and not the icon row")
    func mirroring() throws {
        let menu = designMenu()
        let entries = StatusMenuEntry.entries(of: menu.menu)
        #expect(Array(entries.prefix(7).map(\.title)) == ["Waiting for You \u{00B7} 2", SessionMenuItems.wrappedTitle("Vendor portal: \(vendorPrompt)"),
                                                          SessionMenuItems.wrappedTitle(vendorFrame), "Allow Once",
                                                          "Allow for This Session", "Deny", ""])
        #expect(Array(entries.prefix(6).map(\.kind)) == [.text, .text, .text, .action, .action, .action])
        #expect(plain(entries[1].subtitle) == "Answer by 12:01 PM · \(vendorDetail)", "the window names the session and the deadline too")
        #expect(!entries.contains { $0.title == StatusMenuActionRow.itemTitle })
        let row = try #require(entries.first { $0.title == "Checkout flow" })
        #expect(row.kind == .submenu && row.children.contains { $0.title == "Allow for This Session" })
        let controller = FallbackMenuWindowController(menu: menu.menu) {}
        #expect(controller.shownEntries() == entries)
        #expect(Array(controller.actionButtons.map(\.title).prefix(3)) == ["Allow Once", "Allow for This Session", "Deny"])
        #expect(controller.actionButtons.first?.accessibilityLabel() == "Allow Once: \(vendorPrompt) \(vendorFrame)")
        var pending = [try #require(controller.window.contentView)]
        while let view = pending.popLast() {
            #expect(!(view is QuestionCardAnswerView || view is QuestionCardTextView), "the window copies words and actions, not views")
            pending.append(contentsOf: view.subviews)
        }
        #expect(!controller.window.isVisible && controller.window.windowNumber <= 0)
        // Any other view item is left out, as the icon row is.
        let other = NSMenu()
        let viewItem = NSMenuItem(title: "", action: nil, keyEquivalent: "")
        viewItem.view = NSView()
        other.addItem(viewItem)
        #expect(StatusMenuEntry.mirroredItems(of: other).isEmpty)
    }
}

@MainActor
@Suite("Status menu redesign: the click guard and the held highlight (ofs-g0q)")
struct StatusMenuHoldTests {
    private let target = NSUserInterfaceItemIdentifier("offstage.approval.3.allow_for_session")
    private let other = NSUserInterfaceItemIdentifier("offstage.approval.3.deny")
    private let start = Date(timeIntervalSince1970: 0)

    private func mouseUp() throws -> NSEvent {
        try #require(NSEvent.mouseEvent(with: .leftMouseUp, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: 0, context: nil,
                                        eventNumber: 0, clickCount: 1, pressure: 0))
    }

    @Test("a click on an answer view is ignored until the pointer has moved since the menu opened; then the menu closes and the answer runs")
    func clickGuard() throws {
        _ = NSApplication.shared
        var pointer = CGPoint(x: 100, y: 100)
        let pointerGuard = MenuPointerGuard(pointer: { pointer })
        let menu = NSMenu()
        let stand = MenuClosureAction()
        var answered = 0
        stand.body = { answered += 1 }
        let item = NSMenuItem(title: "Allow for This Session", action: #selector(MenuClosureAction.runClosureAction(_:)), keyEquivalent: "")
        item.target = stand
        let view = QuestionCardAnswerView(symbolName: nil, layout: .init(isFirst: true, gapBefore: false, isLast: true), pointerGuard: pointerGuard)
        item.view = view
        menu.addItem(item)
        #expect(pointerGuard.allowsClick(), "before any opening a click counts")
        pointerGuard.menuOpened()
        view.mouseUp(with: try mouseUp())
        pointer = CGPoint(x: 103, y: 101)
        view.mouseUp(with: try mouseUp())
        turnRunLoop { answered > 0 }
        #expect(answered == 0 && view.ignoredClicks == 2, "a still pointer, and a drift within the tolerance, answer nothing")
        pointer = CGPoint(x: 112, y: 100)
        view.mouseUp(with: try mouseUp())
        #expect(answered == 0, "not inside the menu's tracking")
        turnRunLoop { answered > 0 }
        #expect(answered == 1 && view.ignoredClicks == 2)
        pointer = CGPoint(x: 100, y: 100)
        #expect(pointerGuard.allowsClick(), "once moved, it counts as moved until the menu closes")
        pointerGuard.menuClosed()
        #expect(pointerGuard.origin == nil && pointerGuard.allowsClick())
        // A press from an assistive technology goes to AppKit's element for the item; the view is not one of its own.
        #expect(!view.isAccessibilityElement())
        withExtendedLifetime(stand) {}
    }

    @Test("outside a menu an answer view sends its item's action at once; a dimmed item sends nothing")
    func outsideAMenu() throws {
        _ = NSApplication.shared
        let stand = MenuClosureAction()
        var answered = 0
        stand.body = { answered += 1 }
        let item = NSMenuItem(title: "Deny", action: #selector(MenuClosureAction.runClosureAction(_:)), keyEquivalent: "")
        item.target = stand
        let view = QuestionCardAnswerView(symbolName: "xmark", layout: .init(isFirst: true, gapBefore: false, isLast: true), pointerGuard: nil)
        item.view = view
        view.mouseUp(with: try mouseUp())
        #expect(answered == 1)
        item.isEnabled = false
        view.mouseUp(with: try mouseUp())
        #expect(answered == 1)
        withExtendedLifetime(stand) {}
    }

    @Test("the hold: kept while highlighted, put back while AppKit moves it and the pointer stays, released by a real move")
    func holdSteps() {
        var hold = MenuHighlightHold(target: target, origin: CGPoint(x: 100, y: 100), began: start)
        #expect(hold.check(pointer: CGPoint(x: 100, y: 100), highlighted: target, now: start) == .keep)
        #expect(hold.check(pointer: CGPoint(x: 100, y: 100), highlighted: nil, now: start.addingTimeInterval(0.1)) == .reapply)
        #expect(hold.check(pointer: CGPoint(x: 100, y: 100), highlighted: other, now: start.addingTimeInterval(0.2)) == .reapply,
                "AppKit settling")
        #expect(hold.check(pointer: CGPoint(x: 102, y: 101), highlighted: other, now: start.addingTimeInterval(2)) == .reapply,
                "a mouse event within the tolerance")
        #expect(hold.check(pointer: CGPoint(x: 103, y: 102), highlighted: target, now: start.addingTimeInterval(2.1)) == .keep)
        #expect(hold.check(pointer: CGPoint(x: 110, y: 100), highlighted: other, now: start.addingTimeInterval(3)) == .release(held: true))
        #expect(hold.check(pointer: CGPoint(x: 100, y: 100), highlighted: nil, now: start.addingTimeInterval(4)) == .keep, "over for good")
        #expect(hold.menuClosed() == nil)
    }

    @Test("the hold ends when the keys move the highlight with the pointer still, and when the menu closes; a failed put-back counts as not held")
    func holdEnds() {
        var keys = MenuHighlightHold(target: target, origin: .zero, began: start)
        #expect(keys.check(pointer: .zero, highlighted: other, now: start.addingTimeInterval(1)) == .release(held: true))
        var closed = MenuHighlightHold(target: target, origin: .zero, began: start)
        #expect(closed.menuClosed() == true)
        var failed = MenuHighlightHold(target: target, origin: .zero, began: start)
        #expect(failed.check(pointer: .zero, highlighted: nil, now: start) == .reapply)
        failed.reapplied(took: false)
        #expect(failed.menuClosed() == false)
    }

    @Test("the holder puts the highlight back through the menu and reports once, at the first real move or the close")
    func holder() {
        var highlighted: NSUserInterfaceItemIdentifier?
        var pointer = CGPoint(x: 100, y: 100)
        var now = start
        var takes = true
        var reports: [Bool] = []
        let holder = MenuHighlightHolder(
            highlight: { identifier in
                if takes { highlighted = identifier }
                return takes
            },
            highlighted: { highlighted }, pointer: { pointer }, now: { now }, report: { _, held in reports.append(held) })
        highlighted = target
        holder.begin(target, origin: pointer)
        holder.tick()
        #expect(holder.isHolding && holder.reapplications == 0)
        highlighted = other
        now = now.addingTimeInterval(0.1)
        holder.tick()
        #expect(highlighted == target && holder.reapplications == 1)
        highlighted = nil
        now = now.addingTimeInterval(1)
        holder.tick()
        #expect(highlighted == target && holder.reapplications == 2)
        pointer = CGPoint(x: 100, y: 120)
        holder.tick()
        #expect(!holder.isHolding && reports == [true])
        holder.menuClosed()
        holder.tick()
        #expect(reports == [true], "reported once")

        takes = false
        highlighted = target
        pointer = .zero
        holder.begin(target, origin: .zero)
        highlighted = nil
        holder.tick()
        holder.menuClosed()
        #expect(reports == [true, false], "a highlight that could not be put back did not hold")
    }

    @Test("the keys moving the highlight onto a row with no identifier end the hold; only no highlight at all puts it back")
    func unnamedItemIsNotNothing() {
        var hold = MenuHighlightHold(target: target, origin: .zero, began: start)
        #expect(hold.check(pointer: .zero, highlighted: StatusMenu.unnamedHighlight, now: start.addingTimeInterval(1)) == .release(held: true))
        #expect(StatusMenu().highlightedIdentifier == nil, "a closed menu highlights nothing")
    }

    @Test("the status menu's pointer guard follows the menu's opening and closing")
    func statusMenuGuard() {
        var pointer = CGPoint(x: 10, y: 10)
        let menu = StatusMenu(pointer: { pointer })
        menu.menuWillOpen()
        #expect(!menu.pointerGuard.allowsClick() && menu.pointerGuard.origin == CGPoint(x: 10, y: 10))
        pointer = CGPoint(x: 30, y: 10)
        #expect(menu.pointerGuard.allowsClick())
        menu.menuDidClose()
        #expect(menu.pointerGuard.origin == nil)
    }
}

@MainActor
@Suite("Status menu redesign: assistive technologies and the highlight's colors (ofs-l9d)")
struct StatusMenuAccessibilityTests {
    @Test("Switch Control, Voice Control or Full Keyboard Access on makes the card plain, at once for an announced change and at the next opening")
    func assistiveTechnologiesArePlain() throws {
        for technology in AssistiveTechnology.allCases {
            let menu = designMenu(assistiveTechnology: ManualAssistiveTechnologyMonitor(running: [technology]))
            #expect(menu.shownDrawing == .plain, "\(technology)")
            #expect(!menu.menu.items.contains { $0.view is QuestionCardAnswerView }, "\(technology)")
            #expect(menu.showsPlainItems && menu.rowItem.isHidden && !menu.pauseItem.isHidden,
                    "\(technology) swaps the icon row for the plain items too (ofs-1q4)")
        }
        let monitor = ManualAssistiveTechnologyMonitor()
        let menu = designMenu(assistiveTechnology: monitor)
        #expect(menu.shownDrawing == .cards)
        monitor.set([.switchControl])
        #expect(menu.shownDrawing == .plain, "a change the system announces rebuilds at once")
        monitor.set([])
        #expect(menu.shownDrawing == .cards)
        // The person's checks: the default set to cards-always keeps the card under them, not under VoiceOver.
        let checked = designMenu(drawing: MenuCardDrawing.cardsAlways, assistiveTechnology: ManualAssistiveTechnologyMonitor(running: [.voiceControl]))
        #expect(checked.shownDrawing == .cards && checked.menu.items.contains { $0.view is QuestionCardAnswerView })
        #expect(checked.showsPlainItems, "the default keeps the card, not the icon row")
        let voiceOver = designMenu(drawing: MenuCardDrawing.cardsAlways, voiceOver: ManualVoiceOverMonitor(isRunning: true))
        #expect(voiceOver.shownDrawing == .plain)
        #expect(MenuCardDrawing.chosen(by: { _ in MenuCardDrawing.cardsAlways }) == .cards)
    }

    @Test("the system's monitor reads Voice Control and Full Keyboard Access from the Accessibility pane's switches, and Switch Control from the workspace")
    func systemMonitor() {
        var asked: [String] = []
        let monitor = SystemAssistiveTechnologyMonitor(preference: { key in
            asked.append(key)
            return key == SystemAssistiveTechnologyMonitor.fullKeyboardAccessKey
        })
        let running = monitor.running
        #expect(running.contains(.fullKeyboardAccess) && !running.contains(.voiceControl))
        #expect(running.contains(.switchControl) == NSWorkspace.shared.isSwitchControlEnabled)
        #expect(asked == ["CommandAndControlEnabled", "FullKeyboardAccessEnabled"])
        monitor.onChange {}
        // A switch nobody stored reads as off.
        #expect(!SystemAssistiveTechnologyMonitor.accessibilitySwitch("OffstageNoSuchSwitchForTests"))
    }

    @Test("no card view is an accessibility element of its own: the menu item is the one element, with the label")
    func viewsAreNotElements() throws {
        let menu = designMenu()
        let views = menu.menu.items.compactMap(\.view).filter { $0 is QuestionCardTextView || $0 is QuestionCardFrameView || $0 is QuestionCardAnswerView }
        #expect(views.count == 5)
        #expect(views.allSatisfy { !$0.isAccessibilityElement() })
        #expect(menu.menu.items[3].accessibilityLabel() == "Allow Once: \(vendorPrompt) \(vendorFrame)")
    }

    @Test("a submenu's answers carry the session and the deadline in their help; rows and an offer's answers have short input labels")
    func submenuHelpAndInputLabels() throws {
        let menu = designMenu()
        let submenu = try #require(menu.submenu(ofRow: "Checkout flow"))
        let allow = try #require(submenu.items.first { $0.title == "Allow for This Session" })
        #expect(plain(allow.accessibilityHelp()) == "Checkout flow · answer by 12:03 PM. \(SessionApprovalRow.Choice.allowForSession.toolTip)")
        #expect(allow.accessibilityUserInputLabels() == ["Allow for This Session"])
        let row = try #require(menu.menu.items.first { $0.title == "Checkout flow" })
        #expect(row.accessibilityUserInputLabels() == ["Checkout flow"])
    }

    @Test("a highlighted answer is filled with the system's selection color, its text in the selected menu item's text color")
    func highlightColors() {
        #expect(StatusMenuCard.selectionColor == NSColor.selectedContentBackgroundColor)
        let highlighted = QuestionCardAnswerView.colors(highlighted: true, enabled: true)
        #expect(highlighted.text == NSColor.selectedMenuItemTextColor && highlighted.icon == NSColor.selectedMenuItemTextColor)
        #expect(QuestionCardAnswerView.colors(highlighted: false, enabled: true).text == NSColor.labelColor)
        #expect(QuestionCardAnswerView.colors(highlighted: false, enabled: false).text == NSColor.tertiaryLabelColor)
    }

    @Test("a notification's click highlights its question's Allow, or a handoff's Show Session when it names no question")
    func notificationHighlightRoute() {
        var rows = designRows()
        rows[0] = session("docs-0001", name: "Docs research", handoff: SessionHandoffRow(reason: nil, deadline: nil))
        let handoff = HostShell.notificationHighlight(in: rows, session: "docs-0001", approvalID: nil)
        #expect(handoff.choice == nil && handoff.showSession)
        #expect(handoff.target == SessionMenuItems.handoffShowIdentifier(claudeSessionID: "docs-0001"))
        let question = HostShell.notificationHighlight(in: rows, session: "vendor-0004", approvalID: 12)
        #expect(question.choice == .allowForSession && !question.showSession)
        #expect(question.target == SessionMenuItems.approvalChoiceIdentifier(approvalID: 12, choice: .allowForSession))
        let none = HostShell.notificationHighlight(in: rows, session: "shop-0002", approvalID: nil)
        #expect(none.target == nil && !none.showSession, "a session with no handoff and no question highlights nothing")
        #expect(HostShell.notificationHighlight(in: rows, session: "vendor-0004", approvalID: 99).target == nil, "a question no longer waiting")
        #expect(SessionMenuItems.wait(of: SessionMenuItems.approvalChoiceIdentifier(approvalID: 12, choice: .deny)) == .approval(12))
        #expect(SessionMenuItems.wait(of: SessionMenuItems.handoffShowIdentifier(claudeSessionID: "docs-0001")) == .handoff("docs-0001"))
        #expect(SessionMenuItems.wait(of: NSUserInterfaceItemIdentifier("offstage.menu.unnamed-item")) == nil)
    }
}

@MainActor
@Suite("Status menu redesign: the open menu holds still, and VoiceOver hears the card (ofs-l9d)")
struct StatusMenuOpenHoldTests {
    @Test("while the menu is open new rows wait for it to close; the items stay where they are; the next turn after the close builds them")
    func holdsWhileOpen() {
        let menu = designMenu()
        let before = menu.menu.items.map(\.title)
        menu.menuWillOpen()
        var rows = designRows()
        rows.append(session("new-0006", name: "New session", approvals: [SessionApprovalRow(id: 30, prompt: "New?", deadline: noon)]))
        menu.showSessions(rows)
        #expect(menu.menu.items.map(\.title) == before && menu.holdsChanges, "nothing moves under the pointer")
        #expect(menu.layout.card?.approvalID == 12)
        menu.menuDidClose()
        #expect(menu.menu.items.map(\.title) == before, "a chosen item's action still finds its item this turn")
        turnRunLoop { !menu.holdsChanges }
        #expect(!menu.holdsChanges && menu.layout.card?.approvalID == 30 && menu.sessionTitles.contains("New session"))
    }

    @Test("a question that ends while the menu is open dims its answers in place and the card says so; nothing moves")
    func endedQuestion() throws {
        var announced: [String] = []
        let voiceOver = ManualVoiceOverMonitor(isRunning: false)
        let menu = designMenu(voiceOver: voiceOver, announced: { announced.append($0) })
        let before = menu.menu.items.map(\.identifier)
        let text = try #require(menu.menu.items[1].view as? QuestionCardTextView)
        let textHeight = text.frame.height
        menu.menuWillOpen()
        // The vendor portal's question is answered from its notification; the checkout flow's still waits.
        var rows = designRows()
        rows[3] = session("vendor-0004", name: "Vendor portal", tab: "Vendor")
        menu.showSessions(rows)
        #expect(menu.menu.items.map(\.identifier) == before)
        let answers = menu.menu.items.filter { SessionMenuItems.wait(of: $0.identifier) == .approval(12) }
        #expect(answers.count == 3 && answers.allSatisfy { !$0.isEnabled }, "no live answers for a question that ended")
        #expect(menu.cardEnded && menu.menu.items[1].title == SessionMenuItems.questionEndedNote)
        #expect(menu.menu.items[1].subtitle == "Vendor portal: \(vendorPrompt)")
        #expect(text.endedNote == SessionMenuItems.questionEndedNote && text.frame.height == textHeight)
        let checkout = try #require(menu.submenu(ofRow: "Checkout flow")?.items.first { $0.title == "Allow for This Session" })
        #expect(checkout.isEnabled, "a question still waiting keeps its answers")
        #expect(announced.isEmpty, "nothing is announced without VoiceOver")
        // The checkout flow's question ends too: its submenu's answers dim.
        rows[2] = session("checkout-0003", name: "Checkout flow", tab: "Sign in", folderPath: "/private/tmp/placeholder-home/Projects/checkout-flow")
        menu.showSessions(rows)
        #expect(!checkout.isEnabled)
        menu.menuDidClose()
        turnRunLoop { !menu.holdsChanges }
        #expect(!menu.cardEnded && menu.layout.card == nil && !menu.titles.contains { $0.hasPrefix(SessionMenuItems.waitingHeader) })
    }

    @Test("under VoiceOver a question that ends in the open menu is announced")
    func endedQuestionAnnounced() {
        var announced: [String] = []
        let menu = designMenu(voiceOver: ManualVoiceOverMonitor(isRunning: true), announced: { announced.append($0) })
        menu.menuWillOpen()
        var rows = designRows()
        rows[3] = session("vendor-0004", name: "Vendor portal", tab: "Vendor")
        menu.showSessions(rows)
        #expect(announced.last == "This question ended: Vendor portal, \(vendorPrompt)")
        menu.menuDidClose()
    }

    @Test("opening the menu applies what was held back before it shows")
    func heldChangesApplyAtOpen() {
        let menu = designMenu()
        menu.menuWillOpen()
        menu.showSessions([session("only-0001", name: "Only")])
        #expect(menu.holdsChanges)
        menu.menuDidClose()
        menu.menuWillOpen()
        #expect(!menu.holdsChanges && menu.sessionTitles == ["Only"])
        menu.menuDidClose()
    }

    @Test("with VoiceOver running the card is announced as the menu opens: session, question, frame line and deadline")
    func announcedAtOpen() {
        var announced: [String] = []
        let menu = designMenu(voiceOver: ManualVoiceOverMonitor(isRunning: true), announced: { announced.append($0) })
        #expect(plain(menu.cardAnnouncement()) == "Vendor portal asks: \(vendorPrompt) \(vendorFrame) Answer by 12:01 PM.")
        menu.menuWillOpen()
        #expect(announced.isEmpty, "after the notification's highlight has had its turn")
        turnRunLoop { !announced.isEmpty }
        #expect(announced.map { plain($0) ?? $0 } == ["Vendor portal asks: \(vendorPrompt) \(vendorFrame) Answer by 12:01 PM."])
        menu.menuDidClose()
        // A handoff's card.
        var rows = designRows()
        rows[0] = session("docs-0001", name: "Docs research", handoff: SessionHandoffRow(reason: nil, deadline: noon.addingTimeInterval(840)))
        let handoff = designMenu(rows, focus: StatusMenuFocus(claudeSessionID: "docs-0001"))
        #expect(plain(handoff.cardAnnouncement()) == "Docs research is waiting for you to take over. Take over by 12:14 PM.")
        // Without VoiceOver, or without a card, nothing.
        var silent: [String] = []
        let quiet = designMenu(announced: { silent.append($0) })
        quiet.menuWillOpen()
        let empty = designMenu([session("idle-0001", name: "Idle")], voiceOver: ManualVoiceOverMonitor(isRunning: true),
                               announced: { silent.append($0) })
        #expect(empty.cardAnnouncement() == nil)
        empty.menuWillOpen()
        turnRunLoop { false }
        #expect(silent.isEmpty)
        quiet.menuDidClose()
        empty.menuDidClose()
    }
}
