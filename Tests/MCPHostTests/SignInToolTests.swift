import Credentials
import Foundation
import MCP
@testable import MCPTools
import OffstageEngine
import Synchronization
import Testing
@testable import MCPHost

/// The sign_in tool (ofs-57v.8) through the router and the response contract, over a scripted engine and a stand-in
/// credential provider: the form and its frame's origin, the http refusal, the candidate choice (with several accounts, one
/// not answering), the fill by id, the origin mismatch, the submit and what the call does with the fill lock afterward, the
/// errors as categories, and no password or resolved username in any reply.
@Suite("the sign_in tool")
struct SignInToolTests {
    private static let origin = "http://127.0.0.1:18461"
    private let start = PageEngine.Page(url: URL(string: "\(Self.origin)/login.html")!, title: "Fixture login", text: "fx-login")
    private let next = PageEngine.Page(url: URL(string: "\(Self.origin)/signed-in.html")!, title: "Fixture signed in", text: "fx-in")

    /// Obviously fake values: neither may appear in a reply.
    private static let password = "fx-fake-password-7q2w"
    private static let username = "fx-fake-user-31"

    private static let frameOrigin = CredentialOrigin(url: URL(string: origin)!)!
    private static let form = SignInForm(username: "14", password: "15", origin: frameOrigin, isMainFrame: true)

    /// A provider with items for chosen origins, a search answer, and counts of what it was asked. Nothing real.
    final class StandInProvider: CredentialProvider {
        struct Item: Sendable {
            var id: String
            var title: String
            var origins: [CredentialOrigin]
            var websites: [String]
            var username: String?
            var password: String
            var account: String?
        }

        private struct State: Sendable {
            var items: [Item] = []
            var unanswered: [UnansweredAccount] = []
            var searchError: CredentialError?
            var resolveError: CredentialError?
            var approvalWait: Duration?
            var approvalError: CredentialError?
            var approvalEnd: ApprovalWaitReport.End = .answered
            var reportedState: CredentialProviderState = .ready
            var searches = 0
            var resolved: [SecretField] = []
        }

        private let store = Mutex(State())
        let name = "stand-in"

        init(_ items: [Item] = []) { store.withLock { $0.items = items } }

        func setUnanswered(_ accounts: [UnansweredAccount]) { store.withLock { $0.unanswered = accounts } }
        func failSearch(_ error: CredentialError?) { store.withLock { $0.searchError = error } }
        func failResolve(_ error: CredentialError?) { store.withLock { $0.resolveError = error } }
        /// A pending approval (ofs-ml8.7): the next resolve reports a wait on the person to the calling task for `wait`, as the
        /// app's provider does, then answers, or throws `error`; the wait ends `end` (by default answered, or timed out
        /// with an error).
        func pendApproval(for wait: Duration?, then error: CredentialError? = nil, end: ApprovalWaitReport.End? = nil) {
            store.withLock { $0.approvalWait = wait; $0.approvalError = error; $0.approvalEnd = end ?? (error == nil ? .answered : .timedOut) }
        }
        /// What `state()` reads, whatever the calls do (another account's state, say).
        func report(_ state: CredentialProviderState) { store.withLock { $0.reportedState = state } }
        var searches: Int { store.withLock { $0.searches } }
        /// The fields a value was resolved for, in order.
        var resolved: [SecretField] { store.withLock { $0.resolved } }

        func state() -> CredentialProviderState { store.withLock { $0.reportedState } }

        func candidates(for origin: CredentialOrigin) async throws(CredentialError) -> [CredentialCandidate] {
            try await searchCandidates(for: origin).candidates
        }

        func searchCandidates(for origin: CredentialOrigin) async throws(CredentialError) -> CandidateSearch {
            let (items, unanswered, error) = store.withLock { state in
                state.searches += 1
                return (state.items, state.unanswered, state.searchError)
            }
            if let error { throw error }
            let matching = items.filter { $0.origins.contains(origin) }.map { item in
                CredentialCandidate(id: CredentialItemID(rawValue: item.id), title: item.title, websites: [], username: item.username,
                                    hasOneTimeCode: false, account: item.account)
            }
            return CandidateSearch(candidates: matching, unanswered: unanswered)
        }

        func resolve(_ request: SecretRequest) async throws(CredentialError) -> SecretValue {
            let (items, error) = store.withLock { ($0.items, $0.resolveError) }
            if let error { throw error }
            // One wait: once it is over, the next call finds the approval given.
            let (wait, failure, end) = store.withLock { state in
                defer { state.approvalWait = nil }
                return (state.approvalWait, state.approvalError, state.approvalEnd)
            }
            if let wait {
                await ApprovalWaitReport.span({ try? await Task.sleep(for: wait) }, end: { end })
                if let failure { throw failure }
            }
            guard let item = items.first(where: { $0.id == request.item.rawValue }) else { throw .notFound("no such item") }
            guard item.origins.contains(request.origin) else { throw .originMismatch(origin: request.origin, itemWebsites: item.websites) }
            let value: String
            switch request.field {
            case .username:
                guard let username = item.username else { throw .notFound("the item has no username") }
                value = username
            case .password:
                value = item.password
            }
            store.withLock { $0.resolved.append(request.field) }
            return SecretValue(value)
        }

        func oneTimeCode(for item: CredentialItemID, boundTo origin: CredentialOrigin) async throws(CredentialError) -> OneTimeCode {
            throw .notFound("no code")
        }
    }

    private static func item(_ id: String, title: String, origin: CredentialOrigin = frameOrigin, username: String? = username,
                             account: String? = nil) -> StandInProvider.Item {
        StandInProvider.Item(id: id, title: title, origins: [origin], websites: ["\(origin)/login"], username: username, password: password,
                             account: account)
    }

    private struct Rig {
        let engine = PageEngine()
        let provider: StandInProvider
        let redaction = RedactionSet()
        let registry: SessionRegistry
        let caller: CallerIdentity
        let router: ToolRouter
        let handler: ContractToolHandler

        /// The app's arrangement: the stand-in behind a provider that registers every password it resolves in the contract's
        /// redaction set (ofs-57v.6), as `AppCredentials` does.
        init(_ provider: StandInProvider) {
            self.provider = provider
            let ledger = AttachmentLedger()
            registry = SessionRegistry(engine: engine, ledger: ledger)
            let attachment = ledger.attach(.fake(session: "claude-sign-in", reconnect: false))
            caller = CallerIdentity(claudeSessionID: "claude-sign-in", projectDirectory: "/work", connectionID: attachment.connectionID)
            let redaction = self.redaction
            let registering = RegisteringCredentialProvider(provider) { value, retention in
                redaction.registerResolved(value.revealedString(), keptFor: retention.duration)
            }
            router = ToolRouter.standard(engine: engine, tabs: registry, credentials: registering)
            handler = ContractToolHandler(runner: router, contract: ResponseContract(redaction: redaction))
        }

        func call(_ arguments: [String: Value] = [:]) async throws -> ToolReply {
            try await router.run(ToolCall(tool: .signIn, arguments: arguments, caller: caller))
        }

        /// The call as the agent receives it: the contract's text.
        func rendered(_ arguments: [String: Value] = [:]) async throws -> (text: String, isError: Bool) {
            let result = try await handler.handle(ToolCall(tool: .signIn, arguments: arguments, caller: caller))
            let text = result.content.compactMap { if case .text(let text, _, _) = $0 { text } else { nil } }.joined(separator: "\n")
            return (text, result.isError ?? false)
        }

        func tab() async throws -> TabID {
            try await registry.resolveTab(for: caller, requested: nil).tab
        }
    }

    /// A rig on the login page, the form found as `form`.
    private func rig(_ items: [StandInProvider.Item], form: SignInFormSearch = .found(SignInToolTests.form)) async throws -> (Rig, TabID) {
        let rig = Rig(StandInProvider(items))
        await rig.engine.serve(start)
        await rig.engine.serve(next)
        _ = try await rig.router.run(ToolCall(tool: .navigate, arguments: ["url": .string(start.url.absoluteString)], caller: rig.caller))
        await rig.engine.answerSignInForm(.success(form))
        return (rig, try await rig.tab())
    }

    private static func pressed() -> ActionOutcome { ActionOutcome(summary: "pressed", route: .spi) }
    private static func cleared() -> ActionOutcome { ActionOutcome(summary: ActionOutcome.filledSummary, route: .spi) }

    private func expectNoSecret(_ text: String, sourceLocation: SourceLocation = #_sourceLocation) {
        #expect(!text.contains(Self.password), "the password is in the reply", sourceLocation: sourceLocation)
    }

    // MARK: The person's hand-back (ofs-ml8.4)

    @Test("a fill that finds the person holding the page waits for the hand-back within the field's limit, then fills, and the reply says it waited")
    func waitsForHandBack() async throws {
        let (rig, _) = try await rig([Self.item("stand-in/a", title: "Login A")])
        await rig.engine.personHoldsPage(for: .seconds(12))
        await rig.engine.script([PageEngine.ScriptedAction(result: .success(Self.pressed()), load: next.url)])
        let reply = try await rig.call()
        #expect(!reply.isError, "\(reply)")
        #expect(reply.details.last == "Waited 12 s for the person to hand the page back before filling.", "\(reply.details)")
        #expect(await rig.engine.handBackLimits == [SignInTool.fieldTimeout, SignInTool.fieldTimeout], "each fill may wait up to its limit")
        #expect(rig.provider.resolved == [.username, .password])

        // With nobody holding the page nothing waits, and the reply says nothing of a wait.
        await rig.engine.script([PageEngine.ScriptedAction(result: .success(Self.pressed()), load: next.url)])
        let plain = try await rig.call()
        #expect(!plain.isError && !plain.details.contains { $0.hasPrefix("Waited") }, "\(plain.details)")
    }

    @Test("a hold past the field's limit is refused as human active, with nothing resolved or filled")
    func holdPastTheLimit() async throws {
        let (rig, _) = try await rig([Self.item("stand-in/a", title: "Login A")])
        await rig.engine.personHoldsPage(for: SignInTool.fieldTimeout + .seconds(1))
        let reply = try await rig.call()
        #expect(reply.isError, "\(reply)")
        #expect(rig.provider.resolved.isEmpty && !reply.details.contains { $0.hasPrefix("Waited") }, "\(reply.details)")
        #expect(await rig.engine.performs.isEmpty, "nothing was submitted")
    }

    /// Runs `inner` with the caller's session marked revealed first: the person opened the window after the handler's lease
    /// check let the call through, as when they approve a login's first fill and then open the session's window.
    private struct RevealingFirst: ToolRunning {
        let inner: any ToolRunning
        let reveals: SessionReveals

        func run(_ call: ToolCall) async throws -> ToolReply {
            reveals.set(true, claudeSession: call.caller.claudeSessionID ?? "")
            return try await inner.run(call)
        }
    }

    @Test("a fill refused after the hand-back wait counts in the reveal's lease, once, though the tool answers it instead of throwing")
    func refusalCountsInTheLease() async throws {
        let (rig, _) = try await rig([Self.item("stand-in/a", title: "Login A")])
        let reveals = SessionReveals(leaseWait: .zero)
        let handler = ContractToolHandler(runner: RevealingFirst(inner: rig.router, reveals: reveals),
                                          contract: ResponseContract(redaction: rig.redaction), reveals: reveals)
        await rig.engine.personHoldsPage(for: SignInTool.fieldTimeout + .seconds(1))
        let result = try await handler.handle(ToolCall(tool: .signIn, arguments: [:], caller: rig.caller))
        #expect(result.isError == true)
        #expect(reveals.lease(of: "claude-sign-in")?.refusedActions == 1, "\(String(describing: reveals.lease(of: "claude-sign-in")))")
        #expect(reveals.snapshot.refusedByTool == ["sign_in": 1])

        // A fill that goes in counts nothing.
        reveals.set(false, claudeSession: "claude-sign-in")
        await rig.engine.personHoldsPage(for: nil)
        await rig.engine.script([PageEngine.ScriptedAction(result: .success(Self.pressed()), load: next.url)])
        let plain = try await handler.handle(ToolCall(tool: .signIn, arguments: [:], caller: rig.caller))
        #expect(plain.isError != true)
        #expect(reveals.lease(of: "claude-sign-in")?.refusedActions == 0 && reveals.snapshot.refusedCalls == 1)
    }

    // MARK: One match

    @Test("one matching login: the username and the password go in from it, Enter in the password field submits, and the next page loads")
    func oneMatch() async throws {
        let (rig, tab) = try await rig([Self.item("stand-in/a", title: "Login A")])
        let settles = await rig.engine.settles.count
        await rig.engine.script([PageEngine.ScriptedAction(result: .success(Self.pressed()), load: next.url)])
        let reply = try await rig.call()
        #expect(!reply.isError, "\(reply)")
        #expect(reply.outcome == "Filled the username and the password of the saved login \"Login A\" and pressed Enter in the password "
            + "field to submit. The page then loaded a new page.")
        #expect(reply.details.prefix(5) == [
            "login: item \"stand-in/a\", title \"Login A\"", "username field: ref 14", "password field: ref 15",
            "frame origin: \(Self.origin)",
            "submit: pressed Enter in the password field (ref 15), the form's implicit submission, as a person's Enter",
        ])
        let fills = await rig.engine.secretFills
        #expect(fills.map(\.request) == [
            SecretFillRequest(target: .ref("14"), item: CredentialItemID(rawValue: "stand-in/a"), field: .username),
            SecretFillRequest(target: .ref("15"), item: CredentialItemID(rawValue: "stand-in/a"), field: .password),
        ])
        #expect(fills.allSatisfy { $0.tab == tab && $0.timeout == SignInTool.fieldTimeout && $0.resolvedLength > 0 })
        #expect(await rig.engine.performs.map(\.action) == [.press(keys: "Enter", target: .ref("15"))])
        #expect(await rig.engine.settles.count == settles + 1, "one settle after the submit")
        #expect(await rig.engine.fillLockQueries == 0, "a page that loaded needs no lock check")
        #expect(await rig.engine.loadWatches >= 1)
        #expect(reply.inputRoute == .spi)
        #expect(reply.page?.url == next.url.absoluteString)
        #expect(rig.provider.searches == 1 && rig.provider.resolved == [.username, .password])
        let rendered = try await rig.rendered()
        expectNoSecret(rendered.text)
    }

    @Test("a short or common username garbles none of the reply's own words, the item id or the next-step hint")
    func shortUsernames() async throws {
        for username in ["a", "user"] {
            let (rig, _) = try await rig([Self.item("stand-in/a", title: "Login A", username: username)])
            await rig.engine.script([PageEngine.ScriptedAction(result: .success(Self.pressed()), load: next.url)])
            let reply = try await rig.call(["submit": false])
            #expect(!reply.isError, "\(reply)")
            #expect(reply.details.contains("login: item \"stand-in/a\", title \"Login A\""), "the id stays usable: \(reply.details)")
            #expect(reply.details.contains("username field: ref 14"), "\(reply.details)")
            let text = try await rig.rendered(["submit": false]).text
            #expect(text.contains("username field"), "\(text)")
            #expect(text.contains("stand-in/a"), "\(text)")
        }
    }

    @Test("submitRef clicks to submit; submit false fills and leaves the page fill-locked, saying how to go on")
    func submitChoices() async throws {
        let (rig, _) = try await rig([Self.item("stand-in/a", title: "Login A")])
        await rig.engine.script([PageEngine.ScriptedAction(result: .success(ActionOutcome(summary: "clicked", route: .spi)), load: next.url)])
        let clicked = try await rig.call(["submitRef": "16"])
        #expect(!clicked.isError && clicked.outcome.contains("and clicked ref 16 to submit. The page then loaded a new page."), "\(clicked)")
        #expect(await rig.engine.performs.last?.action == .click(.ref("16")))

        await rig.engine.queueFillLocks([FillLock(tab: try await rig.tab())])
        let unsent = try await rig.call(["submit": false])
        #expect(!unsent.isError, "\(unsent)")
        #expect(unsent.outcome == "Filled the username and the password of the saved login \"Login A\". Not submitted (submit false): "
            + "submit the form yourself (click its button or press Enter in a filled field).")
        #expect(unsent.details.contains { $0.hasPrefix("fill lock: held: read, evaluate, screenshot, pdf, console, fetch and requests on this page are refused") && $0.contains("ref 14 and ref 15") })
        #expect(await rig.engine.performs.count == 1, "no key and no click without submit")
    }

    // MARK: Several matches

    @Test("several matching logins are listed, with ids, titles, usernames, one-time code and accounts, and nothing is filled; then by id")
    func severalMatches() async throws {
        let (rig, _) = try await rig([
            Self.item("stand-in/a", title: "Login A", account: "personal"),
            Self.item("stand-in/b", title: "Login B", username: "fx-other-user", account: "work"),
            Self.item("stand-in/c", title: "Elsewhere", origin: CredentialOrigin(url: URL(string: "https://example.com")!)!),
        ])
        let list = try await rig.call()
        #expect(!list.isError, "a choice is not an error: \(list)")
        #expect(list.outcome == "choose a login: 2 saved logins match \(Self.origin), the sign-in form's frame; nothing was filled. "
            + "Call sign_in again with item set to the one to use.")
        #expect(list.details.prefix(2) == [
            "login 1: item \"stand-in/a\", title \"Login A\", username \"\(Self.username)\", account \"personal\", one-time code: no",
            "login 2: item \"stand-in/b\", title \"Login B\", username \"fx-other-user\", account \"work\", one-time code: no",
        ])
        #expect(await rig.engine.secretFills.isEmpty && rig.provider.resolved.isEmpty)
        #expect(await rig.engine.performs.isEmpty)

        await rig.engine.script([PageEngine.ScriptedAction(result: .success(Self.pressed()), load: next.url)])
        let byID = try await rig.call(["item": "stand-in/b"])
        #expect(!byID.isError && byID.outcome.hasPrefix("Filled the username and the password of the saved login and pressed Enter"), "\(byID)")
        #expect(byID.details.first == "login: item \"stand-in/b\"")
        #expect(rig.provider.searches == 1, "a fill by id asks for no list")
        #expect(await rig.engine.secretFills.map(\.request.item.rawValue) == ["stand-in/b", "stand-in/b"])
    }

    @Test("one account not answering: what answered is listed with the silent account named by position, label and kind; none answering fails with the kind")
    func accounts() async throws {
        let (rig, _) = try await rig([Self.item("stand-in/a", title: "Login A", account: "personal")])
        rig.provider.setUnanswered([UnansweredAccount(position: 2, label: "work", error: .approvalRequired("approve it for someone@example.com"))])
        let list = try await rig.call()
        #expect(!list.isError, "\(list)")
        #expect(list.outcome.hasPrefix("choose a login: 1 saved login matches \(Self.origin), the sign-in form's frame, but not every account answered; nothing was filled."))
        #expect(list.details.contains("not searched: account 2 \"work\" did not answer (approval_required)"))
        #expect(!list.details.joined().contains("someone@example.com"), "the unanswered account's error text is not shown")
        #expect(await rig.engine.secretFills.isEmpty)

        rig.provider.failSearch(.approvalRequired("approve Offstage in the password manager"))
        let failed = try await rig.call()
        #expect(failed.isError && failed.outcome == "approval_required: approve Offstage in the password manager (while searching the saved "
            + "logins); nothing was filled.", "\(failed)")
        rig.provider.failSearch(.failed("the vault named Secret Stuff broke"))
        let withheld = try await rig.call()
        #expect(withheld.isError && withheld.outcome.hasPrefix("failed: the password manager failed;") && !withheld.outcome.contains("Secret Stuff"))
    }

    // MARK: Refusals

    @Test("no matching login is no_matching_item, and nothing is filled")
    func noMatch() async throws {
        let (rig, _) = try await rig([Self.item("stand-in/c", title: "Elsewhere", origin: CredentialOrigin(url: URL(string: "https://example.com")!)!)])
        let reply = try await rig.call()
        #expect(reply.isError && reply.outcome == "no_matching_item: no saved login matches \(Self.origin), the sign-in form's frame; "
            + "nothing was filled.", "\(reply)")
        #expect(await rig.engine.secretFills.isEmpty && rig.provider.resolved.isEmpty)
    }

    @Test("an http frame off this Mac is refused before the provider is asked; https and http on this Mac are not")
    func httpRefused() async throws {
        let http = CredentialOrigin(url: URL(string: "http://example.com")!)!
        let (rig, _) = try await rig([Self.item("stand-in/h", title: "Plain", origin: http)],
                                     form: .found(SignInForm(username: "14", password: "15", origin: http, isMainFrame: true)))
        let reply = try await rig.call()
        #expect(reply.isError && reply.outcome == "http_refused: the sign-in form's frame is http://example.com, and saved logins go only "
            + "into https pages, or http pages on this Mac (localhost); nothing was filled.", "\(reply)")
        let byID = try await rig.call(["item": "stand-in/h"])
        #expect(byID.isError && byID.outcome.hasPrefix("http_refused: "))
        #expect(rig.provider.searches == 0 && rig.provider.resolved.isEmpty)
        #expect(await rig.engine.secretFills.isEmpty)
    }

    @Test("an item for another site, given by id, is origin_mismatch with the frame's origin and the item's domains, and nothing is typed")
    func originMismatch() async throws {
        let elsewhere = CredentialOrigin(url: URL(string: "http://localhost:18462")!)!
        var item = Self.item("stand-in/other", title: "Other", origin: elsewhere)
        item.websites = ["http://localhost:*", "https://login.example.com/path?token=abc"]
        let (rig, _) = try await rig([item])
        let reply = try await rig.call(["item": "stand-in/other"])
        #expect(reply.isError && reply.outcome == "origin_mismatch: the login \"stand-in/other\" is not for this frame's origin; nothing was filled.",
                "\(reply)")
        #expect(reply.details.contains("frame_origin: \(Self.origin)"))
        #expect(reply.details.contains("item_domains: localhost:*, login.example.com"))
        #expect(rig.provider.resolved.isEmpty, "the provider gave no value")
        #expect(await rig.engine.secretFills.map(\.resolvedLength) == [0], "the username's fill was refused, and the password's not tried")
        #expect(await rig.engine.performs.isEmpty, "nothing was typed, clicked or pressed")
    }

    @Test("a form that cannot be chosen says why, with refs only, and asks the provider nothing")
    func formMisses() async throws {
        let (rig, _) = try await rig([Self.item("stand-in/a", title: "Login A")], form: .missing(.noFields))
        let none = try await rig.call()
        #expect(none.isError && none.outcome.hasPrefix("no_sign_in_form: the page shows no password field"), "\(none)")
        await rig.engine.answerSignInForm(.success(.missing(.severalPasswordFields(["15", "17"]))))
        let several = try await rig.call()
        #expect(several.isError && several.outcome.hasPrefix("several_password_fields: the page shows 2 password fields (refs 15, 17)"))
        await rig.engine.answerSignInForm(.success(.missing(.notATextField("16"))))
        let button = try await rig.call(["passwordRef": "16"])
        #expect(button.isError && button.outcome.hasPrefix("invalid request: ref 16 is not a field that takes text"))
        #expect(await rig.engine.signInFormRequests.last == SignInFormRequest(username: nil, password: "16"))
        await rig.engine.answerSignInForm(.failure(.actionFailed(SecretActionFailure.originMismatch.message)))
        let opaque = try await rig.call()
        #expect(opaque.isError && opaque.outcome.hasPrefix("origin_mismatch: the sign-in form is in a frame with no origin"))
        #expect(rig.provider.searches == 0 && rig.provider.resolved.isEmpty)
    }

    @Test("arguments: unknown names, an empty value, submitRef with submit false and the same ref twice are refused before anything runs")
    func arguments() async throws {
        let (rig, _) = try await rig([Self.item("stand-in/a", title: "Login A")])
        for (arguments, message) in [
            (["account": Value.string("x")], "sign_in takes item, usernameRef, passwordRef, submit, submitRef and tab, not account"),
            (["item": ""], "item is empty; leave it out instead"),
            (["submit": false, "submitRef": "16"], "submitRef clicks to submit, so it cannot go with submit false"),
            (["usernameRef": "14", "passwordRef": "14"], "usernameRef and passwordRef name the same field"),
            (["submit": "yes"], "submit must be true or false"),
        ] as [([String: Value], String)] {
            await #expect(throws: EngineError.invalidRequest(message)) { try await rig.call(arguments) }
        }
        #expect(await rig.engine.signInFormRequests.isEmpty && rig.provider.searches == 0)
    }

    // MARK: The lock after the submit

    @Test("a submit that does not move on: the page still holds the fields, so the call clears them, password first, and the lock lifts")
    func failedSignInClears() async throws {
        let (rig, tab) = try await rig([Self.item("stand-in/a", title: "Login A")])
        await rig.engine.script([PageEngine.ScriptedAction(result: .success(Self.pressed())), PageEngine.ScriptedAction(result: .success(Self.cleared())),
                                 PageEngine.ScriptedAction(result: .success(Self.cleared()))])
        await rig.engine.queueFillLocks([FillLock(tab: tab), nil])
        let reply = try await rig.call()
        #expect(!reply.isError, "\(reply)")
        #expect(reply.outcome.hasSuffix("The sign-in did not move on within the settle time: after the submit the page still held the filled "
            + "fields and loaded no new page (a wrong password, a captcha, a step on the same page, or a slow sign-in still running), "
            + "so Offstage cleared them; read the page to see what it says."))
        #expect(reply.details.contains("cleared: the filled fields (ref 14 and ref 15), so the fill lock lifted"))
        #expect(await rig.engine.performs.map(\.action) == [
            .press(keys: "Enter", target: .ref("15")),
            .fill(.ref("15"), text: "", replacing: true), .fill(.ref("14"), text: "", replacing: true),
        ])
        #expect(await rig.engine.fillLockQueries == 2)
    }

    @Test("a field that cannot be cleared leaves the lock held, and the reply says which and why")
    func clearFails() async throws {
        let (rig, tab) = try await rig([Self.item("stand-in/a", title: "Login A")])
        await rig.engine.script([PageEngine.ScriptedAction(result: .success(Self.pressed())),
                                 PageEngine.ScriptedAction(result: .failure(.staleRef("15", reason: .elementGone))),
                                 PageEngine.ScriptedAction(result: .success(Self.cleared()))])
        await rig.engine.queueFillLocks([FillLock(tab: tab), FillLock(tab: tab)])
        let reply = try await rig.call()
        #expect(reply.outcome.hasSuffix("so Offstage cleared them, but the page is still fill-locked (see the cleared line)."), "\(reply)")
        #expect(reply.details.contains { $0.hasPrefix("cleared: not every filled field could be cleared, so the fill lock holds")
            && $0.contains("the password field (ref 15): fill failed: target not found") })
    }

    @Test("a page that empties or removes its form after the submit, with no load, has moved on in place: nothing is cleared")
    func movedOnInPlace() async throws {
        let (rig, _) = try await rig([Self.item("stand-in/a", title: "Login A")])
        await rig.engine.script([PageEngine.ScriptedAction(result: .success(Self.pressed()))])
        let reply = try await rig.call()
        #expect(!reply.isError && reply.outcome.hasSuffix("The page did not load a new page, and no field holds the filled values any more "
            + "(it moved on in place); read it to see where it is."), "\(reply)")
        #expect(await rig.engine.performs.count == 1)
        #expect(await rig.engine.fillLockQueries == 1)
    }

    @Test("a form inside a frame that leaves its fields after the submit, with no load of the page: the reply says its frame moved on (ofs-285.1)")
    func frameMovedOn() async throws {
        let (rig, _) = try await rig([Self.item("stand-in/a", title: "Login A")],
                                     form: .found(SignInForm(username: "5_1_14", password: "5_1_15", origin: Self.frameOrigin, isMainFrame: false)))
        await rig.engine.script([PageEngine.ScriptedAction(result: .success(Self.pressed()))])
        let reply = try await rig.call()
        #expect(!reply.isError && reply.outcome.hasSuffix("The page did not load a new page, and no field holds the filled values any more "
            + "(its sign-in frame moved on or loaded another page); read it to see where it is."), "\(reply)")
        #expect(reply.details.contains { $0.hasPrefix("frame origin: ") && $0.contains("a frame inside the page") }, "\(reply.details)")
    }

    @Test("a first step with a username field alone: the username goes in and is submitted, and with no load it is left for the next step")
    func usernameStep() async throws {
        let (rig, tab) = try await rig([Self.item("stand-in/a", title: "Login A")],
                                       form: .found(SignInForm(username: "14", password: nil, origin: Self.frameOrigin, isMainFrame: true)))
        await rig.engine.script([PageEngine.ScriptedAction(result: .success(Self.pressed()))])
        await rig.engine.queueFillLocks([FillLock(tab: tab)])
        let reply = try await rig.call()
        #expect(!reply.isError, "\(reply)")
        #expect(reply.outcome == "Filled the username of the saved login \"Login A\" and pressed Enter in the username field to submit. The page "
            + "did not load a new page after the username went in. If it now asks for the password, call sign_in again with item \"stand-in/a\".")
        #expect(await rig.engine.performs.map(\.action) == [.press(keys: "Enter", target: .ref("14"))], "the username is not cleared")
        #expect(rig.provider.resolved == [.username])
    }

    @Test("a login without a username fills the password alone and says so")
    func noUsername() async throws {
        let (rig, _) = try await rig([Self.item("stand-in/a", title: "Login A", username: nil)])
        await rig.engine.script([PageEngine.ScriptedAction(result: .success(Self.pressed()), load: next.url)])
        let reply = try await rig.call()
        #expect(!reply.isError && reply.outcome.hasPrefix("Filled the password of the saved login \"Login A\" and pressed Enter in the password field"), "\(reply)")
        #expect(reply.details.contains("username: the saved login has no username, so the username field was left as it was"))
        #expect(rig.provider.resolved == [.password])
    }

    // MARK: A pending approval (ofs-ml8.7)

    /// The call's needs-you marks (`HumanWait`), in order, as the connection would set them.
    final class Marks: Sendable {
        private let values = Mutex<[Bool]>([])
        func record(_ waiting: Bool) { values.withLock { $0.append(waiting) } }
        var all: [Bool] { values.withLock { $0 } }
    }

    private func marked(_ body: () async throws -> ToolReply) async throws -> (ToolReply, [Bool]) {
        let marks = Marks()
        let reply = try await HumanWait.$mark.withValue({ marks.record($0) }) { try await body() }
        return (reply, marks.all)
    }

    @Test("a fill that waits for the person's approval in the password manager is marked needs you meanwhile, fills once it comes, and the reply says it waited")
    func approvalPendingThenApproved() async throws {
        let (rig, _) = try await rig([Self.item("stand-in/a", title: "Login A")])
        rig.provider.pendApproval(for: .milliseconds(1_300))
        await rig.engine.script([PageEngine.ScriptedAction(result: .success(Self.pressed()), load: next.url)])
        let (reply, marks) = try await marked { try await rig.call(["item": "stand-in/a"]) }
        #expect(!reply.isError, "\(reply)")
        #expect(reply.details.contains { $0.hasPrefix("approval: waited ") && $0.hasSuffix("to approve Offstage in the password manager; approved") },
                "\(reply.details)")
        #expect(marks == [true, false], "needs you while the approval was pending, then working again: \(marks)")
        #expect(rig.provider.resolved.contains(.password))
    }

    @Test("a fill whose approval never comes says approval timed out, and that it was waiting for the person")
    func approvalPendingTimesOut() async throws {
        let (rig, _) = try await rig([Self.item("stand-in/a", title: "Login A")])
        rig.provider.pendApproval(for: .milliseconds(500), then: .approvalRequired("approve Offstage in 1Password"))
        let reply = try await rig.call(["item": "stand-in/a"])
        #expect(reply.isError && reply.outcome.hasPrefix("approval_required: approval timed out; approve Offstage in 1Password"), "\(reply)")
        #expect(reply.details.contains { $0.hasPrefix("approval: waiting for the person to approve Offstage") }, "\(reply.details)")
        #expect(!rig.provider.resolved.contains(.password))
    }

    @Test("a refused approval keeps the password manager's words, not \"approval timed out\", and says it was not approved")
    func approvalRefused() async throws {
        let (rig, _) = try await rig([Self.item("stand-in/a", title: "Login A")])
        rig.provider.pendApproval(for: .milliseconds(1_200), then: .approvalRequired("approve Offstage in 1Password"), end: .refused)
        let reply = try await rig.call(["item": "stand-in/a"])
        #expect(reply.isError && reply.outcome.hasPrefix("approval_required: approve Offstage in 1Password (while filling"), "\(reply)")
        #expect(reply.details.contains { $0.hasPrefix("approval: waited ") && $0.hasSuffix("in the password manager; not approved") },
                "\(reply.details)")
    }

    @Test("a call that never waits has no approval line and is never marked, even while the provider's state needs approval")
    func noApprovalLine() async throws {
        let (rig, _) = try await rig([Self.item("stand-in/a", title: "Login A")])
        // Another account unused, or this one idle nine minutes: the state says needs approval, but this call waits on nobody.
        rig.provider.report(.needsApproval("account 1 ready; account 2 needs approval: no approval yet"))
        let (reply, marks) = try await marked { try await rig.call(["item": "stand-in/a"]) }
        #expect(!reply.details.contains { $0.hasPrefix("approval:") }, "\(reply.details)")
        #expect(marks.isEmpty, "\(marks)")
    }

    @Test("a wait shorter than the grace (a read that only might have asked) is no wait for the person")
    func briefWaitIsNone() async throws {
        let (rig, _) = try await rig([Self.item("stand-in/a", title: "Login A")])
        rig.provider.pendApproval(for: .milliseconds(100))
        let (reply, marks) = try await marked { try await rig.call(["item": "stand-in/a"]) }
        #expect(!reply.details.contains { $0.hasPrefix("approval:") }, "\(reply.details)")
        #expect(marks.isEmpty, "\(marks)")
    }

    // MARK: Errors and redaction

    @Test("a provider refusal during the fill is its kind, with the provider's instruction only for the kinds that are one")
    func fillErrors() async throws {
        let (rig, _) = try await rig([Self.item("stand-in/a", title: "Login A")])
        rig.provider.failResolve(.approvalRequired("approve Offstage in the password manager"))
        let approval = try await rig.call(["item": "stand-in/a"])
        #expect(approval.isError && approval.outcome == "approval_required: approve Offstage in the password manager (while filling the "
            + "username); nothing was filled.", "\(approval)")
        rig.provider.failResolve(.unavailable("the file at a private path is broken"))
        let unavailable = try await rig.call(["item": "stand-in/a"])
        #expect(unavailable.isError && unavailable.outcome.hasPrefix("unavailable: the password manager cannot be used now;"))
        #expect(!unavailable.outcome.contains("private path"))
        rig.provider.failResolve(nil)
        let unknown = try await rig.call(["item": "stand-in/none"])
        #expect(unknown.isError && unknown.outcome.hasPrefix("not_found: \"stand-in/none\" is not in the password manager"), "\(unknown)")
        #expect(await rig.engine.performs.isEmpty)
    }

    @Test("a password the field does not keep, after the username went in: the category, and both fields are cleared, the password (which may hold part of the value) first, so the lock lifts")
    func passwordFailsAfterUsername() async throws {
        let (rig, tab) = try await rig([Self.item("stand-in/a", title: "Login A")])
        await rig.engine.failSecretFills([nil, .actionFailed(SecretActionFailure.notAccepted.message)])
        await rig.engine.script([PageEngine.ScriptedAction(result: .success(Self.cleared())), PageEngine.ScriptedAction(result: .success(Self.cleared()))])
        await rig.engine.queueFillLocks([FillLock(tab: tab), nil])
        let reply = try await rig.call()
        #expect(reply.isError && reply.outcome == "fill failed: value not accepted.", "\(reply)")
        #expect(reply.details.contains("password field: failed"))
        #expect(reply.details.contains("cleared: the filled fields (ref 14 and ref 15), so the fill lock lifted"), "\(reply.details)")
        #expect(await rig.engine.performs.map(\.action) == [.fill(.ref("15"), text: "", replacing: true), .fill(.ref("14"), text: "", replacing: true)],
                "no submit; the failed password field, then the username, cleared")
    }

    @Test("a field that failed before anything was sent (the provider refused it) is not cleared; only what went in is")
    func refusedFieldNotCleared() async throws {
        let (rig, tab) = try await rig([Self.item("stand-in/a", title: "Login A")])
        await rig.engine.failSecretFills([nil, .actionFailed(SecretActionFailure.frameChanged.message)])
        await rig.engine.script([PageEngine.ScriptedAction(result: .success(Self.cleared()))])
        await rig.engine.queueFillLocks([FillLock(tab: tab), nil])
        let reply = try await rig.call()
        #expect(reply.isError && reply.outcome == "fill failed: the frame changed before the fill.", "\(reply)")
        #expect(reply.details.contains("cleared: the filled fields (ref 14), so the fill lock lifted"), "\(reply.details)")
        #expect(await rig.engine.performs.map(\.action) == [.fill(.ref("14"), text: "", replacing: true)])
    }

    @Test("a submit that could not be sent (Enter failed) clears the filled fields, password first, and says to call again with submitRef")
    func submitFailsClears() async throws {
        let (rig, tab) = try await rig([Self.item("stand-in/a", title: "Login A")])
        await rig.engine.script([PageEngine.ScriptedAction(result: .failure(.timedOut(operation: "key press"))),
                                 PageEngine.ScriptedAction(result: .success(Self.cleared())), PageEngine.ScriptedAction(result: .success(Self.cleared()))])
        await rig.engine.queueFillLocks([FillLock(tab: tab), nil])
        let reply = try await rig.call()
        #expect(reply.isError, "\(reply)")
        #expect(reply.outcome == "Filled the username and the password of the saved login \"Login A\". Did not submit: pressing Enter failed (see "
            + "the submit line), so Offstage cleared the filled fields; call sign_in again with submitRef set to the form's submit button "
            + "(from a snapshot read).", "\(reply.outcome)")
        #expect(reply.details.contains("cleared: the filled fields (ref 14 and ref 15), so the fill lock lifted"), "\(reply.details)")
        #expect(await rig.engine.performs.map(\.action) == [
            .press(keys: "Enter", target: .ref("15")),
            .fill(.ref("15"), text: "", replacing: true), .fill(.ref("14"), text: "", replacing: true),
        ])

        // A click at submitRef that fails does the same.
        await rig.engine.script([PageEngine.ScriptedAction(result: .failure(.notActionable(NotActionable(ref: "16", finding: .disabled, waited: .seconds(5), attempts: 12)))),
                                 PageEngine.ScriptedAction(result: .success(Self.cleared())), PageEngine.ScriptedAction(result: .success(Self.cleared()))])
        await rig.engine.queueFillLocks([FillLock(tab: tab), nil])
        let clicked = try await rig.call(["submitRef": "16"])
        #expect(clicked.isError && clicked.outcome.contains("Did not submit: clicking ref 16 failed (see the submit line), so Offstage cleared "
            + "the filled fields"), "\(clicked.outcome)")
    }

    @Test("the password and the resolved username are in no reply, even where the next page shows them")
    func nothingEchoed() async throws {
        let (rig, _) = try await rig([Self.item("stand-in/a", title: "Login A")])
        let echo = PageEngine.Page(url: URL(string: "\(Self.origin)/welcome.html?u=\(Self.username)&p=\(Self.password)")!,
                                   title: "Welcome \(Self.username) (\(Self.password))", text: "fx")
        await rig.engine.serve(echo)
        await rig.engine.script([PageEngine.ScriptedAction(result: .success(Self.pressed()), load: echo.url)])
        let rendered = try await rig.rendered()
        expectNoSecret(rendered.text)
        #expect(!rendered.text.contains(Self.username), "the resolved username is redacted from the call's reply")
        #expect(rendered.text.contains("[redacted]"))
    }

    @Test("without a credential provider the router has no sign_in, and with several agent tabs a call naming none is refused")
    func wiring() async throws {
        let engine = PageEngine()
        let ledger = AttachmentLedger()
        let registry = SessionRegistry(engine: engine, ledger: ledger)
        let attachment = ledger.attach(.fake(session: "claude-no-provider", reconnect: false))
        let caller = CallerIdentity(claudeSessionID: "claude-no-provider", projectDirectory: "/work", connectionID: attachment.connectionID)
        let bare = try await ToolRouter.standard(engine: engine, tabs: registry).run(ToolCall(tool: .signIn, arguments: [:], caller: caller))
        #expect(bare.isError && bare.outcome == "The sign_in tool is not implemented yet.")

        let (rig, _) = try await rig([Self.item("stand-in/a", title: "Login A")])
        _ = try await rig.router.run(ToolCall(tool: .tabs, arguments: ["action": "new", "url": .string(start.url.absoluteString)], caller: rig.caller))
        _ = try await rig.router.run(ToolCall(tool: .tabs, arguments: ["action": "new", "url": .string(start.url.absoluteString)], caller: rig.caller))
        await #expect(throws: TabRequiredRefusal.self) { try await rig.call() }
        #expect(await rig.engine.signInFormRequests.isEmpty)
    }
}
