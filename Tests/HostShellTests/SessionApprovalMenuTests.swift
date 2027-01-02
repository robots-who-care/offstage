import AppKit
import Foundation
import Testing

@testable import HostShell

/// A question a session's call waits on (ofs-ml8.8, ofs-l9d): the row says needs you, the question due soonest is the
/// card under Waiting for You with Allow for This Session and Deny, and every other question waits first in its session
/// row's submenu. The menus are built and their items' actions sent directly; no menu is opened and no window is shown.
@MainActor
@Suite("Session approval rows")
struct SessionApprovalMenuTests {
    private static let question = SessionApprovalRow(
        id: 7, prompt: "Use the login \u{201C}GitHub\u{201D} on https://github.com?",
        detail: "An agent wants to sign in with it. It never sees the password.")

    private func facts(approvals: [SessionApprovalRow] = [question], working: Int = 0, paused: Bool = false,
                       revealed: Bool = false, detached: Bool = false) -> SessionMenuFacts {
        SessionMenuFacts(
            claudeSessionID: "9f3c1a7e-0000-4000-8000-000000000000", projectFolder: "shop", profile: "work", tabTitle: "Sign in",
            isDetached: detached, callsWorking: working, isPaused: paused, canReveal: true, isRevealed: revealed, approvals: approvals)
    }

    @Test("a question waiting makes the row say needs you, over idle, driving, paused and shown; a detached row stays detached and shows none")
    func badge() {
        #expect(SessionMenuRow(facts()).badge == .needsYou)
        #expect(SessionMenuRow(facts(working: 1)).badge == .needsYou)
        #expect(SessionMenuRow(facts(paused: true)).badge == .needsYou)
        #expect(SessionMenuRow(facts(revealed: true)).badge == .needsYou)
        #expect(SessionMenuRow(facts(approvals: [])).badge == .idle)
        let detached = SessionMenuRow(facts(detached: true))
        #expect(detached.badge == .detached)
        #expect(detached.approvals.isEmpty)
        #expect(SessionMenuRow(facts()).approvals == [Self.question])
    }

    @Test("a page's refused navigation to a local address (ofs-e3o) is worded from the table: the page's site and the local host, or a page with no site")
    func localNavigationQuestion() throws {
        let english = try #require(Localizer.standard.fixed(language: "en"))
        let row = SessionApprovalRow.localNavigation(id: 3, site: "example.com", host: "192.168.1.1", deadline: Date(timeIntervalSince1970: 60),
                                                     localizer: english)
        #expect(row.prompt == "Let example.com open 192.168.1.1 on your local network?")
        #expect(row.detail == "Offstage stopped a page from opening a device on your local network, such as a router or printer. Allow it "
            + "only if you expect this site to.")
        #expect(row.choices == [.allowOnce, .allowForSession, .deny] && row.id == 3 && row.deadline == Date(timeIntervalSince1970: 60))
        #expect(row.frameLine == nil && row.address == nil)
        #expect(SessionApprovalRow.localNavigation(id: 4, site: nil, host: "router", localizer: english).prompt
            == "Let a page open router on your local network?")
        // In a menu it is a question like any other: the card's text and its three answers.
        let items = SessionMenuItems.approvalItems(for: row, answer: { _, _ in })
        #expect(items.filter { $0.tag == SessionMenuItems.approvalItemTag }.map(\.title) == ["Allow Once", "Allow for This Session", "Deny"])
        #expect(items.first { $0.tag == SessionMenuItems.questionTextTag }?.title.replacingOccurrences(of: "\n", with: " ") == row.prompt)
    }

    @Test("the answers' wording and tooltips")
    func wording() {
        #expect(SessionApprovalRow.Choice.allCases.map(\.title) == ["Allow Once", "Allow for This Session", "Deny"])
        #expect(SessionApprovalRow.Choice.allowForSession.toolTip == "Allow this, and the same request again until this Claude session ends.")
        #expect(SessionApprovalRow.Choice.deny.toolTip == "Refuse. The agent's call fails and nothing is done.")
        #expect(Self.question.choices == [.allowForSession, .deny], "a login's first fill offers these two")
    }

    @Test("the question is the card: its text, then each answer, Deny last, each sending the question's id and the choice")
    func items() throws {
        _ = NSApplication.shared
        var answers: [String] = []
        let rows = [SessionMenuRow(facts()), SessionMenuRow(title: "notes", subtitle: nil, badge: .idle)]
        let items = SessionMenuItems.items(for: rows, answer: { id, choice in answers.append("\(id) \(choice.rawValue)") })
        #expect(items.map { $0.isSeparatorItem ? "-" : $0.title }
            == ["Waiting for You \u{00B7} 1", "shop: \(Self.question.prompt)", "Allow for This Session", "Deny", "-", "Sessions", "shop", "notes"])
        #expect(items.map(\.tag) == [SessionMenuItems.waitingHeaderTag, SessionMenuItems.questionTextTag, SessionMenuItems.approvalItemTag, SessionMenuItems.approvalItemTag,
                                      0, 0, SessionMenuItems.sessionRowTag, SessionMenuItems.sessionRowTag])
        #expect(items[0].isSectionHeader && items[5].isSectionHeader)
        #expect(items[6].subtitle == SessionMenuItems.rowSubtitle("Needs you · \(Self.question.prompt)"))
        #expect(items[6].accessibilityLabel() == "shop, Needs you · \(Self.question.prompt)", "VoiceOver reads the line whole")
        #expect(items[6].accessibilityValue() as? String == SessionMenuItems.waitingValue)
        let prompt = items[1]
        #expect(prompt.subtitle == "An agent wants to sign in with it. It never sees the password.")
        #expect(prompt.action == nil && !prompt.isEnabled, "the question is text the person reads, never highlighted")
        #expect(prompt.toolTip == "shop", "the eyebrow: the session, and when it gives up when known")
        #expect(prompt.view is QuestionCardTextView, "the text block keeps the answers well below the menu's top in either drawing")
        for item in items[2...3] {
            #expect(item.isEnabled && item.action != nil && item.target != nil)
            _ = NSApp.sendAction(try #require(item.action), to: item.target, from: item)
        }
        #expect(answers == ["7 allow_for_session", "7 deny"])
        #expect(items[2].toolTip == SessionApprovalRow.Choice.allowForSession.toolTip)
        #expect(items[2].accessibilityLabel() == "Allow for This Session: \(Self.question.prompt)")
        #expect(items[2].accessibilityHelp() == "shop. \(SessionApprovalRow.Choice.allowForSession.toolTip)",
                "whose question it is, then what the answer does")
        #expect(items[2].image != nil && items[3].image != nil)
        #expect(items[6].submenu == nil, "the card's question is not repeated in its session's submenu")
        let entries = items.map(StatusMenuEntry.entry(for:))
        #expect(entries.map(\.kind) == [.text, .text, .action, .action, .separator, .text, .text, .text],
                "the reopen fallback window shows the answers as buttons")
    }

    @Test("without an answer handler the answers are dimmed and do nothing")
    func noHandler() {
        let items = SessionMenuItems.items(for: [SessionMenuRow(facts())])
        #expect(items[2...3].allSatisfy { !$0.isEnabled && $0.action == nil })
    }

    @Test("the status menu: a handler set at any time reaches the answers; the rows' titles leave the questions out; a question that ends leaves the menu")
    func statusMenu() throws {
        _ = NSApplication.shared
        let menu = StatusMenu()
        menu.showSessions([SessionMenuRow(facts())])
        #expect(menu.sessionTitles == ["shop"])
        #expect(menu.approvalTitles == ["shop: \(Self.question.prompt)", "Allow for This Session", "Deny"])
        #expect(menu.titles.prefix(8) == ["Waiting for You \u{00B7} 1", "shop: \(Self.question.prompt)", "Allow for This Session", "Deny", "-", "Sessions",
                                          "shop", "-"])
        let before = try #require(menu.menu.items.first { $0.title == "Deny" })
        #expect(before.action == nil && !before.isEnabled, "no handler yet")
        var answers: [Int] = []
        menu.onAnswerApproval = { id, _ in answers.append(id) }
        let deny = try #require(menu.menu.items.first { $0.title == "Deny" })
        _ = NSApp.sendAction(try #require(deny.action), to: deny.target, from: deny)
        #expect(answers == [7])
        menu.showSessions([SessionMenuRow(facts(approvals: []))])
        #expect(menu.approvalTitles.isEmpty)
        #expect(menu.menu.items.first { $0.title == "shop" }?.subtitle == "Idle · Sign in")
        #expect(menu.titles.prefix(3) == ["Sessions", "shop", "-"])
    }

    @Test("two questions of one session: the first is the card, the second waits first in the row's submenu with its own answers")
    func twoQuestions() throws {
        _ = NSApplication.shared
        let second = SessionApprovalRow(id: 9, prompt: "Use the login \u{201C}GitLab\u{201D} on https://gitlab.com?", detail: nil)
        let items = SessionMenuItems.items(for: [SessionMenuRow(facts(approvals: [Self.question, second]))], answer: { _, _ in })
        #expect(items[1].title == "shop: \(Self.question.prompt)")
        let row = try #require(items.first { $0.tag == SessionMenuItems.sessionRowTag })
        let submenu = try #require(row.submenu)
        #expect(menuTitles(submenu) == [second.prompt, "-", "Allow for This Session", "Deny"])
        #expect(submenu.items[0].subtitle == nil && !submenu.items[0].isEnabled && submenu.items[0].tag == SessionMenuItems.questionTextTag)
        #expect(submenu.items[2].identifier == SessionMenuItems.approvalChoiceIdentifier(approvalID: 9, choice: .allowForSession))
        #expect(submenu.items[2].accessibilityLabel() == "Allow for This Session: \(second.prompt)")
        #expect(submenu.items[2].accessibilityHelp() == "shop. \(SessionApprovalRow.Choice.allowForSession.toolTip)")
    }
}
