import Credentials
import Foundation
import Synchronization
import Testing
@testable import MCPHost
@testable import MCPTools

/// The person's approval of agent-owned passkeys (ofs-0y0.19) through the app's `PersonApprovals`: creating always asks
/// (Allow Once, Deny), signing in asks once per site per Claude session unless allowed for the session, and the question
/// names the site and the action, never an account, a credential ID or a key. Every other outcome refuses.
@Suite("passkey approval")
struct PasskeyApprovalTests {
    static let origin = CredentialOrigin(scheme: "https", host: "login.example.com", port: nil)!
    static let account = PasskeyAccount(userHandle: Data([9, 8, 7]), name: "agent@example.com", displayName: "Agent Smith")
    static let record = PasskeyRecord(credentialID: Data(repeating: 0xAB, count: 32), relyingPartyID: "example.com", account: account,
                                      publicKey: Data([4] + Array(repeating: 1, count: 64)), signCount: 3, created: .distantPast, lastUsed: .distantPast)

    static func create(_ rpID: String = "example.com", caller: PasskeyCaller = PasskeyCaller(origin: origin)) -> PasskeyApprovalRequest {
        PasskeyApprovalRequest(action: .create(account), relyingPartyID: rpID, caller: caller)
    }

    static func signIn(_ rpID: String = "example.com", caller: PasskeyCaller = PasskeyCaller(origin: origin)) -> PasskeyApprovalRequest {
        PasskeyApprovalRequest(action: .signIn(record), relyingPartyID: rpID, caller: caller)
    }

    static func approval(_ approvals: PersonApprovals, session: String? = "claude-a", isPaused: @escaping @Sendable () -> Bool = { false },
                         log: @escaping @Sendable (String) -> Void = { _ in }) -> PasskeyPersonApproval {
        PasskeyPersonApproval(approver: approvals, session: { session }, isPaused: isPaused, log: log)
    }

    /// Waits until a request is pending (or 5 s pass).
    static func pending(_ approvals: PersonApprovals) async -> PendingApproval? {
        let clock = ContinuousClock()
        let deadline = clock.now + .seconds(5)
        while clock.now < deadline {
            if let first = approvals.pending().first { return first }
            try? await Task.sleep(for: .milliseconds(5))
        }
        return approvals.pending().first
    }

    @Test("creating asks with Allow Once and Deny, names the site and the action, and is never remembered")
    func createAsksEveryTime() async throws {
        let approvals = PersonApprovals()
        let approval = Self.approval(approvals)
        async let first = approval.approve(Self.create())
        let question = try #require(await Self.pending(approvals))
        #expect(question.request.session == "claude-a")
        #expect(question.request.subject == "passkey-create:example.com")
        #expect(question.request.prompt == "Create a passkey for example.com?")
        #expect(question.request.detail == "A page asks Offstage to make the agent a passkey for this site. It stays on this Mac; the agent never sees its key.")
        #expect(question.request.choices == [.allowOnce, .deny])
        #expect(question.request.site == "example.com" && question.request.itemTitle == nil, "its notification names the site alone (ofs-ab4)")
        #expect(!approvals.answer(question.id, with: .allowForSession), "not offered")
        #expect(approvals.answer(question.id, with: .allowOnce))
        #expect(await first)

        async let second = approval.approve(Self.create())
        let again = try #require(await Self.pending(approvals))
        #expect(again.id != question.id, "asked again")
        approvals.answer(again.id, with: .deny)
        #expect(await second == false)
        #expect(approvals.allowedCount(in: "claude-a") == 0)
    }

    @Test("signing in offers Allow Once, Allow for This Session and Deny; Allow Once asks again next time")
    func signInAllowOnce() async throws {
        let approvals = PersonApprovals()
        let approval = Self.approval(approvals)
        async let first = approval.approve(Self.signIn())
        let question = try #require(await Self.pending(approvals))
        #expect(question.request.subject == "passkey-sign-in:example.com")
        #expect(question.request.prompt == "Sign in to example.com with the agent's passkey?")
        #expect(question.request.detail == "A page asks to use the agent's passkey for this site. The agent never sees its key.")
        #expect(question.request.choices == [.allowOnce, .allowForSession, .deny])
        #expect(question.request.site == "example.com" && question.request.itemTitle == nil)
        approvals.answer(question.id, with: .allowOnce)
        #expect(await first)
        async let second = approval.approve(Self.signIn())
        let again = try #require(await Self.pending(approvals))
        approvals.answer(again.id, with: .allowOnce)
        #expect(await second)
    }

    @Test("Allow for This Session covers later sign-ins to that site in that session only, never creation or another site")
    func allowForSessionReused() async throws {
        let approvals = PersonApprovals()
        let approval = Self.approval(approvals)
        async let first = approval.approve(Self.signIn())
        approvals.answer(try #require(await Self.pending(approvals)).id, with: .allowForSession)
        #expect(await first)
        #expect(await approval.approve(Self.signIn()), "no question the second time")
        #expect(approvals.pending().isEmpty)

        async let otherSite = approval.approve(Self.signIn("other.com"))
        let site = try #require(await Self.pending(approvals))
        #expect(site.request.subject == "passkey-sign-in:other.com")
        approvals.answer(site.id, with: .deny)
        #expect(await otherSite == false)

        async let creation = approval.approve(Self.create())
        let created = try #require(await Self.pending(approvals))
        #expect(created.request.subject == "passkey-create:example.com", "creating still asks")
        approvals.answer(created.id, with: .deny)
        #expect(await creation == false)

        async let otherSession = Self.approval(approvals, session: "claude-b").approve(Self.signIn())
        let session = try #require(await Self.pending(approvals))
        #expect(session.request.session == "claude-b", "another session asks")
        approvals.answer(session.id, with: .deny)
        #expect(await otherSession == false)

        approvals.endSession("claude-a")
        async let afterEnd = approval.approve(Self.signIn())
        let asked = try #require(await Self.pending(approvals))
        #expect(asked.request.session == "claude-a", "the session's end forgot its allow")
        approvals.answer(asked.id, with: .deny)
        #expect(await afterEnd == false)
    }

    @Test("a denial, the time limit, a pause and the session's end all refuse")
    func refusals() async throws {
        let quick = PersonApprovals(timeLimit: .milliseconds(100))
        #expect(await Self.approval(quick).approve(Self.signIn()) == false, "nobody answered")
        #expect(quick.pending().isEmpty)

        let paused = PersonApprovals(isPaused: { true })
        #expect(await Self.approval(paused).approve(Self.create()) == false)
        #expect(paused.pending().isEmpty, "a paused app asks nobody")

        let approvals = PersonApprovals()
        async let pausedWhileWaiting = Self.approval(approvals).approve(Self.signIn())
        _ = await Self.pending(approvals)
        approvals.pauseBegan()
        #expect(await pausedWhileWaiting == false)

        async let ended = Self.approval(approvals).approve(Self.signIn())
        _ = await Self.pending(approvals)
        approvals.endSession("claude-a")
        #expect(await ended == false)
    }

    @Test("a pause refuses a sign-in that Allow for This Session covers, and a creation, without asking; after it the allow holds")
    func pauseOverridesAllowForSession() async throws {
        let paused = Mutex(false)
        let approvals = PersonApprovals(isPaused: { paused.withLock { $0 } })
        let lines = Mutex<[String]>([])
        let approval = Self.approval(approvals, isPaused: { paused.withLock { $0 } }, log: { line in lines.withLock { $0.append(line) } })
        async let first = approval.approve(Self.signIn())
        approvals.answer(try #require(await Self.pending(approvals)).id, with: .allowForSession)
        #expect(await first)
        #expect(approvals.isAllowed("passkey-sign-in:example.com", in: "claude-a"))

        paused.withLock { $0 = true }
        approvals.pauseBegan()
        #expect(await approval.approve(Self.signIn()) == false, "the allow for the session does not outlast a pause")
        #expect(await approval.approve(Self.create()) == false)
        #expect(approvals.pending().isEmpty, "a paused app asks nobody")
        let logged = lines.withLock { $0 }
        #expect(logged.count == 2 && logged.allSatisfy { $0.contains("paused") }, "\(logged)")
        #expect(!logged.joined().contains("example.com"), "the log names no site")

        paused.withLock { $0 = false }
        #expect(await approval.approve(Self.signIn()), "after the pause the session's allow still covers the site")
        #expect(approvals.pending().isEmpty)
    }

    @Test("a browser that belongs to no Claude session is refused without asking, and the log names no site")
    func noSession() async {
        let approvals = PersonApprovals()
        let lines = Mutex<[String]>([])
        let approval = Self.approval(approvals, session: nil, log: { line in lines.withLock { $0.append(line) } })
        #expect(await approval.approve(Self.signIn()) == false)
        #expect(approvals.pending().isEmpty)
        let logged = lines.withLock { $0 }
        #expect(logged.count == 1 && !logged.joined().contains("example.com"), "\(logged)")
    }

    @Test("decide says why a request was refused: denied, timed out, paused, no session, ended (ofs-5uz.34)")
    func decisions() async throws {
        let approvals = PersonApprovals()
        async let denied = Self.approval(approvals).decide(Self.signIn())
        approvals.answer(try #require(await Self.pending(approvals)).id, with: .deny)
        #expect(await denied == .denied)
        async let allowed = Self.approval(approvals).decide(Self.signIn())
        approvals.answer(try #require(await Self.pending(approvals)).id, with: .allowOnce)
        #expect(await allowed == .allowed)
        #expect(await Self.approval(PersonApprovals(timeLimit: .milliseconds(100))).decide(Self.signIn()) == .timedOut)
        #expect(await Self.approval(PersonApprovals(isPaused: { true }), isPaused: { true }).decide(Self.create()) == .paused)
        #expect(await Self.approval(approvals, session: nil).decide(Self.create()) == .noSession)
        async let ended = Self.approval(approvals).decide(Self.signIn())
        _ = await Self.pending(approvals)
        approvals.endSession("claude-a")
        #expect(await ended == .canceled)
    }

    @Test("a frame embedded in another site is named with the top-level origin; no question holds an account, an ID or a key")
    func crossOriginAndNoSecrets() {
        let top = CredentialOrigin(scheme: "https", host: "news.test", port: nil)!
        let caller = PasskeyCaller(origin: Self.origin, isCrossOrigin: true, topOrigin: top)
        let question = PasskeyPersonApproval.question(for: Self.signIn(caller: caller), session: "claude-a")
        #expect(question.frameLine == "It comes from a frame of https://login.example.com inside https://news.test.", "\(question.frameLine ?? "")")
        #expect(question.detail?.contains("frame") == false, "the frame line is its own line in the menu (ofs-l9d)")
        #expect(question.fullDetail?.hasSuffix(" It comes from a frame of https://login.example.com inside https://news.test.") == true)
        #expect(PasskeyPersonApproval.question(for: Self.signIn(), session: "s").frameLine == nil)
        let created = PasskeyPersonApproval.question(for: Self.create(caller: caller), session: "claude-a")
        // Its notification names the top-level host and offers no answer (ofs-ab4); a same-origin question carries none.
        #expect(question.topSite == "news.test" && created.topSite == "news.test")
        #expect(PasskeyPersonApproval.question(for: Self.signIn(), session: "s").topSite == nil)
        let forbidden = ["agent@example.com", "Agent Smith", WebAuthnEncoding.base64URL(Self.record.credentialID),
                         WebAuthnEncoding.base64URL(Self.record.publicKey), WebAuthnEncoding.base64URL(Self.account.userHandle)]
        for asked in [question, created, PasskeyPersonApproval.question(for: Self.signIn(), session: "s")] {
            let text = [asked.prompt, asked.fullDetail ?? "", asked.subject].joined(separator: "\n")
            #expect(!forbidden.contains { text.contains($0) }, "\(text)")
        }
    }

    @Test("a long or unprintable relying party ID is shown on one line and cut")
    func shownSite() {
        let long = String(repeating: "a", count: 70) + ".example\u{202E}.com"
        let question = PasskeyPersonApproval.question(for: Self.signIn(long), session: "s")
        #expect(!question.prompt.contains("\u{202E}"))
        #expect(question.prompt.contains("\u{2026}"))
        #expect(question.subject == "passkey-sign-in:" + long, "the subject keeps the whole ID")
    }
}
