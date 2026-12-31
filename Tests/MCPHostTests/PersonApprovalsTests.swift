import Foundation
import Synchronization
import Testing
@testable import MCPHost
@testable import MCPTools

/// The person approvals (ofs-ml8.8): a request waits for the person's answer, the time limit, a pause, the session's end or
/// the call's cancellation; Allow for This Session is remembered for that session and subject only; requests for one
/// subject in one session are one question; and the waiting call counts as waiting for the human.
@Suite("person approvals")
struct PersonApprovalsTests {
    private static let login = ApprovalRequest(session: "claude-a", subject: "login:fixture/a", prompt: "Use the login \u{201C}A\u{201D} on https://a.test?",
                                               detail: "An agent wants to sign in with it. It never sees the password.")

    private static func request(session: String = "claude-a", subject: String = "login:fixture/a",
                                choices: [ApprovalChoice] = [.allowForSession, .deny]) -> ApprovalRequest {
        ApprovalRequest(session: session, subject: subject, prompt: "Use the login?", choices: choices)
    }

    /// Waits until `count` requests are pending (or 5 s pass).
    private static func pending(_ approvals: PersonApprovals, count: Int = 1) async -> [PendingApproval] {
        let clock = ContinuousClock()
        let deadline = clock.now + .seconds(5)
        while clock.now < deadline {
            let pending = approvals.pending()
            if pending.count >= count { return pending }
            try? await Task.sleep(for: .milliseconds(5))
        }
        return approvals.pending()
    }

    /// Counts changes and keeps the log lines.
    final class Recorder: Sendable {
        private let state = Mutex((changes: 0, lines: [String]()))
        var changes: Int { state.withLock { $0.changes } }
        var lines: [String] { state.withLock { $0.lines } }
        func changed() { state.withLock { $0.changes += 1 } }
        func log(_ line: String) { state.withLock { $0.lines.append(line) } }
    }

    @Test("Allow for This Session lets the call go on and is remembered: the session's next request does not ask")
    func allowForSession() async throws {
        let approvals = PersonApprovals()
        async let outcome = approvals.ask(Self.login)
        let pending = await Self.pending(approvals)
        #expect(pending.count == 1)
        #expect(pending.first?.request == Self.login)
        #expect(!approvals.isAllowed("login:fixture/a", in: "claude-a"))
        #expect(approvals.answer(try #require(pending.first).id, with: .allowForSession))
        #expect(await outcome == .allowed(.allowForSession))
        #expect(approvals.pending().isEmpty)
        #expect(approvals.isAllowed("login:fixture/a", in: "claude-a"))
        #expect(approvals.allowedCount(in: "claude-a") == 1)
        #expect(await approvals.ask(Self.login) == .allowed(nil), "the next request is answered by the remembered allow")
        #expect(approvals.pending().isEmpty, "and asks nobody")
    }

    @Test("Deny fails the call and is not remembered: the next request asks again")
    func deny() async throws {
        let approvals = PersonApprovals()
        async let first = approvals.ask(Self.request())
        let id = try #require(await Self.pending(approvals).first).id
        #expect(approvals.answer(id, with: .deny))
        #expect(await first == .denied)
        #expect(!approvals.isAllowed("login:fixture/a", in: "claude-a"))
        async let second = approvals.ask(Self.request())
        let again = try #require(await Self.pending(approvals).first)
        #expect(again.id != id, "a new question")
        approvals.answer(again.id, with: .deny)
        #expect(await second == .denied)
    }

    @Test("Allow Once lets this call go on and is not remembered; an answer a request does not offer changes nothing")
    func allowOnce() async throws {
        let approvals = PersonApprovals()
        async let offered = approvals.ask(Self.request(choices: [.allowOnce, .deny]))
        let id = try #require(await Self.pending(approvals).first).id
        #expect(!approvals.answer(id, with: .allowForSession), "not offered")
        #expect(approvals.pending().count == 1)
        #expect(approvals.answer(id, with: .allowOnce))
        #expect(await offered == .allowed(.allowOnce))
        #expect(!approvals.isAllowed("login:fixture/a", in: "claude-a"))
        #expect(!approvals.answer(id, with: .deny), "already answered")
        #expect(!approvals.answer(9_999, with: .deny), "no such request")
    }

    @Test("two calls of one session for one subject are one question, and its answer goes to both")
    func joined() async throws {
        let approvals = PersonApprovals()
        async let first = approvals.ask(Self.request())
        _ = await Self.pending(approvals)
        async let second = approvals.ask(Self.request())
        try await Task.sleep(for: .milliseconds(50))
        let pending = approvals.pending()
        #expect(pending.count == 1)
        approvals.answer(try #require(pending.first).id, with: .allowForSession)
        #expect(await first == .allowed(.allowForSession))
        #expect(await second == .allowed(.allowForSession))
    }

    @Test("an allow covers its own session and subject only: another session, or another login, asks")
    func perSessionAndSubject() async throws {
        let approvals = PersonApprovals()
        async let mine = approvals.ask(Self.request())
        approvals.answer(try #require(await Self.pending(approvals).first).id, with: .allowForSession)
        #expect(await mine == .allowed(.allowForSession))

        async let other = approvals.ask(Self.request(session: "claude-b"))
        async let another = approvals.ask(Self.request(subject: "login:fixture/b"))
        let pending = await Self.pending(approvals, count: 2)
        #expect(Set(pending.map(\.request.session)) == ["claude-a", "claude-b"])
        #expect(Set(pending.map(\.request.subject)) == ["login:fixture/a", "login:fixture/b"])
        for request in pending { approvals.answer(request.id, with: .deny) }
        #expect(await other == .denied)
        #expect(await another == .denied)
        #expect(approvals.pending(in: "claude-b").isEmpty)
    }

    @Test("at the time limit the waiting calls give up with timedOut and the question leaves the menu")
    func timeLimit() async throws {
        let recorder = Recorder()
        let approvals = PersonApprovals(timeLimit: .milliseconds(150), log: { recorder.log($0) })
        let clock = ContinuousClock()
        let started = clock.now
        let outcome = await approvals.ask(Self.request())
        #expect(outcome == .timedOut(.milliseconds(150)))
        #expect(clock.now - started >= .milliseconds(140))
        #expect(approvals.pending().isEmpty)
        #expect(recorder.lines.contains { $0.hasPrefix("approval: nobody answered within") })
    }

    @Test("a request's dates come from the clock it was given: asked now, the deadline the time limit later")
    func dates() async throws {
        let asked = Date(timeIntervalSince1970: 1_800_000_000)
        let approvals = PersonApprovals(timeLimit: .seconds(120), now: { asked })
        async let outcome = approvals.ask(Self.request())
        let pending = try #require(await Self.pending(approvals).first)
        #expect(pending.askedAt == asked)
        #expect(pending.deadline == asked.addingTimeInterval(120))
        approvals.answer(pending.id, with: .deny)
        _ = await outcome
    }

    @Test("a pause ends every question waiting with paused, remembering nothing; a request while paused does not ask")
    func pause() async throws {
        let paused = Mutex(false)
        let approvals = PersonApprovals(isPaused: { paused.withLock { $0 } })
        async let first = approvals.ask(Self.request())
        async let second = approvals.ask(Self.request(session: "claude-b"))
        _ = await Self.pending(approvals, count: 2)
        paused.withLock { $0 = true }
        approvals.pauseBegan()
        #expect(await first == .paused)
        #expect(await second == .paused)
        #expect(approvals.pending().isEmpty)
        #expect(!approvals.isAllowed("login:fixture/a", in: "claude-a"))
        #expect(await approvals.ask(Self.request()) == .paused)
        #expect(approvals.pending().isEmpty)
    }

    @Test("a pause that begins while a request is on its way (after its first check, before it is shown) ends it with paused, not a question nobody sees")
    func pauseOnTheWay() async {
        let reads = Mutex(0)
        // The first read (the ask's own check) says not paused; every later one (the registration's) says paused.
        let approvals = PersonApprovals(isPaused: { reads.withLock { $0 += 1; return $0 > 1 } })
        #expect(await approvals.ask(Self.request()) == .paused)
        #expect(approvals.pending().isEmpty)
    }

    @Test("a session that ends fails its waiting calls with sessionEnded and forgets its allows; other sessions keep theirs")
    func sessionEnd() async throws {
        let approvals = PersonApprovals()
        for session in ["claude-a", "claude-b"] {
            async let outcome = approvals.ask(Self.request(session: session))
            approvals.answer(try #require(await Self.pending(approvals).first).id, with: .allowForSession)
            #expect(await outcome == .allowed(.allowForSession))
        }
        async let waiting = approvals.ask(Self.request(subject: "login:fixture/b"))
        _ = await Self.pending(approvals)
        approvals.endSession("claude-a")
        #expect(await waiting == .sessionEnded)
        #expect(!approvals.isAllowed("login:fixture/a", in: "claude-a"))
        #expect(approvals.isAllowed("login:fixture/a", in: "claude-b"))
        #expect(approvals.pending().isEmpty)
    }

    @Test("a canceled call stops waiting; the question leaves the menu once no call waits on it")
    func cancellation() async throws {
        let approvals = PersonApprovals()
        let first = Task { await approvals.ask(Self.request()) }
        _ = await Self.pending(approvals)
        let second = Task { await approvals.ask(Self.request()) }
        try await Task.sleep(for: .milliseconds(50))
        first.cancel()
        #expect(await first.value == .canceled)
        #expect(approvals.pending().count == 1, "the other call still waits")
        second.cancel()
        #expect(await second.value == .canceled)
        #expect(approvals.pending().isEmpty)
        let early = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return await approvals.ask(Self.request())
        }
        #expect(await early.value == .canceled)
        #expect(approvals.pending().isEmpty)
    }

    @Test("every change of the questions is told: asked, answered, timed out, paused, ended; the log names no session or login")
    func changesAndLog() async throws {
        let recorder = Recorder()
        let approvals = PersonApprovals(timeLimit: .milliseconds(100), log: { recorder.log($0) })
        approvals.setChangeHandler { recorder.changed() }
        async let answered = approvals.ask(Self.login)
        approvals.answer(try #require(await Self.pending(approvals).first).id, with: .deny)
        _ = await answered
        #expect(recorder.changes == 2)
        _ = await approvals.ask(Self.request(subject: "login:fixture/b"))
        #expect(recorder.changes == 4, "asked and timed out")
        async let paused = approvals.ask(Self.request(subject: "login:fixture/c"))
        _ = await Self.pending(approvals)
        approvals.pauseBegan()
        _ = await paused
        async let ended = approvals.ask(Self.request(subject: "login:fixture/d"))
        _ = await Self.pending(approvals)
        approvals.endSession("claude-a")
        _ = await ended
        #expect(recorder.changes == 8)
        approvals.pauseBegan()
        approvals.endSession("claude-z")
        #expect(recorder.changes == 8, "nothing pending, nothing changed")
        #expect(recorder.lines.contains("approval: asked the person (login)"))
        #expect(recorder.lines.contains("approval: answered deny from the status menu"))
        for line in recorder.lines {
            #expect(!line.contains("claude-a") && !line.contains("fixture/") && !line.contains("a.test"), "\(line)")
        }
    }

    @Test("the waiting call is marked as waiting for the person (HumanWait) for exactly as long as it waits")
    func humanWaitMark() async throws {
        let marks = Mutex([Bool]())
        let approvals = PersonApprovals()
        async let outcome = HumanWait.$mark.withValue({ waiting in marks.withLock { $0.append(waiting) } }) {
            await approvals.ask(Self.request())
        }
        let id = try #require(await Self.pending(approvals).first).id
        #expect(marks.withLock { $0 } == [true])
        approvals.answer(id, with: .allowForSession)
        #expect(await outcome == .allowed(.allowForSession))
        #expect(marks.withLock { $0 } == [true, false])
        _ = await HumanWait.$mark.withValue({ waiting in marks.withLock { $0.append(waiting) } }) {
            await approvals.ask(Self.request())
        }
        #expect(marks.withLock { $0 } == [true, false], "an allow remembered asks nobody, so nothing is marked")
    }

    @Test("a call's activity counts it as waiting for the human while its approval waits, and as working again after")
    func activityPhase() async throws {
        let activity = ToolCallActivity(begin: { _ in NSObject() }, end: { _ in })
        let approvals = PersonApprovals()
        async let reply: ApprovalOutcome = activity.hold(for: "sign_in call", session: "claude-a") { call in
            await HumanWait.$mark.withValue({ call.setWaitingForHuman($0) }) { await approvals.ask(Self.request()) }
        }
        let id = try #require(await Self.pending(approvals).first).id
        #expect(activity.callsBySession()["claude-a"] == ToolCallActivity.SessionCalls(working: 0, waitingForHuman: 1))
        #expect(activity.heldKind == .waitingForHuman, "the Mac may idle-sleep while the call waits for the person")
        approvals.answer(id, with: .deny)
        #expect(await reply == .denied)
        #expect(activity.callsBySession()["claude-a"] == nil)
    }

    @Test("the menu's text for a title from elsewhere is one plain line, cut with an ellipsis")
    func shownText() {
        #expect(ApprovalText.shown("  Git\nHub\t(work)  ", limit: 60) == "Git Hub (work)")
        #expect(ApprovalText.shown("evil\u{202E}txt.exe\u{200B}", limit: 60) == "eviltxt.exe")
        #expect(ApprovalText.shown("\u{0007}\u{200D}", limit: 60) == "(untitled)")
        #expect(ApprovalText.shown(String(repeating: "a", count: 80), limit: 10) == String(repeating: "a", count: 9) + "\u{2026}")
    }
}
