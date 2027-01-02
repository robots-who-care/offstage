import Foundation
import HostShell
import MCPHost
import MCPTools
import RelayWire
import Synchronization
import Testing

@testable import Offstage

/// A private state folder for one test, under the temporary directory: never the person's own.
private func approvalScratchState() throws -> StateDirectory {
    let base = FileManager.default.temporaryDirectory.appending(path: "offstage-approval-wiring-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
    let state = StateDirectory(root: base.appending(path: "Offstage", directoryHint: .isDirectory))
    try state.prepare()
    return state
}

/// Waits until `approvals` has `count` pending requests (or 5 s pass).
private func pending(_ approvals: PersonApprovals, count: Int = 1) async -> [PendingApproval] {
    let clock = ContinuousClock()
    let deadline = clock.now + .seconds(5)
    while clock.now < deadline, approvals.pending().count < count { try? await Task.sleep(for: .milliseconds(5)) }
    return approvals.pending()
}

private func request(_ session: String, subject: String = "login:fixture/a") -> ApprovalRequest {
    ApprovalRequest(session: session, subject: subject, prompt: "Use the login \u{201C}A\u{201D} on https://a.test?",
                    detail: "An agent wants to sign in with it. It never sees the password.")
}

/// The app's side of the person approvals (ofs-ml8.8): rows for the menu, answers back, the icon's needs-you count, the
/// pause ending the questions, `status --json` and the dev hook. Nothing is shown.
@Suite("Approval wiring")
struct ApprovalWiringTests {
    @Test("a pending approval becomes its session's menu row text, and an answer from the menu maps back to the same choice")
    func rows() async throws {
        let approvals = PersonApprovals()
        async let first = approvals.ask(request("claude-a"))
        async let second = approvals.ask(request("claude-b"))
        let asked = await pending(approvals, count: 2)
        let rows = ApprovalWiring.rowsBySession(asked)
        let row = try #require(rows["claude-a"]?.first)
        #expect(row.prompt == "Use the login \u{201C}A\u{201D} on https://a.test?")
        #expect(row.detail == "An agent wants to sign in with it. It never sees the password.")
        #expect(row.choices == [.allowForSession, .deny])
        #expect(row.deadline != nil && row.deadline == asked.first { $0.id == row.id }?.deadline, "the card's answer-by (ofs-l9d)")
        #expect(row.frameLine == nil)
        #expect(rows["claude-b"]?.count == 1)
        for choice in ApprovalChoice.allCases {
            #expect(ApprovalWiring.approvalChoice(ApprovalWiring.menuChoice(choice)) == choice)
        }
        #expect(approvals.answer(row.id, with: ApprovalWiring.approvalChoice(.allowForSession)))
        #expect(await first == .allowed(.allowForSession))
        approvals.answer(try #require(rows["claude-b"]?.first).id, with: .deny)
        #expect(await second == .denied)
        let shown = SessionMenuRow(SessionMenuFacts(
            HostSessionSummary(claudeSessionID: "claude-a", projectFolder: "shop", profile: "work"), approvals: [row]))
        #expect(shown.badge == .needsYou)
        // The titles as the person sees them, and the same answers as ids a script compares in any language.
        #expect(ApprovalWiring.status(of: shown.approvals) == [MenuApprovalStatus(
            prompt: row.prompt, detail: row.detail, choices: ["Allow for This Session", "Deny"], choiceIDs: ["allow_for_session", "deny"])])
        let every = SessionApprovalRow(id: 1, prompt: "p", choices: [.allowOnce, .allowForSession, .deny])
        #expect(ApprovalWiring.status(of: [every])?.first?.choiceIDs == ApprovalChoice.allCases.map(\.rawValue))
        #expect(ApprovalWiring.status(of: []) == nil)
    }

    @Test("the icon counts each attached session that needs the person once: a waiting call or a question; a detached session's question does not count")
    func needsYouCount() async throws {
        let approvals = PersonApprovals()
        async let a = approvals.ask(request("claude-a"))
        async let b = approvals.ask(request("claude-b"))
        async let c = approvals.ask(request("claude-c"))
        let asked = await pending(approvals, count: 3)
        let activity = HostActivity(sessionCount: 4, callsInFlight: 3, deadHelperPIDs: [], sessions: [
            HostSessionSummary(claudeSessionID: "claude-a", projectFolder: "a", profile: "p", callsWaitingForHuman: 1),
            HostSessionSummary(claudeSessionID: "claude-b", projectFolder: "b", profile: "p"),
            HostSessionSummary(claudeSessionID: "claude-c", projectFolder: "c", profile: "p", isDetached: true),
            HostSessionSummary(claudeSessionID: "claude-d", projectFolder: "d", profile: "p", callsWaitingForHuman: 1),
        ])
        #expect(ApprovalWiring.sessionsNeedingYou(activity, pending: asked) == 3, "a (both), b (question), d (waiting call)")
        #expect(ApprovalWiring.sessionsNeedingYou(activity, pending: []) == 2)
        approvals.pauseBegan()
        _ = await (a, b, c)
    }

    @Test("a pause, from any origin, ends every question waiting with paused")
    func pauseEndsQuestions() async throws {
        let state = try approvalScratchState()
        let pause = AppPause(settings: SettingsStore(stateDirectory: state), log: { _, _ in })
        let approvals = PersonApprovals(isPaused: { pause.pause.isPaused })
        pause.whenPaused { approvals.pauseBegan() }
        async let waiting = approvals.ask(request("claude-a"))
        _ = await pending(approvals)
        pause.setPaused(true, from: .link)
        #expect(await waiting == .paused)
        #expect(approvals.pending().isEmpty)
        #expect(await approvals.ask(request("claude-a")) == .paused, "nothing is asked while paused")
        pause.setPaused(false, from: .menu)
        async let after = approvals.ask(request("claude-a"))
        let asked = try #require(await pending(approvals).first)
        approvals.answer(asked.id, with: .deny)
        #expect(await after == .denied)
    }
}

/// `dev-approval=<list|allow|allow-once|deny>:<session>` (ofs-ml8.8, ofs-0y0.19): what the credentials suite answers a
/// first fill and a passkey's questions with.
@MainActor
@Suite("Dev approval command")
struct DevApprovalCommandTests {
    private static func commands(hooksAreEnabled: Bool, approvals: PersonApprovals?) -> AppHostCommands {
        AppHostCommands(
            shell: HostShell(stateDirectory: StateDirectory(root: URL(fileURLWithPath: "/nonexistent-offstage-test")), version: "test"),
            version: "test", hooksAreEnabled: { hooksAreEnabled }, approvals: approvals)
    }

    @Test("list shows the session's questions; allow answers the oldest as Allow for This Session; deny as Deny; none pending answers false")
    func answers() async throws {
        let approvals = PersonApprovals()
        let target = Self.commands(hooksAreEnabled: true, approvals: approvals)
        #expect(target.answer(command: "dev-approval=list:claude-a") == #"{"allowed":0,"pending":[]}"#)
        #expect(target.answer(command: "dev-approval=allow:claude-a") == #"{"allowed":0,"answered":false,"pending":[]}"#)
        async let first = approvals.ask(request("claude-a"))
        async let other = approvals.ask(request("claude-b"))
        let asked = await pending(approvals, count: 2)
        let id = try #require(asked.first { $0.request.session == "claude-a" }).id
        let listed = try #require(target.answer(command: "dev-approval=list:claude-a"))
        #expect(listed == #"{"allowed":0,"pending":[{"choices":["allow_for_session","deny"],"detail":"An agent wants to sign in with it. It never sees the password.","id":\#(id),"prompt":"Use the login \#u{201C}A\#u{201D} on https://a.test?"}]}"#)
        #expect(target.answer(command: "dev-approval=allow:claude-a") == #"{"allowed":1,"answered":true,"choice":"allow_for_session","pending":[]}"#)
        #expect(await first == .allowed(.allowForSession))
        #expect(target.answer(command: "dev-approval=deny:claude-b") == #"{"allowed":0,"answered":true,"choice":"deny","pending":[]}"#)
        #expect(await other == .denied)
    }

    @Test("allow-once answers as Allow Once when the question offers it; a question without it is left waiting")
    func allowOnce() async throws {
        let approvals = PersonApprovals()
        let target = Self.commands(hooksAreEnabled: true, approvals: approvals)
        async let offered = approvals.ask(ApprovalRequest(session: "claude-a", subject: "passkey-create:localhost", prompt: "Create?",
                                                          choices: [.allowOnce, .deny]))
        _ = await pending(approvals)
        #expect(target.answer(command: "dev-approval=allow:claude-a") == #"{"allowed":0,"answered":false,"pending":[{"choices":["allow_once","deny"],"id":1,"prompt":"Create?"}]}"#,
                "Allow for This Session is not offered")
        #expect(target.answer(command: "dev-approval=allow-once:claude-a") == #"{"allowed":0,"answered":true,"choice":"allow_once","pending":[]}"#)
        #expect(await offered == .allowed(.allowOnce))
        async let login = approvals.ask(request("claude-a"))
        _ = await pending(approvals)
        #expect(target.answer(command: "dev-approval=allow-once:claude-a")?.contains(#""answered":false"#) == true, "a login offers no Allow Once")
        approvals.pauseBegan()
        #expect(await login == .paused)
    }

    @Test("a malformed argument, a release build and an app without approvals are refused, changing nothing")
    func refused() async throws {
        let approvals = PersonApprovals()
        async let waiting = approvals.ask(request("claude-a"))
        _ = await pending(approvals)
        let target = Self.commands(hooksAreEnabled: true, approvals: approvals)
        for argument in ["", "allow", "allow:", "yes:claude-a", "ALLOW:claude-a", "allow_once:claude-a"] {
            #expect(target.answer(command: "dev-approval=\(argument)") == #"{"error":"dev-approval needs <list|allow|allow-once|deny>:<claude session id>"}"#, "\(argument)")
        }
        #expect(Self.commands(hooksAreEnabled: false, approvals: approvals).answer(command: "dev-approval=allow:claude-a")
            == #"{"error":"dev hooks are disabled in this build"}"#)
        #expect(Self.commands(hooksAreEnabled: true, approvals: nil).answer(command: "dev-approval=allow:claude-a")
            == #"{"error":"this app has no approvals"}"#)
        #expect(approvals.pending().count == 1)
        approvals.pauseBegan()
        #expect(await waiting == .paused)
    }
}
