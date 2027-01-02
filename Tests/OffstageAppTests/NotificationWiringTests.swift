import Credentials
import Foundation
import HostShell
import MCPHost
import OffstageEngine
@testable import MCPTools
import RelayWire
import Testing

@testable import Offstage

private func pendingApproval(_ id: Int, session: String, subject: String, itemTitle: String? = "Router admin",
                             site: String? = "198.51.100.7") -> PendingApproval {
    PendingApproval(id: id, request: ApprovalRequest(session: session, subject: subject,
                                                     prompt: "Use the login \u{201C}Router admin\u{201D} on https://198.51.100.7:8443/admin?x=1",
                                                     itemTitle: itemTitle, site: site),
                    askedAt: Date(timeIntervalSince1970: 0), deadline: Date(timeIntervalSince1970: 120))
}

private func summary(_ id: String, name: String? = nil, detached: Bool = false, handoffs: Int = 0,
                     passwordManager: Int = 0) -> HostSessionSummary {
    HostSessionSummary(claudeSessionID: id, sessionName: name, projectFolder: "router-site", profile: "home",
                       tabTitle: "Router Network - Secret Page Title", isDetached: detached,
                       callsWaitingForHuman: handoffs + passwordManager, callsWaitingForHandoff: handoffs,
                       callsWaitingForPasswordManager: passwordManager)
}

private func rowTitle(_ summary: HostSessionSummary) -> String {
    SessionMenuRow(SessionMenuFacts(summary), now: Date()).title
}

/// The app's side of the notifications of the waits on the person (ofs-ml8.5): which waits there are, what `status --json`
/// says, and the dev hooks. No notification center is touched: the shell is never started and has none.
@Suite("Notification wiring (ofs-ml8.5)")
struct NotificationWiringTests {
    @Test("every question of an attached session is a wait, by its kind, titled with the session's row title; a detached session's is not")
    func approvalWaits() {
        let sessions = [summary("aaaaaa-1", name: "Wi-Fi check"), summary("bbbbbb-2"), summary("cccccc-3", detached: true)]
        let pending = [
            pendingApproval(4, session: "bbbbbb-2", subject: "passkey-create:localhost"),
            pendingApproval(2, session: "aaaaaa-1", subject: "login:fixture/login-a"),
            pendingApproval(5, session: "bbbbbb-2", subject: "passkey-sign-in:localhost"),
            pendingApproval(6, session: "aaaaaa-1", subject: "screen-share:whatever"),
            pendingApproval(7, session: "cccccc-3", subject: "login:fixture/login-b"),
            pendingApproval(8, session: "gone", subject: "login:fixture/login-b"),
        ]
        let waits = NotificationWiring.waits(sessions: sessions, pending: pending, title: rowTitle, isRevealed: { $0 == "bbbbbb-2" })
        #expect(waits.map(\.id) == ["offstage.approval.2", "offstage.approval.4", "offstage.approval.5", "offstage.approval.6"])
        #expect(waits.map(\.kind) == [.loginApproval, .passkeyCreation, .passkeySignIn, .approval])
        #expect(waits.map(\.claudeSessionID) == ["aaaaaa-1", "bbbbbb-2", "bbbbbb-2", "aaaaaa-1"])
        #expect(waits[0].sessionTitle == "Wi-Fi check")
        #expect(waits[1].sessionTitle == "router-site", "an unnamed session is titled by its project folder (ofs-4jv)")
        #expect(waits.map(\.isSessionRevealed) == [false, true, true, false])
        #expect(waits.map(\.approvalID) == [2, 4, 5, 6], "each carries its question's id, which an answer in its notification answers")
        #expect(waits[0].itemTitle == "Router admin" && waits[0].site == "198.51.100.7")
    }

    @Test("a session with a call waiting for a handoff is one wait; a detached one is not")
    func handoffWaits() {
        let sessions = [summary("aaaaaa-1", name: "Captcha", handoffs: 2), summary("bbbbbb-2", detached: true, handoffs: 1), summary("cccccc-3")]
        let waits = NotificationWiring.waits(sessions: sessions, pending: [], title: rowTitle, isRevealed: { _ in false })
        #expect(waits == [PersonWait(id: "offstage.handoff.aaaaaa-1", claudeSessionID: "aaaaaa-1", sessionTitle: "Captcha", kind: .handoff)])
        #expect(waits.first?.notification.body == "Waiting for you to take over")
    }

    @Test("a session with calls waiting on the password manager's approval is one wait with no answers; a detached one is not (ofs-ml8.30)")
    func passwordManagerWaits() {
        let sessions = [summary("aaaaaa-1", name: "Sign in", passwordManager: 2), summary("bbbbbb-2", detached: true, passwordManager: 1),
                        summary("cccccc-3"), summary("dddddd-4", name: "Captcha", handoffs: 1)]
        let waits = NotificationWiring.waits(sessions: sessions, pending: [], title: rowTitle, isRevealed: { $0 == "aaaaaa-1" })
        #expect(waits.map(\.id) == ["offstage.handoff.dddddd-4", "offstage.password-manager.aaaaaa-1"])
        let wait = waits[1]
        #expect(wait.kind == .passwordManagerApproval && wait.sessionTitle == "Sign in" && wait.isSessionRevealed)
        #expect(wait.answers.isEmpty && wait.approvalID == nil)
        #expect(wait.notification.body == "Approve Offstage in 1Password to continue" && wait.notification.title == "Sign in")
        #expect(wait.notification.categoryIdentifier == "offstage.wait.password_manager_approval", "Show in Menu only")
        // A question of the same session is its own wait, beside it.
        let both = NotificationWiring.waits(sessions: [summary("aaaaaa-1", name: "Sign in", passwordManager: 1)],
                                            pending: [pendingApproval(7, session: "aaaaaa-1", subject: "login:fixture/a")],
                                            title: rowTitle, isRevealed: { _ in false })
        #expect(both.map(\.id) == ["offstage.approval.7", "offstage.password-manager.aaaaaa-1"])
    }

    @Test("once the person has taken the handoff over, its session is no wait, so a posted notification is withdrawn")
    func takenOverHandoff() {
        let sessions = [summary("aaaaaa-1", name: "Captcha", handoffs: 1), summary("bbbbbb-2", name: "Approve", handoffs: 1)]
        let waits = NotificationWiring.waits(sessions: sessions, pending: [], title: rowTitle, isRevealed: { $0 == "aaaaaa-1" },
                                             isTakenOver: { $0 == "aaaaaa-1" })
        #expect(waits.map(\.id) == ["offstage.handoff.bbbbbb-2"])
        // A question of the same session still waits while the person holds its page.
        let question = NotificationWiring.waits(sessions: sessions, pending: [pendingApproval(3, session: "aaaaaa-1", subject: "login:fixture/a")],
                                                title: rowTitle, isRevealed: { _ in true }, isTakenOver: { _ in true })
        #expect(question.map(\.id) == ["offstage.approval.3"])
    }

    @Test("a question's notification names the login's title and the site's host (ofs-ab4), never the prompt's scheme, port, path, query, item id or the page title")
    func noPageContent() {
        let sessions = [summary("aaaaaa-1"), summary("bbbbbb-2", name: "Wi-Fi check")]
        let pending = [pendingApproval(1, session: "aaaaaa-1", subject: "login:fixture/router-admin"),
                       pendingApproval(2, session: "bbbbbb-2", subject: "login:fixture/router-admin")]
        for wait in NotificationWiring.waits(sessions: sessions, pending: pending, title: rowTitle, isRevealed: { _ in false }) {
            let shown = wait.notification.title + "\n" + wait.notification.body
            #expect(wait.notification.body == "Use \u{201C}Router admin\u{201D} on 198.51.100.7?")
            for fragment in ["https", ":8443", "/admin", "?x", "router-admin", "fixture", "Secret Page Title", "Router Network"] {
                #expect(!shown.contains(fragment), "\(fragment) in \(shown)")
            }
        }
    }

    @Test("each question kind's notification offers the answers its menu question offers, in the menu's order")
    func answersMatchTheMenu() {
        let caller = PasskeyCaller(origin: CredentialOrigin(scheme: "https", host: "example.com", port: nil)!)
        let account = PasskeyAccount(userHandle: Data([1, 2, 3]), name: "agent", displayName: "Agent")
        let record = PasskeyRecord(credentialID: Data(repeating: 0xAB, count: 32), relyingPartyID: "example.com", account: account,
                                   publicKey: Data([4] + Array(repeating: 1, count: 64)), signCount: 0, created: .distantPast, lastUsed: .distantPast)
        let create = PasskeyPersonApproval.question(for: PasskeyApprovalRequest(action: .create(account), relyingPartyID: "example.com", caller: caller),
                                              session: "claude-a")
        let signIn = PasskeyPersonApproval.question(for: PasskeyApprovalRequest(action: .signIn(record), relyingPartyID: "example.com", caller: caller),
                                              session: "claude-a")
        #expect(PersonWait.Kind.passkeyCreation.answers == create.choices.map(ApprovalWiring.menuChoice))
        #expect(PersonWait.Kind.passkeySignIn.answers == signIn.choices.map(ApprovalWiring.menuChoice))
        #expect(PersonWait.Kind.loginApproval.answers == LoginApproval.choices.map(ApprovalWiring.menuChoice))
        #expect(NotificationWiring.kind(of: create) == .passkeyCreation && NotificationWiring.kind(of: signIn) == .passkeySignIn)
    }

    @Test("a page's refused navigation to a local address (ofs-e3o): its own kind, its notification names the site and the host, and its menu row is worded by the shell")
    func localNavigationQuestion() throws {
        let approval = LocalNavigationPersonApproval(approver: PersonApprovals(), session: { "aaaaaa-1" }, isPaused: { false })
        let request = approval.request(for: LocalNavigationQuestion(tab: TabID("t1"), pageHost: "www.console.example.com", host: "192.168.1.1"),
                                       session: "aaaaaa-1")
        #expect(NotificationWiring.kind(of: request) == .localNavigation)
        #expect(PersonWait.Kind.localNavigation.answers == request.choices.map(ApprovalWiring.menuChoice))
        let pending = PendingApproval(id: 11, request: request, askedAt: Date(timeIntervalSince1970: 0), deadline: Date(timeIntervalSince1970: 120))
        let waits = NotificationWiring.waits(sessions: [summary("aaaaaa-1", name: "Router")], pending: [pending], title: rowTitle,
                                             isRevealed: { _ in false })
        let wait = try #require(waits.first)
        #expect(wait.kind == .localNavigation && wait.site == "example.com" && wait.destinationHost == "192.168.1.1")
        #expect(wait.notification.body == "Let example.com open 192.168.1.1 on your local network?")
        #expect(wait.notification.categoryIdentifier == "offstage.wait.local_navigation")
        // In the person's session window the question is there, in its sidebar: no notification is posted for it.
        #expect(NotificationWiring.waits(sessions: [summary("aaaaaa-1")], pending: [pending], title: rowTitle, isRevealed: { _ in true })
            .first?.isSessionRevealed == true)
        let row = ApprovalWiring.row(pending)
        #expect(row.prompt == SessionApprovalRow.localNavigation(id: 11, site: "example.com", host: "192.168.1.1").prompt)
        #expect(row.choices == [.allowOnce, .allowForSession, .deny] && row.deadline == Date(timeIntervalSince1970: 120) && row.id == 11)
        #expect(ApprovalWiring.devStatus(pending).prompt == "Let example.com open 192.168.1.1 on your local network?")
    }

    @Test("a passkey question from a frame embedded in another site names the top site and offers Show in Menu only; a same-origin one offers the menu's answers")
    @MainActor
    func framedPasskeyQuestion() throws {
        let frame = try #require(CredentialOrigin(scheme: "https", host: "login.bank.example", port: nil))
        let top = try #require(CredentialOrigin(scheme: "https", host: "news.example", port: 8443))
        let account = PasskeyAccount(userHandle: Data([1, 2, 3]), name: "agent", displayName: "Agent")
        let record = PasskeyRecord(credentialID: Data(repeating: 0xAB, count: 32), relyingPartyID: "bank.example", account: account,
                                   publicKey: Data([4] + Array(repeating: 1, count: 64)), signCount: 0, created: .distantPast, lastUsed: .distantPast)
        let framed = PasskeyCaller(origin: frame, isCrossOrigin: true, topOrigin: top)
        let signIn = PasskeyPersonApproval.question(
            for: PasskeyApprovalRequest(action: .signIn(record), relyingPartyID: "bank.example", caller: framed), session: "aaaaaa-1")
        let create = PasskeyPersonApproval.question(
            for: PasskeyApprovalRequest(action: .create(account), relyingPartyID: "bank.example", caller: framed), session: "aaaaaa-1")
        let sameOrigin = PasskeyPersonApproval.question(
            for: PasskeyApprovalRequest(action: .signIn(record), relyingPartyID: "bank.example", caller: PasskeyCaller(origin: frame)),
            session: "aaaaaa-1")
        #expect(signIn.topSite == "news.example" && create.topSite == "news.example" && sameOrigin.topSite == nil)
        #expect(signIn.frameLine == "It comes from a frame of https://login.bank.example inside https://news.example:8443.",
                "the menu's frame line still names both origins")
        #expect(signIn.subject == sameOrigin.subject, "an allow for the session covers the site, framed or not")

        let pending = [signIn, create, sameOrigin].enumerated().map { index, request in
            PendingApproval(id: index + 3, request: request, askedAt: Date(timeIntervalSince1970: 0), deadline: Date(timeIntervalSince1970: 120))
        }
        let waits = NotificationWiring.waits(sessions: [summary("aaaaaa-1", name: "Bank")], pending: pending, title: rowTitle,
                                             isRevealed: { _ in false })
        #expect(waits.map(\.topSite) == ["news.example", "news.example", nil])
        #expect(waits.map(\.notification.body) == ["Sign in to bank.example inside news.example with the agent's passkey?",
                                                   "Create a passkey for bank.example inside news.example?",
                                                   "Sign in to bank.example with the agent's passkey?"])
        #expect(waits.map(\.notification.categoryIdentifier) == ["offstage.wait.passkey_sign_in.framed", "offstage.wait.passkey_creation.framed",
                                                                 "offstage.wait.passkey_sign_in"])

        let notifier = PersonWaitNotifier()
        notifier.setOptedOutForTests(true)
        notifier.update(waits, isMenuShowing: false)
        let status = NotificationWiring.status(of: notifier.snapshot())
        #expect(status.waits.map(\.actions) == [["Show in Menu"], ["Show in Menu"], ["Allow Once", "Allow for This Session", "Deny", "Show in Menu"]])
        let answer = notifier.answer(id: "offstage.approval.3", choice: .allowForSession, rehearsal: true)
        #expect(answer?.isOffered == false && answer?.reason == PersonWaitNotifier.notOfferedReason, "a framed question was answered from its notification")
        #expect(notifier.answer(id: "offstage.approval.5", choice: .allowForSession, rehearsal: true)?.isOffered == true)
    }

    @Test("status reports the permission, the posting, each wait and the last click, in snake_case")
    @MainActor
    func status() throws {
        let notifier = PersonWaitNotifier()
        notifier.setOptedOutForTests(true)
        notifier.update([PersonWait(id: "offstage.approval.3", claudeSessionID: "aaaaaa-1", sessionTitle: "Wi-Fi check", kind: .loginApproval)],
                        isMenuShowing: false)
        notifier.click(id: "offstage.approval.3", rehearsal: true)
        let json = StatusJSON.string(from: NotificationWiring.status(of: notifier.snapshot()))
        #expect(json == #"{"answers":0,"authorization":"unavailable","authorization_requested":false,"began":1,"clicks":1,"# +
            #""last_click":{"id":"offstage.approval.3","person_span":false,"rehearsal":true,"response":"none","session":"aaaaaa-1"},"# +
            #""posted":0,"posting":"off_for_tests","waits":[{"actions":["Allow for This Session","Deny","Show in Menu"],"# +
            #""body":"Waiting for your approval to use a saved login","id":"offstage.approval.3","kind":"login_approval","# +
            #""session":"aaaaaa-1","state":"withheld_for_tests","title":"Wi-Fi check"}],"# +
            #""withdrawn":0,"withheld_for_tests":1}"#)
    }
}

/// What the shell was asked to decide: whether each answer was a rehearsal.
@MainActor
private final class Decisions {
    var rehearsals: [Bool] = []
}

/// `dev-notifications=<off|on|status>` and `dev-notification-click=<id>` (ofs-ml8.5), over a shell that was never started,
/// so it has no notification center and no status item: nothing is posted and nothing reaches the screen.
@Suite("Dev notification commands (ofs-ml8.5)")
struct DevNotificationCommandTests {
    @MainActor
    private static func commands(hooksAreEnabled: Bool, approvals: PersonApprovals? = nil) -> (AppHostCommands, HostShell) {
        let shell = HostShell(stateDirectory: StateDirectory(root: URL(fileURLWithPath: "/nonexistent-offstage-test")), version: "test")
        return (AppHostCommands(shell: shell, version: "test", hooksAreEnabled: { hooksAreEnabled }, approvals: approvals), shell)
    }

    /// Waits until `count` questions are pending (or 5 s pass).
    private static func pending(_ approvals: PersonApprovals, count: Int = 1) async -> [PendingApproval] {
        let clock = ContinuousClock()
        let deadline = clock.now + .seconds(5)
        while clock.now < deadline, approvals.pending().count < count { try? await Task.sleep(for: .milliseconds(5)) }
        return approvals.pending()
    }

    /// The shell's side of an answer, as a started shell decides it (`HostShell.answerFromNotification`): whether the
    /// question still waits and offers the answer. Never answers: the hook answers, when asked, through its own path.
    @MainActor
    private static func decideLikeTheShell(_ shell: HostShell, _ approvals: PersonApprovals, answers: Decisions) {
        shell.notifications.answerApproval = { id, choice, rehearsal in
            answers.rehearsals.append(rehearsal)
            let waits = approvals.pending().contains { $0.id == id && $0.request.choices.contains(ApprovalWiring.approvalChoice(choice)) }
            return NotificationAnswerOutcome(isPending: waits, answered: false, personSpan: waits)
        }
    }

    @MainActor
    private static func hold(_ shell: HostShell, _ question: PendingApproval, kind: PersonWait.Kind, number: Int) {
        var waits = shell.notifications.snapshot().waits.map(\.wait)
        waits.append(PersonWait(id: "offstage.approval.\(number)", claudeSessionID: question.request.session, sessionTitle: "Wi-Fi check",
                                kind: kind, itemTitle: question.request.itemTitle, site: question.request.site, approvalID: question.id))
        shell.notifications.update(waits, isMenuShowing: false)
    }

    @Test("an answer is rehearsed by default and answers nothing; with answer it answers the question through the dev approval path")
    func actionAnswers() async throws {
        let approvals = PersonApprovals()
        let (target, shell) = await Self.commands(hooksAreEnabled: true, approvals: approvals)
        let decisions = await Decisions()
        _ = await Self.ask(target, "dev-notifications=off")
        await Self.decideLikeTheShell(shell, approvals, answers: decisions)
        async let login = approvals.ask(ApprovalRequest(session: "aaaaaa-1", subject: "login:fixture/a", prompt: "Use?",
                                                        choices: [.allowForSession, .deny], itemTitle: "A", site: "localhost"))
        let question = try #require(await Self.pending(approvals).first)
        await Self.hold(shell, question, kind: .loginApproval, number: question.id)
        let id = "offstage.approval.\(question.id)"

        var answer = await Self.ask(target, "dev-notification-action=allow:rehearse:\(id)")
        var given = answer["answer"] as? [String: Any]
        #expect(answer["clicked"] as? Bool == true && given?["choice"] as? String == "allow_for_session" && given?["rehearsal"] as? Bool == true)
        #expect(given?["offered"] as? Bool == true && given?["answered"] as? Bool == false && given?["approval"] as? Int == question.id)
        #expect(given?["person_span"] as? Bool == true && given?["reason"] == nil && given?["session"] as? String == "aaaaaa-1")
        #expect(approvals.pending().count == 1, "a rehearsal answered the question")
        #expect(await shell.notifications.snapshot().lastAnswer?.answered == false, "status says a rehearsal answered")

        answer = await Self.ask(target, "dev-notification-action=allow-once:answer:\(id)")
        given = answer["answer"] as? [String: Any]
        #expect(given?["offered"] as? Bool == false && given?["answered"] as? Bool == false
                && given?["reason"] as? String == "the notification does not offer that answer", "a login offers no Allow Once")

        answer = await Self.ask(target, "dev-notification-action=allow:answer:\(id)")
        given = answer["answer"] as? [String: Any]
        #expect(given?["answered"] as? Bool == true && given?["reason"] == nil)
        #expect(await login == .allowed(.allowForSession))
        let last = await shell.notifications.snapshot().lastAnswer
        #expect(last?.answered == true && last?.rehearsal == true && last?.id == id, "status disagrees with the hook's reply")
        let status = await NotificationWiring.status(of: shell.notifications.snapshot())
        #expect(status.lastAnswer?.answered == true)
        #expect(await decisions.rehearsals == [true, true], "the hook asked the shell to answer for real, or asked it about an answer not offered")
        #expect(await shell.notifications.snapshot().answers == 3)
    }

    @Test("deny with answer denies; Show in Menu rehearses a click that says so; an ended wait or an unknown id answers nothing")
    func actionDenyAndShowInMenu() async throws {
        let approvals = PersonApprovals()
        let (target, shell) = await Self.commands(hooksAreEnabled: true, approvals: approvals)
        let decisions = await Decisions()
        _ = await Self.ask(target, "dev-notifications=off")
        await Self.decideLikeTheShell(shell, approvals, answers: decisions)
        async let asked = approvals.ask(ApprovalRequest(session: "aaaaaa-1", subject: "passkey-create:localhost", prompt: "Create?",
                                                        choices: [.allowOnce, .deny], site: "localhost"))
        let question = try #require(await Self.pending(approvals).first)
        await Self.hold(shell, question, kind: .passkeyCreation, number: question.id)
        let id = "offstage.approval.\(question.id)"

        var answer = await Self.ask(target, "dev-notification-action=show-in-menu:rehearse:\(id)")
        let click = answer["click"] as? [String: Any]
        #expect(answer["clicked"] as? Bool == true && click?["action"] as? String == "show_in_menu" && click?["rehearsal"] as? Bool == true)
        #expect(answer["answer"] == nil && approvals.pending().count == 1)

        answer = await Self.ask(target, "dev-notification-action=deny:answer:\(id)")
        #expect((answer["answer"] as? [String: Any])?["answered"] as? Bool == true)
        #expect(await asked == .denied)
        #expect(await shell.notifications.snapshot().lastAnswer?.answered == true)

        await MainActor.run { shell.notifications.update([], isMenuShowing: false) }
        answer = await Self.ask(target, "dev-notification-action=deny:answer:\(id)")
        #expect(answer["clicked"] as? Bool == false && answer["reason"] as? String == "no wait on the person has that notification id")
        answer = await Self.ask(target, "dev-notification-action=allow:rehearse:offstage.approval.99")
        #expect(answer["clicked"] as? Bool == false)
    }

    /// The listener's queue asks off the main thread, and the command waits for the main actor, as in the app.
    private static func ask(_ target: AppHostCommands, _ command: String) async -> [String: Any] {
        let answer = await Task.detached { target.answer(command: command) }.value ?? ""
        return (try? JSONSerialization.jsonObject(with: Data(answer.utf8))) as? [String: Any] ?? ["unparsed": answer]
    }

    @Test("off turns posting off for the run and says so; on turns it back; status changes nothing and has no changed")
    func offOnStatus() async {
        let (target, shell) = await Self.commands(hooksAreEnabled: true)
        var answer = await Self.ask(target, "dev-notifications=status")
        #expect(answer["posting"] as? String == "unavailable" && answer["changed"] == nil)
        answer = await Self.ask(target, "dev-notifications=off")
        #expect(answer["posting"] as? String == "off_for_tests" && answer["changed"] as? Bool == true)
        #expect(answer["authorization_requested"] as? Bool == false)
        answer = await Self.ask(target, "dev-notifications=off")
        #expect(answer["changed"] as? Bool == false)
        #expect(await shell.notifications.snapshot().posting == .offForTests)
        answer = await Self.ask(target, "dev-notifications=on")
        #expect(answer["posting"] as? String == "unavailable" && answer["changed"] as? Bool == true, "a shell with no center posts nothing")
        #expect(await shell.notifications.snapshot().posting == .unavailable)
    }

    @Test("a click names a wait the app holds now, withheld or not; another id is not clicked")
    func click() async {
        let (target, shell) = await Self.commands(hooksAreEnabled: true)
        _ = await Self.ask(target, "dev-notifications=off")
        await MainActor.run {
            shell.notifications.update([PersonWait(id: "offstage.approval.1", claudeSessionID: "aaaaaa-1", sessionTitle: "Wi-Fi check",
                                                   kind: .loginApproval)], isMenuShowing: false)
        }
        var answer = await Self.ask(target, "dev-notification-click=offstage.approval.9")
        #expect(answer["clicked"] as? Bool == false && answer["reason"] as? String == "no wait on the person has that notification id")
        answer = await Self.ask(target, "dev-notification-click=offstage.approval.1")
        let click = answer["click"] as? [String: Any]
        #expect(answer["clicked"] as? Bool == true && click?["session"] as? String == "aaaaaa-1" && click?["rehearsal"] as? Bool == true)
        #expect(await shell.notifications.snapshot().clicks == 1)
    }

    @Test("a malformed argument and a release build are refused, changing nothing")
    func refused() async {
        let (target, shell) = await Self.commands(hooksAreEnabled: true)
        for argument in ["", "OFF", "yes", "off "] {
            #expect(await Self.ask(target, "dev-notifications=\(argument)")["error"] as? String == "dev-notifications takes off, on or status")
        }
        #expect(await Self.ask(target, "dev-notification-click=")["error"] as? String == "dev-notification-click needs a notification id")
        for argument in ["", "allow", "allow:rehearse", "allow:rehearse:", "yes:rehearse:offstage.approval.1", "allow:now:offstage.approval.1",
                         "show-in-menu:answer:offstage.approval.1", "ALLOW:rehearse:offstage.approval.1", "allow_once:answer:offstage.approval.1"] {
            #expect(await Self.ask(target, "dev-notification-action=\(argument)")["error"] as? String
                == "dev-notification-action needs <show-in-menu|allow|allow-once|deny>:<rehearse|answer>:<notification id>", "\(argument)")
        }
        let (release, releaseShell) = await Self.commands(hooksAreEnabled: false)
        for command in ["dev-notifications=off", "dev-notifications=status", "dev-notification-click=offstage.approval.1",
                        "dev-notification-action=allow:answer:offstage.approval.1"] {
            #expect(await Self.ask(release, command)["error"] as? String == "dev hooks are disabled in this build")
        }
        #expect(await shell.notifications.snapshot().posting == .unavailable)
        #expect(await releaseShell.notifications.snapshot().posting == .unavailable)
    }
}

/// The real notification center is made in one place, the app's launch, and the opt-out is changed by the dev hook alone:
/// no test and no other product path can reach the system's center, and nothing else turns posting off.
@Suite("Notification center boundaries (ofs-ml8.5)")
struct NotificationBoundaryTests {
    private static let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()

    private static func lines(under folder: String) throws -> [(file: String, line: String)] {
        let enumerator = FileManager.default.enumerator(at: root.appending(path: folder), includingPropertiesForKeys: nil)
        let files = (enumerator?.allObjects as? [URL] ?? []).filter { $0.pathExtension == "swift" }
        return try files.flatMap { file in
            try String(contentsOf: file, encoding: .utf8).split(separator: "\n").map { (file.lastPathComponent, String($0)) }
        }
    }

    @Test("only SystemNotificationCenter touches UNUserNotificationCenter, and only the app's launch makes one")
    func oneCenter() throws {
        let sources = try Self.lines(under: "Sources")
        #expect(sources.count > 1000)
        let centers = sources.filter { $0.line.contains("UNUserNotificationCenter.current(") }
        #expect(Set(centers.map(\.file)) == ["SystemNotificationCenter.swift"], "\(centers)")
        let makers = sources.filter { $0.line.contains("SystemNotificationCenter.makeIfUsable(") }
        #expect(makers.map(\.file) == ["AppController.swift"], "\(makers)")
        let attaches = sources.filter { $0.line.contains(".startNotifications(") }
        #expect(attaches.map(\.file) == ["AppController.swift"], "\(attaches)")
        let tests = try Self.lines(under: "Tests")
        let fromTests = tests.filter { $0.line.contains("UNUserNotificationCenter.current(") || $0.line.contains("makeIfUsable(")
            || $0.line.contains("startNotifications(") }
        #expect(fromTests.allSatisfy { $0.file == "NotificationWiringTests.swift" }, "a test reaches the real center: \(fromTests)")
    }

    @Test("the click handler is set before the center's delegate is installed: the center calls it on a queue of its own")
    func clickHandlerBeforeDelegate() throws {
        let lines = try Self.lines(under: "Sources").filter { $0.file == "SystemNotificationCenter.swift" }.map(\.line)
        let handler = lines.firstIndex { $0.contains("delegate.responded = ") }
        let categories = lines.firstIndex { $0.contains("center.setNotificationCategories(") }
        let installed = lines.firstIndex { $0.contains("center.delegate = delegate") }
        #expect(handler != nil && installed != nil, "\(String(describing: handler)) \(String(describing: installed))")
        if let handler, let installed { #expect(handler < installed, "the delegate is installed before its click handler is set") }
        // The Options' actions are registered before any response can come (ofs-ab4).
        if let categories, let installed { #expect(categories < installed) } else { Issue.record("no categories are registered") }
    }

    @Test("the opt-out is changed by the dev hook only")
    func optOutCaller() throws {
        let callers = try Self.lines(under: "Sources").filter { $0.line.contains("setOptedOutForTests(") }
        #expect(callers.count == 2, "\(callers)")
        #expect(callers.contains { $0.file == "PersonNotifications.swift" && $0.line.contains("public func setOptedOutForTests(") })
        #expect(callers.contains { $0.file == "AppHostCommands.swift" })
    }
}
