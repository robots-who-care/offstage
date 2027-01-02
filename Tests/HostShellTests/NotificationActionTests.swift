import AppKit
import Foundation
import Testing
import UserNotifications

@testable import HostShell

private func question(_ number: Int, kind: PersonWait.Kind = .loginApproval, session: String = "claude-a", itemTitle: String? = "Router",
                      site: String? = "site.example", topSite: String? = nil) -> PersonWait {
    PersonWait(id: "offstage.approval.\(number)", claudeSessionID: session, sessionTitle: "Wi-Fi check", kind: kind,
               itemTitle: itemTitle, site: site, topSite: topSite, approvalID: kind == .handoff ? nil : number)
}

@MainActor
private func attached() -> (PersonWaitNotifier, StandInNotificationCenter) {
    let center = StandInNotificationCenter()
    center.reading = .authorized
    let notifier = PersonWaitNotifier()
    notifier.attach(center)
    return (notifier, center)
}

/// Records what the notifier asks the shell for: each answer, each menu opening.
@MainActor
private final class ShellStandIn {
    var answers: [(approvalID: Int, choice: SessionApprovalRow.Choice, rehearsal: Bool)] = []
    var openings: [(session: String?, approvalID: Int?, rehearsal: Bool)] = []
    /// What the shell says of the question: still waiting and offering the answer.
    var isPending = true

    func wire(_ notifier: PersonWaitNotifier) {
        notifier.answerApproval = { [unowned self] approvalID, choice, rehearsal in
            self.answers.append((approvalID, choice, rehearsal))
            return NotificationAnswerOutcome(isPending: self.isPending, answered: self.isPending && !rehearsal, personSpan: true)
        }
        notifier.openMenu = { [unowned self] session, approvalID, rehearsal in
            self.openings.append((session, approvalID, rehearsal))
            return MenuAtSession(response: "status_menu", personSpan: true, firstRowSession: session)
        }
    }
}

@Suite("Approval notifications name what they approve and offer its answers (ofs-ab4)")
@MainActor
struct ApprovalNotificationContentTests {
    @Test("a page's refused navigation to a local address (ofs-e3o) names the page's site and the local host, on one clean line, and offers all three answers")
    func localNavigationBody() {
        func wait(site: String?, host: String?) -> PersonWait {
            PersonWait(id: "offstage.approval.9", claudeSessionID: "claude-a", sessionTitle: "Wi-Fi check", kind: .localNavigation,
                       site: site, approvalID: 9, destinationHost: host)
        }
        #expect(wait(site: "example.com", host: "192.168.1.1").notification.body == "Let example.com open 192.168.1.1 on your local network?")
        #expect(wait(site: nil, host: "router").notification.body == "Let a page open router on your local network?")
        #expect(wait(site: "example.com", host: nil).notification.body == PersonWait.Kind.localNavigation.reason)
        #expect(PersonWait.Kind.localNavigation.reason == "Waiting for your approval to open an address on your local network")
        let messy = wait(site: "example\n.com", host: "nas\u{202E}.local").notification.body
        #expect(!messy.contains("\n") && !messy.contains("\u{202E}"), "\(messy)")
        #expect(wait(site: "example.com", host: "nas.local").answers == [.allowOnce, .allowForSession, .deny])
        #expect(wait(site: "example.com", host: "nas.local").notification.categoryIdentifier == "offstage.wait.local_navigation")
    }

    @Test("a first fill names the login's title and the site's host; a passkey names the site")
    func bodiesNameWhatIsApproved() {
        #expect(question(1).notification.body == "Use \u{201C}Router\u{201D} on site.example?")
        #expect(question(2, kind: .passkeyCreation, itemTitle: nil, site: "localhost").notification.body == "Create a passkey for localhost?")
        #expect(question(3, kind: .passkeySignIn, itemTitle: nil, site: "localhost").notification.body
            == "Sign in to localhost with the agent's passkey?")
        #expect(question(4).notification.title == "Wi-Fi check", "the title is still the session's")
    }

    @Test("a question a frame embedded in another site asked names that site too, one line and capped")
    func framedBodies() {
        #expect(question(1, kind: .passkeySignIn, itemTitle: nil, site: "bank.example", topSite: "news.example").notification.body
            == "Sign in to bank.example inside news.example with the agent's passkey?")
        #expect(question(2, kind: .passkeyCreation, itemTitle: nil, site: "bank.example", topSite: "news.example").notification.body
            == "Create a passkey for bank.example inside news.example?")
        #expect(question(3, topSite: "news.example").notification.body == "Use \u{201C}Router\u{201D} on site.example inside news.example?")
        let messy = question(4, kind: .passkeySignIn, itemTitle: nil, site: "bank.example", topSite: "news\n\u{202E}.example").notification.body
        #expect(messy == "Sign in to bank.example inside news .example with the agent's passkey?", "\(messy)")
        let long = question(5, kind: .passkeyCreation, itemTitle: nil, site: "bank.example", topSite: String(repeating: "c", count: 200))
        #expect(long.notification.body.count == "Create a passkey for bank.example inside ?".count + PersonNotification.maximumSiteLength)
        // A top site with nothing visible left must not read as the site asking on its own page.
        #expect(question(6, kind: .passkeySignIn, itemTitle: nil, site: "bank.example", topSite: "\u{200B}\n").notification.body
            == PersonWait.Kind.passkeySignIn.reason)
    }

    @Test("a framed question's notification offers Show in Menu only, under a category of its own; an unframed one the kind's answers")
    func framedCategory() {
        let framed = question(1, kind: .passkeySignIn, itemTitle: nil, site: "bank.example", topSite: "news.example")
        #expect(framed.isFramed && framed.answers.isEmpty)
        #expect(framed.notification.categoryIdentifier == "offstage.wait.passkey_sign_in.framed")
        #expect(framed.category?.actions.map(\.title) == ["Show in Menu"])
        #expect(framed.category?.hiddenPreviewBody == PersonWait.Kind.passkeySignIn.reason)
        let plain = question(2, kind: .passkeySignIn, itemTitle: nil, site: "bank.example")
        #expect(!plain.isFramed && plain.answers == [.allowOnce, .allowForSession, .deny])
        #expect(plain.notification.categoryIdentifier == "offstage.wait.passkey_sign_in")
        #expect(PersonWait.Kind.approval.categoryIdentifier(framed: true) == "offstage.wait.approval", "a kind with no answer has one category")
        #expect(PersonWait.Kind.handoff.categoryIdentifier(framed: true) == nil)
    }

    @Test("without what it names, or for a kind that names nothing, the body is the kind's reason")
    func fallbacks() {
        #expect(question(1, itemTitle: nil).notification.body == PersonWait.Kind.loginApproval.reason)
        #expect(question(1, site: nil).notification.body == PersonWait.Kind.loginApproval.reason)
        #expect(question(1, itemTitle: "\n\u{200B}\t").notification.body == PersonWait.Kind.loginApproval.reason, "an invisible title")
        #expect(question(2, kind: .passkeyCreation, site: nil).notification.body == PersonWait.Kind.passkeyCreation.reason)
        #expect(question(3, kind: .approval).notification.body == "Waiting for your approval")
        #expect(question(4, kind: .handoff).notification.body == "Waiting for you to take over")
    }

    @Test("the title and the site are one line with no control or reordering characters, and capped")
    func sanitized() {
        let body = question(1, itemTitle: "Router\nadmin\t\u{0007}\u{202E}lanigiro\u{200B}", site: "192.0.2.1\u{202E}").notification.body
        #expect(body == "Use \u{201C}Router admin lanigiro\u{201D} on 192.0.2.1?", "\(body.unicodeScalars.map { String($0.value, radix: 16) })")
        #expect(!body.unicodeScalars.contains { $0.properties.generalCategory == .control || $0.properties.generalCategory == .format })
        let long = question(1, itemTitle: String(repeating: "a", count: 200), site: String(repeating: "b", count: 200)).notification.body
        let parts = long.dropFirst("Use \u{201C}".count).split(separator: "\u{201D}")
        #expect(parts.first?.count == PersonNotification.maximumItemTitleLength && parts.first?.hasSuffix("\u{2026}") == true, "\(long)")
        #expect(long.hasSuffix("\u{2026}?") && long.count < 200, "\(long.count)")
    }

    @Test("each question's category offers the menu's answers in its order, then Show in Menu; a wait on the password manager Show in Menu only; a handoff has none")
    func categories() throws {
        let categories = Dictionary(uniqueKeysWithValues: PersonNotificationCategory.all.map { ($0.identifier, $0) })
        #expect(Set(categories.keys) == ["offstage.wait.login_approval", "offstage.wait.passkey_creation", "offstage.wait.passkey_sign_in",
                                         "offstage.wait.approval", "offstage.wait.login_approval.framed",
                                         "offstage.wait.passkey_creation.framed", "offstage.wait.passkey_sign_in.framed",
                                         "offstage.wait.login_offer", "offstage.wait.password_manager_approval",
                                         "offstage.wait.local_navigation", "offstage.wait.local_navigation.framed"])
        #expect(PersonNotificationCategory.all.count == categories.count, "a category is registered twice")
        for framed in categories.values where framed.identifier.hasSuffix(".framed") {
            #expect(framed.actions.map(\.title) == ["Show in Menu"], "\(framed.identifier) offers an answer")
        }
        #expect(PersonWait.Kind.handoff.categoryIdentifier == nil && question(1, kind: .handoff).notification.categoryIdentifier == nil)
        let login = try #require(categories["offstage.wait.login_approval"])
        #expect(login.actions.map(\.title) == ["Allow for This Session", "Deny", "Show in Menu"])
        #expect(login.actions.map(\.identifier) == ["offstage.answer.allow_for_session", "offstage.answer.deny", "offstage.show-in-menu"])
        #expect(categories["offstage.wait.passkey_creation"]?.actions.map(\.title) == ["Allow Once", "Deny", "Show in Menu"])
        #expect(categories["offstage.wait.passkey_sign_in"]?.actions.map(\.title) == ["Allow Once", "Allow for This Session", "Deny", "Show in Menu"])
        #expect(categories["offstage.wait.local_navigation"]?.actions.map(\.title) == ["Allow Once", "Allow for This Session", "Deny", "Show in Menu"],
                "ofs-e3o")
        #expect(categories["offstage.wait.approval"]?.actions.map(\.title) == ["Show in Menu"], "a question it cannot name offers no answer")
        #expect(categories["offstage.wait.password_manager_approval"]?.actions.map(\.title) == ["Show in Menu"],
                "the person answers in the password manager (ofs-ml8.30)")
        // An offer of a moved folder's saved logins has answers of its own (its suite checks them, ofs-507).
        for category in categories.values where category.identifier != "offstage.wait.login_offer" {
            for action in category.actions {
                // An answer never brings Offstage forward; only Show in Menu does, as a click does. An allow needs the Mac unlocked.
                #expect(action.opensApp == (action.response == .showInMenu), "\(category.identifier) \(action.title)")
                let allows = if case .answer(let choice) = action.response { choice != .deny } else { false }
                #expect(action.needsUnlock == allows, "\(category.identifier) \(action.title)")
            }
            // A hidden preview shows no site: a question's generic reason, or the password manager's own words.
            #expect(category.hiddenPreviewBody.hasPrefix("Waiting for your approval")
                    || (category.identifier == "offstage.wait.password_manager_approval"
                        && category.hiddenPreviewBody == "Approve Offstage in 1Password to continue"), "\(category.identifier)")
        }
        #expect(question(1).notification.categoryIdentifier == "offstage.wait.login_approval")
    }

    @Test("an action identifier of Offstage's names its response; any other names none")
    func actionIdentifiers() {
        for choice in SessionApprovalRow.Choice.allCases {
            #expect(PersonNotificationResponse(actionIdentifier: PersonNotificationResponse.answerIdentifier(choice)) == .answer(choice))
        }
        #expect(PersonNotificationResponse(actionIdentifier: "offstage.show-in-menu") == .showInMenu)
        #expect(PersonNotificationResponse(actionIdentifier: "com.apple.UNNotificationDefaultActionIdentifier") == nil)
        #expect(PersonNotificationResponse(actionIdentifier: "offstage.answer.maybe") == nil)
        #expect(PersonNotificationResponse.answer(.allowForSession).name == "allow_for_session" && PersonNotificationResponse.showInMenu.name == "show_in_menu")
    }
}

@Suite("Answers and Show in Menu from a notification (ofs-ab4)")
@MainActor
struct NotificationAnswerTests {
    @Test("Allow for This Session and Deny answer the wait's question as the person's, opening nothing")
    func allowAndDeny() {
        let (notifier, center) = attached()
        let shell = ShellStandIn()
        shell.wire(notifier)
        notifier.update([question(3), question(4, session: "claude-b")], isMenuShowing: false)
        center.onResponse?("offstage.approval.3", "claude-a", .answer(.allowForSession))
        center.onResponse?("offstage.approval.4", "claude-b", .answer(.deny))
        #expect(shell.answers.map(\.approvalID) == [3, 4] && shell.answers.map(\.choice) == [.allowForSession, .deny])
        #expect(shell.answers.allSatisfy { !$0.rehearsal })
        #expect(shell.openings.isEmpty, "an answer opened the menu")
        let snapshot = notifier.snapshot()
        #expect(snapshot.answers == 2 && snapshot.clicks == 0)
        let last = snapshot.lastAnswer
        #expect(last?.id == "offstage.approval.4" && last?.claudeSessionID == "claude-b" && last?.choice == .deny && last?.approvalID == 4)
        #expect(last?.answered == true && last?.isOffered == true && last?.personSpan == true && last?.reason == nil && last?.rehearsal == false)
    }

    @Test("an answer on a wait that ended, or that was never held, does nothing")
    func endedOrUnknown() {
        let (notifier, center) = attached()
        let shell = ShellStandIn()
        shell.wire(notifier)
        notifier.update([question(3)], isMenuShowing: false)
        notifier.update([], isMenuShowing: false)
        center.onResponse?("offstage.approval.3", "claude-a", .answer(.allowForSession))
        center.onResponse?("offstage.approval.99", "claude-a", .answer(.deny))
        #expect(shell.answers.isEmpty && shell.openings.isEmpty)
        #expect(notifier.snapshot().answers == 0 && notifier.snapshot().lastAnswer == nil)
        #expect(notifier.answer(id: "offstage.approval.3", choice: .deny, rehearsal: true) == nil, "a rehearsal on an ended wait")
    }

    @Test("an answer the notification does not offer, or on a handoff, reaches no question")
    func notOffered() {
        let (notifier, _) = attached()
        let shell = ShellStandIn()
        shell.wire(notifier)
        notifier.update([question(5, kind: .passkeyCreation), question(6, kind: .handoff), question(7, kind: .approval)], isMenuShowing: false)
        let creation = notifier.answer(id: "offstage.approval.5", choice: .allowForSession, rehearsal: false)
        let handoff = notifier.answer(id: "offstage.approval.6", choice: .deny, rehearsal: false)
        let other = notifier.answer(id: "offstage.approval.7", choice: .allowForSession, rehearsal: false)
        #expect(shell.answers.isEmpty)
        for answer in [creation, handoff, other] {
            #expect(answer?.isOffered == false && answer?.answered == false && answer?.reason == PersonWaitNotifier.notOfferedReason)
        }
        #expect(notifier.answer(id: "offstage.approval.5", choice: .allowOnce, rehearsal: false)?.answered == true, "creation offers Allow Once")
    }

    @Test("a framed question's notification answers nothing, whatever answer comes; Show in Menu still opens the menu")
    func framedOffersNoAnswer() {
        let (notifier, center) = attached()
        let shell = ShellStandIn()
        shell.wire(notifier)
        notifier.update([question(5, kind: .passkeySignIn, itemTitle: nil, site: "bank.example", topSite: "news.example")], isMenuShowing: false)
        for choice in SessionApprovalRow.Choice.allCases {
            center.onResponse?("offstage.approval.5", "claude-a", .answer(choice))
            let last = notifier.snapshot().lastAnswer
            #expect(last?.isOffered == false && last?.answered == false && last?.reason == PersonWaitNotifier.notOfferedReason, "\(choice)")
        }
        #expect(notifier.answer(id: "offstage.approval.5", choice: .allowOnce, rehearsal: true)?.isOffered == false, "the dev hook's rehearsal")
        #expect(shell.answers.isEmpty, "a framed question reached the shell's answer")
        center.onResponse?("offstage.approval.5", "claude-a", .showInMenu)
        #expect(shell.openings.map(\.approvalID) == [5])
    }

    @Test("a question that no longer waits is left alone and says so")
    func noLongerWaiting() {
        let (notifier, _) = attached()
        let shell = ShellStandIn()
        shell.isPending = false
        shell.wire(notifier)
        notifier.update([question(3)], isMenuShowing: false)
        let answer = notifier.answer(id: "offstage.approval.3", choice: .allowForSession, rehearsal: false)
        #expect(shell.answers.count == 1 && answer?.answered == false && answer?.reason == PersonWaitNotifier.noLongerWaitingReason)
    }

    @Test("the dev hook's answer rehearses: the shell is asked to decide, not to answer")
    func rehearsal() {
        let (notifier, _) = attached()
        let shell = ShellStandIn()
        shell.wire(notifier)
        notifier.setOptedOutForTests(true)
        notifier.update([question(3)], isMenuShowing: false)
        let answer = notifier.answer(id: "offstage.approval.3", choice: .allowForSession, rehearsal: true)
        #expect(shell.answers.count == 1 && shell.answers[0].rehearsal)
        #expect(answer?.rehearsal == true && answer?.answered == false && answer?.isPending == true && answer?.reason == nil)
    }

    @Test("the dev hook's answer through its own path marks the rehearsed last answer answered, and nothing else")
    func devAnswered() {
        let (notifier, _) = attached()
        let shell = ShellStandIn()
        shell.wire(notifier)
        notifier.setOptedOutForTests(true)
        notifier.update([question(3), question(5, kind: .passkeyCreation)], isMenuShowing: false)
        notifier.answer(id: "offstage.approval.3", choice: .allowForSession, rehearsal: true)
        notifier.recordDevAnswered(id: "offstage.approval.4")
        #expect(notifier.snapshot().lastAnswer?.answered == false, "another notification's answer was marked")
        notifier.recordDevAnswered(id: "offstage.approval.3")
        #expect(notifier.snapshot().lastAnswer?.answered == true && notifier.snapshot().lastAnswer?.rehearsal == true)
        notifier.answer(id: "offstage.approval.5", choice: .allowForSession, rehearsal: true)
        notifier.recordDevAnswered(id: "offstage.approval.5")
        #expect(notifier.snapshot().lastAnswer?.answered == false, "an answer the notification does not offer was marked answered")
        #expect(notifier.snapshot().answers == 2, "marking counted an answer")
    }

    @Test("Show in Menu opens the menu as a click does, with the question's id for its highlight")
    func showInMenu() {
        let (notifier, center) = attached()
        let shell = ShellStandIn()
        shell.wire(notifier)
        notifier.update([question(3, session: "claude-b"), question(8, kind: .handoff, session: "claude-c")], isMenuShowing: false)
        center.onResponse?("offstage.approval.3", "claude-b", .showInMenu)
        center.onResponse?("offstage.approval.3", "claude-b", .click)
        center.onResponse?("offstage.approval.8", "claude-c", .click)
        #expect(shell.openings.map(\.session) == ["claude-b", "claude-b", "claude-c"])
        #expect(shell.openings.map(\.approvalID) == [3, 3, nil], "a handoff has no question to highlight")
        #expect(shell.answers.isEmpty)
        let snapshot = notifier.snapshot()
        #expect(snapshot.clicks == 3 && snapshot.lastClick?.response == .click)
        notifier.update([], isMenuShowing: false)
        center.onResponse?("offstage.approval.3", "claude-b", .showInMenu)
        #expect(shell.openings.last?.session == "claude-b" && shell.openings.last?.approvalID == nil, "an ended wait opens at its session, unhighlighted")
        #expect(notifier.snapshot().lastClick?.response == .showInMenu)
    }
}

@MainActor
private func rig() throws -> (PersonWindowCoordinator, StandInPresenter, HostCounters) {
    let base = FileManager.default.temporaryDirectory.appending(path: "offstage-notification-action-test-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
    let state = StateDirectory(root: base.appending(path: "Offstage", directoryHint: .isDirectory))
    try state.prepare()
    let store = FirstRunStore(stateDirectory: state)
    try store.record(.skipped)
    let counters = HostCounters()
    let presenter = StandInPresenter()
    let menu = StatusMenu()
    let presence = StatusItemPresence(isVisible: true, isInMenubar: true, systemVisibility: nil)
    let coordinator = PersonWindowCoordinator(counters: counters, presenter: presenter, statusMenu: .init(presence: { presence }, menu: { menu.menu }),
                                              firstRunStore: store, iconRenderer: nil)
    return (coordinator, presenter, counters)
}

private func row(session: String, approvals: [SessionApprovalRow]) -> SessionMenuRow {
    SessionMenuRow(title: session, subtitle: nil, badge: .needsYou, claudeSessionID: session, approvals: approvals)
}

@Suite("An answer from a notification is the menu's answer, inside the person's span (ofs-ab4)")
@MainActor
struct NotificationAnswerShellTests {
    @Test("the menu's answer runs once inside the person's span, nothing is shown or brought forward, and the span ends after")
    func answersInsideSpan() throws {
        let (coordinator, presenter, counters) = try rig()
        var answered: [(Int, SessionApprovalRow.Choice, Bool)] = []
        var sources: [SessionApprovalRow.AnswerSource] = []
        let rows = [row(session: "claude-a", approvals: [SessionApprovalRow(id: 3, prompt: "Use?")])]
        let outcome = HostShell.answer(3, with: .allowForSession, rehearsal: false, rows: rows,
                                       handler: {
                                           answered.append(($0, $1, counters.scopes.isOpen(.humanReveal)))
                                           sources.append($2)
                                       },
                                       beginPersonAction: { coordinator.beginPersonAction() },
                                       isPersonSpanOpen: { counters.scopes.isOpen(.humanReveal) })
        #expect(outcome == NotificationAnswerOutcome(isPending: true, answered: true, personSpan: true))
        #expect(answered.count == 1 && answered[0].0 == 3 && answered[0].1 == .allowForSession && answered[0].2, "not answered inside the span")
        #expect(sources == [.notification], "the answer is recorded as the status menu's")
        #expect(SessionApprovalRow.AnswerSource.notification.phrase == "a notification"
                && SessionApprovalRow.AnswerSource.statusMenu.phrase == "the status menu")
        #expect(presenter.menuOpenings == 0 && presenter.presented.isEmpty && presenter.broughtForward.isEmpty)
        presenter.runScheduled()
        #expect(!counters.scopes.isOpen(.humanReveal) && coordinator.isIdle)
    }

    @Test("a question no row holds, or that does not offer the answer, is left alone with no span")
    func notPending() throws {
        let (coordinator, _, counters) = try rig()
        var calls = 0
        let rows = [row(session: "claude-a", approvals: [SessionApprovalRow(id: 3, prompt: "Create?", choices: [.allowOnce, .deny])])]
        for (id, choice) in [(3, SessionApprovalRow.Choice.allowForSession), (9, .deny)] {
            let outcome = HostShell.answer(id, with: choice, rehearsal: false, rows: rows, handler: { _, _, _ in calls += 1 },
                                           beginPersonAction: { coordinator.beginPersonAction() },
                                           isPersonSpanOpen: { counters.scopes.isOpen(.humanReveal) })
            #expect(!outcome.isPending && !outcome.answered && !outcome.personSpan)
        }
        #expect(calls == 0 && coordinator.isIdle && !counters.scopes.isOpen(.humanReveal))
    }

    @Test("a rehearsal decides and answers nothing, holding no span; before the shell starts nothing is answered")
    func rehearsalAndUnstarted() throws {
        let (coordinator, _, counters) = try rig()
        var calls = 0
        let rows = [row(session: "claude-a", approvals: [SessionApprovalRow(id: 3, prompt: "Use?")])]
        let rehearsed = HostShell.answer(3, with: .deny, rehearsal: true, rows: rows, handler: { _, _, _ in calls += 1 },
                                         beginPersonAction: { coordinator.beginPersonAction() },
                                         isPersonSpanOpen: { counters.scopes.isOpen(.humanReveal) })
        #expect(rehearsed == NotificationAnswerOutcome(isPending: true, answered: false, personSpan: true))
        #expect(calls == 0 && coordinator.isIdle && !counters.scopes.isOpen(.humanReveal))
        let unstarted = HostShell.answer(3, with: .deny, rehearsal: false, rows: rows, handler: { _, _, _ in calls += 1 }, beginPersonAction: nil,
                                         isPersonSpanOpen: { false })
        #expect(!unstarted.answered && calls == 0)
    }
}

@Suite("A notification's click highlights the question's Allow item (ofs-4hx)")
@MainActor
struct NotificationHighlightTests {
    @Test("each answer's item carries an identifier of its question and answer; the Allow for This Session one is chosen, else Allow Once")
    func identifiersAndChoice() throws {
        _ = NSApplication.shared
        let login = SessionApprovalRow(id: 3, prompt: "Use?")
        let creation = SessionApprovalRow(id: 4, prompt: "Create?", choices: [.allowOnce, .deny])
        let signIn = SessionApprovalRow(id: 5, prompt: "Sign in?", choices: [.allowOnce, .allowForSession, .deny])
        let items = SessionMenuItems.approvalItems(for: login, answer: { _, _ in })
        #expect(items.map(\.identifier?.rawValue) == [nil, nil, "offstage.approval.3.allow_for_session", "offstage.approval.3.deny"])
        let rows = [row(session: "claude-a", approvals: [login, creation]), row(session: "claude-b", approvals: [signIn])]
        #expect(SessionMenuItems.highlightChoice(in: rows, approvalID: 3) == .allowForSession)
        #expect(SessionMenuItems.highlightChoice(in: rows, approvalID: 4) == .allowOnce)
        #expect(SessionMenuItems.highlightChoice(in: rows, approvalID: 5) == .allowForSession)
        #expect(SessionMenuItems.highlightChoice(in: rows, approvalID: 9) == nil)
    }

    @Test("the status menu highlights the question's Allow item through the highlighter")
    func highlightsThroughGuard() throws {
        _ = NSApplication.shared
        let menu = StatusMenu()
        menu.onAnswerApproval = { _, _ in }
        menu.showSessions([row(session: "claude-a", approvals: [SessionApprovalRow(id: 3, prompt: "Use?")])])
        var highlighted: [NSMenuItem] = []
        let identifier = SessionMenuItems.approvalChoiceIdentifier(approvalID: 3, choice: .allowForSession)
        #expect(menu.highlightItem(identifier, using: { item, owner in
            highlighted.append(item)
            return owner === menu.menu
        }))
        #expect(highlighted.map(\.title) == ["Allow for This Session"] && highlighted.first?.menu === menu.menu)
    }

    @Test("without the private highlighting the menu is left as it is: rows first, nothing highlighted")
    func fallsBackToRowsFirst() throws {
        _ = NSApplication.shared
        let menu = StatusMenu()
        menu.onAnswerApproval = { _, _ in }
        let rows = HostShell.ordered([row(session: "claude-a", approvals: []),
                                      row(session: "claude-b", approvals: [SessionApprovalRow(id: 3, prompt: "Use?")])], focus: "claude-b")
        menu.showSessions(rows)
        let before = menu.titles
        let identifier = SessionMenuItems.approvalChoiceIdentifier(approvalID: 3, choice: .allowForSession)
        #expect(!menu.highlightItem(identifier, using: { _, _ in false }), "an unavailable highlighter highlighted")
        #expect(menu.titles == before && menu.sessionTitles.first == "claude-b")
        var calls = 0
        #expect(!menu.highlightItem(SessionMenuItems.approvalChoiceIdentifier(approvalID: 9, choice: .allowForSession), using: { _, _ in
            calls += 1
            return true
        }))
        #expect(calls == 0, "an item the menu does not have reached the highlighter")
    }

    @Test("the highlight's result: reported during the opening call, it is known at once; after it, pending until the report; another item's report or a second one is dropped")
    func watchSettlesTheResult() {
        let allow = SessionMenuItems.approvalChoiceIdentifier(approvalID: 3, choice: .allowForSession)
        let other = SessionMenuItems.approvalChoiceIdentifier(approvalID: 4, choice: .allowForSession)
        var watch = MenuHighlightWatch()
        // AppKit tracked the menu inside the opening call: the report came before the call returned.
        watch.begin(allow)
        #expect(watch.report(other, applied: true) == nil)
        #expect(watch.report(allow, applied: true) == nil, "a report during the opening call went to the notifier")
        #expect(watch.finish(attempted: true) == .applied)
        #expect(watch.report(allow, applied: false) == nil, "a second report was taken")
        // The menu tracks after the call returned: pending, then the report settles it.
        watch.begin(allow)
        #expect(watch.finish(attempted: true) == .pending)
        #expect(watch.report(other, applied: true) == nil)
        #expect(watch.report(allow, applied: false) == false)
        #expect(watch.report(allow, applied: true) == nil, "a second report was taken")
        // Reported as not taken during the call.
        watch.begin(allow)
        _ = watch.report(allow, applied: false)
        #expect(watch.finish(attempted: true) == .notApplied)
        // Nothing tried: the rows-first route, a rehearsal (nothing to watch), a click with no question.
        watch.begin(allow)
        #expect(watch.finish(attempted: false) == nil)
        #expect(watch.report(allow, applied: true) == nil)
        watch.begin(nil)
        #expect(watch.finish(attempted: true) == nil)
        // A new click drops what an earlier one still waited for.
        watch.begin(allow)
        #expect(watch.finish(attempted: true) == .pending)
        watch.begin(other)
        #expect(watch.report(allow, applied: true) == nil)
        #expect(watch.finish(attempted: true) == .pending && watch.report(other, applied: true) == true)
    }

    @Test("a real click's pending highlight is settled by the menu's report; a settled, rehearsed or rows-first click is left as it is")
    func notifierSettlesPendingHighlight() {
        let (notifier, _) = attached()
        var result: MenuAtSession.HighlightResult? = .pending
        notifier.openMenu = { session, _, _ in
            MenuAtSession(response: "status_menu", personSpan: true, firstRowSession: session, highlightChoice: .allowForSession,
                          highlightRoute: result == nil ? .rowsFirst : .menuHighlight, highlightResult: result)
        }
        notifier.update([question(3)], isMenuShowing: false)
        notifier.click(id: "offstage.approval.3", rehearsal: false)
        #expect(notifier.snapshot().lastClick?.opening.highlightResult == .pending)
        notifier.highlightResolved(applied: true)
        #expect(notifier.snapshot().lastClick?.opening.highlightResult == .applied)
        notifier.highlightResolved(applied: false)
        #expect(notifier.snapshot().lastClick?.opening.highlightResult == .applied, "a settled click changed")
        notifier.click(id: "offstage.approval.3", rehearsal: false)
        notifier.highlightResolved(applied: false)
        #expect(notifier.snapshot().lastClick?.opening.highlightResult == .notApplied)
        notifier.click(id: "offstage.approval.3", rehearsal: true)
        notifier.highlightResolved(applied: true)
        #expect(notifier.snapshot().lastClick?.rehearsal == true && notifier.snapshot().lastClick?.opening.highlightResult == .pending,
                "a rehearsal was settled")
        result = nil
        notifier.click(id: "offstage.approval.3", rehearsal: false)
        notifier.highlightResolved(applied: true)
        #expect(notifier.snapshot().lastClick?.opening.highlightResult == nil, "a rows-first click got a result")
    }

    @Test("a click's menu opening names the item to highlight; a rehearsal opens nothing; a reopen names none")
    func coordinatorPassesHighlight() throws {
        let (coordinator, presenter, _) = try rig()
        let identifier = SessionMenuItems.approvalChoiceIdentifier(approvalID: 3, choice: .allowForSession)
        #expect(coordinator.openMenuForNotification(rehearsal: true, highlighting: identifier).response == .statusMenu)
        #expect(presenter.menuOpenings == 0)
        #expect(coordinator.openMenuForNotification(highlighting: identifier).response == .statusMenu)
        #expect(presenter.highlights == [identifier])
        presenter.closeMenu()
        presenter.runScheduled()
        coordinator.handleReopen()
        #expect(presenter.highlights == [identifier, nil])
    }
}

@Suite("The system's categories carry the Options' options (ofs-ab4)")
struct SystemNotificationCategoryTests {
    /// `SystemNotificationCenter.categories` makes plain `UNNotificationCategory` and `UNNotificationAction` objects: no
    /// notification center is made or touched, so this runs in a test process.
    @Test("no answer brings Offstage forward; the allows need the Mac unlocked, Deny does not; Show in Menu brings it forward; a hidden preview shows the kind's reason")
    func options() throws {
        let made = SystemNotificationCenter.categories(PersonNotificationCategory.all)
        let categories = Dictionary(uniqueKeysWithValues: made.map { ($0.identifier, $0) })
        #expect(Set(categories.keys) == Set(PersonNotificationCategory.all.map(\.identifier)) && made.count == PersonNotificationCategory.all.count)
        for kind in PersonWait.Kind.allCases {
            for framed in [false, true] {
                guard let model = PersonNotificationCategory.of(kind, framed: framed) else {
                    #expect(kind == .handoff, "\(kind) has no category")
                    continue
                }
                let category = try #require(categories[model.identifier], "\(model.identifier) is not registered")
                #expect(category.actions.map(\.identifier) == model.actions.map(\.identifier), "\(model.identifier)")
                #expect(category.actions.map(\.title) == model.actions.map(\.title), "\(model.identifier)")
                #expect(category.hiddenPreviewsBodyPlaceholder == kind.reason, "\(model.identifier)")
                #expect(category.intentIdentifiers.isEmpty && category.options.isEmpty, "\(model.identifier)")
                for action in category.actions {
                    switch PersonNotificationResponse(actionIdentifier: action.identifier) {
                    case .answer(.deny)?:
                        #expect(action.options.isEmpty, "\(model.identifier) Deny: \(action.options.rawValue)")
                    case .answer?:
                        #expect(action.options == .authenticationRequired, "\(model.identifier) \(action.title): \(action.options.rawValue)")
                    case .showInMenu?:
                        #expect(action.options == .foreground, "\(model.identifier) Show in Menu: \(action.options.rawValue)")
                    case .loginOffer(.carryOver)?:
                        #expect(action.options == .authenticationRequired, "\(model.identifier) Carry Over: \(action.options.rawValue)")
                    case .loginOffer(.notNow)?:
                        #expect(action.options.isEmpty, "\(model.identifier) Not Now: \(action.options.rawValue)")
                    case .openSettings?:
                        #expect(action.options == .foreground, "\(model.identifier) Open Settings: \(action.options.rawValue)")
                    case .click?, nil:
                        Issue.record("\(model.identifier) has an action Offstage does not name: \(action.identifier)")
                    }
                    #expect(!action.options.contains(.destructive), "\(model.identifier) \(action.title)")
                }
            }
        }
        let login = try #require(categories["offstage.wait.login_approval"])
        #expect(login.actions.map(\.options) == [.authenticationRequired, [], .foreground])
        #expect(categories["offstage.wait.passkey_sign_in.framed"]?.actions.map(\.options) == [.foreground], "a framed question offers an answer")
    }
}
