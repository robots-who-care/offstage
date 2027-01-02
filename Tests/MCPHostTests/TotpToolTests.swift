import Credentials
import Foundation
import MCP
@testable import MCPTools
import OffstageEngine
import Synchronization
import Testing
@testable import MCPHost

/// The fill_totp tool (ofs-57v.9) through the router and the response contract, over a scripted engine and a stand-in
/// credential provider whose codes follow an injected clock: the field's frame and its origin, the choice of login, the
/// per-key fill request (never a paste), the rollover wait, the Enter that submits and the lock afterward, the errors as
/// categories, and no code in any reply.
@Suite("the fill_totp tool")
struct TotpToolTests {
    private static let origin = "http://localhost:18462"
    private let start = PageEngine.Page(url: URL(string: "\(Self.origin)/totp-single.html")!, title: "Fixture code", text: "fx-code")
    private let next = PageEngine.Page(url: URL(string: "\(Self.origin)/totp-single.html?verified=1")!, title: "Fixture verified", text: "fx-in")
    private static let frameOrigin = CredentialOrigin(url: URL(string: origin)!)!
    private static let form = SignInForm(username: "21", password: nil, origin: frameOrigin, isMainFrame: true)

    /// A clock that only moves when the tool sleeps: the date is `epoch` plus what has passed.
    final class StepClock: CredentialClock {
        private struct State: Sendable {
            var elapsed: Duration = .zero
            var sleeps: [Duration] = []
        }

        private let state = Mutex(State())
        private let epoch: TimeInterval

        init(epoch: TimeInterval) { self.epoch = epoch }

        var sleeps: [Duration] { state.withLock { $0.sleeps } }
        func now() -> Duration { state.withLock { $0.elapsed } }
        func sleep(until deadline: Duration) async throws {
            state.withLock { state in
                state.sleeps.append(deadline - state.elapsed)
                state.elapsed = max(state.elapsed, deadline)
            }
        }

        func currentDate() -> Date {
            let elapsed = state.withLock { $0.elapsed }
            return Date(timeIntervalSince1970: epoch + Double(elapsed.components.seconds) + Double(elapsed.components.attoseconds) / 1e18)
        }
    }

    /// Items with a code that is the 30 s period's number, so a code of one period differs from the next's. Nothing real.
    final class StandInProvider: CredentialProvider {
        struct Item: Sendable {
            var id: String
            var title: String
            var origins: [CredentialOrigin]
            var hasCode: Bool? = true
            var account: String?
        }

        private struct State: Sendable {
            var items: [Item] = []
            var unanswered: [UnansweredAccount] = []
            var searchError: CredentialError?
            var codeError: CredentialError?
            var approvalWait: Duration?
            var approvalError: CredentialError?
            var approvalEnd: ApprovalWaitReport.End = .answered
            var searches = 0
            var codeAsks = 0
            var passwordsResolved = 0
        }

        private let store = Mutex(State())
        private let clock: any CredentialClock
        let name = "stand-in"

        init(_ items: [Item] = [], clock: any CredentialClock) {
            self.clock = clock
            store.withLock { $0.items = items }
        }

        func setUnanswered(_ accounts: [UnansweredAccount]) { store.withLock { $0.unanswered = accounts } }
        func failSearch(_ error: CredentialError?) { store.withLock { $0.searchError = error } }
        func failCode(_ error: CredentialError?) { store.withLock { $0.codeError = error } }
        /// A pending approval (ofs-ml8.7): the next code call reports a wait on the person to the calling task for `wait`, as the
        /// app's provider does, then answers, or throws `error`; the wait ends `end` (by default answered, or timed out with
        /// an error).
        func pendApproval(for wait: Duration?, then error: CredentialError? = nil, end: ApprovalWaitReport.End? = nil) {
            store.withLock { $0.approvalWait = wait; $0.approvalError = error; $0.approvalEnd = end ?? (error == nil ? .answered : .timedOut) }
        }
        var searches: Int { store.withLock { $0.searches } }
        var codeAsks: Int { store.withLock { $0.codeAsks } }

        /// The code for the 30 s period that holds `date`.
        static func code(at date: Date) -> String {
            String(format: "%06d", 100_000 + Int(date.timeIntervalSince1970 / 30) % 800_000)
        }

        func state() -> CredentialProviderState { .ready }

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
                CredentialCandidate(id: CredentialItemID(rawValue: item.id), title: item.title, websites: [], username: "fx-user",
                                    hasOneTimeCode: item.hasCode, account: item.account)
            }
            return CandidateSearch(candidates: matching, unanswered: unanswered)
        }

        func resolve(_ request: SecretRequest) async throws(CredentialError) -> SecretValue {
            store.withLock { $0.passwordsResolved += 1 }
            throw .notFound("fill_totp asks for no field")
        }

        func oneTimeCode(for item: CredentialItemID, boundTo origin: CredentialOrigin) async throws(CredentialError) -> OneTimeCode {
            let (items, error) = store.withLock { state in
                state.codeAsks += 1
                return (state.items, state.codeError)
            }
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
            guard let found = items.first(where: { $0.id == item.rawValue }) else { throw .notFound("no such item") }
            guard found.origins.contains(origin) else { throw .originMismatch(origin: origin, itemWebsites: ["localhost:*"]) }
            return OneTimeCode(code: SecretValue(Self.code(at: clock.currentDate())), period: .seconds(30))
        }
    }

    private static func item(_ id: String, title: String, hasCode: Bool? = true, account: String? = nil,
                             origin: CredentialOrigin = frameOrigin) -> StandInProvider.Item {
        StandInProvider.Item(id: id, title: title, origins: [origin], hasCode: hasCode, account: account)
    }

    /// 10 s into a 30 s period: 20 s left, no wait. And 27 s in: 3 s left, which waits.
    private static let midPeriod: TimeInterval = 1_700_000_010
    private static let nearEnd: TimeInterval = 1_700_000_037

    private struct Rig {
        let engine = PageEngine()
        let clock: StepClock
        let provider: StandInProvider
        let redaction = RedactionSet()
        let registry: SessionRegistry
        let caller: CallerIdentity
        let tool: TotpTool
        let router: ToolRouter
        let handler: ContractToolHandler

        init(_ items: [StandInProvider.Item], epoch: TimeInterval) {
            clock = StepClock(epoch: epoch)
            provider = StandInProvider(items, clock: clock)
            let ledger = AttachmentLedger()
            registry = SessionRegistry(engine: engine, ledger: ledger)
            let attachment = ledger.attach(.fake(session: "claude-totp", reconnect: false))
            caller = CallerIdentity(claudeSessionID: "claude-totp", projectDirectory: "/work", connectionID: attachment.connectionID)
            let redaction = self.redaction
            let registering = RegisteringCredentialProvider(provider) { value, retention in
                redaction.registerResolved(value.revealedString(), keptFor: retention.duration)
            }
            tool = TotpTool(engine: engine, tabs: registry, provider: registering, clock: clock)
            router = ToolRouter.standard(engine: engine, tabs: registry, credentials: registering)
            handler = ContractToolHandler(runner: router, contract: ResponseContract(redaction: redaction))
        }

        func call(_ arguments: [String: Value] = ["ref": "21"]) async throws -> ToolReply {
            try await tool.run(ToolCall(tool: .fillTotp, arguments: arguments, caller: caller))
        }

        func rendered(_ arguments: [String: Value] = ["ref": "21"]) async throws -> (text: String, isError: Bool) {
            let result = try await handler.handle(ToolCall(tool: .fillTotp, arguments: arguments, caller: caller))
            let text = result.content.compactMap { if case .text(let text, _, _) = $0 { text } else { nil } }.joined(separator: "\n")
            return (text, result.isError ?? false)
        }

        func tab() async throws -> TabID { try await registry.resolveTab(for: caller, requested: nil).tab }
    }

    private func makeRig(_ items: [StandInProvider.Item], epoch: TimeInterval = TotpToolTests.midPeriod,
                     form: SignInFormSearch = .found(TotpToolTests.form)) async throws -> (Rig, TabID) {
        let rig = Rig(items, epoch: epoch)
        await rig.engine.serve(start)
        await rig.engine.serve(next)
        _ = try await rig.router.run(ToolCall(tool: .navigate, arguments: ["url": .string(start.url.absoluteString)], caller: rig.caller))
        await rig.engine.answerSignInForm(.success(form))
        return (rig, try await rig.tab())
    }

    private static func pressed() -> ActionOutcome { ActionOutcome(summary: "pressed", route: .spi) }
    private static func cleared() -> ActionOutcome { ActionOutcome(summary: ActionOutcome.filledSummary, route: .spi) }
    private static func codeNow(_ epoch: TimeInterval) -> String { StandInProvider.code(at: Date(timeIntervalSince1970: epoch)) }

    // MARK: The person's hand-back (ofs-ml8.4)

    @Test("a code that finds the person holding the page waits for the hand-back within the field's limit, then is typed, and the reply says it waited")
    func waitsForHandBack() async throws {
        let (rig, tab) = try await makeRig([Self.item("stand-in/a", title: "Login A")])
        await rig.engine.personHoldsPage(for: .seconds(70))
        await rig.engine.queueFillLocks([FillLock(tab: tab)])
        await rig.engine.script([PageEngine.ScriptedAction(result: .success(Self.pressed()), load: next.url)])
        let reply = try await rig.call()
        #expect(!reply.isError, "\(reply)")
        #expect(reply.details.last == "Waited 1 min 10 s for the person to hand the page back before filling.", "\(reply.details)")
        #expect(await rig.engine.handBackLimits == [TotpTool.fieldTimeout])
        #expect(rig.provider.codeAsks == 1)
    }

    @Test("a code refused after the hand-back wait tells the lease once; one that goes in tells it nothing")
    func refusalCountsInTheLease() async throws {
        let (rig, tab) = try await makeRig([Self.item("stand-in/a", title: "Login A")])
        let refusals = Mutex(0)
        await rig.engine.personHoldsPage(for: TotpTool.fieldTimeout + .seconds(1))
        let refused = try await LeaseRefusals.$counter.withValue({ refusals.withLock { $0 += 1 } }) { try await rig.call() }
        #expect(refused.isError, "\(refused)")
        #expect(refusals.withLock { $0 } == 1)
        await rig.engine.personHoldsPage(for: nil)
        await rig.engine.queueFillLocks([FillLock(tab: tab)])
        await rig.engine.script([PageEngine.ScriptedAction(result: .success(Self.pressed()), load: next.url)])
        let typed = try await LeaseRefusals.$counter.withValue({ refusals.withLock { $0 += 1 } }) { try await rig.call() }
        #expect(!typed.isError, "\(typed)")
        #expect(refusals.withLock { $0 } == 1)
    }

    // MARK: One match

    @Test("one matching login: the code is asked for the frame's origin, typed per key into the ref, Enter submits, and the next page loads")
    func oneMatch() async throws {
        let (rig, tab) = try await makeRig([Self.item("stand-in/a", title: "Login A")])
        await rig.engine.queueFillLocks([FillLock(tab: tab)])
        await rig.engine.script([PageEngine.ScriptedAction(result: .success(Self.pressed()), load: next.url)])
        let reply = try await rig.call()
        #expect(!reply.isError, "\(reply)")
        #expect(reply.outcome == "Typed the one-time code of the saved login \"Login A\" and pressed Enter in the field to submit. "
            + "The page then loaded a new page.")
        #expect(reply.details.prefix(4) == [
            "login: item \"stand-in/a\", title \"Login A\"", "code field: ref 21", "frame origin: \(Self.origin)",
            "submit: pressed Enter in the code field (ref 21), the form's implicit submission, as a person's Enter",
        ])
        let fills = await rig.engine.secretFills
        #expect(fills.map(\.request) == [SecretFillRequest.oneTimeCode(target: .ref("21"), item: CredentialItemID(rawValue: "stand-in/a"))])
        #expect(fills.first?.request.entry == .perKey && fills.first?.request.oneTimeCode == true, "typed per key, never pasted")
        #expect(fills.allSatisfy { $0.tab == tab && $0.timeout == TotpTool.fieldTimeout && $0.resolvedLength == 6 })
        #expect(await rig.engine.signInFormRequests == [SignInFormRequest(username: "21")])
        #expect(await rig.engine.performs.map(\.action) == [.press(keys: "Enter", target: .ref("21"))])
        #expect(reply.details.contains("entry: per-key (a one-time-code field, typed per key)"), "\(reply.details)")
        #expect(reply.inputRoute == .spi)
        #expect(reply.page?.url == next.url.absoluteString)
        #expect(rig.provider.searches == 1 && rig.provider.codeAsks == 1 && rig.clock.sleeps.isEmpty)
        let code = Self.codeNow(Self.midPeriod)
        #expect(!(try await rig.rendered()).text.contains(code), "the code is in a reply")
    }

    @Test("an item given by id needs no search; submit false and submitRef")
    func submitChoices() async throws {
        let (rig, tab) = try await makeRig([Self.item("stand-in/a", title: "Login A")])
        await rig.engine.queueFillLocks([FillLock(tab: tab)])
        await rig.engine.script([PageEngine.ScriptedAction(result: .success(ActionOutcome(summary: "clicked", route: .spi)), load: next.url)])
        let clicked = try await rig.call(["ref": "21", "item": "stand-in/a", "submitRef": "30"])
        #expect(!clicked.isError && clicked.outcome.contains("and clicked ref 30 to submit. The page then loaded a new page."), "\(clicked)")
        #expect(await rig.engine.performs.last?.action == .click(.ref("30")))
        #expect(rig.provider.searches == 0, "a fill by id asks for no list")

        await rig.engine.queueFillLocks([FillLock(tab: tab)])
        let before = await rig.engine.performs.count
        let unsent = try await rig.call(["ref": "21", "item": "stand-in/a", "submit": false])
        #expect(!unsent.isError && unsent.outcome == "Typed the one-time code of the saved login. Not submitted (submit false): submit the form yourself.", "\(unsent)")
        #expect(await rig.engine.performs.count == before, "no key and no click without submit")
    }

    @Test("a page that moved on by itself at the last digit gets no Enter, and a summary of filled, not verified counts as typed")
    func movedOnAndUnverified() async throws {
        let (rig, _) = try await makeRig([Self.item("stand-in/a", title: "Login A")])
        // No lock after the fill (the page left the document as the code's last digit went in): nothing is pressed.
        let reply = try await rig.call()
        #expect(!reply.isError && reply.outcome == "Typed the one-time code of the saved login \"Login A\". " + Self.acted, "\(reply)")
        #expect(await rig.engine.performs.isEmpty, "no Enter went to a page that moved on")
        #expect(await rig.engine.filledFieldsAsks == 1, "the fields were asked what became of them")
    }

    // MARK: A page that acts by itself (ofs-m0j)

    private static let acted = "The page acted on the code by itself after its last digit, so Offstage sent no submit of its own."

    @Test("a page that submits the code itself at the last digit and loads the next page: its answer is waited for first, no Enter, and the fields are not asked")
    func submittedByPage() async throws {
        let (rig, _) = try await makeRig([Self.item("stand-in/a", title: "Login A")])
        await rig.engine.loadDuringNextSecretFill(next.url)
        let settled = await rig.engine.settleRequests.count
        let reply = try await rig.call()
        #expect(!reply.isError, "\(reply)")
        #expect(reply.outcome == "Typed the one-time code of the saved login \"Login A\". " + Self.acted + " The page then loaded a new page.")
        #expect(reply.details.contains("submit: none needed: the page acted on the code by itself after its last digit"), "\(reply.details)")
        #expect(await rig.engine.performs.isEmpty, "no Enter, no clear")
        #expect(await rig.engine.settleRequests.count == settled + 1, "one settle: the page's own answer")
        #expect(await rig.engine.fillLockQueries == 1)
        #expect(await rig.engine.filledFieldsAsks == 0)
        #expect(reply.page?.url == next.url.absoluteString)
    }

    @Test("a page that empties the code field by itself with no new page rejected the code: code_rejected, an error, nothing cleared or pressed")
    func emptiedByPage() async throws {
        let (rig, _) = try await makeRig([Self.item("stand-in/a", title: "Login A")])
        await rig.engine.setFilledFieldsState(.emptied)
        let reply = try await rig.call()
        #expect(reply.isError, "\(reply)")
        #expect(reply.outcome == TotpTool.rejectedCategory + " Typed the one-time code of the saved login \"Login A\". " + Self.acted + " "
            + TotpTool.rejectedSentence, "\(reply)")
        #expect(await rig.engine.performs.isEmpty, "the page is left as it is")
        #expect(await rig.engine.filledFieldsAsks == 1)
        let rendered = try await rig.rendered()
        #expect(rendered.isError && rendered.text.hasPrefix("code_rejected: the page did not take the code."), "\(rendered.text)")
        #expect(!rendered.text.contains(Self.codeNow(Self.midPeriod)))

        // After an Enter of Offstage's own, the same: the lock held until the submit, then the page emptied the field.
        let (pressed, tab) = try await makeRig([Self.item("stand-in/a", title: "Login A")])
        await pressed.engine.queueFillLocks([FillLock(tab: tab), nil])
        await pressed.engine.script([PageEngine.ScriptedAction(result: .success(Self.pressed()))])
        await pressed.engine.setFilledFieldsState(.emptied)
        let before = await pressed.engine.settleRequests.count
        let afterEnter = try await pressed.call()
        #expect(afterEnter.isError && afterEnter.outcome.hasPrefix(TotpTool.rejectedCategory + " Typed the one-time code")
            && afterEnter.outcome.hasSuffix("and pressed Enter in the field to submit. " + TotpTool.rejectedSentence), "\(afterEnter)")
        #expect(await pressed.engine.performs.map(\.action) == [.press(keys: "Enter", target: .ref("21"))], "pressed once, nothing cleared")
        #expect(await pressed.engine.settleRequests.count == before + 2, "the page's own answer, then the submit's")
    }

    @Test("a fill the page emptied before it could be read back fails as value not accepted and says the page rejected the code")
    func emptiedBeforeReadBack() async throws {
        let (rig, _) = try await makeRig([Self.item("stand-in/a", title: "Login A")])
        await rig.engine.failSecretFills([.actionFailed(SecretActionFailure.notAccepted.message)])
        await rig.engine.setFilledFieldsState(.emptied)
        let reply = try await rig.call()
        #expect(reply.isError && reply.outcome == "fill failed: value not accepted. " + TotpTool.rejectedSentence, "\(reply)")
        #expect(await rig.engine.performs.isEmpty, "nothing to clear")
    }

    @Test("a page that takes the code field away with no new page moved on in place: no error")
    func goneInPlace() async throws {
        let (rig, _) = try await makeRig([Self.item("stand-in/a", title: "Login A")])
        await rig.engine.setFilledFieldsState(.gone)
        let reply = try await rig.call()
        #expect(!reply.isError && reply.outcome == "Typed the one-time code of the saved login \"Login A\". " + Self.acted
            + " The code field then left the page with no new page loaded: the page took the code and moved on in place; read it to see "
            + "where it is.", "\(reply)")
        #expect(await rig.engine.performs.isEmpty)
    }

    @Test("a field still held after the page's answer gets Enter; one the page still holds after it is cleared, and the fields are not asked")
    func heldGetsEnter() async throws {
        let (rig, tab) = try await makeRig([Self.item("stand-in/a", title: "Login A")])
        await rig.engine.queueFillLocks([FillLock(tab: tab), FillLock(tab: tab), nil])
        await rig.engine.script([PageEngine.ScriptedAction(result: .success(Self.pressed())), PageEngine.ScriptedAction(result: .success(Self.cleared()))])
        await rig.engine.setFilledFieldsState(.emptied)
        let reply = try await rig.call()
        #expect(!reply.isError && reply.outcome.contains("The code did not take within the settle time"), "\(reply)")
        #expect(await rig.engine.filledFieldsAsks == 0, "a held lock is cleared, not asked about")
    }

    // MARK: Choosing

    @Test("several logins that may have a code are listed, one known to have none is left out, and nothing is typed; then by id")
    func severalMatches() async throws {
        let (rig, _) = try await makeRig([
            Self.item("stand-in/a", title: "Login A", account: "personal"), Self.item("stand-in/b", title: "Login B", hasCode: nil, account: "work"),
            Self.item("stand-in/n", title: "No code", hasCode: false),
            Self.item("stand-in/c", title: "Elsewhere", origin: CredentialOrigin(url: URL(string: "https://example.com")!)!),
        ])
        let list = try await rig.call()
        #expect(!list.isError, "\(list)")
        #expect(list.outcome == "choose a login: 2 saved logins that may have a one-time code match \(Self.origin), the code field's frame; "
            + "nothing was typed. Call fill_totp again with item set to the one to use.")
        #expect(list.details.prefix(2) == [
            "login 1: item \"stand-in/a\", title \"Login A\", username \"fx-user\", account \"personal\", one-time code: yes",
            "login 2: item \"stand-in/b\", title \"Login B\", username \"fx-user\", account \"work\"",
        ])
        let none = await rig.engine.secretFills
        #expect(none.isEmpty && rig.provider.codeAsks == 0)
    }

    @Test("none matching, none with a code, and an account not answering are said in categories; nothing is typed")
    func noMatch() async throws {
        let (rig, _) = try await makeRig([Self.item("stand-in/c", title: "Elsewhere", origin: CredentialOrigin(url: URL(string: "https://example.com")!)!)])
        let none = try await rig.call()
        #expect(none.isError && none.outcome == "no_matching_item: no saved login matches \(Self.origin), the code field's frame; nothing was typed.", "\(none)")

        let (second, _) = try await makeRig([Self.item("stand-in/n", title: "No code", hasCode: false)])
        let nocode = try await second.call()
        #expect(nocode.isError && nocode.outcome == "no_matching_item: no saved login with a one-time code matches \(Self.origin), the code field's frame; nothing was typed.", "\(nocode)")

        let (third, _) = try await makeRig([Self.item("stand-in/a", title: "Login A")])
        third.provider.setUnanswered([UnansweredAccount(position: 2, label: "work", error: .approvalRequired("approve it for someone@example.com"))])
        let partial = try await third.call()
        #expect(!partial.isError && partial.outcome.hasPrefix("choose a login: 1 saved login that may have a one-time code matches"), "\(partial)")
        #expect(partial.details.contains("not searched: account 2 \"work\" did not answer (approval_required)"))
        #expect(!partial.details.joined().contains("someone@example.com"))
        third.provider.failSearch(.locked)
        let locked = try await third.call()
        #expect(locked.isError && locked.outcome.hasPrefix("locked: "), "\(locked)")
        let fills = await rig.engine.secretFills
        #expect(fills.isEmpty && second.provider.codeAsks == 0)
    }

    // MARK: Refusals

    @Test("an http frame off this Mac is refused before the provider is asked")
    func httpRefused() async throws {
        let http = CredentialOrigin(url: URL(string: "http://example.com")!)!
        let (rig, _) = try await makeRig([Self.item("stand-in/h", title: "Plain", origin: http)],
                                     form: .found(SignInForm(username: "21", password: nil, origin: http, isMainFrame: true)))
        for arguments in [["ref": Value.string("21")], ["ref": "21", "item": "stand-in/h"]] {
            let reply = try await rig.call(arguments)
            #expect(reply.isError && reply.outcome == "http_refused: the code field's frame is http://example.com, and saved logins go only "
                + "into https pages, or http pages on this Mac (localhost); nothing was typed.", "\(reply)")
        }
        let fills = await rig.engine.secretFills
        #expect(rig.provider.searches == 0 && rig.provider.codeAsks == 0 && fills.isEmpty)
    }

    @Test("an item for another site, given by id, is origin_mismatch with the frame's origin and the item's domains")
    func originMismatch() async throws {
        let (rig, _) = try await makeRig([Self.item("stand-in/other", title: "Other", origin: CredentialOrigin(url: URL(string: "http://localhost:1")!)!)])
        let reply = try await rig.call(["ref": "21", "item": "stand-in/other"])
        #expect(reply.isError && reply.outcome == "origin_mismatch: the login \"stand-in/other\" is not for this frame's origin; the code was not typed.", "\(reply)")
        #expect(reply.details.contains("frame_origin: \(Self.origin)") && reply.details.contains("item_domains: localhost:*"))
        #expect(await rig.engine.performs.isEmpty)
    }

    @Test("a ref that is not a text field, no field, and a frame without an origin are said with refs only")
    func formMisses() async throws {
        let (rig, _) = try await makeRig([Self.item("stand-in/a", title: "Login A")], form: .missing(.notATextField("21")))
        let button = try await rig.call()
        #expect(button.isError && button.outcome.hasPrefix("invalid request: ref 21 is not a field that takes text"), "\(button)")
        await rig.engine.answerSignInForm(.success(.missing(.noFields)))
        let none = try await rig.call()
        #expect(none.isError && none.outcome.hasPrefix("no_code_field: ref 21"), "\(none)")
        await rig.engine.answerSignInForm(.failure(.actionFailed(SecretActionFailure.originMismatch.message)))
        let opaque = try await rig.call()
        #expect(opaque.isError && opaque.outcome.hasPrefix("origin_mismatch: the code field is in a frame with no origin"))
        #expect(rig.provider.searches == 0 && rig.provider.codeAsks == 0)
    }

    @Test("arguments: ref is required; unknown names, an empty value and submitRef with submit false are refused before anything runs")
    func arguments() async throws {
        let (rig, _) = try await makeRig([Self.item("stand-in/a", title: "Login A")])
        for (arguments, message) in [
            ([:], "fill_totp needs ref, the code field's ref from a snapshot read"),
            (["ref": Value.string("21"), "account": "x"], "fill_totp takes ref, item, submit, submitRef and tab, not account"),
            (["ref": "21", "item": ""], "item is empty; leave it out instead"),
            (["ref": "21", "submit": false, "submitRef": "30"], "submitRef clicks to submit, so it cannot go with submit false"),
        ] as [([String: Value], String)] {
            await #expect(throws: EngineError.invalidRequest(message)) { try await rig.call(arguments) }
        }
        #expect(await rig.engine.signInFormRequests.isEmpty && rig.provider.searches == 0)
    }

    // MARK: The rollover

    @Test("a code with under 5 s left waits for the next one (under 5 s), and the next one is what is typed")
    func rollover() async throws {
        let (rig, tab) = try await makeRig([Self.item("stand-in/a", title: "Login A")], epoch: Self.nearEnd)
        await rig.engine.queueFillLocks([FillLock(tab: tab)])
        await rig.engine.script([PageEngine.ScriptedAction(result: .success(Self.pressed()), load: next.url)])
        let reply = try await rig.call()
        #expect(!reply.isError, "\(reply)")
        #expect(rig.provider.codeAsks == 2, "the near-expired code was dropped and the next asked for")
        let slept = try #require(rig.clock.sleeps.first)
        #expect(rig.clock.sleeps.count == 1 && slept > .seconds(3) && slept < .seconds(5), "\(rig.clock.sleeps)")
        #expect(reply.details.contains("rollover: the code had 3.0 s left, so the call waited 3.2 s for the next one"), "\(reply.details)")
        #expect(await rig.engine.secretFills.first?.resolvedLength == 6)
        let expired = Self.codeNow(Self.nearEnd), fresh = Self.codeNow(Self.nearEnd + 4)
        #expect(expired != fresh)
        let text = try await rig.rendered(["ref": "21", "item": "stand-in/a"]).text
        #expect(!text.contains(expired) && !text.contains(fresh))
    }

    @Test("a code with 4.5 s left waits; one with 5.1 s left is typed at once")
    func noRollover() async throws {
        let (rig, tab) = try await makeRig([Self.item("stand-in/a", title: "Login A")], epoch: 1_700_000_035.5)
        await rig.engine.queueFillLocks([FillLock(tab: tab)])
        await rig.engine.script([PageEngine.ScriptedAction(result: .success(Self.pressed()), load: next.url)])
        _ = try await rig.call()
        #expect(rig.clock.sleeps.count == 1, "4.5 s left waits")
        let (early, tab2) = try await makeRig([Self.item("stand-in/a", title: "Login A")], epoch: 1_700_000_034.9)
        await early.engine.queueFillLocks([FillLock(tab: tab2)])
        await early.engine.script([PageEngine.ScriptedAction(result: .success(Self.pressed()), load: next.url)])
        _ = try await early.call()
        #expect(early.clock.sleeps.isEmpty && early.provider.codeAsks == 1, "5.1 s left does not")
    }

    // MARK: Failures

    @Test("a rejected code fails as value not accepted with no code, clears nothing the page already cleared, and a held lock is cleared")
    func notAccepted() async throws {
        let (rig, tab) = try await makeRig([Self.item("stand-in/a", title: "Login A")])
        await rig.engine.failSecretFills([.actionFailed(SecretActionFailure.notAccepted.message)])
        await rig.engine.queueFillLocks([FillLock(tab: tab), nil])
        await rig.engine.script([PageEngine.ScriptedAction(result: .success(Self.cleared()))])
        let reply = try await rig.call()
        #expect(reply.isError && reply.outcome == "fill failed: value not accepted.", "\(reply)")
        #expect(reply.details.contains { $0.hasPrefix("The page did not keep the code") })
        #expect(reply.details.contains("cleared: the code field (ref 21), so the fill lock lifted"), "\(reply.details)")
        #expect(await rig.engine.performs.map(\.action) == [.fill(.ref("21"), text: "", replacing: true)])
        let code = Self.codeNow(Self.midPeriod)
        #expect(!(try await rig.rendered()).text.contains(code))
        #expect(!"\(reply)".contains(code))
    }

    @Test("a field that keeps part of the code and cannot be cleared: the call asks the engine to let reads through, and says what still holds")
    func stuckFieldLetsReadsThrough() async throws {
        let (rig, tab) = try await makeRig([Self.item("stand-in/a", title: "Login A")])
        await rig.engine.failSecretFills([.actionFailed(SecretActionFailure.notAccepted.message)])
        await rig.engine.queueFillLocks([FillLock(tab: tab), FillLock(tab: tab, reason: .rejectedCode)])
        await rig.engine.script([PageEngine.ScriptedAction(result: .failure(.actionFailed(SecretActionFailure.notAccepted.message)))])
        await rig.engine.setLetsReadsAfterRejectedCode(true)
        let reply = try await rig.call()
        #expect(reply.isError && reply.outcome == "fill failed: value not accepted.", "\(reply)")
        #expect(reply.details.contains { $0.hasPrefix("cleared: the code field could not be cleared, so the fill lock holds for evaluate, "
            + "screenshot, pdf, console, fetch and requests on this page until it loads another page or the field is cleared; read goes "
            + "through, with the field and the code left out; fill failed: ") }, "\(reply.details)")
        #expect(reply.details.contains { $0.hasPrefix("The page did not keep the code") && $0.contains("read the page to see what it says") })
        #expect(await rig.engine.readsAfterRejectedCodeAsks == [tab], "asked once, after the clear failed")
        let code = Self.codeNow(Self.midPeriod)
        #expect(!"\(reply)".contains(code))

        // After a submit that did not take, the same: the outcome says the page reads.
        let (submitted, second) = try await makeRig([Self.item("stand-in/a", title: "Login A")])
        await submitted.engine.queueFillLocks([FillLock(tab: second), FillLock(tab: second), FillLock(tab: second, reason: .rejectedCode)])
        await submitted.engine.script([PageEngine.ScriptedAction(result: .success(Self.pressed())),
                                       PageEngine.ScriptedAction(result: .failure(.actionFailed(SecretActionFailure.notAccepted.message)))])
        await submitted.engine.setLetsReadsAfterRejectedCode(true)
        let taken = try await submitted.call()
        #expect(!taken.isError && taken.outcome.hasSuffix("so Offstage tried to clear it, but the field kept part of the code, so the page "
            + "is still fill-locked for everything but reads (see the cleared line); read the page to see what it says."), "\(taken)")

        // An engine that keeps the whole lock (a page that also holds a password): the old words, reads refused.
        let (strict, third) = try await makeRig([Self.item("stand-in/a", title: "Login A")])
        await strict.engine.failSecretFills([.actionFailed(SecretActionFailure.notAccepted.message)])
        await strict.engine.queueFillLocks([FillLock(tab: third), FillLock(tab: third)])
        await strict.engine.script([PageEngine.ScriptedAction(result: .failure(.actionFailed(SecretActionFailure.notAccepted.message)))])
        let held = try await strict.call()
        #expect(held.details.contains { $0.hasPrefix("cleared: the code field could not be cleared, so the fill lock holds: read, evaluate, "
            + "screenshot, pdf, console, fetch and requests on this page are refused until it loads another page or the field is cleared; "
            + "fill failed: ") }, "\(held.details)")
        #expect(await strict.engine.readsAfterRejectedCodeAsks == [third])
        // A clear that lifts the lock asks nothing.
        let (lifted, _) = try await makeRig([Self.item("stand-in/a", title: "Login A")])
        await lifted.engine.failSecretFills([.actionFailed(SecretActionFailure.notAccepted.message)])
        await lifted.engine.queueFillLocks([FillLock(tab: try await lifted.tab()), nil])
        await lifted.engine.script([PageEngine.ScriptedAction(result: .success(Self.cleared()))])
        _ = try await lifted.call()
        #expect(await lifted.engine.readsAfterRejectedCodeAsks.isEmpty)
    }

    @Test("without a key press the fill fails as input unavailable, with the reason and no code anywhere")
    func noInputRoute() async throws {
        let (rig, _) = try await makeRig([Self.item("stand-in/a", title: "Login A")])
        await rig.engine.failSecretFills([.capabilityUnavailable("no key press", gap: .noInputRoute)])
        let reply = try await rig.call()
        #expect(reply.isError && reply.outcome == "fill failed: input unavailable.", "\(reply)")
        #expect(reply.details.contains { $0.contains("never pasted") && $0.contains("inside a frame") }, "\(reply.details)")
        #expect(await rig.engine.performs.isEmpty, "no paste, no click")
    }

    @Test("a code that waits for the person's approval in the password manager is typed once it comes, and the reply says it waited")
    func approvalPendingThenApproved() async throws {
        let (rig, tab) = try await makeRig([Self.item("stand-in/a", title: "Login A")])
        rig.provider.pendApproval(for: .milliseconds(1_300))
        await rig.engine.queueFillLocks([FillLock(tab: tab)])
        await rig.engine.script([PageEngine.ScriptedAction(result: .success(Self.pressed()), load: next.url)])
        let reply = try await rig.call()
        #expect(!reply.isError, "\(reply)")
        #expect(reply.details.contains { $0.hasPrefix("approval: waited ") && $0.hasSuffix("to approve Offstage in the password manager; approved") },
                "\(reply.details)")
    }

    @Test("a code whose approval never comes says approval timed out, and that it was waiting for the person")
    func approvalPendingTimesOut() async throws {
        let (rig, _) = try await makeRig([Self.item("stand-in/a", title: "Login A")])
        rig.provider.pendApproval(for: .milliseconds(500), then: .approvalRequired("approve Offstage in 1Password"))
        let reply = try await rig.call(["ref": "21", "item": "stand-in/a"])
        #expect(reply.isError && reply.outcome.hasPrefix("approval_required: approval timed out; approve Offstage in 1Password"), "\(reply)")
        #expect(reply.details.contains { $0.hasPrefix("approval: waiting for the person to approve Offstage") }, "\(reply.details)")
    }

    @Test("a provider's refusals are categories: the kind, the text only for the person's instruction")
    func providerErrors() async throws {
        let (rig, _) = try await makeRig([Self.item("stand-in/a", title: "Login A")])
        rig.provider.failCode(.approvalRequired("approve Offstage in the password manager"))
        let approval = try await rig.call(["ref": "21", "item": "stand-in/a"])
        #expect(approval.isError && approval.outcome == "approval_required: approve Offstage in the password manager (while getting the "
            + "one-time code); nothing was typed.", "\(approval)")
        rig.provider.failCode(.notFound("the item has no one-time code"))
        let none = try await rig.call(["ref": "21", "item": "stand-in/a"])
        #expect(none.isError && none.outcome.contains("has no one-time code; call fill_totp without item"), "\(none)")
        rig.provider.failCode(.failed("the vault named Secret Stuff broke"))
        let withheld = try await rig.call(["ref": "21", "item": "stand-in/a"])
        #expect(withheld.isError && withheld.outcome.hasPrefix("failed: the password manager failed;") && !withheld.outcome.contains("Secret Stuff"))
    }

    @Test("a submit that does not move on leaves the field held: the call clears it and says why")
    func failedSubmitClears() async throws {
        let (rig, tab) = try await makeRig([Self.item("stand-in/a", title: "Login A")])
        await rig.engine.queueFillLocks([FillLock(tab: tab), FillLock(tab: tab), nil])
        await rig.engine.script([PageEngine.ScriptedAction(result: .success(Self.pressed())), PageEngine.ScriptedAction(result: .success(Self.cleared()))])
        let reply = try await rig.call()
        #expect(!reply.isError && reply.outcome.hasSuffix("The code did not take within the settle time: the page still held the field and "
            + "loaded no new page (a wrong or expired code, or a step on the same page), so Offstage cleared it; read the page to see what it says."), "\(reply)")
        #expect(await rig.engine.performs.map(\.action) == [.press(keys: "Enter", target: .ref("21")), .fill(.ref("21"), text: "", replacing: true)])
    }

    @Test("a submit that could not be sent (Enter failed) clears the field and says to call again with submitRef")
    func submitFailsClears() async throws {
        let (rig, tab) = try await makeRig([Self.item("stand-in/a", title: "Login A")])
        await rig.engine.queueFillLocks([FillLock(tab: tab), FillLock(tab: tab), nil])
        await rig.engine.script([PageEngine.ScriptedAction(result: .failure(.timedOut(operation: "key press"))),
                                 PageEngine.ScriptedAction(result: .success(Self.cleared()))])
        let reply = try await rig.call()
        #expect(reply.isError && reply.outcome.hasSuffix("Did not submit: pressing Enter failed (see the submit line), so Offstage cleared the "
            + "code field; call fill_totp again with submitRef set to the form's submit button (from a snapshot read)."), "\(reply)")
        #expect(!reply.outcome.contains("did not take"))
        #expect(reply.details.contains("cleared: the code field (ref 21), so the fill lock lifted"), "\(reply.details)")
        #expect(await rig.engine.performs.map(\.action) == [.press(keys: "Enter", target: .ref("21")), .fill(.ref("21"), text: "", replacing: true)])
    }

    // MARK: Wiring

    @Test("the router runs fill_totp only with a credential provider")
    func wiring() async throws {
        let rig = Rig([], epoch: Self.midPeriod)
        await rig.engine.serve(start)
        _ = try await rig.router.run(ToolCall(tool: .navigate, arguments: ["url": .string(start.url.absoluteString)], caller: rig.caller))
        let without = ToolRouter.standard(engine: rig.engine, tabs: rig.registry)
        let reply = try await without.run(ToolCall(tool: .fillTotp, arguments: ["ref": "21"], caller: rig.caller))
        #expect(reply.isError && reply.outcome.contains("not implemented"), "\(reply)")
        await rig.engine.answerSignInForm(.success(.found(Self.form)))
        let with = try await rig.router.run(ToolCall(tool: .fillTotp, arguments: ["ref": "21"], caller: rig.caller))
        #expect(with.outcome.hasPrefix("no_matching_item"), "\(with)")
    }
}
