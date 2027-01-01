import AppKit
import Foundation
import Testing

@testable import HostShell

/// An offer of a moved folder's saved logins (ofs-bkw) under a session's menu row: the prompt names where the folder was,
/// then Carry Over and Not Now, each a person action whose handler is called inside the person span. The menus are built
/// and their items' actions sent directly; no menu is opened and no window is shown.
@MainActor
@Suite("Session rows: the offer of a moved folder's saved logins (ofs-bkw)")
struct SessionLoginOfferMenuTests {
    private static let offer = SessionLoginOfferRow(
        storeKey: "folder:/private/tmp/offstage-fixture/new/site", candidateProfile: "site~3f9a2c1d5e6b", folderName: "site",
        location: "~/code/old/site")

    private func facts(offers: [SessionLoginOfferRow] = [offer], approvals: [SessionApprovalRow] = []) -> SessionMenuFacts {
        SessionMenuFacts(
            claudeSessionID: "9f3c1a7e-0000-4000-8000-000000000000", projectFolder: "site", profile: "site~0a1b2c3d4e5f",
            approvals: approvals, loginOffers: offers)
    }

    @Test("the wording: the prompt names where the folder was, the answers say what they do; the row's badge does not change")
    func wording() {
        #expect(Self.offer.prompt == "Saved logins from ~/code/old/site")
        #expect(SessionLoginOfferRow.detail == "That folder is gone. Use its saved logins in this folder?")
        #expect(SessionLoginOfferRow.Choice.allCases.map(\.title) == ["Carry Over", "Not Now"])
        #expect(SessionLoginOfferRow.Choice.carryOver.toolTip(location: "~/a").contains("takes over the saved logins of ~/a"))
        #expect(SessionLoginOfferRow.Choice.notNow.toolTip(location: "~/a").contains("won't offer the saved logins of ~/a"))
        let row = SessionMenuRow(facts())
        #expect(row.badge == .idle, "nothing waits on the answer, so the row does not say needs you")
        #expect(row.loginOffers == [Self.offer])
    }

    @Test("the offer follows the row and its questions, indented: the prompt, then Carry Over and Not Now, each sending the offer and the choice")
    func items() throws {
        _ = NSApplication.shared
        var answers: [String] = []
        let question = SessionApprovalRow(id: 3, prompt: "Use the login?")
        let items = SessionMenuItems.items(
            for: [SessionMenuRow(facts(approvals: [question]))],
            answerLoginOffer: { offer, choice in answers.append("\(offer.candidateProfile) \(choice.rawValue)") })
        #expect(items.map(\.title) == ["site · 9f3c1a · site~0a1b2c3d4e5f", "Use the login?", "Allow for This Session", "Deny",
                                       Self.offer.prompt, "Carry Over", "Not Now"])
        #expect(items[4...].allSatisfy { $0.indentationLevel == 1 && $0.tag == SessionMenuItems.loginOfferItemTag })
        let prompt = items[4]
        #expect(prompt.subtitle == SessionLoginOfferRow.detail)
        #expect(prompt.action == nil && prompt.isEnabled, "the prompt is text the person reads")
        for item in items[5...6] {
            #expect(item.isEnabled && item.action != nil && item.target != nil)
            _ = NSApp.sendAction(try #require(item.action), to: item.target, from: item)
        }
        #expect(answers == ["site~3f9a2c1d5e6b carry_over", "site~3f9a2c1d5e6b not_now"])
        #expect(items[5].accessibilityLabel() == "Carry Over: \(Self.offer.prompt)")
        #expect(items[6].toolTip == SessionLoginOfferRow.Choice.notNow.toolTip(location: Self.offer.location))
        #expect(items[4...].map(StatusMenuEntry.entry(for:)).map(\.kind) == [.text, .action, .action],
                "the reopen fallback window shows the answers as buttons")
    }

    @Test("several candidates: one prompt and its answers each; without a handler the answers are dimmed")
    func severalAndDimmed() {
        let second = SessionLoginOfferRow(storeKey: Self.offer.storeKey, candidateProfile: "site~aaaaaaaaaaaa", folderName: "site",
                                          location: "~/archive/site")
        let items = SessionMenuItems.items(for: [SessionMenuRow(facts(offers: [Self.offer, second]))])
        #expect(items.map(\.title) == ["site · 9f3c1a · site~0a1b2c3d4e5f", Self.offer.prompt, "Carry Over", "Not Now",
                                       second.prompt, "Carry Over", "Not Now"])
        #expect(items.filter { $0.title == "Carry Over" || $0.title == "Not Now" }.allSatisfy { !$0.isEnabled && $0.action == nil })
    }

    @Test("an answer is a person action: its handler is called inside the person span, which ends when the handler returns")
    func personSpan() throws {
        _ = NSApplication.shared
        var events: [String] = []
        let begin: PersonActionBegin = {
            events.append("span opened")
            return { events.append("span closed") }
        }
        let items = SessionMenuItems.items(
            for: [SessionMenuRow(facts())], answerLoginOffer: { _, choice in events.append(choice.rawValue) }, beginPersonAction: begin)
        let carry = try #require(items.first { $0.title == "Carry Over" })
        _ = NSApp.sendAction(try #require(carry.action), to: carry.target, from: carry)
        #expect(events == ["span opened", "carry_over", "span closed"])
    }

    @Test("the status menu: the handler and the span reach the answers whenever set; the session titles leave the offer out; an answered offer leaves")
    func statusMenu() throws {
        _ = NSApplication.shared
        let menu = StatusMenu()
        menu.showSessions([SessionMenuRow(facts())])
        #expect(menu.sessionTitles == ["site · 9f3c1a · site~0a1b2c3d4e5f"])
        #expect(menu.loginOfferItems.map(\.title) == [Self.offer.prompt, "Carry Over", "Not Now"])
        #expect(menu.loginOfferItems.dropFirst().allSatisfy { !$0.isEnabled }, "no handler yet")

        var events: [String] = []
        menu.onAnswerLoginOffer = { _, choice in
            let inSpan = events.last == "open"
            events.append("\(choice.rawValue) in span: \(inSpan)")
        }
        menu.beginPersonAction = {
            events.append("open")
            return { events.append("closed") }
        }
        let carry = try #require(menu.loginOfferItems.first { $0.title == "Carry Over" })
        #expect(carry.isEnabled)
        menu.menu.performActionForItem(at: menu.menu.index(of: carry))
        #expect(events == ["open", "carry_over in span: true", "closed"])

        menu.showSessions([SessionMenuRow(facts(offers: []))])
        #expect(menu.loginOfferItems.isEmpty)
        #expect(menu.sessionTitles == ["site · 9f3c1a · site~0a1b2c3d4e5f"])
    }
}
