import Credentials
import Foundation
import MCP
import OffstageEngine
import Synchronization

/// The `sign_in` tool (ofs-57v.8): fills a saved login's username and password from the credential provider into the page's
/// sign-in form and submits it, without the agent ever seeing the password. It replaces Playwright MCP's `--secrets`.
///
/// - **The form.** The engine finds the username and password fields in a new read (`BrowserEngine.signInForm`, rules in
///   `SignInForm`), or checks the refs the agent gave (`usernameRef`, `passwordRef`), and reads the security origin of the
///   frame that holds them: the target frame's, never the top page's. A first step that shows only a username field, and a
///   second step that shows only a password field, each fill the one field.
/// - **Scheme.** A frame that is not https, or http on this Mac, is refused before the provider is asked (`http_refused`):
///   the origin matcher's rule (`OriginMatching.canMatch`), with no override.
/// - **Which login.** With `item`, that item. Without it, the provider's candidates for the frame's origin
///   (`CredentialProvider.searchCandidates`): none is `no_matching_item`; exactly one, with every account answering, is
///   used; several (or one while an account did not answer) are listed and nothing is filled. Each candidate shows its
///   opaque id, its title, its username, whether it has a one-time code and, with several accounts, the account's label (the
///   short name the person gave it in Settings, else the account as typed); never a secret. Accounts that did not answer
///   are named by position, label and error kind; the call fails only when no account answers.
/// - **The person's approval** (ofs-ml8.8, `LoginApproval`): before a login's first fill in a Claude session, the call waits
///   for the person's answer in the status menu, which names the frame's origin and the login's title. It is asked before
///   the provider reads any secret, so a denial, the time limit or a pause reads none; Allow for This Session covers the
///   login in that session from then on. Choosing among candidates does not ask.
/// - **The fill.** Each field goes through `BrowserEngine.fillSecret` with the app's provider, which resolves it again for
///   the frame's origin as it is then (ofs-57v.5): the value crosses as an argument only, the field is marked and obscured,
///   and the tab's fill lock engages (ofs-57v.7). A login with no username fills the password alone.
/// - **Submit** (`submit`, on by default): Enter in the last field filled (the form's implicit submission), or a click at
///   `submitRef`. Then the tab settles like every action, inside one load watch around the whole call.
/// - **The lock until the submit completes.** A submit whose page loads another document releases the lock (the engine, at
///   the commit). Without a load, the lock is asked again: lifted, the page moved on in place (it removed or emptied the
///   form). Still held after a password went in, the sign-in did not move on (a wrong password, a captcha, an error), so
///   the call clears the fields it filled, which lifts the lock and lets the agent read why. After a username alone it
///   leaves the field (a form that asks for the password next often sends the username again) and says how to go on. A call
///   that fails after it filled a field, or whose submit could not be sent, clears what it filled too, and so does the field
///   that failed when part of the value may have gone into it (ofs-5uz.12).
/// - **One secret fill at a time** per browser session (`SecretFillGate`, ofs-5uz.12): a call made while another sign_in,
///   fill_totp or secret fill runs in the session is refused (`fill_busy`) before anything is read or filled.
/// - **Errors** are categories: the engine's `fill failed: <category>` (`SecretActionFailure`) and the provider's error kind
///   (`CredentialError.kind`). The provider's own text is shown only for the kinds whose text is its instruction to the person
///   (not set up, the Mac locked, approval needed); an origin mismatch names the frame's origin and the item's websites
///   (hosts and ports only).
/// - **Reply.** The username the call resolved is redacted from the reply like a fill's secret (`CallSecretRedaction`):
///   usernames are not in the process-wide set, which holds every password the app's provider resolves (ofs-57v.6). No page
///   text is read for the reply: during the lock a read would be refused, and the URL and title are the envelope's.
public struct SignInTool: ToolRunning {
    /// How long finding the form may take: one read and the frame's origin.
    public static let formTimeout: Duration = .seconds(20)
    /// How long the candidate search may take. The provider bounds its own calls (a 30 s read, or the 60 s approval window
    /// when its client is new or idle); this only catches a provider that does not.
    public static let searchTimeout: Duration = .seconds(100)
    /// How long each field may take: the provider's answer (up to its 60 s approval window) and the fill.
    public static let fieldTimeout: Duration = .seconds(90)
    /// How long the submit's key or click may take.
    public static let submitTimeout: Duration = .seconds(10)
    /// How long clearing one field may take.
    public static let clearTimeout: Duration = .seconds(10)

    private let engine: any BrowserEngine
    private let tabs: any TabResolving
    private let provider: any CredentialProvider
    private let matcher: any OriginMatching
    /// Asks the person before a login's first fill in each Claude session (ofs-ml8.8); nil fills without asking (tests of
    /// the fill itself).
    private let approvals: (any PersonApproving)?
    /// One secret fill at a time per session, shared with fill_totp and the fill tool (ofs-5uz.12).
    private let gate: SecretFillGate

    public init(engine: any BrowserEngine, tabs: any TabResolving, provider: any CredentialProvider,
                matcher: any OriginMatching = RegistrableDomainMatcher(), approvals: (any PersonApproving)? = nil,
                gate: SecretFillGate = SecretFillGate()) {
        self.engine = engine
        self.tabs = tabs
        self.provider = provider
        self.matcher = matcher
        self.approvals = approvals
        self.gate = gate
    }

    public func run(_ call: ToolCall) async throws -> ToolReply {
        // Checked before the tab is resolved: a bad request takes no page notices.
        let request = try Request.parse(call.arguments)
        // A read-only session refuses a sign-in before the password manager is asked (ofs-5uz.32): it submits a form.
        try await ReadOnlyCheck.refuse(.secretFill, for: call.caller, using: tabs)
        let tab = try await tabs.resolveTab(for: call.caller, requested: request.tab)
        let recorder = ProviderRecorder(provider)
        // The password manager's approval waits of this call's own provider calls (ofs-ml8.7).
        let wait = ApprovalWait()
        var reply = switch await wait.run({
            await gate.withTurn(in: tab.session, tool: "sign_in", tab: tab.tab, {
                await signIn(request, on: tab, caller: call.caller, recorder: recorder)
            })
        }) {
        case .success(let reply): reply
        case .failure(let busy): busy.reply(for: "sign_in", nothing: "nothing was filled")
        }
        if let line = wait.line { reply.details.append(line) }
        // A username of one or two characters is not redacted: no page echo of it says anything, and it would rewrite the
        // reply's own words. Offstage's lines are redacted only from an engine error's free text on (`quotedSpans: false`),
        // so an item id or a title quoted in them stays usable; the page's URL, title and body are redacted in full.
        let usernames = recorder.usernames.filter { $0.count > 2 }
        return await reply.withPageNotices(from: engine, for: tab).redacting(usernames, quotedSpans: false)
    }

    // MARK: Arguments

    struct Request: Sendable, Equatable {
        var item: String?
        var usernameRef: String?
        var passwordRef: String?
        var submit = true
        var submitRef: String?
        var tab: String?

        static let keys: Set<String> = ["item", "usernameRef", "passwordRef", "submit", "submitRef", "tab"]

        static func parse(_ arguments: [String: Value]) throws(EngineError) -> Request {
            if let unknown = arguments.keys.sorted().first(where: { !keys.contains($0) }) {
                throw .invalidRequest("sign_in takes item, usernameRef, passwordRef, submit, submitRef and tab, not \(unknown)")
            }
            let values = ToolArguments(arguments)
            var request = Request()
            request.item = try values.string("item")
            request.usernameRef = try values.string("usernameRef")
            request.passwordRef = try values.string("passwordRef")
            request.submit = try values.bool("submit") ?? true
            request.submitRef = try values.string("submitRef")
            request.tab = try values.string("tab")
            for (name, value) in [("item", request.item), ("usernameRef", request.usernameRef), ("passwordRef", request.passwordRef),
                                  ("submitRef", request.submitRef)] where value?.isEmpty == true {
                throw .invalidRequest("\(name) is empty; leave it out instead")
            }
            if request.submitRef != nil, !request.submit {
                throw .invalidRequest("submitRef clicks to submit, so it cannot go with submit false")
            }
            if request.usernameRef != nil, request.usernameRef == request.passwordRef {
                throw .invalidRequest("usernameRef and passwordRef name the same field")
            }
            return request
        }
    }

    // MARK: The call

    /// One field the call fills.
    struct Field: Sendable, Equatable {
        var kind: SecretField
        var ref: String
    }

    /// What the call did inside its load watch.
    struct Run: Sendable {
        /// The fields filled, in order, with their outcomes.
        var filled: [(field: Field, outcome: ActionOutcome)] = []
        /// The field that failed and its error (already a category), when one did.
        var failed: (field: Field, error: EngineError)?
        /// A username the login does not have: the field was left as it was.
        var usernameMissing = false
        var submit: Submit?
        var settle: Result<SettleOutcome, EngineError>?
        var load: MainFrameLoad = .none

        enum Submit: Sendable {
            case pressed(ActionOutcome, ref: String)
            case clicked(ActionOutcome, ref: String)
            case failed(EngineError, clicking: String?)
            /// Not sent, because a dialog paused the page first.
            case paused
        }

        var dialog: PageDialog? {
            if let dialog = filled.lazy.compactMap({ $0.outcome.openedDialog }).first { return dialog }
            switch submit {
            case .pressed(let outcome, _)?, .clicked(let outcome, _)?: if let dialog = outcome.openedDialog { return dialog }
            default: break
            }
            if case .success(let settle)? = settle, case .heldDialog(let dialog)? = settle.reason { return dialog }
            return nil
        }

        /// The errors the run met: a field's, the submit's and the settle's.
        var errors: [EngineError] {
            var errors = [failed?.error].compactMap { $0 }
            if case .failed(let error, _)? = submit { errors.append(error) }
            if case .failure(let error)? = settle { errors.append(error) }
            return errors
        }
    }

    private func signIn(_ request: Request, on tab: TabTarget, caller: CallerIdentity, recorder: ProviderRecorder) async -> ToolReply {
        // 1. The form and its frame's origin.
        let form: SignInForm
        do {
            let formRequest = SignInFormRequest(username: request.usernameRef, password: request.passwordRef)
            switch try await engine.signInForm(formRequest, in: tab.tab, timeout: Self.formTimeout) {
            case .found(let found): form = found
            case .missing(let miss): return Self.reply(for: miss)
            }
        } catch {
            if error == .actionFailed(SecretActionFailure.originMismatch.message) {
                return .failure("origin_mismatch: the sign-in form is in a frame with no origin a saved login can be for (a sandboxed "
                    + "frame or a data: page); nothing was filled.")
            }
            return EngineToolCall.failureReply(for: error)
        }
        var details = Self.fieldLines(form)

        // 2. The scheme: https, or http on this Mac.
        guard matcher.canMatch(form.origin) else {
            let kind = form.origin.scheme == "http" ? "http_refused" : "origin_refused"
            return ToolReply(outcome: "\(kind): the sign-in form's frame is \(form.origin), and saved logins go only into https pages, "
                + "or http pages on this Mac (localhost); nothing was filled.", isError: true, details: details)
        }

        // 3. Which login.
        let item: CredentialItemID
        var candidate: CredentialCandidate?
        if let given = request.item {
            item = CredentialItemID(rawValue: given)
        } else {
            let search: CandidateSearch
            switch await Self.search(provider, origin: form.origin, timeout: Self.searchTimeout) {
            case .success(let found): search = found
            case .failure(let error): return credentialFailure(error, details: details, doing: "searching the saved logins")
            }
            details += search.unanswered.map(Self.unansweredLine)
            guard !search.candidates.isEmpty else {
                var outcome = "no_matching_item: no saved login matches \(form.origin), the sign-in form's frame"
                if !search.unanswered.isEmpty { outcome += ", in the accounts that answered" }
                return ToolReply(outcome: outcome + "; nothing was filled.", isError: true, details: details)
            }
            guard search.candidates.count == 1, search.unanswered.isEmpty else {
                return Self.choice(search, origin: form.origin, details: details)
            }
            candidate = search.candidates[0]
            item = search.candidates[0].id
        }
        details.insert(Self.loginLine(item: item, candidate: candidate), at: 0)

        // The person's approval of the login's first fill in this Claude session, before the provider reads any secret.
        if let approvals {
            switch await LoginApproval(approver: approvals).decide(
                item: item, candidate: candidate, origin: form.origin, caller: caller, purpose: .signIn, provider: provider,
                searchTimeout: Self.searchTimeout, details: details) {
            case .fill(let line):
                if let line { details.append(line) }
            case .refuse(let reply):
                return reply
            case .searchFailed(let error):
                return credentialFailure(error, details: details, doing: "finding the login to ask the person about")
            }
        }

        // 4. Fill, submit and settle, inside one load watch.
        let fields = [form.username.map { Field(kind: .username, ref: $0) }, form.password.map { Field(kind: .password, ref: $0) }]
            .compactMap { $0 }
        let engine = self.engine
        var run: Run
        // A fill the person approved while they had the session's window open waits for them to hand it back (ofs-ml8.4).
        let handBack = HandBackWaits()
        do {
            let watched = try await handBack.allowing(limit: Self.fieldTimeout) { () async throws(EngineError) in
                try await engine.watchingNextLoad(in: tab.tab) { () async throws(EngineError) -> Run in
                    await Self.fillAndSubmit(fields, item: item, request: request, in: tab.tab, using: engine, provider: recorder)
                }
            }
            run = watched.value
            run.load = watched.load
        } catch {
            LeaseRefusals.note([error])
            return EngineToolCall.failureReply(for: error)
        }
        // A fill refused because the person still held the page after the wait counts in the reveal's lease.
        LeaseRefusals.note(run.errors)
        var reply = await finish(run, item: item, form: form, candidate: candidate, request: request, details: details, tab: tab,
                                 recorder: recorder)
        if let line = handBack.line { reply.details.append(line) }
        return reply
    }

    /// The fields in order, stopping at the first that fails or pauses the page; then the submit; then the settle.
    static func fillAndSubmit(_ fields: [Field], item: CredentialItemID, request: Request, in tab: TabID, using engine: any BrowserEngine,
                              provider: ProviderRecorder) async -> Run {
        var run = Run()
        for field in fields {
            provider.forgetError()
            do {
                let outcome = try await engine.fillSecret(SecretFillRequest(target: .ref(field.ref), item: item, field: field.kind),
                                                          from: provider, in: tab, timeout: fieldTimeout)
                run.filled.append((field, outcome))
                if outcome.openedDialog != nil { break }
            } catch {
                // A login with no username: the password still goes in, and the username field stays as it was.
                if field.kind == .username, fields.count > 1, error == .actionFailed(SecretActionFailure.itemNotFound.message),
                   case .notFound? = provider.lastError {
                    run.usernameMissing = true
                    provider.forgetError()
                    continue
                }
                run.failed = (field, SecretActionFailure.reduced(error))
                break
            }
        }
        let wentIn = !run.filled.isEmpty
        if request.submit, wentIn, run.failed == nil {
            if run.dialog != nil {
                run.submit = .paused
            } else if let ref = request.submitRef {
                do {
                    run.submit = .clicked(try await engine.perform(.click(.ref(ref)), in: tab, timeout: submitTimeout), ref: ref)
                } catch {
                    run.submit = .failed(error, clicking: ref)
                }
            } else if let last = run.filled.last?.field {
                do {
                    let pressed = try await engine.perform(.press(keys: "Enter", target: .ref(last.ref)), in: tab, timeout: submitTimeout)
                    run.submit = .pressed(pressed, ref: last.ref)
                } catch {
                    run.submit = .failed(error, clicking: nil)
                }
            }
        }
        if wentIn, run.dialog == nil {
            run.settle = await SettleAfterAction.wait(in: tab, using: engine)
        }
        return run
    }

    // MARK: After the watch

    /// What became of the fill lock once the call's own input was done.
    enum LockEnd: Equatable {
        /// Nothing was filled, or the page loaded or began to load another document.
        case notAsked
        /// The page holds no filled secret any more: it moved on in place.
        case lifted
        /// Still held, left so: a username alone went in, nothing was submitted, or a dialog paused the page.
        case held
        /// Held after the submit, or after a failure, so the call cleared its fields; `lifted` says whether that lifted it,
        /// `failures` lists the fields that could not be cleared.
        case cleared(lifted: Bool, failures: [String])
    }

    private func finish(_ run: Run, item: CredentialItemID, form: SignInForm, candidate: CredentialCandidate?, request: Request,
                        details: [String], tab: TabTarget, recorder: ProviderRecorder) async -> ToolReply {
        var details = details
        let loaded: Bool = switch run.load {
        case .none: false
        case .pending, .loaded, .failed: true
        }
        let passwordFilled = run.filled.contains { $0.field.kind == .password }
        let submitted: Bool = switch run.submit {
        case .pressed?, .clicked?: true
        default: false
        }
        let submitFailed: Bool = if case .failed? = run.submit { true } else { false }
        // The fields the call may have put a secret in, in the order they are cleared: the one that failed when part of its value
        // may have gone in (typed and not kept whole, or the fill ended while typing), then those filled, the password first.
        var touched: [Field] = run.filled.map(\.field).reversed()
        if let (field, error) = run.failed, Self.mayHaveTyped(error) { touched.insert(field, at: 0) }

        // The lock: lifted by the page, or cleared by the call when the submit did not move on, could not be sent, or the call
        // failed after a fill.
        var lock = LockEnd.notAsked
        if !touched.isEmpty, !loaded, run.dialog == nil {
            let held = await heldLock(on: tab.tab)
            if !held {
                lock = .lifted
            } else if run.failed != nil || submitFailed || (submitted && passwordFilled) {
                lock = await clear(touched, on: tab.tab)
            } else {
                lock = .held
            }
        }

        // A field failed: its category, then what the call did before it.
        if let (field, error) = run.failed {
            var reply = fillFailure(error, field: field, item: item, form: form, recorder: recorder, details: details)
            reply.details += Self.lockLines(lock, fields: touched.reversed())
            if let first = run.filled.first { reply = reply.withInput(from: first.outcome) }
            return reply
        }

        // Everything the call filled went in.
        let what = Self.filledPhrase(run)
        var sentences = ["Filled \(what) of the saved login" + (candidate.map { " \"\(Self.quoted($0.title))\"" } ?? "")]
        var isError = false
        switch run.submit {
        case nil:
            sentences[0] += "."
            if !request.submit {
                sentences.append("Not submitted (submit false): submit the form yourself (click its button or press Enter in a filled field).")
            }
        case .pressed(_, let ref)?:
            let name = run.filled.last?.field.kind == .password ? "password" : "username"
            sentences[0] += " and pressed Enter in the \(name) field to submit."
            details.append("submit: pressed Enter in the \(name) field (ref \(ref)), the form's implicit submission, as a person's Enter")
        case .clicked(_, let ref)?:
            sentences[0] += " and clicked ref \(ref) to submit."
            details.append("submit: clicked ref \(ref)")
        case .failed(let error, let clicking)?:
            sentences[0] += "."
            let how = clicking.map { "clicking ref \($0)" } ?? "pressing Enter"
            // The filled fields are cleared (the cleared line): a page fill-locked with no submit on the way would refuse every
            // read, the one that finds the submit button included.
            let again = "call sign_in again with submitRef set to the form's submit button (from a snapshot read)"
            switch lock {
            case .cleared(true, _):
                sentences.append("Did not submit: \(how) failed (see the submit line), so Offstage cleared the filled fields; \(again).")
            case .cleared(false, _):
                sentences.append("Did not submit: \(how) failed (see the submit line), and Offstage could not clear every filled field, "
                    + "so the page is still fill-locked (see the cleared line).")
            default:
                sentences.append("Did not submit: \(how) failed (see the submit line); \(again).")
            }
            details.append("submit: failed: " + EngineToolCall.message(for: error))
            isError = true
        case .paused?:
            sentences[0] += "."
            sentences.append("Did not submit: a dialog paused the page first.")
        }
        if run.usernameMissing {
            details.append("username: the saved login has no username, so the username field was left as it was")
        }

        // What the page did next.
        var body: [String] = []
        let summary = (try? await engine.tabs(in: tab.session))?.first { $0.tab == tab.tab }
        if summary == nil {
            sentences.append("The tab then closed.")
        } else {
            sentences += FillTool.nextPage(run.load, body: &body)
            if let dialog = run.dialog {
                let place = dialog.tab == tab.tab ? "" : " on tab \(dialog.tab)"
                sentences.append("The page then opened a \(dialog.kind.rawValue) (dialog \(dialog.id)\(place)), which pauses it until it is answered.")
            }
        }
        let nextStep = "If it now asks for the password, call sign_in again with item \"\(Self.quoted(item.rawValue))\"."
        switch lock {
        case .notAsked:
            if submitted, !passwordFilled, loaded { sentences.append(nextStep) }
        case .lifted:
            if submitted {
                // A form inside a frame (ofs-285.1): the frame's own load is not the page's, and takes the fields with it.
                let how = form.isMainFrame ? "it moved on in place" : "its sign-in frame moved on or loaded another page"
                sentences.append("The page did not load a new page, and no field holds the filled values any more (\(how)); "
                    + (passwordFilled ? "read it to see where it is." : "read it to see where it is. " + nextStep))
            }
        case .held:
            if submitted, !passwordFilled {
                sentences.append("The page did not load a new page after the username went in. " + nextStep)
            }
            details += Self.lockLines(lock, fields: run.filled.map(\.field))
        case .cleared(let lifted, _):
            if submitted, !submitFailed {
                sentences.append("The sign-in did not move on within the settle time: after the submit the page still held the filled fields and "
                    + "loaded no new page (a wrong password, a captcha, a step on the same page, or a slow sign-in still running), "
                    + "so Offstage cleared them"
                    + (lifted ? "; read the page to see what it says." : ", but the page is still fill-locked (see the cleared line)."))
            }
            details += Self.lockLines(lock, fields: run.filled.map(\.field))
        }
        var page: PageContent?
        if let summary { page = PageContent(url: summary.url?.absoluteString, title: summary.title?.isEmpty == false ? summary.title : nil) }
        if !body.isEmpty {
            page = page ?? PageContent()
            page?.body = body.joined(separator: "\n")
        }
        var reply = ToolReply(outcome: sentences.joined(separator: " "), isError: isError, page: page, details: details)
        reply = Self.withInput(reply, from: run)
        if let settle = run.settle, summary != nil, run.dialog == nil { reply = reply.withSettle(settle) }
        for outcome in run.filled.map(\.outcome) { reply = reply.withClipboardWrites(from: outcome) }
        return reply
    }

    /// Whether a field's failure may have left part of the value in it: the value went in and was not kept whole (`value not
    /// accepted`, which also covers a page that moved the focus away mid-typing), or the fill ended while it ran (`timed out`,
    /// `page rejected the input`). The other categories are refusals before anything was sent.
    static func mayHaveTyped(_ error: EngineError) -> Bool {
        guard case .actionFailed(let message) = error else { return false }
        return [SecretActionFailure.notAccepted, .timedOut, .rejected].contains { $0.message == message }
    }

    /// Whether the tab's own fill lock holds now (the engine asks the page whether a filled field still holds a value).
    private func heldLock(on tab: TabID) async -> Bool {
        guard let lock = try? await engine.fillLock(blocking: tab) else { return false }
        return lock.tab == tab
    }

    /// Clears `fields` (an ordinary fill with an empty value, which takes a held field out of the lock), then asks the lock.
    private func clear(_ fields: [Field], on tab: TabID) async -> LockEnd {
        var failures: [String] = []
        for field in fields {
            do {
                _ = try await engine.perform(.fill(.ref(field.ref), text: "", replacing: true), in: tab, timeout: Self.clearTimeout)
            } catch {
                failures.append("the \(field.kind.rawValue) field (ref \(field.ref)): \(SecretActionFailure.message(for: error))")
            }
        }
        return .cleared(lifted: !(await heldLock(on: tab)), failures: failures)
    }

    // MARK: Replies

    /// `username field: ref 14`, `password field: ref 15` and the frame's origin.
    static func fieldLines(_ form: SignInForm) -> [String] {
        var lines: [String] = []
        if let ref = form.username { lines.append("username field: ref \(ref)") }
        if let ref = form.password { lines.append("password field: ref \(ref)") }
        lines.append("frame origin: \(form.origin)" + (form.isMainFrame ? "" : " (a frame inside the page; logins are matched to it, not to the top page)"))
        return lines
    }

    /// `login: item "fixture/login-a", title "...", account "personal"`.
    static func loginLine(item: CredentialItemID, candidate: CredentialCandidate?) -> String {
        var line = "login: item \"\(quoted(item.rawValue))\""
        if let candidate {
            line += ", title \"\(quoted(candidate.title))\""
            if let account = candidate.account { line += ", account \"\(quoted(account))\"" }
        }
        return line
    }

    /// The list of logins to choose from: nothing was filled.
    static func choice(_ search: CandidateSearch, origin: CredentialOrigin, details: [String]) -> ToolReply {
        let count = search.candidates.count
        var outcome = count == 1
            ? "choose a login: 1 saved login matches \(origin), the sign-in form's frame, but not every account answered; nothing was filled."
            : "choose a login: \(count) saved logins match \(origin), the sign-in form's frame; nothing was filled."
        outcome += " Call sign_in again with item set to the one to use."
        let lines = search.candidates.enumerated().map { index, candidate in
            var line = "login \(index + 1): item \"\(quoted(candidate.id.rawValue))\", title \"\(quoted(candidate.title))\""
            if let username = candidate.username, !username.isEmpty { line += ", username \"\(quoted(username))\"" }
            if let account = candidate.account { line += ", account \"\(quoted(account))\"" }
            if let code = candidate.hasOneTimeCode { line += ", one-time code: \(code ? "yes" : "no")" }
            return line
        }
        return ToolReply(outcome: outcome, details: lines + details)
    }

    /// An account that did not answer the search: its position, label and error kind, never the error's text (it may quote the
    /// account as 1Password names it).
    static func unansweredLine(_ account: UnansweredAccount) -> String {
        "not searched: account \(account.position) \"\(quoted(account.label))\" did not answer (\(account.error.kind))"
    }

    /// The reply for a form that could not be chosen.
    static func reply(for miss: SignInFormMiss) -> ToolReply {
        switch miss {
        case .noFields:
            return .failure("no_sign_in_form: the page shows no password field and no username field that takes text; nothing was filled. "
                + "Open the sign-in page first, or read the page (snapshot) and give the fields as usernameRef and passwordRef.")
        case .severalPasswordFields(let refs):
            return .failure("several_password_fields: the page shows \(refs.count) password fields (refs \(refs.joined(separator: ", "))); "
                + "nothing was filled. Read the page (snapshot) and give the sign-in form's fields as passwordRef and usernameRef.")
        case .severalUsernameFields(let refs):
            return .failure("several_username_fields: the page shows no password field and \(refs.count) fields that could take the "
                + "username (refs \(refs.joined(separator: ", "))); nothing was filled. Read the page (snapshot) and give the field as usernameRef.")
        case .differentFrames:
            return .failure("invalid request: usernameRef and passwordRef are in different frames; give the fields of one form. "
                + "Change the request and try again.")
        case .notATextField(let ref):
            return .failure("invalid request: ref \(ref) is not a field that takes text; give the sign-in form's username and password "
                + "fields from a snapshot read. Change the request and try again.")
        }
    }

    /// A field that failed: its category, and for the provider's refusals what the provider said in categories.
    private func fillFailure(_ error: EngineError, field: Field, item: CredentialItemID, form: SignInForm, recorder: ProviderRecorder,
                             details: [String]) -> ToolReply {
        var details = details
        details.append("\(field.kind.rawValue) field: failed")
        let nothing = "nothing was filled"
        let message: String = switch error {
        case .actionFailed(let text): text
        default: SecretActionFailure.message(for: error)
        }
        switch recorder.lastError {
        case .originMismatch(let origin, let websites)?:
            details.append("frame_origin: \(origin)")
            details.append("item_domains: " + (websites.isEmpty ? "none" : websites.map(Self.domain).joined(separator: ", ")))
            return ToolReply(outcome: "origin_mismatch: the login \"\(Self.quoted(item.rawValue))\" is not for this frame's origin; "
                + "\(field.kind == .password ? "the password was not filled" : nothing).", isError: true, details: details)
        case .some(let credential) where Self.isProviders(message, credential):
            return credentialFailure(credential, details: details, doing: "filling the \(field.kind.rawValue)", item: item)
        default:
            if message == SecretActionFailure.originMismatch.message {
                details.append("frame_origin: \(form.origin)")
                return ToolReply(outcome: "origin_mismatch: the frame of the \(field.kind.rawValue) field has no origin a saved login can be "
                    + "for (a sandboxed frame, or WebKit and the page disagree on it); \(nothing).", isError: true, details: details)
            }
            return ToolReply(outcome: message + ".", isError: true, details: details + [FillTool.secretHint(message)])
        }
    }

    /// Whether a fill's category `message` is the provider's refusal `error` (and not the engine's own failure after a provider
    /// error it recorded earlier, such as its own time limit while the provider still waited).
    static func isProviders(_ message: String, _ error: CredentialError) -> Bool {
        switch message {
        case SecretActionFailure.itemNotFound.message, SecretActionFailure.invalidRequest.message,
             SecretActionFailure.credentialUnavailable.message:
            return true
        case SecretActionFailure.timedOut.message:
            if case .timedOut = error { return true }
            return false
        default:
            return false
        }
    }

    /// A provider error, as its kind: the text only for the kinds whose text is the provider's instruction to the person.
    private func credentialFailure(_ error: CredentialError, details: [String], doing: String, item: CredentialItemID? = nil) -> ToolReply {
        var details = details
        if let detail = provider.scrubbedDetail(of: error) { details.append("detail: \(detail)") }
        let id = item.map { "\"\(Self.quoted($0.rawValue))\"" } ?? "the login"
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
        case .notFound: "\(id) is not in the password manager, or has no such field; call sign_in without item to list the logins for this page"
        case .invalidRequest: "\(id) is not an id from this tool's list; call sign_in without item to list the logins for this page"
        case .originMismatch: "\(id) is not for this frame's origin"
        }
        return ToolReply(outcome: "\(error.kind): \(sentence) (while \(doing)); nothing was filled.", isError: true, details: details)
    }

    /// What the fill lock refuses on the page, as the lock lines name it.
    static let refusedWhileLocked = "read, evaluate, screenshot, pdf, console, fetch and requests on this page"

    /// The lock's lines after the call's own input.
    static func lockLines(_ lock: LockEnd, fields: [Field]) -> [String] {
        let refs = fields.map { "ref \($0.ref)" }.joined(separator: " and ")
        switch lock {
        case .notAsked, .lifted:
            return []
        case .held:
            return ["fill lock: held: \(refusedWhileLocked) are refused until it loads another page or the filled "
                + "fields are cleared (fill \(refs) with an empty value)"]
        case .cleared(true, _):
            return ["cleared: the filled fields (\(refs)), so the fill lock lifted"]
        case .cleared(false, let failures):
            var line = "cleared: not every filled field could be cleared, so the fill lock holds: \(refusedWhileLocked) "
                + "are refused until it loads another page or the fields are cleared"
            if !failures.isEmpty { line += "; " + failures.joined(separator: "; ") }
            return [line]
        }
    }

    /// "the username and the password", "the password", "the username".
    static func filledPhrase(_ run: Run) -> String {
        let kinds = run.filled.map(\.field.kind)
        switch (kinds.contains(.username), kinds.contains(.password)) {
        case (true, true): return "the username and the password"
        case (false, true): return "the password"
        default: return "the username"
        }
    }

    /// The reply with the input line of the fills and the submit: one route when they agree, else the least trusted.
    static func withInput(_ reply: ToolReply, from run: Run) -> ToolReply {
        var outcomes = run.filled.map(\.outcome)
        switch run.submit {
        case .pressed(let outcome, _)?, .clicked(let outcome, _)?: outcomes.append(outcome)
        default: break
        }
        guard let first = outcomes.first else { return reply }
        let routes = outcomes.compactMap { InputRoute(of: $0) }
        guard Set(routes).count > 1 else { return reply.withInput(from: first) }
        var mixed = reply
        mixed.inputRoute = routes.min { FillTool.trust($0) < FillTool.trust($1) }
        return mixed
    }

    /// A website as host and port, without its scheme, path or query (an item's address may carry a token in either).
    static func domain(_ website: String) -> String {
        let withScheme = website.contains("://") ? website : "https://" + website
        guard let components = URLComponents(string: withScheme.replacingOccurrences(of: ":*", with: "")), let host = components.host,
              !host.isEmpty else { return "(not a web address)" }
        let shownHost = host.contains(":") && !host.hasPrefix("[") ? "[\(host)]" : host
        if website.contains(":*") { return shownHost + ":*" }
        return shownHost + (components.port.map { ":\($0)" } ?? "")
    }

    /// Text for a double-quoted span: a quote, a backslash and line breaks escaped (`ToolReply.jsonEscaped`).
    static func quoted(_ text: String) -> String { ToolReply.jsonEscaped(text) }

    /// The provider's candidate search within `timeout`: a provider that does not answer in time is canceled.
    static func search(_ provider: any CredentialProvider, origin: CredentialOrigin,
                       timeout: Duration) async -> Result<CandidateSearch, CredentialError> {
        await withTaskGroup(of: Result<CandidateSearch, CredentialError>?.self) { group in
            group.addTask {
                do throws(CredentialError) {
                    return .success(try await provider.searchCandidates(for: origin))
                } catch {
                    return .failure(error)
                }
            }
            group.addTask {
                try? await Task.sleep(for: timeout)
                return nil
            }
            let first = await group.next()
            group.cancelAll()
            return (first ?? nil) ?? .failure(.timedOut("the password manager did not answer within \(timeout)"))
        }
    }
}

extension SignInTool {
    /// The provider the call's fills go through: the app's, with what the engine's resolve calls met kept for the reply. The
    /// engine reduces a provider error to a category, so this is how the tool knows an origin mismatch's websites, the error's
    /// kind, and the username it must redact. It keeps no password: a password resolved is handed on and not kept.
    final class ProviderRecorder: CredentialProvider {
        private struct Seen: Sendable {
            var lastError: CredentialError?
            var usernames: [String] = []
        }

        private let base: any CredentialProvider
        private let seen = Mutex(Seen())

        init(_ base: any CredentialProvider) {
            self.base = base
        }

        /// The last error a resolve threw.
        var lastError: CredentialError? { seen.withLock { $0.lastError } }
        /// Every username resolved during the call.
        var usernames: [String] { seen.withLock { $0.usernames } }

        func forgetError() { seen.withLock { $0.lastError = nil } }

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
                let value = try await base.resolve(request)
                if request.field == .username, !value.isEmpty {
                    let username = value.revealedString()
                    seen.withLock { $0.usernames.append(username) }
                }
                return value
            } catch {
                seen.withLock { $0.lastError = error }
                throw error
            }
        }

        func oneTimeCode(for item: CredentialItemID, boundTo origin: CredentialOrigin) async throws(CredentialError) -> OneTimeCode {
            try await base.oneTimeCode(for: item, boundTo: origin)
        }

        func scrubbedDetail(of error: CredentialError) -> String? { base.scrubbedDetail(of: error) }
    }
}
