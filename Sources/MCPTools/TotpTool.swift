import Credentials
import Foundation
import MCP
import OffstageEngine
import Synchronization

/// The `fill_totp` tool (ofs-57v.9): types the saved login's current one-time code into the code field the agent names, and
/// submits it, without the agent ever seeing the code.
///
/// - **The field.** `ref` is the single code field, or any box of a split code (the engine finds the group and types from its
///   first box, one box per digit). The engine reads the security origin of the frame that holds the ref
///   (`BrowserEngine.signInForm` with the ref as the field, which answers refs and an origin only, so it works while a fill
///   lock holds), and a frame that is not https, or http on this Mac, is refused before the provider is asked.
/// - **Which login.** With `item`, that item. Without it, the provider's candidates for the frame's origin that may have a
///   one-time code: none is `no_matching_item`; exactly one, with every account answering, is used; several (or one while an
///   account did not answer) are listed and nothing is typed.
/// - **The person's approval** (ofs-ml8.8, `LoginApproval`): as sign_in's, and shared with it: before a login's first fill
///   in a Claude session the call waits for the person's answer, asked before the provider reads the code, so a denial reads
///   none; a login the session already allowed (for a sign-in, say) does not ask again.
/// - **The code.** `BrowserEngine.fillSecret` (a `SecretFillRequest.oneTimeCode`) asks the provider for the code bound to the
///   frame's origin as it is then, and types it per key: one trusted keydown and keyup per digit, verified by reading the field
///   back. It is never pasted: with no key-press route (no key-press interaction on this Mac, or a field inside a frame, where
///   the key press does not reach) the fill fails as `fill failed: input unavailable` and nothing is typed. A page that rejects
///   the code and clears the field fails as `fill failed: value not accepted`. A page that submits itself at the last digit and
///   leaves the document ends `filled, not verified`, which counts as success.
/// - **The rollover.** A code with less than `rolloverThreshold` left (at most half its period) is not typed: the call waits
///   for the next one, under 5 s, and asks again. The wait is in the provider the engine calls (`CodeProvider`), so it happens
///   after the frame's origin is known and before anything is typed, inside the fill's time limit.
/// - **Submit** (`submit`, on by default): first the page's own answer to the last digit is waited for (the settle), since
///   many code entries submit themselves (ofs-m0j); only when the page still holds the filled field after it, Enter in the
///   field (any box of a split code) or a click at `submitRef`, then the settle again. A page that acted by itself (it loaded
///   another page, or emptied or took away the code field) gets no Enter, so the code is never sent twice.
/// - **Judging the end** (ofs-m0j). A new page means the code took. With none, the fields tell (`filledFieldsState`): taken
///   away, the page moved on in place (counted as taken); emptied by the page, it rejected the code, which the reply says
///   as an error while the page stays as it is, so the agent can read its message; still holding the code, it did not take
///   within the settle time.
/// - **The lock.** As sign_in's: a submit whose page loads another document releases it; still held after the submit means the
///   code did not take (a wrong code, a step on the same page), so the call clears the field (every box of a split code)
///   and lets the agent read why. A fill that failed after typing, and a submit that could not be sent, clear it too. A
///   field that keeps part of the code and resists clearing leaves the lock held; the call then asks the engine to let reads
///   through it (`BrowserEngine.allowReadsAfterRejectedCode`, ofs-fwl), scrubbed of the code, so the agent can still read the
///   page's error, while scripts, screenshots, PDFs, the console, fetch and requests stay refused.
/// - **One secret fill at a time** per browser session (`SecretFillGate`, ofs-5uz.12): a call made while another fill_totp,
///   sign_in or secret fill runs in the session is refused (`fill_busy`) before anything is read or typed.
/// - **Reply.** Never the code: the process-wide redaction set holds every code the app's provider resolves for its retention
///   (ofs-57v.6), and the codes of this call are redacted from the reply as well. The input line says the key presses' route.
public struct TotpTool: ToolRunning {
    /// How long the form search may take: one read and the frame's origin.
    public static let formTimeout: Duration = .seconds(20)
    /// How long the candidate search may take (see `SignInTool.searchTimeout`).
    public static let searchTimeout: Duration = .seconds(100)
    /// How long the fill may take: the provider's answer (up to its 60 s approval window), the rollover wait and the typing.
    public static let fieldTimeout: Duration = .seconds(90)
    /// How long the submit's key or click may take.
    public static let submitTimeout: Duration = .seconds(10)
    /// How long clearing the field may take.
    public static let clearTimeout: Duration = .seconds(10)
    /// A code with less than this left (and at most half its period) is not typed; the call waits for the next one.
    public static let rolloverThreshold: Duration = .seconds(5)

    private let engine: any BrowserEngine
    private let tabs: any TabResolving
    private let provider: any CredentialProvider
    private let matcher: any OriginMatching
    private let clock: any CredentialClock
    /// Asks the person before a login's first fill in each Claude session (ofs-ml8.8); nil fills without asking (tests of
    /// the fill itself).
    private let approvals: (any PersonApproving)?
    /// One secret fill at a time per session, shared with sign_in and the fill tool (ofs-5uz.12).
    private let gate: SecretFillGate

    public init(engine: any BrowserEngine, tabs: any TabResolving, provider: any CredentialProvider,
                matcher: any OriginMatching = RegistrableDomainMatcher(), clock: any CredentialClock = SystemCredentialClock(),
                approvals: (any PersonApproving)? = nil, gate: SecretFillGate = SecretFillGate()) {
        self.engine = engine
        self.tabs = tabs
        self.provider = provider
        self.matcher = matcher
        self.clock = clock
        self.approvals = approvals
        self.gate = gate
    }

    public func run(_ call: ToolCall) async throws -> ToolReply {
        let request = try Request.parse(call.arguments)
        // A read-only session refuses a one-time code before the password manager is asked (ofs-5uz.32): it submits a form.
        try await ReadOnlyCheck.refuse(.secretFill, for: call.caller, using: tabs)
        let tab = try await tabs.resolveTab(for: call.caller, requested: request.tab)
        let recorder = CodeProvider(provider, clock: clock)
        // The password manager's approval waits of this call's own provider calls (ofs-ml8.7).
        let wait = ApprovalWait()
        var reply = switch await wait.run({
            await gate.withTurn(in: tab.session, tool: "fill_totp", tab: tab.tab, {
                await fillCode(request, on: tab, caller: call.caller, recorder: recorder)
            })
        }) {
        case .success(let reply): reply
        case .failure(let busy): busy.reply(for: "fill_totp", nothing: "nothing was typed")
        }
        if let line = wait.line { reply.details.append(line) }
        let codes = recorder.codes
        return await reply.withPageNotices(from: engine, for: tab).redacting(codes, quotedSpans: false)
    }

    // MARK: Arguments

    struct Request: Sendable, Equatable {
        var ref = ""
        var item: String?
        var submit = true
        var submitRef: String?
        var tab: String?

        static let keys: Set<String> = ["ref", "item", "submit", "submitRef", "tab"]

        static func parse(_ arguments: [String: Value]) throws(EngineError) -> Request {
            if let unknown = arguments.keys.sorted().first(where: { !keys.contains($0) }) {
                throw .invalidRequest("fill_totp takes ref, item, submit, submitRef and tab, not \(unknown)")
            }
            let values = ToolArguments(arguments)
            var request = Request()
            guard let ref = try values.string("ref"), !ref.isEmpty else {
                throw .invalidRequest("fill_totp needs ref, the code field's ref from a snapshot read")
            }
            request.ref = ref
            request.item = try values.string("item")
            request.submit = try values.bool("submit") ?? true
            request.submitRef = try values.string("submitRef")
            request.tab = try values.string("tab")
            for (name, value) in [("item", request.item), ("submitRef", request.submitRef)] where value?.isEmpty == true {
                throw .invalidRequest("\(name) is empty; leave it out instead")
            }
            if request.submitRef != nil, !request.submit {
                throw .invalidRequest("submitRef clicks to submit, so it cannot go with submit false")
            }
            return request
        }
    }

    // MARK: The call

    /// What the call did inside its load watch.
    struct Run: Sendable {
        var filled: ActionOutcome?
        var failed: EngineError?
        var submit: Submit?
        var settle: Result<SettleOutcome, EngineError>?
        var load: MainFrameLoad = .none

        enum Submit: Sendable {
            case pressed(ActionOutcome)
            case clicked(ActionOutcome, ref: String)
            case failed(EngineError, clicking: String?)
            /// Not sent: the page acted on the code by itself after its last digit (it no longer holds the filled field: it
            /// loaded another page, or emptied or took away the field), so nothing was submitted a second time.
            case byPage
            /// Not sent: a dialog paused the page first.
            case skipped
        }

        var dialog: PageDialog? {
            if let dialog = filled?.openedDialog { return dialog }
            switch submit {
            case .pressed(let outcome)?, .clicked(let outcome, _)?: if let dialog = outcome.openedDialog { return dialog }
            default: break
            }
            if case .success(let settle)? = settle, case .heldDialog(let dialog)? = settle.reason { return dialog }
            return nil
        }

        /// The errors the run met: the code's, the submit's and the settle's.
        var errors: [EngineError] {
            var errors = [failed].compactMap { $0 }
            if case .failed(let error, _)? = submit { errors.append(error) }
            if case .failure(let error)? = settle { errors.append(error) }
            return errors
        }
    }

    private func fillCode(_ request: Request, on tab: TabTarget, caller: CallerIdentity, recorder: CodeProvider) async -> ToolReply {
        // 1. The field's frame and its origin.
        let origin: CredentialOrigin
        let isMainFrame: Bool
        do {
            switch try await engine.signInForm(SignInFormRequest(username: request.ref), in: tab.tab, timeout: Self.formTimeout) {
            case .found(let form):
                origin = form.origin
                isMainFrame = form.isMainFrame
            case .missing(.notATextField(let ref)):
                return .failure("invalid request: ref \(ref) is not a field that takes text; give the code field's ref from a snapshot read. "
                    + "Change the request and try again.")
            case .missing:
                return .failure("no_code_field: ref \(request.ref) is not a field Offstage can type a code into; nothing was typed. "
                    + "Read the page (snapshot) and give the code field's ref.")
            }
        } catch {
            if error == .actionFailed(SecretActionFailure.originMismatch.message) {
                return .failure("origin_mismatch: the code field is in a frame with no origin a saved login can be for (a sandboxed "
                    + "frame or a data: page); nothing was typed.")
            }
            return .failure(EngineToolCall.message(for: error))
        }
        var details = ["code field: ref \(request.ref)",
                       "frame origin: \(origin)" + (isMainFrame ? "" : " (a frame inside the page; logins are matched to it, not to the top page)")]

        // 2. The scheme: https, or http on this Mac.
        guard matcher.canMatch(origin) else {
            let kind = origin.scheme == "http" ? "http_refused" : "origin_refused"
            return ToolReply(outcome: "\(kind): the code field's frame is \(origin), and saved logins go only into https pages, "
                + "or http pages on this Mac (localhost); nothing was typed.", isError: true, details: details)
        }

        // 3. Which login.
        let item: CredentialItemID
        var candidate: CredentialCandidate?
        if let given = request.item {
            item = CredentialItemID(rawValue: given)
        } else {
            let search: CandidateSearch
            switch await SignInTool.search(provider, origin: origin, timeout: Self.searchTimeout) {
            case .success(let found): search = found
            case .failure(let error): return credentialFailure(error, details: details, doing: "searching the saved logins")
            }
            details += search.unanswered.map(SignInTool.unansweredLine)
            // A candidate known to have no one-time code cannot be the one; one that may have (or is not known) can.
            let possible = search.candidates.filter { $0.hasOneTimeCode != false }
            guard !possible.isEmpty else {
                var outcome = search.candidates.isEmpty
                    ? "no_matching_item: no saved login matches \(origin), the code field's frame"
                    : "no_matching_item: no saved login with a one-time code matches \(origin), the code field's frame"
                if !search.unanswered.isEmpty { outcome += ", in the accounts that answered" }
                return ToolReply(outcome: outcome + "; nothing was typed.", isError: true, details: details)
            }
            guard possible.count == 1, search.unanswered.isEmpty else { return Self.choice(possible, origin: origin, details: details) }
            candidate = possible[0]
            item = possible[0].id
        }
        details.insert(SignInTool.loginLine(item: item, candidate: candidate), at: 0)

        // The person's approval of the login's first fill in this Claude session, before the provider reads the code.
        if let approvals {
            switch await LoginApproval(approver: approvals).decide(
                item: item, candidate: candidate, origin: origin, caller: caller, purpose: .oneTimeCode, provider: provider,
                searchTimeout: Self.searchTimeout, details: details) {
            case .fill(let line):
                if let line { details.append(line) }
            case .refuse(let reply):
                return reply
            case .searchFailed(let error):
                return credentialFailure(error, details: details, doing: "finding the login to ask the person about")
            }
        }

        // 4. Type, submit and settle, inside one load watch.
        let engine = self.engine
        var run: Run
        // A code the person approved while they had the session's window open waits for them to hand it back (ofs-ml8.4).
        let handBack = HandBackWaits()
        do {
            let watched = try await handBack.allowing(limit: Self.fieldTimeout) { () async throws(EngineError) in
                try await engine.watchingNextLoad(in: tab.tab) { () async throws(EngineError) -> Run in
                    await Self.typeAndSubmit(item: item, request: request, in: tab.tab, using: engine, provider: recorder)
                }
            }
            run = watched.value
            run.load = watched.load
        } catch {
            LeaseRefusals.note([error])
            return .failure(EngineToolCall.message(for: error))
        }
        // A fill refused because the person still held the page after the wait counts in the reveal's lease.
        LeaseRefusals.note(run.errors)
        var reply = await finish(run, item: item, candidate: candidate, request: request, details: details, tab: tab, recorder: recorder)
        if let line = handBack.line { reply.details.append(line) }
        return reply
    }

    /// The code, then the submit, then the settle.
    static func typeAndSubmit(item: CredentialItemID, request: Request, in tab: TabID, using engine: any BrowserEngine,
                              provider: CodeProvider) async -> Run {
        var run = Run()
        do {
            run.filled = try await engine.fillSecret(SecretFillRequest.oneTimeCode(target: .ref(request.ref), item: item), from: provider,
                                                     in: tab, timeout: fieldTimeout)
        } catch {
            run.failed = SecretActionFailure.reduced(error)
            return run
        }
        if run.dialog != nil {
            run.submit = request.submit ? .skipped : nil
        } else if request.submit {
            // The page's own answer to the last digit first (ofs-m0j): many code entries submit themselves, and an Enter sent
            // while the page's check is on its way would send the code a second time, which a site may count as a failed try.
            run.settle = await SettleAfterAction.wait(in: tab, using: engine)
            // A page that took the last digit and acted by itself (it loaded another document, or emptied or removed the
            // field) has nothing left to submit, and an Enter there would go to whatever the page shows now.
            let held = (try? await engine.fillLock(blocking: tab))?.tab == tab
            if run.dialog != nil {
                run.submit = .skipped
            } else if !held {
                run.submit = .byPage
            } else if let ref = request.submitRef {
                do {
                    run.submit = .clicked(try await engine.perform(.click(.ref(ref)), in: tab, timeout: submitTimeout), ref: ref)
                } catch {
                    run.submit = .failed(error, clicking: ref)
                }
            } else {
                do {
                    run.submit = .pressed(try await engine.perform(.press(keys: "Enter", target: .ref(request.ref)), in: tab,
                                                                    timeout: submitTimeout))
                } catch {
                    run.submit = .failed(error, clicking: nil)
                }
            }
            // The settle above was the page's own answer; a submit sent since gets one of its own.
            switch run.submit {
            case .pressed?, .clicked?, .failed?: run.settle = nil
            default: break
            }
        }
        if run.dialog == nil, run.settle == nil { run.settle = await SettleAfterAction.wait(in: tab, using: engine) }
        return run
    }

    // MARK: After the watch

    private func finish(_ run: Run, item: CredentialItemID, candidate: CredentialCandidate?, request: Request, details: [String],
                        tab: TabTarget, recorder: CodeProvider) async -> ToolReply {
        var details = details
        if let waited = recorder.waited { details.append("rollover: the code had \(Self.seconds(waited.left)) left, so the call waited \(Self.seconds(waited.slept)) for the next one") }
        let loaded: Bool = switch run.load {
        case .none: false
        case .pending, .loaded, .failed: true
        }

        // The lock: still held with no new page means the code did not take (or the call failed after typing): clear the field.
        // Lifted with no new page, the fields say what the page did (ofs-m0j): emptied them (it rejected the code) or took them
        // away (it moved on in place).
        var cleared: ClearEnd?
        var fields: FilledFieldsState?
        if !loaded, run.dialog == nil, run.filled != nil || run.failed != nil {
            let held = (try? await engine.fillLock(blocking: tab.tab))?.tab == tab.tab
            let submitted: Bool = switch run.submit {
            case .pressed?, .clicked?, .failed?: true
            case .byPage?, .skipped?, nil: false
            }
            if held, run.failed != nil || submitted {
                cleared = await clear(request.ref, on: tab.tab)
            } else if !held {
                fields = try? await engine.filledFieldsState(in: tab.tab)
            }
        }

        if let error = run.failed {
            var reply = failure(error, item: item, recorder: recorder, details: details)
            if fields == .emptied, error == .actionFailed(SecretActionFailure.notAccepted.message) {
                reply.outcome += " " + Self.rejectedSentence
            }
            if let cleared { reply.details += cleared.lines }
            return reply
        }

        let submitFailed: Bool = if case .failed? = run.submit { true } else { false }
        var sentences = ["Typed the one-time code of the saved login" + (candidate.map { " \"\(SignInTool.quoted($0.title))\"" } ?? "")]
        var isError = false
        switch run.submit {
        case nil:
            sentences[0] += "."
            if !request.submit { sentences.append("Not submitted (submit false): submit the form yourself.") }
        case .pressed?:
            sentences[0] += " and pressed Enter in the field to submit."
            details.append("submit: pressed Enter in the code field (ref \(request.ref)), the form's implicit submission, as a person's Enter")
        case .clicked(_, let ref)?:
            sentences[0] += " and clicked ref \(ref) to submit."
            details.append("submit: clicked ref \(ref)")
        case .failed(let error, let clicking)?:
            sentences[0] += "."
            let how = clicking.map { "clicking ref \($0)" } ?? "pressing Enter"
            // The field is cleared (the cleared line): a page fill-locked with no submit on the way would refuse every read, the
            // one that finds the submit button included.
            let again = "call fill_totp again with submitRef set to the form's submit button (from a snapshot read)"
            switch cleared?.lifted {
            case true?: sentences.append("Did not submit: \(how) failed (see the submit line), so Offstage cleared the code field; \(again).")
            case false? where cleared?.readsThrough == true:
                sentences.append("Did not submit: \(how) failed (see the submit line), and Offstage could not clear the code field, so the "
                    + "page is still fill-locked for everything but reads (see the cleared line); read it, then \(again).")
            case false?: sentences.append("Did not submit: \(how) failed (see the submit line), and Offstage could not clear the code field, "
                + "so the page is still fill-locked (see the cleared line).")
            case nil: sentences.append("Did not submit: \(how) failed (see the submit line); \(again).")
            }
            details.append("submit: failed: " + EngineToolCall.message(for: error))
            isError = true
        case .byPage?:
            sentences[0] += "."
            sentences.append("The page acted on the code by itself after its last digit, so Offstage sent no submit of its own.")
            details.append("submit: none needed: the page acted on the code by itself after its last digit")
        case .skipped?:
            sentences[0] += "."
            if run.dialog != nil { sentences.append("Did not submit: a dialog paused the page first.") }
        }
        if let outcome = run.filled, outcome.summary == ActionOutcome.unverifiedFillSummary {
            sentences.append("The code could not be read back (the page moved on or replaced the field as it was typed), so it is counted as typed, not verified.")
        }

        var body: [String] = []
        let summary = (try? await engine.tabs(in: tab.session))?.first { $0.tab == tab.tab }
        if summary == nil {
            sentences.append("The tab then closed.")
        } else {
            sentences += FillTool.nextPage(run.load, body: &body)
            switch fields {
            case .emptied?:
                sentences.insert(Self.rejectedCategory, at: 0)
                sentences.append(Self.rejectedSentence)
                isError = true
            case .gone?:
                sentences.append("The code field then left the page with no new page loaded: the page took the code and moved on in "
                    + "place; read it to see where it is.")
            default: break
            }
            if let dialog = run.dialog {
                let place = dialog.tab == tab.tab ? "" : " on tab \(dialog.tab)"
                sentences.append("The page then opened a \(dialog.kind.rawValue) (dialog \(dialog.id)\(place)), which pauses it until it is answered.")
            }
        }
        if let cleared, !submitFailed {
            let end = if cleared.lifted { "cleared it; read the page to see what it says." }
                else if cleared.readsThrough { "tried to clear it, but the field kept part of the code, so the page is still fill-locked for "
                    + "everything but reads (see the cleared line); read the page to see what it says." }
                else { "cleared it, but the page is still fill-locked (see the cleared line)." }
            sentences.append("The code did not take within the settle time: the page still held the field and loaded no new page (a wrong or "
                + "expired code, or a step on the same page), so Offstage " + end)
        }
        if let cleared { details += cleared.lines }
        var page: PageContent?
        if let summary { page = PageContent(url: summary.url?.absoluteString, title: summary.title?.isEmpty == false ? summary.title : nil) }
        if !body.isEmpty {
            page = page ?? PageContent()
            page?.body = body.joined(separator: "\n")
        }
        var reply = ToolReply(outcome: sentences.joined(separator: " "), isError: isError, page: page, details: details)
        if let outcome = run.filled {
            reply = reply.withInput(from: outcome).withTextEntry(from: outcome).withClipboardWrites(from: outcome)
        }
        if let settle = run.settle, summary != nil, run.dialog == nil { reply = reply.withSettle(settle) }
        return reply
    }

    /// What the reply says when the page emptied the code field by itself with no new page (ofs-m0j).
    static let rejectedSentence = "The page then emptied the code field by itself and loaded no new page, so it rejected the code "
        + "(a wrong or expired code, or one already used); the page is left as it is: read it to see what it says, and call "
        + "fill_totp again for a new code if the page asks for one."

    /// The category an outcome starts with when the page rejected the code (ofs-m0j).
    static let rejectedCategory = "code_rejected: the page did not take the code."

    struct ClearEnd: Sendable {
        var lifted: Bool
        var failure: String?
        /// Not lifted, but reads of the page go through it (ofs-fwl, `BrowserEngine.allowReadsAfterRejectedCode`): the field
        /// kept part of a code that did not take, so the agent can read what the page says while the rest stays refused.
        var readsThrough = false

        var lines: [String] {
            if lifted { return ["cleared: the code field (ref \(refText)), so the fill lock lifted"] }
            if readsThrough {
                return ["cleared: the code field could not be cleared, so the fill lock holds for \(Self.refusedWhileReadable) until it "
                    + "loads another page or the field is cleared; read goes through, with the field and the code left out"
                    + (failure.map { "; \($0)" } ?? "")]
            }
            return ["cleared: the code field could not be cleared, so the fill lock holds: \(SignInTool.refusedWhileLocked) are "
                + "refused until it loads another page or the field is cleared" + (failure.map { "; \($0)" } ?? "")]
        }

        /// What the lock still refuses once it lets reads through.
        static let refusedWhileReadable = "evaluate, screenshot, pdf, console, fetch and requests on this page"

        var refText = ""
    }

    /// Clears the code field with an empty ordinary fill. When the lock still holds afterward (the field kept part of the
    /// code and resisted clearing), the engine is asked to let reads through it, so the agent can read the page's error
    /// without reloading and losing the step (ofs-fwl); the engine does so only for a page that holds nothing but one-time
    /// codes.
    private func clear(_ ref: String, on tab: TabID) async -> ClearEnd {
        var end = ClearEnd(lifted: false)
        end.refText = ref
        do {
            _ = try await engine.perform(.fill(.ref(ref), text: "", replacing: true), in: tab, timeout: Self.clearTimeout)
        } catch {
            end.failure = SecretActionFailure.message(for: error)
        }
        end.lifted = (try? await engine.fillLock(blocking: tab))?.tab != tab
        if !end.lifted { end.readsThrough = (try? await engine.allowReadsAfterRejectedCode(in: tab)) ?? false }
        return end
    }

    // MARK: Replies

    /// The list of logins to choose from: nothing was typed.
    static func choice(_ candidates: [CredentialCandidate], origin: CredentialOrigin, details: [String]) -> ToolReply {
        let count = candidates.count
        let outcome = (count == 1
            ? "choose a login: 1 saved login that may have a one-time code matches \(origin), the code field's frame, but not every account answered; nothing was typed."
            : "choose a login: \(count) saved logins that may have a one-time code match \(origin), the code field's frame; nothing was typed.")
            + " Call fill_totp again with item set to the one to use."
        let lines = candidates.enumerated().map { index, candidate in
            var line = "login \(index + 1): item \"\(SignInTool.quoted(candidate.id.rawValue))\", title \"\(SignInTool.quoted(candidate.title))\""
            if let username = candidate.username, !username.isEmpty { line += ", username \"\(SignInTool.quoted(username))\"" }
            if let account = candidate.account { line += ", account \"\(SignInTool.quoted(account))\"" }
            if let code = candidate.hasOneTimeCode { line += ", one-time code: \(code ? "yes" : "no")" }
            return line
        }
        return ToolReply(outcome: outcome, details: lines + details)
    }

    /// The fill's failure: its category, and for the provider's refusals what the provider said in categories.
    private func failure(_ error: EngineError, item: CredentialItemID, recorder: CodeProvider, details: [String]) -> ToolReply {
        var details = details
        details.append("code field: failed")
        let message: String = switch error {
        case .actionFailed(let text): text
        default: SecretActionFailure.message(for: error)
        }
        switch recorder.lastError {
        case .originMismatch(let origin, let websites)?:
            details.append("frame_origin: \(origin)")
            details.append("item_domains: " + (websites.isEmpty ? "none" : websites.map(SignInTool.domain).joined(separator: ", ")))
            return ToolReply(outcome: "origin_mismatch: the login \"\(SignInTool.quoted(item.rawValue))\" is not for this frame's origin; "
                + "the code was not typed.", isError: true, details: details)
        case .some(let credential) where SignInTool.isProviders(message, credential):
            return credentialFailure(credential, details: details, doing: "getting the one-time code", item: item)
        default:
            if message == SecretActionFailure.originMismatch.message {
                return ToolReply(outcome: "origin_mismatch: the code field's frame has no origin a saved login can be for (a sandboxed frame, "
                    + "or WebKit and the page disagree on it); the code was not typed.", isError: true, details: details)
            }
            return ToolReply(outcome: message + ".", isError: true, details: details + [Self.hint(message)])
        }
    }

    static func hint(_ message: String) -> String {
        switch message {
        case SecretActionFailure.unavailable.message:
            "A one-time code is only typed with key presses, never pasted, and none can reach this field: either this Mac has no key-press input "
                + "(offstage-mcp status says), or the field is inside a frame, where the key press does not go. Nothing was typed."
        case SecretActionFailure.notAccepted.message:
            "The page did not keep the code (it rejected it, or reformatted or cleared the field); the code is never shown, so read the page to see what it says."
        default:
            FillTool.secretHint(message)
        }
    }

    /// A provider error, as its kind: the text only for the kinds whose text is the provider's instruction to the person.
    private func credentialFailure(_ error: CredentialError, details: [String], doing: String, item: CredentialItemID? = nil) -> ToolReply {
        var details = details
        if let detail = provider.scrubbedDetail(of: error) { details.append("detail: \(detail)") }
        let id = item.map { "\"\(SignInTool.quoted($0.rawValue))\"" } ?? "the login"
        let sentence: String = switch error {
        case .notConfigured(let text): text
        // "approval timed out" only when this call's own wait for the approval ran out; a refusal keeps the provider's words.
        case .approvalRequired(let text): ApprovalWait.current?.timedOut == true ? "approval timed out; \(text)" : text
        case .locked: CredentialError.lockedMessage
        case .timedOut: "the password manager did not answer in time; try again"
        case .unavailable: "the password manager cannot be used now; offstage-mcp status says why"
        case .rateLimited: "the password manager refused too many requests; wait a minute and try again"
        case .canceled: "the call was canceled"
        case .failed: "the password manager failed; offstage-mcp status and Offstage's credentials log say more"
        case .notFound: "\(id) is not in the password manager, or has no one-time code; call fill_totp without item to list the logins for this page"
        case .invalidRequest: "\(id) is not an id from this tool's list; call fill_totp without item to list the logins for this page"
        case .originMismatch: "\(id) is not for this frame's origin"
        }
        return ToolReply(outcome: "\(error.kind): \(sentence) (while \(doing)); nothing was typed.", isError: true, details: details)
    }

    private static func seconds(_ duration: Duration) -> String {
        let value = Double(duration.components.seconds) + Double(duration.components.attoseconds) / 1e18
        return String(format: "%.1f s", value)
    }
}

extension TotpTool {
    /// The provider the call's fill goes through: the app's, with the rollover wait and what the call needs for the reply. It
    /// holds the codes it handed out (for redaction of the reply only) and the last error, and never returns a code with less
    /// than `rolloverThreshold` left: it waits for the next period first.
    final class CodeProvider: CredentialProvider {
        struct Waited: Sendable {
            var left: Duration
            var slept: Duration
        }

        private struct Seen: Sendable {
            var lastError: CredentialError?
            var codes: [String] = []
            var waited: Waited?
        }

        private let base: any CredentialProvider
        private let clock: any CredentialClock
        private let seen = Mutex(Seen())

        init(_ base: any CredentialProvider, clock: any CredentialClock) {
            self.base = base
            self.clock = clock
        }

        var lastError: CredentialError? { seen.withLock { $0.lastError } }
        /// Every code handed out during the call, as text, for redacting the reply.
        var codes: [String] { seen.withLock { $0.codes } }
        var waited: Waited? { seen.withLock { $0.waited } }

        var name: String { base.name }
        func state() -> CredentialProviderState { base.state() }

        func candidates(for origin: CredentialOrigin) async throws(CredentialError) -> [CredentialCandidate] {
            try await base.candidates(for: origin)
        }

        func searchCandidates(for origin: CredentialOrigin) async throws(CredentialError) -> CandidateSearch {
            try await base.searchCandidates(for: origin)
        }

        func resolve(_ request: SecretRequest) async throws(CredentialError) -> SecretValue {
            do {
                return try await base.resolve(request)
            } catch {
                seen.withLock { $0.lastError = error }
                throw error
            }
        }

        func oneTimeCode(for item: CredentialItemID, boundTo origin: CredentialOrigin) async throws(CredentialError) -> OneTimeCode {
            do throws(CredentialError) {
                var code = try await base.oneTimeCode(for: item, boundTo: origin)
                remember(code)
                let left = code.remaining(at: clock.currentDate())
                let threshold = min(TotpTool.rolloverThreshold, code.period / 2)
                if left < threshold {
                    // Wait for the next period (a little past it, so the provider's clock is in it too), then ask again.
                    let slept = left + .milliseconds(250)
                    let start = clock.now()
                    do {
                        try await clock.sleep(until: start + slept)
                    } catch {
                        throw CredentialError.canceled
                    }
                    seen.withLock { $0.waited = Waited(left: left, slept: slept) }
                    code = try await base.oneTimeCode(for: item, boundTo: origin)
                    remember(code)
                }
                return code
            } catch {
                seen.withLock { $0.lastError = error }
                throw error
            }
        }

        private func remember(_ code: OneTimeCode) {
            let text = code.code.revealedString()
            if !text.isEmpty { seen.withLock { $0.codes.append(text) } }
        }

        func scrubbedDetail(of error: CredentialError) -> String? { base.scrubbedDetail(of: error) }
    }
}
