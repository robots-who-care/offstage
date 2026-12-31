import Foundation
import MCP
import OffstageEngine

/// The `fill` tool (ofs-vhe.19): sets one or more fields in one call, text fields and
/// selects alike, optionally presses Enter to submit, then settles. It replaces browser_type, _fill_form, _select_option and
/// _press_sequentially.
///
/// - **Fields.** Each has its own target (`TargetArgument`: a ref, a role with an optional name, or a text) and a value,
///   and runs as one engine action, in order. A text field, text area or editing host gets `PageAction.fill` with
///   `replacing: true`: text entry (ofs-vhe.11) in automatic mode, paste-style with a per-key retry on a mismatch and per
///   key for a one-time-code target, or with `perKey` per key (`TextEntryMode.perKey`). Each field gets the action's
///   actionability checks and wait (ofs-vhe.13) and its own timeout (`fieldTimeout`).
/// - **Selects.** The tool needs no field kind from the agent: a fill at a `<select>` is refused before anything is typed
///   (`SelectRules.notTyped`), and the tool then sends `PageAction.select` with the same target and value; a role target
///   whose role is a select's (combobox, listbox) tries the select first and falls back to the fill on
///   `SelectRules.notASelect`. The engine matches the value to the options' values first and, only when none is, to their
///   trimmed labels (`OptionMatch`, ofs-pel), chooses the option through WebKit's `selectMenuItem` with its value (measured:
///   it matches values, not labels; harness/fixtures/notes/select-change.md) and then by its index, then dispatches
///   `input` and `change` from script, which the page sees as untrusted (selectMenuItem fires none); the select is never
///   clicked or keyed, so no native menu can open (ofs-vhe.24). The reply's `option:` line says which matched, and an
///   `events:` line says the events were untrusted. A text that names no option, only a disabled one, or several with
///   different values chooses nothing, and the reply lists the options in the untrusted block (`OptionReply`, ofs-6kw).
/// - **Stop at the first failure.** A field that fails (a target that matches no element or several, an element that did
///   not become actionable, a refusal, a secret the field did not keep) ends the call: the fields after it are reported as
///   not attempted, and nothing is submitted. A form half-filled past a failure, then submitted, is worse than one the
///   agent finishes knowingly. An ordinary value the field shows differently (a mask, a formatter) is not a failure:
///   the call goes on, and the field's lines say so. A confirm or prompt a field raises pauses the page: the call
///   stops there too.
/// - **Submit.** With `submit`, once every field went in, Enter is pressed (`PageAction.press`, trusted on the SPI route)
///   in the last field the call filled that is a single-line `<input>` (`TextEntryReport.FieldKind.input`): the form's
///   implicit submission, as a person's Enter. Never in a select (it would open its native menu), a text area or
///   editable content (a line break); with no such field the submit is refused, before any key, and when a field's kind
///   could not be told (the reader could not reach it, ofs-ci7), the refusal says so. The script route has no key press,
///   so there the submit fails with the route's refusal. Nor is Enter pressed when a field the call filled is known to hold
///   less than its value (`TextEntryReport.isShort`, ofs-03s: the typing stopped before the whole text went in, or the value
///   read back has fewer characters): a form sent with a short value, a password missing a character, is worse than one the
///   agent submits after checking. A reformatted value that is as long or longer (a mask's punctuation) still submits.
/// - **Secrets.** A field with `secret` goes to the engine as `.carriesSecret`: its value crosses as an argument only, it
///   is never put in the reply (the engine's summaries and errors for it are fixed categories, and the field never has a
///   shown value: a value it did not keep fails "fill failed: value not accepted", and one that could not be read back
///   succeeds "not verified"), its failures say only their category (`SecretActionFailure`), and the reply is redacted of
///   it in page text and in the spans of Offstage's lines that quote page or agent text, never in refs, field numbers or
///   timings (`CallSecretRedaction`, ofs-if3). The helper's debug trace writes its length only (`HelperRelay.TraceRedaction`). A secret field is
///   never treated as a select. A call with a secret field takes the session's one turn for secret fills (`SecretFillGate`,
///   ofs-5uz.12), shared with sign_in and fill_totp: while another runs, it is refused (`fill_busy`) and nothing is filled.
///   When such a call submits and the page neither loads another document nor lets go of the filled values (the submit did
///   not move on, or Enter could not be pressed), the call clears its secret fields, as sign_in does, so the page is not left
///   fill-locked with nothing on the way to release it.
/// - **Settle.** After the last field, or after the submit, the tab settles like every action (`SettleAfterAction`,
///   ofs-vhe.15), inside the load watch around the whole call (`watchingNextLoad`), so the reply can say the call loaded a
///   new page. Nothing is settled when no field went in (the first failed) or a dialog paused the page.
/// - **Reply.** One field reads like the click tool's reply: Offstage's outcome line, `pageChanged`, the `input:` line
///   (`withInput`), the target and actionability lines, the text entry lines (`TextEntryReply`) or the `option:` line, the
///   submit line and the settle line. Several fields get a summary line, then each field's lines prefixed `field N`,
///   every field with its own outcome line. When the fields' routes differ, the `input:` line names the least trusted
///   one and each field has its own `field N input:` line. Page text (a resolved element's role and name, a field's
///   shown value, a cover or candidate list, a failed load's error, the URL and title) goes only in the untrusted block.
///   Then the clipboard writes the fill caused (`withClipboardWrites`) and the session's page notices.
public struct FillTool: ToolRunning {
    /// How long each field's action may take: resolving a role or text target, the actionability wait (at most 5 s plus
    /// the last pass), and text entry, whose per-key typing runs about 33 ms a key and may type a field twice (paste-style,
    /// then per key). The settle after the last field comes on top (`SettleAfterAction.longestWait`).
    public static let fieldTimeout: Duration = .seconds(15)
    /// How long the submit's Enter may take.
    public static let submitTimeout: Duration = .seconds(10)
    /// How long each read of the page's text that decides `pageChanged` may take.
    static let textReadTimeout: Duration = .seconds(5)

    /// How long clearing one secret field after a submit that did not move on may take.
    static let clearTimeout: Duration = .seconds(10)

    private let engine: any BrowserEngine
    private let tabs: any TabResolving
    private let fieldTimeout: Duration
    /// One secret fill at a time per session, shared with sign_in and fill_totp (ofs-5uz.12).
    private let gate: SecretFillGate

    public init(engine: any BrowserEngine, tabs: any TabResolving, fieldTimeout: Duration = FillTool.fieldTimeout,
                gate: SecretFillGate = SecretFillGate()) {
        self.engine = engine
        self.tabs = tabs
        self.fieldTimeout = fieldTimeout
        self.gate = gate
    }

    public func run(_ call: ToolCall) async throws -> ToolReply {
        // Checked before the tab is resolved: a bad request takes no page notices.
        let request = try Request.parse(call.arguments)
        let tab = try await tabs.resolveTab(for: call.caller, requested: request.tab)
        let reply: ToolReply
        if request.fields.contains(where: \.secret) {
            reply = switch await gate.withTurn(in: tab.session, tool: "fill", tab: tab.tab, { await fill(request, on: tab) }) {
            case .success(let filled): filled
            case .failure(let busy): busy.reply(for: "fill", nothing: "nothing was filled")
            }
        } else {
            reply = await fill(request, on: tab)
        }
        // Dialogs held or answered in advance, alerts accepted, permissions refused and clipboard writes no outcome carried.
        return await reply.withPageNotices(from: engine, for: tab).redacting(request.fields.filter(\.secret).map(\.value))
    }

    // MARK: Arguments

    /// One field as the call gives it.
    struct Field: Sendable, Equatable {
        var target: ElementTarget
        var value: String
        var perKey = false
        var secret = false
    }

    /// The call's arguments.
    struct Request: Sendable, Equatable {
        var fields: [Field]
        var submit = false
        var tab: String?

        static let keys: Set<String> = ["fields", "submit", "tab"]
        static let fieldKeys: Set<String> = TargetArgument.keys.union(["value", "perKey", "secret"])

        /// Throws `invalidRequest`, naming the field and what to change, for an argument the tool does not take, no fields,
        /// a field that is not an object, a field without a target or a value, a malformed target and a wrong type.
        static func parse(_ arguments: [String: Value]) throws(EngineError) -> Request {
            if let unknown = arguments.keys.sorted().first(where: { !keys.contains($0) }) {
                let perKey = unknown == "perKey" ? ": perKey goes on each field that needs it" : ""
                throw .invalidRequest("fill takes fields, submit and tab, not \(unknown)\(perKey)")
            }
            guard case .array(let list)? = arguments["fields"], !list.isEmpty else {
                throw .invalidRequest("fields must be a list of one or more fields, each a target (ref, role or text) and a value")
            }
            var fields: [Field] = []
            for (index, item) in list.enumerated() {
                let number = index + 1
                guard case .object(let values) = item else {
                    throw .invalidRequest("field \(number) must be an object: a target (ref, role or text) and a value")
                }
                if let unknown = values.keys.sorted().first(where: { !fieldKeys.contains($0) }) {
                    throw .invalidRequest("field \(number) has no argument \(unknown): a field takes ref, role, name, text, exact, value, perKey and secret")
                }
                let field = ToolArguments(values)
                let target: ElementTarget?
                do {
                    target = try TargetArgument.parse(values)
                } catch {
                    throw Self.prefixed(error, number)
                }
                guard let target else { throw .invalidRequest("field \(number): give the element as ref, role or text") }
                let value: String?
                let perKey: Bool?
                let secret: Bool?
                do {
                    value = try field.string("value")
                    perKey = try field.bool("perKey")
                    secret = try field.bool("secret")
                } catch {
                    throw Self.prefixed(error, number)
                }
                guard let value else {
                    throw .invalidRequest("field \(number) needs a value: the text to type, or the label or value of a select's option")
                }
                fields.append(Field(target: target, value: value, perKey: perKey ?? false, secret: secret ?? false))
            }
            let flags = ToolArguments(arguments)
            return Request(fields: fields, submit: try flags.bool("submit") ?? false, tab: try flags.string("tab"))
        }

        private static func prefixed(_ error: EngineError, _ number: Int) -> EngineError {
            guard case .invalidRequest(let message) = error else { return error }
            return .invalidRequest("field \(number): \(message)")
        }
    }

    // MARK: Filling

    /// What became of one field.
    enum FieldResult: Sendable, Equatable {
        /// The field went in: typed (`.text`) or its option chosen (`.select`).
        case done(ActionOutcome, Kind)
        /// The field failed with this error (for a secret, already reduced to its category).
        case failed(EngineError)
        /// An earlier field failed or paused the page, so this one was not tried.
        case notAttempted

        enum Kind: Sendable, Equatable { case text, select }

        var outcome: ActionOutcome? {
            if case .done(let outcome, _) = self { return outcome }
            return nil
        }
    }

    /// What became of the submit.
    enum SubmitResult: Sendable, Equatable {
        /// Enter was pressed in field `field` (1-based), at `ref` when the field's outcome named one.
        case pressed(ActionOutcome, field: Int, ref: String?)
        /// Pressing Enter in field `field` failed.
        case failed(EngineError, field: Int)
        /// No key was sent, for this reason.
        case notSent(NotSent)

        enum NotSent: Sendable, Equatable {
            /// A field failed or a dialog paused the page first.
            case stopped
            /// The call filled no single-line input.
            case noInput
            /// The page left the document after field N's input (a widget that submits itself).
            case pageLeft(field: Int)
            /// The call filled no field known to be a single-line input, and field N's kind could not be told: the reader could
            /// not reach it after the fill, and the read did not say either (ofs-ci7).
            case kindUnknown(field: Int)
            /// Field N (the first such) is known to hold less than its value (`TextEntryReport.isShort`, ofs-03s).
            case shortValue(field: Int)
        }

        var outcome: ActionOutcome? {
            if case .pressed(let outcome, _, _) = self { return outcome }
            return nil
        }
    }

    /// Everything the call did inside its load watch.
    struct Run: Sendable, Equatable {
        var results: [FieldResult]
        var submit: SubmitResult?
        /// The settle after the last action; nil when nothing went in or a dialog paused the page.
        var settle: Result<SettleOutcome, EngineError>?
        var load: MainFrameLoad = .none
    }

    private func fill(_ request: Request, on tab: TabTarget) async -> ToolReply {
        // The tab before, for `pageChanged` and the tabs the page opens, as the click tool reads them. Neither read stops the
        // call.
        let tabsBefore = (try? await engine.tabs(in: tab.session)) ?? []
        let summaryBefore = tabsBefore.first { $0.tab == tab.tab }
        var textBefore: String?
        if summaryBefore?.url != nil { textBefore = try? await engine.read(tab.tab, as: .text, timeout: Self.textReadTimeout).body }
        let engine = self.engine, fieldTimeout = self.fieldTimeout
        var run: Run
        do {
            let watched = try await engine.watchingNextLoad(in: tab.tab) { () async throws(EngineError) -> Run in
                await Self.runFields(request, in: tab.tab, using: engine, fieldTimeout: fieldTimeout)
            }
            run = watched.value
            run.load = watched.load
        } catch {
            return .failure(EngineToolCall.message(for: error))
        }
        // Nothing went in: nothing changed that a read must account for.
        guard run.results.contains(where: { $0.outcome != nil }) else {
            return Self.reply(for: run, request: request, tab: tab.tab, after: summaryBefore, pageChanged: nil, newTabs: [])
        }
        let tabsAfter = try? await engine.tabs(in: tab.session)
        let after = tabsAfter?.first { $0.tab == tab.tab }
        var pageChanged = ClickTool.pageChanged(before: summaryBefore, after: after, load: run.load)
        if pageChanged == nil, let textBefore, Self.pausingDialog(run) == nil,
           let textAfter = try? await engine.read(tab.tab, as: .text, timeout: Self.textReadTimeout).body {
            pageChanged = textAfter != textBefore
        }
        let opened = (tabsAfter ?? []).filter { summary in !tabsBefore.contains { $0.tab == summary.tab } }.map(\.tab)
        let cleared = await clearSecrets(after: run, request: request, in: tab.tab)
        var reply = Self.reply(for: run, request: request, tab: tab.tab, after: after, pageChanged: pageChanged, newTabs: opened)
        if let cleared {
            reply.outcome += " " + cleared.sentence
            reply.details.append(cleared.line)
        }
        return reply
    }

    /// What clearing the secret fields after the submit did.
    struct SecretClear: Equatable {
        /// The refs cleared (or tried), in the order the fields came.
        var refs: [String]
        /// Enter went in (false: pressing it failed).
        var pressed: Bool
        /// The lock lifted afterward.
        var lifted: Bool
        var failures: [String] = []

        var sentence: String {
            let what = pressed ? "The page still held the filled secret fields after the submit and loaded no new page, so Offstage cleared them"
                : "Nothing is on the way to submit the filled secret fields, so Offstage cleared them"
            guard lifted else { return what + ", but the page is still fill-locked (see the cleared line)." }
            return what + (pressed ? "; read the page to see what it says."
                : "; read the page for its submit button, fill them again and click it.")
        }

        var line: String {
            let list = refs.map { "ref \($0)" }.joined(separator: " and ")
            if lifted { return "cleared: the secret fields (\(list)), so the fill lock lifted" }
            return "cleared: not every secret field could be cleared, so the fill lock holds: \(SignInTool.refusedWhileLocked) are refused "
                + "until it loads another page or the fields are cleared" + (failures.isEmpty ? "" : "; " + failures.joined(separator: "; "))
        }
    }

    /// After a submit (pressed, or a press that failed) that loaded nothing, with the tab's own lock still held: clears every
    /// secret field the call filled, the last first, with an ordinary fill of an empty value, then asks the lock again. Nil when
    /// there was nothing to clear: no submit, no secret went in, the page loaded or let go of the values, or a dialog paused it.
    private func clearSecrets(after run: Run, request: Request, in tab: TabID) async -> SecretClear? {
        let pressed: Bool
        switch run.submit {
        case .pressed?: pressed = true
        case .failed?: pressed = false
        default: return nil
        }
        guard case .none = run.load, Self.pausingDialog(run) == nil else { return nil }
        let targets: [(ref: String?, target: ElementTarget)] = run.results.indices.compactMap { index in
            let field = request.fields[index]
            guard field.secret, let outcome = run.results[index].outcome else { return nil }
            if let ref = outcome.resolvedTarget?.ref { return (ref, .ref(ref)) }
            if case .ref(let given) = field.target { return (given, field.target) }
            return (nil, field.target)
        }
        guard !targets.isEmpty, (try? await engine.fillLock(blocking: tab))?.tab == tab else { return nil }
        var failures: [String] = []
        for (ref, target) in targets.reversed() {
            do {
                _ = try await engine.perform(.fill(target, text: "", replacing: true), in: tab, timeout: Self.clearTimeout)
            } catch {
                failures.append("the field" + (ref.map { " at ref \($0)" } ?? "") + ": " + SecretActionFailure.message(for: error))
            }
        }
        let lifted = (try? await engine.fillLock(blocking: tab))?.tab != tab
        return SecretClear(refs: targets.compactMap(\.ref), pressed: pressed, lifted: lifted, failures: failures)
    }

    /// The fields in order, stopping at the first that fails or pauses the page, then the submit, then the settle.
    static func runFields(_ request: Request, in tab: TabID, using engine: any BrowserEngine, fieldTimeout: Duration) async -> Run {
        var results: [FieldResult] = []
        var stopped = false
        for field in request.fields {
            guard !stopped else {
                results.append(.notAttempted)
                continue
            }
            do {
                let (outcome, kind) = try await perform(field, in: tab, using: engine, timeout: fieldTimeout)
                results.append(.done(outcome, kind))
                // The page is paused until the dialog is answered: nothing more can go in.
                if outcome.openedDialog != nil { stopped = true }
            } catch {
                results.append(.failed(field.secret ? SecretActionFailure.reduced(error) : error))
                stopped = true
            }
        }
        var run = Run(results: results)
        if request.submit {
            run.submit = stopped ? .notSent(.stopped) : await submit(after: results, fields: request.fields, in: tab, using: engine)
        }
        if results.contains(where: { $0.outcome != nil }), pausingDialog(run) == nil {
            run.settle = await SettleAfterAction.wait(in: tab, using: engine)
        }
        return run
    }

    /// One field's action: a fill, or a select for a `<select>` (see the type's notes).
    static func perform(_ field: Field, in tab: TabID, using engine: any BrowserEngine,
                        timeout: Duration) async throws(EngineError) -> (ActionOutcome, FieldResult.Kind) {
        let fill = PageAction.fill(field.target, text: field.value, replacing: true, entry: field.perKey ? .perKey : .automatic)
        if field.secret {
            return (try await engine.perform(fill, sensitivity: .carriesSecret, in: tab, timeout: timeout), .text)
        }
        let select = PageAction.select(field.target, value: field.value)
        if case .role(let role, _, _) = field.target, selectRoles.contains(role.lowercased()) {
            do {
                return (try await engine.perform(select, in: tab, timeout: timeout), .select)
            } catch where error == SelectRules.notASelect {
                // A combobox that takes text (an autocomplete input): typed below.
            }
        }
        do {
            return (try await engine.perform(fill, in: tab, timeout: timeout), .text)
        } catch where error == SelectRules.notTyped {
            return (try await engine.perform(select, in: tab, timeout: timeout), .select)
        }
    }

    /// The snapshot roles of a `<select>`: a menu is a combobox, a list box (`size` or `multiple`) a listbox.
    static let selectRoles: Set<String> = ["combobox", "listbox"]

    /// Enter in the last single-line input the call filled, unless the page left the document after it, or a field the call
    /// filled holds less than its value (ofs-03s). With no such input, a field whose kind could not be told
    /// (`TextEntryReport.Unreadable.unreachable` with no field kind, ofs-ci7) refuses the submit for that reason, not as if no
    /// text input had been filled.
    static func submit(after results: [FieldResult], fields: [Field], in tab: TabID, using engine: any BrowserEngine) async -> SubmitResult {
        func report(_ index: Int) -> TextEntryReport? {
            guard case .done(let outcome, .text) = results[index] else { return nil }
            return outcome.textEntry
        }
        let candidate = results.indices.last { report($0)?.fieldKind == .input }
        guard let index = candidate, let outcome = results[index].outcome else {
            let unknown = results.indices.last { report($0).map { $0.fieldKind == nil && $0.unreadable == .unreachable } ?? false }
            return .notSent(unknown.map { .kindUnknown(field: $0 + 1) } ?? .noInput)
        }
        if outcome.textEntry?.unreadable == .pageLeft { return .notSent(.pageLeft(field: index + 1)) }
        if let short = results.indices.first(where: { report($0)?.isShort == true }) { return .notSent(.shortValue(field: short + 1)) }
        // The ref the field resolved to; else the field's own target, resolved again for the key.
        var ref = outcome.resolvedTarget?.ref
        if ref == nil, case .ref(let given) = fields[index].target { ref = given }
        do {
            let target = ref.map { ElementTarget.ref($0) } ?? fields[index].target
            let pressed = try await engine.perform(.press(keys: "Enter", target: target), in: tab, timeout: submitTimeout)
            return .pressed(pressed, field: index + 1, ref: ref)
        } catch {
            return .failed(error, field: index + 1)
        }
    }

    /// The dialog that paused the page during a field, the submit or the settle, if any.
    static func pausingDialog(_ run: Run) -> PageDialog? {
        if let dialog = run.results.lazy.compactMap({ $0.outcome?.openedDialog }).first { return dialog }
        if let dialog = run.submit?.outcome?.openedDialog { return dialog }
        if case .success(let settle)? = run.settle, case .heldDialog(let dialog)? = settle.reason { return dialog }
        return nil
    }

    // MARK: Reply

    /// One field's part of the reply, before it is placed: its sentence, Offstage's lines and the page text.
    struct FieldPart {
        /// What happened, as an outcome line: "Filled the field at ref 12."
        var sentence: String
        /// Offstage's lines, unprefixed (`entry: paste-style`).
        var details: [String] = []
        /// Page text for the untrusted block, one line each, as a one-field reply shows it (`field: textbox "Email" [ref=14]`,
        /// `field value: ...`, or a failure's own lines).
        var page: [String] = []
        /// The failure reply, for a field that failed.
        var failure: ToolReply?
        /// The field went in but is not verified: it shows another value, or could not be read back.
        var unverified = false

        /// The field's own line in a several-field reply, after `field N: `.
        var fieldLine: String {
            var text = sentence
            if text.hasSuffix(".") { text.removeLast() }
            if failure == nil || text.hasPrefix("fill failed: ") { return FillTool.lowercasedFirst(text) }
            return "failed: " + FillTool.lowercasedFirst(text)
        }
    }

    static func reply(for run: Run, request: Request, tab: TabID, after: TabSummary?, pageChanged: Bool?, newTabs: [TabID]) -> ToolReply {
        let total = request.fields.count
        let single = total == 1
        let parts = run.results.enumerated().map { index, result in part(for: result, field: request.fields[index]) }
        let done = run.results.filter { $0.outcome != nil }.count
        let failedIndex = run.results.firstIndex { if case .failed = $0 { true } else { false } }
        let paused = pausingDialog(run)

        // One field that failed reads as the click tool's failure: nothing went in.
        if single, done == 0 {
            var reply = parts[0].failure ?? .failure(parts[0].sentence)
            if run.submit != nil { reply.outcome += " Nothing was submitted." }
            return reply
        }

        // The input routes of everything that went in: one line when they agree, else the least trusted and one per action.
        var delivered: [ActionOutcome] = run.results.compactMap(\.outcome)
        if let pressed = run.submit?.outcome { delivered.append(pressed) }
        let routes = delivered.compactMap { InputRoute(of: $0) }
        let mixed = Set(routes).count > 1 || (delivered.count > 1 && delivered.contains { !$0.failedRoutes.isEmpty })

        // The outcome line: what the fields did, the submit, then what the page did next.
        var sentences: [String] = []
        var isError = failedIndex != nil
        if single {
            sentences.append(parts[0].sentence)
        } else if let failedIndex {
            var line = "Filled \(done) of \(total) fields: field \(failedIndex + 1) failed"
            if failedIndex + 1 < total { line += ", so \(notAttempted(from: failedIndex + 2, to: total))" }
            sentences.append(line + ".")
        } else if done < total {
            sentences.append("Filled \(done) of \(total) fields.")
        } else {
            let unverified = parts.indices.filter { parts[$0].unverified }.map { $0 + 1 }
            var line = "Filled \(total) fields"
            if !unverified.isEmpty { line += "; \(fieldList(unverified)) \(unverified.count == 1 ? "is" : "are") not verified" }
            sentences.append(line + ".")
        }
        var submitDetails: [String] = []
        switch run.submit {
        case nil:
            break
        case .pressed(let pressed, let field, let ref)?:
            sentences.append(single ? "Pressed Enter in it to submit." : "Pressed Enter in field \(field) to submit.")
            var line = "submit: pressed Enter in " + (single ? "the field" : "field \(field)")
            if let ref, TargetArgument.isRefShaped(ref) { line += " (ref \(ref))" }
            submitDetails.append(line + ", the form's implicit submission, as a person's Enter")
            if mixed { submitDetails.append("submit input: " + inputText(pressed)) }
        case .failed(let error, let field)?:
            sentences.append("Did not submit: pressing Enter in \(single ? "the field" : "field \(field)") failed (see the submit line); "
                + "click the form's submit button instead.")
            submitDetails.append("submit: failed: " + EngineToolCall.message(for: error))
            isError = true
        case .notSent(.stopped)?:
            sentences.append("Nothing was submitted.")
            isError = true
        case .notSent(.noInput)?:
            sentences.append("Did not submit: the call filled no single-line text input to press Enter in; click the form's submit button instead.")
            submitDetails.append("submit: not sent: Enter goes only into an input, where it submits the form; in a select it would open "
                + "the native menu, and in a text area or editable content it adds a line break")
            isError = true
        case .notSent(.pageLeft(let field))?:
            sentences.append("Did not submit: the page left the document after \(single ? "the field" : "field \(field)") went in, "
                + "as a form that submits itself does; read the page to see where it is.")
            submitDetails.append("submit: not sent: the page had already moved on")
        case .notSent(.kindUnknown(let field))?:
            let subject = single ? "the field's" : "field \(field)'s"
            sentences.append("Did not submit: \(subject) kind could not be read back after the fill, so Offstage cannot tell whether it "
                + "is a single-line text input; press Enter in it with press, or click the form's submit button.")
            submitDetails.append("submit: not sent: Enter goes only into a single-line input, where it submits the form; in a text area "
                + "or editable content it adds a line break, and the reader could not reach \(single ? "the field" : "field \(field)") to tell")
            isError = true
        case .notSent(.shortValue(let field))?:
            let subject = single ? "the field holds" : "field \(field) holds"
            sentences.append("Did not submit: \(subject) fewer characters than its value (see the verified line); read the page and fill "
                + "it again, then press Enter in it with press or click the form's submit button.")
            submitDetails.append("submit: not sent: \(single ? "the field's" : "field \(field)'s") value is short of the text, and a form "
                + "submitted with a short value (a password missing a character) is worse than one submitted after a check")
            isError = true
        }
        var body: [String] = []
        if done == 0 {
            // Nothing went in: the page did nothing the call must account for.
        } else if after == nil {
            sentences.append("The tab then closed.")
        } else {
            sentences += nextPage(run.load, body: &body)
            if let paused {
                let place = paused.tab == tab ? "" : " on tab \(paused.tab)"
                var line = "The page then opened a \(paused.kind.rawValue) (dialog \(paused.id)\(place)), which pauses it until it is answered"
                if let during = run.results.firstIndex(where: { $0.outcome?.openedDialog != nil }), during + 1 < total {
                    line += ", so \(notAttempted(from: during + 2, to: total))"
                    isError = true
                }
                sentences.append(line + ".")
            }
        }

        // Each field's lines, then the submit's, then the tabs the page opened.
        var details: [String] = []
        for (index, part) in parts.enumerated() {
            let number = index + 1
            let input = mixed ? run.results[index].outcome.map { ["input: " + inputText($0)] } ?? [] : []
            if single {
                details += input + part.details
                body += part.page
            } else {
                details.append("field \(number): " + part.fieldLine)
                details += (input + part.details).map { prefixed($0, number) }
                body += part.page.map { pageLine($0, number) }
            }
        }
        details += submitDetails
        if !newTabs.isEmpty {
            let listed = newTabs.map(\.rawValue).joined(separator: ", ")
            details.append("new tab\(newTabs.count == 1 ? "" : "s"): \(listed), opened by the page during the fill; "
                + "the current tab stays this one: select \(newTabs.count == 1 ? "it" : "one") with tabs to act on it")
        }

        var page: PageContent?
        if let after { page = PageContent(url: after.url?.absoluteString, title: after.title?.isEmpty == false ? after.title : nil) }
        if !body.isEmpty {
            page = page ?? PageContent()
            page?.body = body.joined(separator: "\n")
        }
        var reply = ToolReply(outcome: sentences.joined(separator: " "), isError: isError, pageChanged: paused == nil ? pageChanged : nil,
                              page: page, details: details)
        if let first = delivered.first {
            if mixed {
                reply.inputRoute = routes.min { trust($0) < trust($1) }
            } else {
                reply = reply.withInput(from: first)
            }
        }
        // The outcome line already says when the tab closed or a dialog paused the page.
        if let settle = run.settle, after != nil, paused == nil { reply = reply.withSettle(settle) }
        for outcome in delivered { reply = reply.withClipboardWrites(from: outcome) }
        return reply
    }

    /// The part of the reply for one field.
    static func part(for result: FieldResult, field: Field) -> FieldPart {
        switch result {
        case .notAttempted:
            return FieldPart(sentence: "Not attempted.")
        case .failed(let error):
            if field.secret, case .actionFailed(let message) = error, SecretActionFailure.allCases.contains(where: { $0.message == message }) {
                let reply = ToolReply(outcome: message, isError: true, details: [secretHint(message)])
                return FieldPart(sentence: message, details: reply.details, failure: reply)
            }
            let failure = failureReply(for: error)
            return FieldPart(sentence: failure.outcome, details: failure.details,
                             page: failure.page?.body.map { $0.components(separatedBy: "\n") } ?? [], failure: failure)
        case .done(let outcome, let kind):
            var part = FieldPart(sentence: "")
            let element = elementPhrase(outcome, target: field.target, kind: kind)
            if let resolved = outcome.resolvedTarget {
                part.details += TargetArgument.resolvedDetails(resolved)
                part.page.append("field: " + TargetArgument.elementLine(resolved.element))
            }
            if let waited = ActionabilityReply.waitedDetail(outcome) { part.details.append(waited) }
            switch kind {
            case .select:
                part.sentence = "Chose an option in \(element)."
                if let match = outcome.optionMatch { part.details.append("option: " + optionText(match)) }
                // WebKit's selectMenuItem fires no events, so the engine dispatches input and change from script: an
                // `input: spi` line alone would read as trusted (harness/fixtures/notes/select-change.md).
                if outcome.route == .spi { part.details.append(selectEvents) }
            case .text:
                part.sentence = "Filled \(element)."
                if let report = outcome.textEntry {
                    part.details += TextEntryReply.details(report)
                    if let block = TextEntryReply.pageBlock(report) { part.page.append(block) }
                    if report.mismatch != nil {
                        part.sentence = "Filled \(element), but it shows a different value."
                        part.unverified = true
                    } else if !report.verified {
                        part.sentence = "Filled \(element), not verified."
                        part.unverified = true
                    }
                }
            }
            return part
        }
    }

    /// "the field at ref 12" or "the select at ref 12", or without the ref when it does not look like one of the engine's.
    static func elementPhrase(_ outcome: ActionOutcome, target: ElementTarget, kind: FieldResult.Kind) -> String {
        let noun = kind == .select ? "the select" : "the field"
        var ref = outcome.resolvedTarget?.ref
        if ref == nil, case .ref(let given) = target { ref = given }
        guard let ref, TargetArgument.isRefShaped(ref) else { return noun }
        return "\(noun) at ref \(ref)"
    }

    /// What a select chosen on the SPI route sent the page.
    static let selectEvents = "events: input and change dispatched by script (untrusted), as WebKit's option choice fires none"

    /// The `option:` line's text.
    static func optionText(_ match: OptionMatch) -> String {
        switch match {
        case .label: "chosen by its label, the text given"
        case .value: "chosen by its value, the text given"
        case .valueOverLabel: "chosen by its value, the text given; another option has that text as its label, and values are matched first"
        }
    }

    /// The failure reply for a field's error: an ambiguous or unmatched target, an element that did not become actionable or
    /// was refused, an option text that chose nothing (`OptionReply`), or any other engine error with its recovery hint.
    static func failureReply(for error: EngineError) -> ToolReply {
        TargetArgument.failureReply(for: error)
            ?? ActionabilityReply.failureReply(for: error)
            ?? OptionReply.failureReply(for: error)
            ?? .failure(EngineToolCall.message(for: error))
    }

    /// What to do about a secret field's failure, by its category.
    static func secretHint(_ message: String) -> String {
        switch message {
        case SecretActionFailure.notAccepted.message:
            "The field did not keep the value (a page that checks, reformats or clears it); its value is never shown, so read the page to see its state."
        case SecretActionFailure.notActionable.message:
            "The field did not become visible, enabled and editable within 5 s: read the page to see its state, then try again."
        case SecretActionFailure.ambiguousTarget.message:
            "Target the field by its ref from a snapshot read, or narrow the name or text."
        case SecretActionFailure.targetNotFound.message:
            "Read the page (snapshot) and target the field by a current ref."
        default:
            "Read the page to see its state, then try again."
        }
    }

    /// What the page did after the fields, as the click tool says it.
    static func nextPage(_ load: MainFrameLoad, body: inout [String]) -> [String] {
        switch load {
        case .none:
            return []
        case .pending:
            return ["The page then began to load a new page, which had not arrived when the wait ended."]
        case .loaded(let navigation):
            var sentences = ["The page then loaded a new page."]
            if !navigation.redirectedFrom.isEmpty {
                let count = navigation.redirectedFrom.count
                sentences.append("Followed \(count) redirect\(count == 1 ? "" : "s").")
            }
            if navigation.isStillLoading { sentences.append("It is usable but was still loading when the wait ended.") }
            return sentences
        case .failed(let error):
            body.append("load error: \(error.description)")
            return ["The page then tried to load a new page, which failed; the error is in the page block."]
        }
    }

    /// The input line's text for one outcome, with the routes that failed first.
    static func inputText(_ outcome: ActionOutcome) -> String {
        let reply = ToolReply(outcome: "").withInput(from: outcome)
        return (reply.inputRoute?.responseText ?? "unknown") + reply.failedInputRoutesText
    }

    /// How much the page can trust a route's input: the least trusted is named on a reply whose fields took several.
    static func trust(_ route: InputRoute) -> Int {
        switch route {
        case .js: 0
        case .jsEdit: 1
        case .nsevent: 2
        case .spi: 3
        }
    }

    /// `field 3 entry: ...` for a key line (lowercase words, then a colon), `field 3: The field ...` for a sentence.
    static func prefixed(_ line: String, _ number: Int) -> String {
        if let colon = line.firstIndex(of: ":"), colon > line.startIndex,
           line[..<colon].allSatisfy({ $0.isLowercase || $0 == " " }) {
            return "field \(number) " + line
        }
        return "field \(number): " + line
    }

    /// A page line of a one-field reply, labeled with its field for a several-field reply: `field: ...` becomes
    /// `field 3: ...`, `field value: ...` becomes `field 3 value: ...`, and a failure's own line gets `field 3: ` before it.
    static func pageLine(_ line: String, _ number: Int) -> String {
        if line.hasPrefix("field: ") { return "field \(number): " + line.dropFirst("field: ".count) }
        if line.hasPrefix("field value: ") { return "field \(number) value: " + line.dropFirst("field value: ".count) }
        return "field \(number): " + line
    }

    /// The sentence with its first letter lowercased, for a line that goes after a label.
    static func lowercasedFirst(_ sentence: String) -> String {
        guard let first = sentence.first, first.isUppercase else { return sentence }
        return first.lowercased() + sentence.dropFirst()
    }

    /// "field 5 was not attempted", "fields 4 and 5 were not attempted", "fields 3 to 5 were not attempted".
    static func notAttempted(from: Int, to: Int) -> String {
        fieldRange(from, to) + (from == to ? " was" : " were") + " not attempted"
    }

    /// "field 4", "fields 4 and 5", "fields 4 to 7".
    static func fieldRange(_ from: Int, _ to: Int) -> String {
        if from == to { return "field \(from)" }
        if to == from + 1 { return "fields \(from) and \(to)" }
        return "fields \(from) to \(to)"
    }

    /// "field 2", "fields 2 and 5", "fields 2, 3 and 5".
    static func fieldList(_ numbers: [Int]) -> String {
        guard numbers.count > 1 else { return "field \(numbers.first ?? 0)" }
        return "fields " + numbers.dropLast().map(String.init).joined(separator: ", ") + " and \(numbers.last ?? 0)"
    }
}

extension ToolReply {
    /// The reply with every value in `secrets` redacted from what came from the page or the agent, for the fill tool's secret
    /// fields (ofs-vhe.19, ofs-if3): the page text (URL, title, body, the notices' page text, clipboard writes), where a page
    /// that echoes a field or puts it in an address (a form sent by GET) would show it, and the spans of Offstage's lines that
    /// quote page or agent text (a quoted name, an engine error's free text). Offstage's structural text (refs, field
    /// numbers, counts, timings, the settle line) is left alone, so a short secret garbles none of it
    /// (`CallSecretRedaction`). The response contract then applies the process-wide `RedactionSet` as for every reply.
    ///
    /// Each secret is also redacted as a page or a quote can re-spell it: percent-encoded (query and strict forms),
    /// form-encoded (`+` for a space), HTML-escaped and JSON-escaped.
    ///
    /// With `quotedSpans` false, Offstage's lines are redacted only from an engine error's free text on, and the quoted spans
    /// in them (an item id, a title) are left alone: for a secret that is not a password and may be short (a username).
    func redacting(_ secrets: [String], quotedSpans: Bool = true) -> ToolReply {
        CallSecretRedaction(secrets: secrets, quotedSpans: quotedSpans)?.reply(self) ?? self
    }
}

extension ToolReply {
    /// The raw secret and the spellings a page, an address or a quote would carry.
    static func spellings(of secret: String) -> [String] {
        var out = [secret]
        let strict = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~")
        let strictEncoded = secret.addingPercentEncoding(withAllowedCharacters: strict)
        out.append(strictEncoded ?? secret)
        out.append((strictEncoded ?? secret).replacingOccurrences(of: "%20", with: "+"))
        out.append(secret.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? secret)
        out.append(secret.replacingOccurrences(of: "&", with: "&amp;").replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;").replacingOccurrences(of: "\"", with: "&quot;")
            .replacingOccurrences(of: "'", with: "&#39;"))
        out.append(jsonEscaped(secret))
        return out
    }

    /// The text as a quoted span holds it (`ElementLocator.quoted`, `SnapshotReply.quote`): a quote, a backslash and a line
    /// break escaped with a backslash, other control characters as `\u` escapes.
    static func jsonEscaped(_ text: String) -> String {
        var out = ""
        for scalar in text.unicodeScalars {
            switch scalar {
            case "\"": out += "\\\""
            case "\\": out += "\\\\"
            case "\n": out += "\\n"
            case "\r": out += "\\r"
            case "\t": out += "\\t"
            case _ where ResponseContract.breaksLines(scalar) || scalar.properties.generalCategory == .format:
                out += String(format: "\\u%04x", scalar.value)
            default: out.unicodeScalars.append(scalar)
            }
        }
        return out
    }
}
