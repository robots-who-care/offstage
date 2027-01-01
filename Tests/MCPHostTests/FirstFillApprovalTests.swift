import Credentials
import Foundation
import MCP
@testable import MCPTools
import OffstageEngine
import Synchronization
import Testing
@testable import MCPHost

/// The person's approval before a login's first fill in each Claude session (ofs-ml8.8), through sign_in and fill_totp
/// over a scripted engine, a stand-in approver (or the real approvals answered by the test) and a provider that counts
/// every secret it is asked for: the question names the frame's origin and the login's title and nothing secret; it comes
/// before any secret is read, so every refusal reads none; choosing among candidates does not ask; Allow for This Session
/// covers the login in that session only, for both tools.
@Suite("first-fill approval")
struct FirstFillApprovalTests {
    private static let origin = "http://127.0.0.1:18461"
    private static let frameOrigin = CredentialOrigin(url: URL(string: origin)!)!
    private static let otherOrigin = CredentialOrigin(url: URL(string: "http://localhost:18462")!)!
    private static let form = SignInForm(username: "14", password: "15", origin: frameOrigin, isMainFrame: true)
    private static let codeForm = SignInForm(username: "21", password: nil, origin: frameOrigin, isMainFrame: true)
    private let start = PageEngine.Page(url: URL(string: "\(Self.origin)/login.html")!, title: "Fixture login", text: "fx-login")
    private let next = PageEngine.Page(url: URL(string: "\(Self.origin)/signed-in.html")!, title: "Fixture signed in", text: "fx-in")

    /// Obviously fake values; neither may appear in a question or a reply.
    private static let password = "fx-fake-password-9k1m"
    private static let username = "fx-fake-user-58"
    private static let code = "246813"

    /// Logins for chosen origins, and a count of every secret asked for: passwords, usernames and codes.
    final class CountingProvider: CredentialProvider {
        struct Item: Sendable {
            var id: String
            var title: String
            var origins: [CredentialOrigin]
        }

        private struct State: Sendable {
            var items: [Item] = []
            var searchError: CredentialError?
            var searches = 0
            var resolves = 0
            var codes = 0
        }

        private let store = Mutex(State())
        let name = "counting"

        init(_ items: [Item]) { store.withLock { $0.items = items } }

        func failSearch(_ error: CredentialError?) { store.withLock { $0.searchError = error } }
        var searches: Int { store.withLock { $0.searches } }
        /// Secret reads: every `resolve` and every `oneTimeCode`, whatever came of it.
        var secretReads: Int { store.withLock { $0.resolves + $0.codes } }

        func state() -> CredentialProviderState { .ready }

        func candidates(for origin: CredentialOrigin) async throws(CredentialError) -> [CredentialCandidate] {
            try await searchCandidates(for: origin).candidates
        }

        func searchCandidates(for origin: CredentialOrigin) async throws(CredentialError) -> CandidateSearch {
            let (items, error) = store.withLock { state in
                state.searches += 1
                return (state.items, state.searchError)
            }
            if let error { throw error }
            return CandidateSearch(candidates: items.filter { $0.origins.contains(origin) }.map { item in
                CredentialCandidate(id: CredentialItemID(rawValue: item.id), title: item.title, websites: [], username: FirstFillApprovalTests.username,
                                    hasOneTimeCode: true)
            })
        }

        func resolve(_ request: SecretRequest) async throws(CredentialError) -> SecretValue {
            store.withLock { $0.resolves += 1 }
            return SecretValue(request.field == .username ? FirstFillApprovalTests.username : FirstFillApprovalTests.password)
        }

        func oneTimeCode(for item: CredentialItemID, boundTo origin: CredentialOrigin) async throws(CredentialError) -> OneTimeCode {
            store.withLock { $0.codes += 1 }
            return OneTimeCode(code: SecretValue(FirstFillApprovalTests.code), period: .seconds(30))
        }
    }

    /// Records each question and answers from a script (Deny once the script runs out); an allow it gave for the session is
    /// remembered the way the app's approvals remember it.
    final class StandInApprover: PersonApproving {
        private struct State: Sendable {
            var outcomes: [ApprovalOutcome]
            var asked: [ApprovalRequest] = []
            var allowed: Set<String> = []
            var allowedChecks = 0
        }

        private let state: Mutex<State>

        init(_ outcomes: [ApprovalOutcome] = []) { state = Mutex(State(outcomes: outcomes)) }

        var asked: [ApprovalRequest] { state.withLock { $0.asked } }

        func allow(_ subject: String, in session: String) { state.withLock { _ = $0.allowed.insert(session + " " + subject) } }

        func isAllowed(_ subject: String, in session: String) -> Bool {
            state.withLock { $0.allowed.contains(session + " " + subject) }
        }

        func ask(_ request: ApprovalRequest) async -> ApprovalOutcome {
            state.withLock { state in
                state.asked.append(request)
                let outcome = state.outcomes.isEmpty ? .denied : state.outcomes.removeFirst()
                if outcome == .allowed(.allowForSession) { state.allowed.insert(request.session + " " + request.subject) }
                return outcome
            }
        }
    }

    /// A clock stopped 15 s into a 30 s period, so a code is never close enough to its rollover to be asked for twice.
    struct MidPeriodClock: CredentialClock {
        func now() -> Duration { .zero }
        func sleep(until deadline: Duration) async throws {}
        func currentDate() -> Date { Date(timeIntervalSince1970: 1_800_000_015) }
    }

    /// The standard router, with fill_totp on the stopped clock (the router's own fill_totp reads the Mac's clock, so a
    /// code near its rollover would be read twice).
    private struct Runner: ToolRunning {
        let router: ToolRouter
        let totp: TotpTool

        func run(_ call: ToolCall) async throws -> ToolReply {
            call.tool == .fillTotp ? try await totp.run(call) : try await router.run(call)
        }
    }

    private struct Rig {
        let engine = PageEngine()
        let provider: CountingProvider
        let registry: SessionRegistry
        let callers: [CallerIdentity]
        let router: ToolRouter
        let runner: Runner
        let handler: ContractToolHandler

        init(_ items: [CountingProvider.Item], approver: any PersonApproving) {
            provider = CountingProvider(items)
            let ledger = AttachmentLedger()
            registry = SessionRegistry(engine: engine, ledger: ledger)
            callers = ["claude-a", "claude-b"].map { session in
                let attachment = ledger.attach(.fake(session: session, reconnect: false))
                return CallerIdentity(claudeSessionID: session, projectDirectory: "/work", connectionID: attachment.connectionID)
            }
            router = ToolRouter.standard(engine: engine, tabs: registry, credentials: provider, approvals: approver)
            runner = Runner(router: router, totp: TotpTool(engine: engine, tabs: registry, provider: provider, clock: MidPeriodClock(),
                                                           approvals: approver))
            handler = ContractToolHandler(runner: runner, contract: ResponseContract())
        }

        func call(_ tool: V1Tool, _ arguments: [String: Value] = [:], as caller: Int = 0) async throws -> ToolReply {
            try await runner.run(ToolCall(tool: tool, arguments: arguments, caller: callers[caller]))
        }

        func rendered(_ tool: V1Tool, _ arguments: [String: Value] = [:], as caller: Int = 0) async throws -> String {
            let result = try await handler.handle(ToolCall(tool: tool, arguments: arguments, caller: callers[caller]))
            return result.content.compactMap { if case .text(let text, _, _) = $0 { text } else { nil } }.joined(separator: "\n")
        }
    }

    private static func item(_ id: String, title: String, origin: CredentialOrigin = frameOrigin) -> CountingProvider.Item {
        CountingProvider.Item(id: id, title: title, origins: [origin])
    }

    /// A rig with both sessions on the login page, the form found as `form`.
    private func rig(_ items: [CountingProvider.Item], approver: any PersonApproving,
                     form: SignInForm = FirstFillApprovalTests.form) async throws -> Rig {
        let rig = Rig(items, approver: approver)
        await rig.engine.serve(start)
        await rig.engine.serve(next)
        for index in rig.callers.indices {
            _ = try await rig.call(.navigate, ["url": .string(start.url.absoluteString)], as: index)
        }
        await rig.engine.answerSignInForm(.success(.found(form)))
        return rig
    }

    private func expectNothingSecret(in request: ApprovalRequest?, sourceLocation: SourceLocation = #_sourceLocation) {
        let text = [request?.prompt, request?.detail].compactMap { $0 }.joined(separator: " ")
        for secret in [Self.password, Self.username, Self.code] {
            #expect(!text.contains(secret), "the question holds a secret or the username", sourceLocation: sourceLocation)
        }
    }

    // MARK: sign_in

    @Test("the first fill asks once, naming the frame's origin and the login's title and nothing secret, then fills")
    func asksThenFills() async throws {
        let approver = StandInApprover([.allowed(.allowForSession)])
        let rig = try await rig([Self.item("stand-in/a", title: "Login A")], approver: approver)
        await rig.engine.script([PageEngine.ScriptedAction(result: .success(ActionOutcome(summary: "pressed", route: .spi)), load: next.url)])
        let reply = try await rig.call(.signIn)
        #expect(!reply.isError, "\(reply)")
        let asked = try #require(approver.asked.first)
        #expect(approver.asked.count == 1)
        #expect(asked.session == "claude-a")
        #expect(asked.subject == "login:stand-in/a")
        #expect(asked.prompt == "Use the login \u{201C}Login A\u{201D} on \(Self.origin)?")
        #expect(asked.detail == "An agent wants to sign in with it. It never sees the password.")
        #expect(asked.choices == [.allowForSession, .deny])
        expectNothingSecret(in: asked)
        #expect(reply.details.contains("approval: the person allowed this login for this Claude session"))
        #expect(rig.provider.secretReads == 2, "the username and the password, after the answer")
        #expect(await rig.engine.secretFills.count == 2)
    }

    @Test("a denial fails the call with zero secret reads, nothing typed and nothing submitted")
    func denied() async throws {
        let approver = StandInApprover([.denied])
        let rig = try await rig([Self.item("stand-in/a", title: "Login A")], approver: approver)
        let reply = try await rig.call(.signIn)
        #expect(reply.isError)
        #expect(reply.outcome == "denied: the person denied the use of the saved login \"Login A\" on \(Self.origin) in this session; "
            + "nothing was filled. Do not try this login again unless the person asks you to.")
        #expect(rig.provider.secretReads == 0)
        #expect(await rig.engine.secretFills.isEmpty)
        #expect(await rig.engine.performs.isEmpty)
        let text = try await rig.rendered(.signIn)
        #expect(!text.contains(Self.password) && !text.contains(Self.username))
        #expect(rig.provider.secretReads == 0, "nor the second denial")
    }

    @Test("the time limit, a pause, the session's end and a canceled call each fail with their kind and zero secret reads")
    func otherEndings() async throws {
        let cases: [(ApprovalOutcome, String)] = [
            (.timedOut(.seconds(120)), "approval_timed_out: the person did not answer Offstage's request to use the saved login \"Login A\" on "
                + "\(Self.origin) within 2 minutes; nothing was filled. Ask them to choose Allow for This Session under this session in "
                + "Offstage's menu bar menu, then call sign_in again."),
            (.paused, "paused: the person paused agents from Offstage's menu bar icon while this call waited for their approval of "
                + "the saved login \"Login A\" on \(Self.origin); nothing was filled. Wait for them to choose Resume Agents, or ask "
                + "them; retrying gets the same answer until then."),
            (.sessionEnded, "session_ended: this Offstage session ended while the call waited for the person's approval; nothing was filled."),
            (.canceled, "canceled: the call was canceled while it waited for the person's approval; nothing was filled."),
        ]
        for (outcome, text) in cases {
            let rig = try await rig([Self.item("stand-in/a", title: "Login A")], approver: StandInApprover([outcome]))
            let reply = try await rig.call(.signIn)
            #expect(reply.isError && reply.outcome == text, "\(outcome): \(reply.outcome)")
            #expect(reply.details.first == "login: item \"stand-in/a\", title \"Login A\"")
            #expect(rig.provider.secretReads == 0, "\(outcome)")
            #expect(await rig.engine.secretFills.isEmpty)
        }
    }

    @Test("choosing among candidates does not ask; filling the one chosen by id asks with its title")
    func choiceDoesNotAsk() async throws {
        let approver = StandInApprover([.denied])
        let rig = try await rig([Self.item("stand-in/a", title: "Login A"), Self.item("stand-in/b", title: "Login B")], approver: approver)
        let listed = try await rig.call(.signIn)
        #expect(!listed.isError && listed.outcome.hasPrefix("choose a login: 2 saved logins match"))
        #expect(approver.asked.isEmpty)
        let reply = try await rig.call(.signIn, ["item": "stand-in/b"])
        #expect(reply.outcome.hasPrefix("denied: the person denied the use of the saved login \"Login B\""))
        #expect(approver.asked.map(\.prompt) == ["Use the login \u{201C}Login B\u{201D} on \(Self.origin)?"])
        #expect(rig.provider.searches == 2, "the list, then the search for the title")
        #expect(rig.provider.secretReads == 0)
    }

    @Test("a login given by id that is not one of the frame's is refused before anything is asked or read")
    func notListed() async throws {
        let approver = StandInApprover([.allowed(.allowForSession)])
        let rig = try await rig([Self.item("stand-in/local", title: "Local", origin: Self.otherOrigin)], approver: approver)
        let reply = try await rig.call(.signIn, ["item": "stand-in/local"])
        #expect(reply.isError)
        #expect(reply.outcome == "origin_mismatch: the login \"stand-in/local\" is not one of the saved logins for \(Self.origin), the "
            + "sign-in form's frame; nothing was filled. Call sign_in without item to list the logins for this page.")
        #expect(reply.details.contains("frame_origin: \(Self.origin)"))
        #expect(approver.asked.isEmpty)
        #expect(rig.provider.secretReads == 0)
    }

    @Test("a search that fails while finding the login's title is the provider's error kind, with nothing asked or read")
    func searchFails() async throws {
        let approver = StandInApprover([.allowed(.allowForSession)])
        let rig = try await rig([Self.item("stand-in/a", title: "Login A")], approver: approver)
        rig.provider.failSearch(.locked)
        let reply = try await rig.call(.signIn, ["item": "stand-in/a"])
        #expect(reply.isError && reply.outcome.hasPrefix("locked: "), "\(reply.outcome)")
        #expect(reply.outcome.contains("while finding the login to ask the person about"))
        #expect(approver.asked.isEmpty)
        #expect(rig.provider.secretReads == 0)
    }

    @Test("a login the session already allows fills without asking, and without a search for its title")
    func alreadyAllowed() async throws {
        let approver = StandInApprover()
        approver.allow("login:stand-in/a", in: "claude-a")
        let rig = try await rig([Self.item("stand-in/a", title: "Login A")], approver: approver)
        let reply = try await rig.call(.signIn, ["item": "stand-in/a", "submit": false])
        #expect(!reply.isError, "\(reply)")
        #expect(approver.asked.isEmpty)
        #expect(rig.provider.searches == 0)
        #expect(!reply.details.contains { $0.hasPrefix("approval:") })
        #expect(rig.provider.secretReads == 2)
    }

    // MARK: fill_totp

    @Test("fill_totp asks before the provider reads the code, with its own second line; a denial reads no code")
    func totpAsks() async throws {
        let approver = StandInApprover([.denied, .allowed(.allowForSession)])
        let rig = try await rig([Self.item("stand-in/a", title: "Login A")], approver: approver, form: Self.codeForm)
        let denied = try await rig.call(.fillTotp, ["ref": "21"])
        #expect(denied.isError)
        #expect(denied.outcome == "denied: the person denied the use of the saved login \"Login A\" on \(Self.origin) in this session; "
            + "nothing was typed. Do not try this login again unless the person asks you to.")
        #expect(rig.provider.secretReads == 0)
        let asked = try #require(approver.asked.first)
        #expect(asked.detail == "An agent wants to type its one-time code. It never sees the code.")
        #expect(asked.subject == "login:stand-in/a")
        expectNothingSecret(in: asked)
        let typed = try await rig.call(.fillTotp, ["ref": "21"])
        #expect(!typed.isError, "\(typed)")
        #expect(typed.details.contains("approval: the person allowed this login for this Claude session"))
        #expect(rig.provider.secretReads == 1, "the one code")
        let text = try await rig.rendered(.fillTotp, ["ref": "21"])
        #expect(!text.contains(Self.code))
        #expect(approver.asked.count == 2, "the allow for the session covers the third call")
    }

    @Test("the standard router gives both credential tools the approvals: its fill_totp asks too, and a denial reads no code")
    func routerWiring() async throws {
        let approver = StandInApprover([.denied])
        let rig = try await rig([Self.item("stand-in/a", title: "Login A")], approver: approver, form: Self.codeForm)
        let reply = try await rig.router.run(ToolCall(tool: .fillTotp, arguments: ["ref": "21"], caller: rig.callers[0]))
        #expect(reply.outcome.hasPrefix("denied: "), "\(reply)")
        #expect(approver.asked.count == 1)
        #expect(rig.provider.secretReads == 0)
    }

    // MARK: The app's approvals

    /// Answers the first question that comes with `choice`, and returns it.
    private static func answerNext(_ approvals: PersonApprovals, with choice: ApprovalChoice) async throws -> PendingApproval {
        let clock = ContinuousClock()
        let deadline = clock.now + .seconds(5)
        while clock.now < deadline {
            if let pending = approvals.pending().first {
                approvals.answer(pending.id, with: choice)
                return pending
            }
            try await Task.sleep(for: .milliseconds(5))
        }
        throw CancellationError()
    }

    @Test("with the app's approvals: the first fill waits for the answer; Allow for This Session covers sign_in and fill_totp in that session; another session asks again")
    func appApprovals() async throws {
        let approvals = PersonApprovals()
        let rig = try await rig([Self.item("stand-in/a", title: "Login A")], approver: approvals)

        let noSubmit: [String: Value] = ["submit": false]
        async let first = rig.call(.signIn, noSubmit)
        let asked = try await Self.answerNext(approvals, with: .allowForSession)
        #expect(asked.request.prompt == "Use the login \u{201C}Login A\u{201D} on \(Self.origin)?")
        // What its notification names (ofs-ab4): the login's title and the host alone, no scheme or port.
        #expect(asked.request.itemTitle == "Login A" && asked.request.site == "127.0.0.1")
        let firstReply = try await first
        #expect(!firstReply.isError, "\(firstReply)")
        #expect(rig.provider.secretReads == 2)

        let secondReply = try await rig.call(.signIn, noSubmit)
        #expect(!secondReply.isError, "\(secondReply)")
        #expect(approvals.pending().isEmpty)
        await rig.engine.answerSignInForm(.success(.found(Self.codeForm)))
        let codeReply = try await rig.call(.fillTotp, ["ref": "21"])
        #expect(!codeReply.isError, "the login's code needs no second question: \(codeReply)")
        #expect(approvals.pending().isEmpty)

        await rig.engine.answerSignInForm(.success(.found(Self.form)))
        let readsBefore = rig.provider.secretReads
        async let other = rig.call(.signIn, noSubmit, as: 1)
        let otherAsked = try await Self.answerNext(approvals, with: .deny)
        #expect(otherAsked.request.session == "claude-b")
        let otherReply = try await other
        #expect(otherReply.outcome.hasPrefix("denied: "))
        #expect(rig.provider.secretReads == readsBefore, "the other session's denial read nothing")

        approvals.endSession("claude-a")
        async let again = rig.call(.signIn, noSubmit)
        let askedAgain = try await Self.answerNext(approvals, with: .deny)
        #expect(askedAgain.request.session == "claude-a", "a session that ended forgets its allows")
        let againReply = try await again
        #expect(againReply.isError)
    }

    @Test("the registry tells the app each session it ends, so the approvals end its questions and forget its allows")
    func registryEndsApprovals() async throws {
        let approvals = PersonApprovals()
        let ledger = AttachmentLedger()
        let registry = SessionRegistry(engine: PageEngine(), ledger: ledger, sessionEnded: { approvals.endSession($0) })
        _ = ledger.attach(.fake(session: "claude-a", reconnect: false))
        async let allowed = approvals.ask(ApprovalRequest(session: "claude-a", subject: "login:x", prompt: "?"))
        _ = try await Self.answerNext(approvals, with: .allowForSession)
        _ = await allowed
        async let waiting = approvals.ask(ApprovalRequest(session: "claude-a", subject: "login:y", prompt: "?"))
        let clock = ContinuousClock()
        let deadline = clock.now + .seconds(5)
        while approvals.pending().isEmpty, clock.now < deadline { try await Task.sleep(for: .milliseconds(5)) }
        await registry.end(claudeSessionID: "claude-a")
        #expect(await waiting == .sessionEnded)
        #expect(!approvals.isAllowed("login:x", in: "claude-a"))
    }
}
