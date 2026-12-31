import AppKit
import Foundation
import Testing

@testable import HostShell

/// A question a session's call waits on (ofs-ml8.8) in the session's menu row: the row says needs you, and the question
/// follows it, indented, with Allow for This Session and Deny. The menus are built and their items' actions sent
/// directly; no menu is opened and no window is shown.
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

    @Test("the answers' wording and tooltips")
    func wording() {
        #expect(SessionApprovalRow.Choice.allCases.map(\.title) == ["Allow Once", "Allow for This Session", "Deny"])
        #expect(SessionApprovalRow.Choice.allowForSession.toolTip == "Allow this, and the same request again until this Claude session ends.")
        #expect(SessionApprovalRow.Choice.deny.toolTip == "Refuse. The agent's call fails and nothing is done.")
        #expect(Self.question.choices == [.allowForSession, .deny], "a login's first fill offers these two")
    }

    @Test("the question follows its row, indented: its text with the second line beneath, then each answer, which sends the question's id and the choice")
    func items() throws {
        _ = NSApplication.shared
        var answers: [String] = []
        let rows = [SessionMenuRow(facts()), SessionMenuRow(title: "notes · 0b2d44 · default", subtitle: nil, badge: .idle)]
        let items = SessionMenuItems.items(for: rows, answer: { id, choice in answers.append("\(id) \(choice.rawValue)") })
        #expect(items.map(\.title) == ["shop · 9f3c1a · work", Self.question.prompt, "Allow for This Session", "Deny", "notes · 0b2d44 · default"])
        #expect(items.map(\.indentationLevel) == [0, 1, 1, 1, 0])
        #expect(items.map(\.tag) == [0, SessionMenuItems.approvalItemTag, SessionMenuItems.approvalItemTag, SessionMenuItems.approvalItemTag, 0])
        #expect(items[0].badge?.stringValue == "needs you")
        let prompt = items[1]
        #expect(prompt.subtitle == "An agent wants to sign in with it. It never sees the password.")
        #expect(prompt.action == nil && prompt.isEnabled, "the question is text the person reads")
        for item in items[2...3] {
            #expect(item.isEnabled && item.action != nil && item.target != nil)
            _ = NSApp.sendAction(try #require(item.action), to: item.target, from: item)
        }
        #expect(answers == ["7 allow_for_session", "7 deny"])
        #expect(items[2].toolTip == SessionApprovalRow.Choice.allowForSession.toolTip)
        #expect(items[2].accessibilityLabel() == "Allow for This Session: \(Self.question.prompt)")
        let entries = items.map(StatusMenuEntry.entry(for:))
        #expect(entries.map(\.kind) == [.text, .text, .action, .action, .text], "the reopen fallback window shows the answers as buttons")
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
        #expect(menu.sessionTitles == ["shop · 9f3c1a · work"])
        #expect(menu.approvalTitles == [Self.question.prompt, "Allow for This Session", "Deny"])
        #expect(menu.titles.prefix(5) == ["shop · 9f3c1a · work", Self.question.prompt, "Allow for This Session", "Deny", "-"])
        let before = try #require(menu.menu.items.first { $0.title == "Deny" })
        #expect(before.action == nil && !before.isEnabled, "no handler yet")
        var answers: [Int] = []
        menu.onAnswerApproval = { id, _ in answers.append(id) }
        let deny = try #require(menu.menu.items.first { $0.title == "Deny" })
        _ = NSApp.sendAction(try #require(deny.action), to: deny.target, from: deny)
        #expect(answers == [7])
        menu.showSessions([SessionMenuRow(facts(approvals: []))])
        #expect(menu.approvalTitles.isEmpty)
        #expect(menu.menu.items.first?.badge?.stringValue == "idle")
        #expect(menu.titles.prefix(2) == ["shop · 9f3c1a · work", "-"])
    }

    @Test("two questions of one session each get their own answers, oldest first")
    func twoQuestions() {
        let second = SessionApprovalRow(id: 9, prompt: "Use the login \u{201C}GitLab\u{201D} on https://gitlab.com?", detail: nil)
        let items = SessionMenuItems.items(for: [SessionMenuRow(facts(approvals: [Self.question, second]))])
        #expect(items.map(\.title) == ["shop · 9f3c1a · work", Self.question.prompt, "Allow for This Session", "Deny",
                                       second.prompt, "Allow for This Session", "Deny"])
        #expect(items[4].subtitle == nil)
    }
}
