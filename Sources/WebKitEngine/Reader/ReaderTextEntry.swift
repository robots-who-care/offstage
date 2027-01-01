import Foundation
import OffstageEngine
import SPIGuard
import WebKit

/// Text entry's private-world half (`Reader/offstage-text-entry.js`, embedded by ReaderScriptPlugin as `TextEntrySource`).
/// It runs in the agent world next to the reader script, whose refs and predicates it uses, and is installed lazily by the
/// first call into a frame's world, like the script input dispatcher.
@MainActor
enum TextEntryScript {
    /// The script's `VERSION`. A test checks that the two agree.
    static let version = 5
    static let globalName = "offstageTextEntry"
    static var source: String { TextEntrySource.text }

    /// An expression for `ReaderScript.body(returning:)` (which installs the reader first): installs the script in the
    /// frame's world unless this version is there, then evaluates `call` on it (`judge(ref, length, replacing)`).
    static func expression(_ call: String) -> String {
        """
        (() => {
          if (!(globalThis.\(globalName) && globalThis.\(globalName).version === \(version))) {
        \(source)
          }
          return \(globalName).\(call);
        })()
        """
    }
}

/// What the private world judged a fill's target to be (`offstageTextEntry.judge`).
struct TextEntryJudgment {
    enum Kind: String {
        case value, fixed, editable, file
        case notText = "not-text"
    }

    let kind: Kind
    let role: String
    /// The element's tag name (`input`, `textarea`, `select`, ...).
    let tag: String
    /// The maxlength the browser applies to typing, or nil.
    let maxLength: Int?
    /// The field's value before the fill. Page text: never logged, never in an outcome or an error. Empty when `held`.
    let old: String
    let oldLength: Int
    /// The field (or a box of its group) still holds a secret a fill put there (ofs-57v.5): an ordinary fill into it is
    /// answered as a secret fill is, and may only replace the value.
    let held: Bool
    let oneTimeCode: Bool
    /// The one-time-code group's boxes, as script refs in document order, when the target is one of them.
    let group: [String]?

    init?(_ object: [String: Any]) {
        guard object["status"] as? String == "ok", let kind = (object["kind"] as? String).flatMap(Kind.init(rawValue:)) else { return nil }
        self.kind = kind
        role = object["role"] as? String ?? ""
        tag = object["tag"] as? String ?? ""
        let max = (object["maxLength"] as? NSNumber)?.intValue ?? -1
        maxLength = max >= 0 ? max : nil
        old = object["old"] as? String ?? ""
        oldLength = (object["oldLength"] as? NSNumber)?.intValue ?? 0
        oneTimeCode = object["oneTimeCode"] as? Bool ?? false
        held = object["held"] as? Bool ?? false
        group = ((object["group"] as? [String: Any])?["refs"] as? [Any])?.compactMap { $0 as? String }
    }

    /// The kind of field for the outcome (`TextEntryReport.FieldKind`, ofs-vhe.19); nil for an element that takes no text.
    var fieldKind: TextEntryReport.FieldKind? {
        switch kind {
        case .editable: .editable
        case .value: tag == "textarea" ? .textArea : .input
        // A date, time, color or range input: no Enter goes into it (the submit step skips it).
        case .fixed, .file, .notText: nil
        }
    }
}

/// Text entry (ofs-vhe.11; docs/architecture.md, "Text entry"): how a fill at a ref enters its text on each input route, and
/// how its value is verified.
///
/// 1. **Judge**, in the element's frame, in Offstage's private world (`offstageTextEntry.judge`): what the element takes
///    (a value, a fixed-form value, editable content), its maxlength, its value now, and whether it is a one-time-code field
///    (`autocomplete="one-time-code"`) or one box of a one-time-code group (at least 4 adjacent single-character inputs).
/// 2. **Choose** the entry (`TextEntryMode`): automatic types a one-time-code target per key and pastes the rest.
/// 3. **Enter**: paste-style is one insertion (SPI text input by node id; on the script route WebKit's editing command
///    `insertText`); per-key empties the field first when replacing (`offstageTextEntry.clear`: select, then the editing
///    command `delete`, never a paste or the pasteboard; tried twice), focuses it from the private world, and sends one key
///    press per character, checking before each key that the focus is still on the field (or on its group, where the page
///    moves it from box to box; a box the page does not move on from is left for the next by the private world after a short
///    wait). No key is sent once the focus has left: that ends the entry with `TextEntryMismatch.Cause.focusLeft`. The check
///    and the key are two round trips, so the page could move the focus between them, or in its own keydown handler (WebKit
///    then sends the character to the new focus: measured, `TextEntryTests.keyGuard`); for that, the private world's key
///    guard (`begin` to `end`) cancels any key of the entry that reaches another element, and counts it. Per-key entry runs
///    in the main frame only: WebKit's key press with no node id goes to the main frame's document even when a frame's
///    field has the focus (measured), so a field inside a frame is never typed into per key, and every key of an entry
///    passes the guard.
/// 4. **Verify** (`offstageTextEntry.verify`): after the page's handlers have had two turns, the value read back must be the
///    text (replacing) or the old value followed by the text (appending). For a secret the comparison runs in the private
///    world and only "match" or "no match" comes back.
/// 5. **Retry**: in automatic mode, a paste-style value that does not match is cleared and typed per key once, when the text
///    can be typed per key, the key press is available, the fill replaces, and the field's maxlength does not already
///    explain the difference; an explicit per-key fill is typed once more on a mismatch. An explicit paste-style fill never
///    retries. A secret retries the same way: both entries go by the SPI route into the same field, so it still reaches the
///    page by one route only (a paste-blocking password field takes it on the retry).
/// 6. **Outcome**: `ActionOutcome.textEntry`. An ordinary fill that still does not match succeeds with the field's shown
///    value as page text (`TextEntryMismatch`); a secret-carrying one fails with `SecretActionFailure.notAccepted`. One whose
///    field cannot be read back (the page replaced it or navigated right after the input) succeeds unverified, with the
///    reason (`TextEntryReport.Unreadable`); a secret's fixed summary is then `ActionOutcome.unverifiedFillSummary`.
///
/// Nothing here touches a pasteboard: WebKit's text input and editing commands insert the text directly, and `delete` on a
/// selection removes it without copying it anywhere.
extension ReaderBridge {
    // MARK: The SPI route

    /// A fill at a ref on the SPI route.
    func enterText(_ ref: String, text: String, replacing: Bool, mode: TextEntryMode, sensitivity: ActionSensitivity,
                   redact: @escaping @Sendable (String) -> String, timeout: Duration) async throws(EngineError) -> ActionOutcome {
        let carriesSecret = sensitivity == .carriesSecret
        let deadline = ScriptDeadline(timeout)
        let target = try await resolve(ref, timeout: try deadline.remaining())
        guard let scriptRef = target.scriptRef, let frame = target.frame else {
            // A uid line the read's join did not reach: the private world cannot judge, focus or read the element back. The read
            // still says what kind of field it is, when it can (ofs-ci7): the fill tool's submit needs a single-line input.
            if mode == .perKey { throw .targetRefused(ref, reason: .unreachable) }
            // Nor can it register the field as holding a secret (ofs-57v.5): evaluate stays refused on this document instead.
            if carriesSecret { recordUnregisteredSecretFill(inSubframe: target.frame?.isMainFrame != true) }
            let outcome = try await pasteByNode(ref, uid: target.line.uid, text: text, replacing: replacing, sensitivity: sensitivity,
                                                redact: redact, deadline: deadline)
            return ActionOutcome(summary: carriesSecret ? ActionOutcome.unverifiedFillSummary : outcome.summary,
                                 textEntry: TextEntryReport(entry: .pasteStyle, verified: false, unreadable: .unreachable,
                                                            fieldKind: target.line.element?.fieldKind))
        }
        var place = EntryPlace(ref: ref, scriptRef: scriptRef, frame: frame)
        let judgment = try await judge(&place, text: text, replacing: replacing, carriesSecret: carriesSecret, deadline: deadline)
        let secret = carriesSecret || judgment.held
        let plan = try Self.plan(judgment, text: text, replacing: replacing, mode: mode, keyPress: SPIFeatures.of(webView).isUsable(.interactionKeyPress),
                                 route: .spi, inFrame: !frame.isMainFrame)
        let erase = Self.erasesByKey(judgment, plan: plan, secret: secret)
        // A group's boxes take one character each: the plan has already held the text to the group's size.
        if plan.groupRefs == nil { try Self.refuseSecretTooLong(judgment, text: text, replacing: replacing, secret: secret) }
        let lease = TimerThrottlingLeases.acquire(webView.configuration.preferences)
        defer { if lease { TimerThrottlingLeases.release(webView.configuration.preferences) } }

        var summary: String?
        var entry: TextEntryReport.Entry
        var attempts = 1
        var check: Verification
        switch plan.first {
        case .pasteStyle:
            if judgment.kind == .editable, !replacing {
                throw InputAttempt.routeCannot(.targetUnaddressable, .capabilityUnavailable(Self.editableAppendDetail, gap: .notOnRoute(.spi)))
            }
            let pasted = try await pasteByNode(ref, uid: target.line.uid, text: replacing ? text : judgment.old + text, replacing: true,
                                               sensitivity: sensitivity, redact: redact, deadline: deadline)
            summary = pasted.summary
            entry = .pasteStyle
            check = try await verify(place, refs: [scriptRef], old: judgment.old, text: text, replacing: replacing, secret: secret,
                                     deadline: deadline)
            if !check.match, let reason = plan.noRetry ?? (check.unreadable != nil ? .unreadable : nil) {
                return try finish(check, entry: entry, attempts: attempts, plan: plan, judgment: judgment, text: text, replacing: replacing,
                                  secret: secret, summary: summary, noRetry: reason, redact: redact)
            }
            guard !check.match else { break }
            // Automatic mode: clear and type it per key once.
            attempts = 2
            let typed = try await typePerKey(place, refs: [scriptRef], text: text, replacing: true, deadline: deadline, eraseByKey: erase)
            entry = .pasteStyleThenPerKey
            summary = (summary.map { $0 + " " } ?? "") + Self.retrySentence(typed)
            check = try await afterPerKey(typed, place: place, refs: [scriptRef], judgment: judgment, text: text, replacing: replacing,
                                          secret: secret, deadline: deadline)
        case .perKey:
            let refs = plan.groupRefs ?? [scriptRef]
            let typed = try await typePerKey(place, refs: refs, text: text, replacing: replacing, deadline: deadline, eraseByKey: erase)
            entry = .perKey
            summary = Self.perKeySentence(typed, target: plan.target)
            check = try await afterPerKey(typed, place: place, refs: refs, judgment: judgment, text: text, replacing: replacing,
                                          secret: secret, deadline: deadline)
            // A field that could not be read back (the page left the document, or replaced the field) is not typed again: there is
            // nothing left to type into, and a one-time code that auto-submitted must not be tried twice.
            if !check.match, check.unreadable == nil, plan.retriesPerKey, typed.focusLeftAfter == nil, !typed.notCleared {
                attempts = 2
                let again = try await typePerKey(place, refs: refs, text: text, replacing: true, deadline: deadline, keyGap: Self.againKeyGap,
                                                 eraseByKey: erase)
                summary = (summary.map { $0 + " " } ?? "") + Self.againSentence(again)
                check = try await afterPerKey(again, place: place, refs: refs, judgment: judgment, text: text, replacing: replacing,
                                              secret: secret, deadline: deadline)
            }
        }
        return try finish(check, entry: entry, attempts: attempts, plan: plan, judgment: judgment, text: text, replacing: replacing,
                          secret: secret, summary: summary, noRetry: nil, redact: redact)
    }

    // MARK: The script route

    /// A fill at a ref on the script route (ofs-vhe.9, ofs-vhe.11): paste-style only. A text field, text area or editable
    /// content takes WebKit's editing command `insertText` from the private world (`ActionRoute.scriptEditing`); a date,
    /// time, color or range field takes its value through the dispatcher's setter and untrusted events, as ofs-vhe.9 built
    /// it (`ActionRoute.script`: those fields take a value whole, which the setter checks; the editing command was not
    /// measured on them). A per-key fill, or a one-time-code group in automatic mode, has no input route here.
    func enterTextByScript(_ target: ElementTarget, text: String, replacing: Bool, mode: TextEntryMode, sensitivity: ActionSensitivity,
                           redact: @escaping @Sendable (String) -> String, timeout: Duration) async throws(EngineError) -> ActionOutcome {
        let carriesSecret = sensitivity == .carriesSecret
        let deadline = ScriptDeadline(timeout)
        if mode == .perKey { throw .capabilityUnavailable(Self.perKeyDetail, gap: .notOnRoute(.script)) }
        let (ref, scriptRef, frame) = try await scriptTarget(target, action: "fill", deadline: deadline)
        var place = EntryPlace(ref: ref, scriptRef: scriptRef, frame: frame)
        let judgment = try await judge(&place, text: text, replacing: replacing, carriesSecret: carriesSecret, deadline: deadline)
        let secret = carriesSecret || judgment.held
        let plan = try Self.plan(judgment, text: text, replacing: replacing, mode: mode, keyPress: false, route: .script)
        let lease = TimerThrottlingLeases.acquire(webView.configuration.preferences)
        defer { if lease { TimerThrottlingLeases.release(webView.configuration.preferences) } }

        let summary: String
        let route: ActionRoute
        if judgment.kind == .fixed {
            try InputAttempt.checkSecretBinding()
            InputAttempt.willSend()
            let reply = try await callInFrame(ScriptInputScript.expression("fill(ref, text, replacing, secret)"),
                                              ["ref": scriptRef, "text": text, "replacing": replacing, "secret": secret],
                                              frame: frame, ref: ref, timeout: try deadline.remaining())
            summary = try Self.fillSummary(reply, ref: ref, replacing: replacing)
            route = .script
        } else {
            try InputAttempt.checkSecretBinding()
            InputAttempt.willSend()
            let reply = try await callInFrame(TextEntryScript.expression("paste(ref, text, replacing, secret)"),
                                              ["ref": scriptRef, "text": text, "replacing": replacing, "secret": secret],
                                              frame: frame, ref: ref, timeout: try deadline.remaining())
            summary = try Self.pasteSummary(reply, ref: ref, cleared: text.isEmpty && replacing)
            route = .scriptEditing
        }
        let check = try await verify(place, refs: [scriptRef], old: judgment.old, text: text, replacing: replacing, secret: secret,
                                     deadline: deadline)
        let outcome = try finish(check, entry: .pasteStyle, attempts: 1, plan: plan, judgment: judgment, text: text,
                                 replacing: replacing, secret: secret, summary: summary, noRetry: plan.noRetry, redact: redact)
        return outcome.delivered(by: route)
    }

    // MARK: The NSEvent route

    /// A fill at a ref on the NSEvent route (ofs-5uz.3): per key only, with the per-key steps of the SPI route (clear when
    /// replacing, focus from the private world, the key guard, one key per character with the focus checked before each,
    /// the value read back), each key an NSEvent key down and up sent to the live host window (`NSEventSender.typeKey`).
    /// Automatic mode types per key whatever the target, and types once more on a mismatch when replacing (unless the
    /// field's maxlength explains it). What the route does not take is found before anything is typed and is a route gap,
    /// so the script route's editing command takes it: a paste-style fill, a fixed-form value, a field inside a frame, an
    /// element the private world cannot reach. An explicit per-key fill refuses those as the SPI route does.
    func enterTextByNSEvent(_ ref: String, text: String, replacing: Bool, mode: TextEntryMode, sensitivity: ActionSensitivity,
                            redact: @escaping @Sendable (String) -> String, timeout: Duration,
                            sender: NSEventSender) async throws(EngineError) -> ActionOutcome {
        let carriesSecret = sensitivity == .carriesSecret
        let deadline = ScriptDeadline(timeout)
        if mode == .pasteStyle { throw NSEventInput.gap(NSEventInput.pasteDetail) }
        let target = try await resolve(ref, timeout: try deadline.remaining())
        guard let scriptRef = target.scriptRef, let frame = target.frame else {
            if mode == .perKey { throw .targetRefused(ref, reason: .unreachable) }
            throw NSEventInput.gap(NSEventInput.unreachableReason)
        }
        var place = EntryPlace(ref: ref, scriptRef: scriptRef, frame: frame)
        let judgment = try await judge(&place, text: text, replacing: replacing, carriesSecret: carriesSecret, deadline: deadline)
        let secret = carriesSecret || judgment.held
        let plan = try Self.plan(judgment, text: text, replacing: replacing, mode: mode, keyPress: true, route: .nsevent,
                                 inFrame: !frame.isMainFrame)
        if plan.groupRefs == nil { try Self.refuseSecretTooLong(judgment, text: text, replacing: replacing, secret: secret) }
        let lease = TimerThrottlingLeases.acquire(webView.configuration.preferences)
        defer { if lease { TimerThrottlingLeases.release(webView.configuration.preferences) } }

        let refs = plan.groupRefs ?? [scriptRef]
        let erase = Self.erasesByKey(judgment, plan: plan, secret: secret)
        let typed = try await typePerKey(place, refs: refs, text: text, replacing: replacing, deadline: deadline, sender: sender,
                                         eraseByKey: erase)
        var summary = Self.perKeySentence(typed, target: plan.target, route: .nsevent)
        var attempts = 1
        var check = try await afterPerKey(typed, place: place, refs: refs, judgment: judgment, text: text, replacing: replacing,
                                          secret: secret, deadline: deadline)
        if !check.match, check.unreadable == nil, plan.retriesPerKey, typed.focusLeftAfter == nil, !typed.notCleared {
            attempts = 2
            let again = try await typePerKey(place, refs: refs, text: text, replacing: true, deadline: deadline, sender: sender,
                                             keyGap: Self.againKeyGap, eraseByKey: erase)
            summary += " " + Self.againSentence(again)
            check = try await afterPerKey(again, place: place, refs: refs, judgment: judgment, text: text, replacing: replacing,
                                          secret: secret, deadline: deadline)
        }
        return try finish(check, entry: .perKey, attempts: attempts, plan: plan, judgment: judgment, text: text, replacing: replacing,
                          secret: secret, summary: summary, noRetry: nil, redact: redact)
    }

    // MARK: Planning

    /// Where an entry happens: the ref the agent gave, the script ref of its element and its frame.
    struct EntryPlace {
        let ref: String
        let scriptRef: String
        let frame: ReaderReadFrame
        /// What `verify` does with the secret field registry afterward (ofs-57v.5; `offstageTextEntry.verify`'s `mark`):
        /// "remember" after a secret fill, "forget" after an ordinary fill that replaces a held field's value, else "".
        /// `judge` sets it.
        var mark = ""
    }

    /// How a fill will enter its text, decided before anything is sent.
    struct EntryPlan: Equatable {
        enum First: Equatable { case pasteStyle, perKey }

        let first: First
        let target: TextEntryReport.Target
        /// The one-time-code group's boxes, when the entry types into them.
        let groupRefs: [String]?
        /// Why a paste-style mismatch will not be typed again per key (nil: it will, in automatic mode).
        let noRetry: TextEntryReport.NoRetry?
        /// An explicit per-key fill (or any fill on the NSEvent route): typed once more on a mismatch, unless the text is a
        /// one-time code.
        let retriesPerKey: Bool
    }

    /// The plan for a fill (`TextEntryMode`), or the refusal that ends it before anything is sent: per-key text the key press
    /// cannot type (`TextEntryRules.perKeyRefusal`), a one-time-code group with no key press (`gap: .noInputRoute`), per-key
    /// entry into a field inside a frame (`inFrame`, `gap: .noInputRoute`: measured, WebKit's key press with no node id goes
    /// to the main frame's document even when a frame's field has the focus), a group shorter than the text, a field that
    /// takes no text.
    static func plan(_ judgment: TextEntryJudgment, text: String, replacing: Bool, mode: TextEntryMode, keyPress: Bool,
                     route: ActionRoute, inFrame: Bool = false) throws(EngineError) -> EntryPlan {
        switch judgment.kind {
        case .file: throw untypeable(kind: "file", role: "")
        // A select's option is chosen, never typed: the fill tool (ofs-vhe.19) answers this refusal with a select.
        case .notText where judgment.tag == "select": throw SelectRules.notTyped
        case .notText: throw untypeable(kind: "none", role: judgment.role)
        case .value, .fixed, .editable: break
        }
        let typeable = TextEntryRules.isTypeablePerKey(text)
        let length = text.count
        var group = judgment.group.flatMap { $0.count >= TextEntryRules.groupMinimum ? $0 : nil }
        // An empty fill gets a group only to clear a filled code (ofs-5uz.12); where no key press reaches the group (a code
        // there could not have been typed by key), it empties the one box, as any empty fill does.
        if length == 0, inFrame || !(route == .nsevent || (route == .spi && keyPress)) { group = nil }
        let oneTimeCodeField = group == nil && judgment.oneTimeCode && judgment.kind == .value && replacing
            && (1...TextEntryRules.oneTimeCodeFieldLimit).contains(length)
        let target: TextEntryReport.Target = group.map { .oneTimeCodeGroup(boxes: $0.count) } ?? (oneTimeCodeField ? .oneTimeCodeField : .field)
        // A one-time code is never typed a second time after a mismatch (ofs-m0j): a page that submits the code at its last
        // character and empties the field when it is wrong has spent it, and a second entry is a second attempt it counts.
        let spendsCode = target != .field || judgment.oneTimeCode || InputAttempt.current?.oneTimeCode == true

        switch mode {
        case .perKey:
            guard typeable else { throw TextEntryRules.perKeyRefusal }
            guard judgment.kind != .fixed else { throw fixedPerKeyRefusal }
            if let group, length > group.count { throw groupTooShort(group.count) }
            guard route == .spi || route == .nsevent else { throw .capabilityUnavailable(perKeyDetail, gap: .notOnRoute(.script)) }
            guard !inFrame else {
                throw .capabilityUnavailable(route == .nsevent ? NSEventInput.frameDetail : perKeyFrameDetail, gap: .noInputRoute)
            }
            return EntryPlan(first: .perKey, target: target, groupRefs: group, noRetry: nil, retriesPerKey: replacing && !spendsCode)
        case .pasteStyle:
            if route == .nsevent { throw NSEventInput.gap(NSEventInput.pasteDetail) }
            return EntryPlan(first: .pasteStyle, target: target, groupRefs: nil, noRetry: .pasteStyleAsked, retriesPerKey: false)
        case .automatic:
            if let group {
                guard typeable else { throw TextEntryRules.perKeyRefusal }
                if length > group.count { throw groupTooShort(group.count) }
                guard route == .nsevent || (route == .spi && keyPress), !inFrame else {
                    throw .capabilityUnavailable(groupNeedsKeysDetail(route, inFrame: inFrame), gap: .noInputRoute)
                }
                return EntryPlan(first: .perKey, target: target, groupRefs: group, noRetry: nil, retriesPerKey: false)
            }
            // The NSEvent route types everything per key; what it cannot type goes to the script route before any key.
            if route == .nsevent {
                if judgment.kind == .fixed { throw NSEventInput.gap(NSEventInput.fixedFormReason) }
                if inFrame { throw NSEventInput.gap(NSEventInput.frameReason) }
                guard typeable else { throw NSEventInput.gap(NSEventInput.untypeableDetail) }
                let maxLengthExplains = judgment.maxLength.map { length > $0 } ?? false
                return EntryPlan(first: .perKey, target: target, groupRefs: nil, noRetry: nil,
                                 retriesPerKey: replacing && !maxLengthExplains && !spendsCode)
            }
            let noRetry: TextEntryReport.NoRetry? =
                if route != .spi { .notOnRoute }
                else if judgment.kind == .fixed { .fixedForm }
                else if !replacing { .appending }
                else if !typeable { .textNotTypeable }
                else if !keyPress { .keyPressUnavailable }
                else if inFrame { .inFrame }
                else if let max = judgment.maxLength, length > max { .maxLength }
                else { nil }
            let keys = typeable && keyPress && route == .spi && !inFrame
            if oneTimeCodeField, keys {
                return EntryPlan(first: .perKey, target: target, groupRefs: nil, noRetry: nil, retriesPerKey: false)
            }
            // Appending to editable content on the SPI route: WebKit's text input would insert at its own click point, so the
            // text is typed per key after the content when it can be.
            if judgment.kind == .editable, !replacing, keys {
                return EntryPlan(first: .perKey, target: target, groupRefs: nil, noRetry: nil, retriesPerKey: false)
            }
            return EntryPlan(first: .pasteStyle, target: target, groupRefs: nil, noRetry: noRetry, retriesPerKey: false)
        }
    }

    // MARK: Steps

    /// Judges the target; for a fill carrying a secret, the private world registers the field as holding one before
    /// anything is sent (ofs-57v.5). A field that still holds a filled secret takes an ordinary fill only when it replaces
    /// the value: appending would need the old value, which never leaves the private world. Sets `place.mark` for `verify`.
    private func judge(_ place: inout EntryPlace, text: String, replacing: Bool, carriesSecret: Bool,
                       deadline: ScriptDeadline) async throws(EngineError) -> TextEntryJudgment {
        // A one-time code's fill also finds a split code whose boxes carry no maxlength (ofs-m0j).
        let code = carriesSecret && InputAttempt.current?.oneTimeCode == true
        let reply = try await callInFrame(TextEntryScript.expression("judge(ref, length, replacing, secret, code)"),
                                          ["ref": place.scriptRef, "length": text.count, "replacing": replacing, "secret": carriesSecret,
                                           "code": code],
                                          frame: place.frame, ref: place.ref, timeout: try deadline.remaining())
        guard let object = reply as? [String: Any] else { throw .scriptFailed("the text entry script returned nothing") }
        try Self.throwIfStale(object, ref: place.ref)
        guard let judgment = TextEntryJudgment(object) else { throw .scriptFailed("the text entry script could not judge the field") }
        if carriesSecret {
            place.mark = "remember"
            if !place.frame.isMainFrame { secretFillRecord.inSubframe = true }
        } else if judgment.held {
            guard replacing else { throw Self.heldAppendRefusal }
            place.mark = "forget"
        }
        return judgment
    }

    /// An ordinary fill that would append to a field still holding a filled secret (ofs-57v.5).
    static let heldAppendRefusal = EngineError.invalidRequest(
        "the field holds a secret that a fill put there, so a fill can only replace its value (or clear it), never add to it")

    /// Notes a secret fill whose field the private world cannot reach, so cannot register (ofs-57v.5).
    private func recordUnregisteredSecretFill(inSubframe: Bool) {
        secretFillRecord.unregisteredGeneration = commitGeneration
        if inSubframe { secretFillRecord.inSubframe = true }
    }

    /// SPI text input by node id, through the input actor's secret and redaction policy.
    private func pasteByNode(_ ref: String, uid: String?, text: String, replacing: Bool, sensitivity: ActionSensitivity,
                             redact: @escaping @Sendable (String) -> String, deadline: ScriptDeadline) async throws(EngineError) -> ActionOutcome {
        guard let uid else {
            throw InputAttempt.routeCannot(.targetUnaddressable, .capabilityUnavailable(
                "fill on the SPI route needs an element with a WebKit node id; this widget has a script ref only", gap: .notOnRoute(.spi)))
        }
        await nodePasteHook?()
        return try await input.perform(.fill(.node(uid), text: text, replacing: replacing, entry: .pasteStyle), sensitivity: sensitivity,
                                       redact: redact, timeout: try deadline.remaining())
    }

    /// What one per-key entry did.
    struct PerKeyTyping {
        /// Keys sent, a key typed again counted each time.
        var keys = 0
        /// Keys the private world's key guard canceled because they reached another element (`offstageTextEntry.begin`).
        var stopped = 0
        /// Canceled keys typed again once the focus was back on the field (ofs-03s).
        var retyped = 0
        /// The page moved the focus out of the field or group after this many keys had gone in, so no more were sent (keys
        /// sent, less those the guard canceled).
        var focusLeftAfter: Int?
        /// The field could not be emptied first, so nothing was typed.
        var notCleared = false
        /// Backspace keys pressed to empty the field first, where the page undid WebKit's editing command's deletion (ofs-m0j).
        var erasedByKey = 0
    }

    /// Whether a per-key entry's emptying may fall back to Backspace keys (ofs-m0j): for a one-time-code group or field and a
    /// field that holds or takes a secret, whose page may take a removal only from a Backspace key. Other fields keep the
    /// editing command alone.
    static func erasesByKey(_ judgment: TextEntryJudgment, plan: EntryPlan, secret: Bool) -> Bool {
        plan.groupRefs != nil || judgment.oneTimeCode || secret
    }

    /// Empties `refs` when `replacing` (or when they hold anything), focuses the first and turns the key guard on, then types
    /// `text` one key press per character, checking the focus before each key and once after the last, and turns the guard
    /// off. A key the guard canceled (the page had moved the focus as it was sent) is typed again when the check finds the
    /// focus back on the field, at most once per character of the text overall (ofs-03s). With `keyGap` (a paced entry), the
    /// emptied field must stay empty for `againSettle` before the first key, and each key after the first waits `keyGap`
    /// first, so the page's handlers for the last key are done before the next goes in (a typing that lost characters to a
    /// page that writes back the value it saw a moment before). The keys go by the SPI route's key press, or with `sender`
    /// as NSEvents (ofs-5uz.3). With `eraseByKey`, a field the editing command could not empty is emptied with Backspace keys
    /// (`eraseByKey(_:refs:deadline:sender:)`, ofs-m0j).
    private func typePerKey(_ place: EntryPlace, refs: [String], text: String, replacing: Bool,
                            deadline: ScriptDeadline, sender: NSEventSender? = nil,
                            keyGap: Duration? = nil, eraseByKey: Bool = false) async throws(EngineError) -> PerKeyTyping {
        var typing = PerKeyTyping()
        let group = refs.count > 1
        InputAttempt.willSend()
        if replacing {
            var cleared = try await call(place, "clear(refs)", ["refs": refs], deadline: deadline)
            // Once more: a page that moved the focus as a box emptied (some groups step back on a deletion) has settled.
            if cleared["empty"] as? Bool != true { cleared = try await call(place, "clear(refs)", ["refs": refs], deadline: deadline) }
            // A page that undid the deletion (a controlled component that takes a removal only from a Backspace key, as many
            // one-time-code widgets do): Backspace in each field that still holds anything, as a person would.
            if cleared["empty"] as? Bool != true, eraseByKey {
                (cleared, typing.erasedByKey) = try await self.eraseByKey(place, refs: refs, deadline: deadline, sender: sender)
            }
            guard cleared["empty"] as? Bool == true else {
                typing.notCleared = true
                return typing
            }
            // A paced entry types again after a mismatch: the page may still be handling the earlier keys, and one that writes
            // back a value it saw a moment before puts it back after the clear (measured: 16 stale characters restored, then
            // the 31 typed after them). Wait until the field stays empty for `againSettle` (at most three times).
            if keyGap != nil {
                for _ in 0..<3 {
                    try? await Task.sleep(for: Self.againSettle)
                    cleared = try await call(place, "clear(refs)", ["refs": refs], deadline: deadline)
                    guard cleared["empty"] as? Bool == true else {
                        typing.notCleared = true
                        return typing
                    }
                    if (cleared["deleted"] as? NSNumber)?.intValue ?? 0 == 0 { break }
                }
            }
        }
        let begun = try await call(place, "begin(refs)", ["refs": refs], deadline: deadline)
        guard begun["focused"] as? Bool == true else {
            typing.focusLeftAfter = 0
            return typing
        }
        do {
            if sender == nil, text.count > 1, InputAttempt.current?.faults.contains(.wholeTextKeyPress) == true {
                // A dev pin's fault (ofs-57v.10): the whole text in one key press. WebKit types each character and its summary
                // quotes the text; the input actor drops that summary as it drops every key press's.
                try InputAttempt.checkSecretBinding()
                try await input.typeKey(text, deadline: deadline.instant)
                typing.keys = text.count
                InputFaultLog.wholeTextKeyPress(characters: typing.keys)
            } else {
                let characters = Array(text)
                var index = 0
                var canceledSeen = 0
                // An empty text types nothing: the clear above was the whole entry (an empty fill that clears a field or a
                // group after a failed submit, ofs-5uz.12).
                while !characters.isEmpty {
                    if index > 0 {
                        if let keyGap, index < characters.count { try? await Task.sleep(for: keyGap) }
                        // Before each key, and once after the last (where a group's full last box is no reason to wait).
                        let check = index < characters.count
                            ? try await focusReady(place, refs: refs, group: group, deadline: deadline)
                            : await focusNow(place, refs: refs, group: group, deadline: deadline)
                        if check.canceled > canceledSeen {
                            // The key just sent reached another element and the guard canceled it: type it again.
                            canceledSeen = check.canceled
                            if check.ready, typing.retyped < characters.count {
                                index -= 1
                                typing.retyped += 1
                            }
                        }
                        if index == characters.count { break }
                        guard check.ready else {
                            typing.focusLeftAfter = index
                            break
                        }
                    }
                    // A provider-resolved secret goes in only while its frame still holds the document it was bound to (ofs-57v.5).
                    try InputAttempt.checkSecretBinding()
                    if let sender {
                        try await sender.typeKey(String(characters[index]), deadline: deadline.instant)
                    } else {
                        try await input.typeKey(String(characters[index]), deadline: deadline.instant)
                    }
                    typing.keys += 1
                    index += 1
                }
            }
        } catch {
            _ = await endKeyGuard(place)
            throw error
        }
        // The guard's count covers every key canceled, those typed again included.
        typing.stopped = await endKeyGuard(place)
        if typing.stopped > typing.retyped || typing.focusLeftAfter != nil { typing.focusLeftAfter = max(0, typing.keys - typing.stopped) }
        return typing
    }

    /// Empties `refs` with Backspace keys (ofs-m0j), for a page that undid WebKit's editing command `delete`: each round the
    /// private world focuses the last field that still holds anything, with the caret after its contents and the key guard on
    /// for the fields (`offstageTextEntry.eraseStep`), and one Backspace goes by the entry's key route, at most
    /// `eraseKeyLimit` keys in all; then the key guard goes off and the fields are checked (`clear`, which also tries the
    /// editing command once more). Returns that check and the keys pressed. A field the page keeps filling back is left
    /// as it is, and the entry then fails as not cleared.
    private func eraseByKey(_ place: EntryPlace, refs: [String], deadline: ScriptDeadline,
                            sender: NSEventSender?) async throws(EngineError) -> ([String: Any], Int) {
        var keys = 0
        do {
            while keys < Self.eraseKeyLimit {
                let step = try await call(place, "eraseStep(refs, first)", ["refs": refs, "first": keys == 0], deadline: deadline)
                guard ((step["index"] as? NSNumber)?.intValue ?? -1) >= 0, step["focused"] as? Bool == true else { break }
                if let sender, let backspace = NSEventKeys.named["Backspace"] {
                    try await sender.press([backspace], deadline: deadline.instant)
                } else {
                    try await input.typeKey("Backspace", deadline: deadline.instant)
                }
                keys += 1
            }
        } catch {
            _ = await endKeyGuard(place)
            throw error
        }
        _ = await endKeyGuard(place)
        return (try await call(place, "clear(refs)", ["refs": refs], deadline: deadline), keys)
    }

    /// The most Backspace keys one emptying presses (ofs-m0j): a six-digit code takes six, a 31-character value 31.
    static let eraseKeyLimit = 40

    /// Turns the key guard off: the keys it canceled. Never throws and never waits on the action's deadline (the guard
    /// lapses by itself in the page soon after anyway); a frame whose document has gone took its guard with it (0).
    private func endKeyGuard(_ place: EntryPlace) async -> Int {
        let reply = try? await callInFrame(TextEntryScript.expression("end()"), [:], frame: place.frame, ref: place.ref, timeout: .seconds(2))
        return ((reply as? [String: Any])?["stopped"] as? NSNumber)?.intValue ?? 0
    }

    /// A focus check between keys: whether the next key may go, and how many keys the key guard has canceled so far in the
    /// entry.
    struct FocusCheck {
        var ready: Bool
        var canceled: Int
    }

    /// Whether the next key may go: the focus is still on the field, or on a box of the group that can take a character. A
    /// group's page usually moves the focus on in its input handler; when it leaves the focus on a full box for
    /// `groupFocusWait`, the private world moves it to the next box. A focus that has left the field or group may come back
    /// within `focusReturnWait` (a page that blurs the field and focuses it again as it renders, measured on the typing
    /// fixture's focus blip field, ofs-03s); after that, never ready.
    ///
    /// Both waits are judged by when each look was asked for, not by when its answer was read: the answer is a main-actor
    /// job, and an app whose main actor is held for a moment (seen in test processes under load: a 10 ms blur's refocus
    /// reported as the focus having left, ofs-w0s) would otherwise end the wait on a look the page answered within it, the
    /// focus back since. The wait ends only on a look asked for after it ran out that still finds the focus away.
    private func focusReady(_ place: EntryPlace, refs: [String], group: Bool, deadline: ScriptDeadline) async throws(EngineError) -> FocusCheck {
        let start = ContinuousClock.now
        while true {
            let asked = ContinuousClock.now
            let state = try await call(place, "focusState(refs, group)", ["refs": refs, "group": group], deadline: deadline)
            let index = (state["index"] as? NSNumber)?.intValue ?? -1
            let canceled = (state["canceled"] as? NSNumber)?.intValue ?? 0
            if index < 0 {
                guard asked - start < Self.focusReturnWait else { return FocusCheck(ready: false, canceled: canceled) }
            } else {
                guard group else { return FocusCheck(ready: true, canceled: canceled) }
                if state["full"] as? Bool != true { return FocusCheck(ready: true, canceled: canceled) }
                if asked - start >= Self.groupFocusWait {
                    guard index + 1 < refs.count else { return FocusCheck(ready: false, canceled: canceled) }
                    let moved = try await call(place, "moveTo(ref)", ["ref": refs[index + 1]], deadline: deadline)
                    return FocusCheck(ready: moved["focused"] as? Bool == true, canceled: canceled)
                }
            }
            try? await Task.sleep(for: .milliseconds(20))
        }
    }

    /// The focus check after the last key: ready when the focus is on the field or a box of the group, full or not, with no
    /// wait. Never throws: a page that left the document after the last key (a one-time-code widget that submits itself) is
    /// for the read-back to report, and then nothing is typed again.
    private func focusNow(_ place: EntryPlace, refs: [String], group: Bool, deadline: ScriptDeadline) async -> FocusCheck {
        guard let state = try? await call(place, "focusState(refs, group)", ["refs": refs, "group": group], deadline: deadline) else {
            return FocusCheck(ready: false, canceled: 0)
        }
        return FocusCheck(ready: ((state["index"] as? NSNumber)?.intValue ?? -1) >= 0,
                          canceled: (state["canceled"] as? NSNumber)?.intValue ?? 0)
    }

    /// The longest a group's page may take to move the focus to the next box before the private world moves it.
    static let groupFocusWait = Duration.milliseconds(400)

    /// The longest the focus may be away from the field or group between two keys before the entry ends (ofs-03s).
    static let focusReturnWait = Duration.milliseconds(400)

    /// The pause before each key after the first when an explicit per-key fill types its text again after a mismatch (ofs-03s):
    /// with the key press's own 33 ms, a key about every 80 ms, a fast typist's pace, so a page that writes back a value it
    /// saw 40 ms earlier (`typing-handlers.html`'s stale write-back field, which lost a character in 3 of 20 fast entries)
    /// has done so before the next key.
    static let againKeyGap = Duration.milliseconds(50)

    /// How long a field emptied for a paced entry must stay empty before the first key (ofs-03s): longer than the stale
    /// write-back field's 40 ms.
    static let againSettle = Duration.milliseconds(100)

    /// The verification after a per-key entry; nothing to compare when nothing was typed because the field could not be
    /// emptied, or the focus left before the first key.
    private func afterPerKey(_ typing: PerKeyTyping, place: EntryPlace, refs: [String], judgment: TextEntryJudgment, text: String,
                             replacing: Bool, secret: Bool, deadline: ScriptDeadline) async throws(EngineError) -> Verification {
        var check = try await verify(place, refs: refs, old: judgment.old, text: text, replacing: replacing, secret: secret, deadline: deadline)
        check.typing = typing
        return check
    }

    private func call(_ place: EntryPlace, _ expression: String, _ arguments: [String: Any],
                      deadline: ScriptDeadline) async throws(EngineError) -> [String: Any] {
        let reply = try await callInFrame(TextEntryScript.expression(expression), arguments, frame: place.frame, ref: place.ref,
                                          timeout: try deadline.remaining())
        guard let object = reply as? [String: Any] else { throw .scriptFailed("the text entry script returned nothing") }
        try Self.throwIfStale(object, ref: place.ref)
        return object
    }

    /// The value read back and compared (`offstageTextEntry.verify`). For a secret only `match` is filled in.
    struct Verification {
        var match: Bool
        var shown: String?
        var shownLength = 0
        var expectedLength = 0
        var typing: PerKeyTyping?
        /// Why the field could not be read back, when it could not: the element was gone (a page that re-renders the field),
        /// or its document had changed (a page that navigates on input). The text went in, but nothing can be compared.
        var unreadable: TextEntryReport.Unreadable?
    }

    private func verify(_ place: EntryPlace, refs: [String], old: String, text: String, replacing: Bool, secret: Bool,
                        deadline: ScriptDeadline) async throws(EngineError) -> Verification {
        let object: [String: Any]
        do {
            object = try await call(place, "verify(refs, old, text, replacing, secret, mark)",
                                    ["refs": refs, "old": old, "text": text, "replacing": replacing, "secret": secret, "mark": place.mark],
                                    deadline: deadline)
        } catch {
            // The input was sent; an element the page replaced or a document it left cannot be read back, which is no failure of
            // the fill. Any other error (a timeout) is the action's answer.
            guard case .staleRef(_, let reason) = error else { throw error }
            return Verification(match: false, unreadable: reason == .documentChanged ? .pageLeft : .replaced)
        }
        let match = object["match"] as? Bool ?? false
        if secret { return Verification(match: match) }
        return Verification(match: match, shown: object["shown"] as? String, shownLength: (object["shownLength"] as? NSNumber)?.intValue ?? 0,
                            expectedLength: (object["expectedLength"] as? NSNumber)?.intValue ?? text.count)
    }

    /// The outcome of a verified entry, or for a secret that does not match, its failure.
    private func finish(_ check: Verification, entry: TextEntryReport.Entry, attempts: Int, plan: EntryPlan, judgment: TextEntryJudgment,
                        text: String, replacing: Bool, secret: Bool, summary: String?, noRetry: TextEntryReport.NoRetry?,
                        redact: @Sendable (String) -> String) throws(EngineError) -> ActionOutcome {
        let fieldKind = judgment.fieldKind
        if check.match {
            let report = TextEntryReport(entry: entry, target: plan.target, attempts: attempts, verified: true, fieldKind: fieldKind)
            return ActionOutcome(summary: secret ? ActionOutcome.filledSummary : summary.map(redact), textEntry: report)
        }
        if let unreadable = check.unreadable {
            // Per-key typing that had stopped short before the field went (ofs-03s): the field holds at most the keys that went
            // in, which is no fill of a secret, and an ordinary fill says so rather than pass for an unverified whole value.
            var stopped: TextEntryReport.Stopped?
            if let typing = check.typing, typing.focusLeftAfter != nil || typing.notCleared {
                stopped = TextEntryReport.Stopped(typed: typing.notCleared ? 0 : typing.focusLeftAfter ?? 0, characters: text.count)
                if secret { throw .actionFailed(SecretActionFailure.notAccepted.message) }
            }
            // Otherwise not an error: the text went in and nothing contradicts it. A secret's fixed summary says it is not verified.
            let report = TextEntryReport(entry: entry, target: plan.target, attempts: attempts, verified: false, unreadable: unreadable,
                                         fieldKind: fieldKind, stopped: stopped)
            return ActionOutcome(summary: secret ? ActionOutcome.unverifiedFillSummary : summary.map(redact), textEntry: report)
        }
        if secret { throw .actionFailed(SecretActionFailure.notAccepted.message) }
        let cause: TextEntryMismatch.Cause =
            if let keys = check.typing?.focusLeftAfter { .focusLeft(afterKeys: keys) }
            else if check.typing?.notCleared == true { .notCleared }
            else if let max = judgment.maxLength, check.expectedLength > max, check.shownLength == max { .maxLength(kept: max) }
            else { .pageChanged }
        let mismatch = TextEntryMismatch(shownValue: check.shown ?? "", shownLength: check.shownLength, expectedLength: check.expectedLength,
                                         cause: cause).redacted(by: redact)
        let report = TextEntryReport(entry: entry, target: plan.target, attempts: attempts, verified: false, mismatch: mismatch,
                                     noRetry: noRetry, fieldKind: fieldKind)
        return ActionOutcome(summary: summary.map(redact), textEntry: report)
    }

    // MARK: Refusals and sentences

    /// A secret that the field's maxlength would cut is refused before anything is typed (ofs-vhe.9's rule, on both routes).
    private static func refuseSecretTooLong(_ judgment: TextEntryJudgment, text: String, replacing: Bool, secret: Bool) throws(EngineError) {
        guard secret, let max = judgment.maxLength else { return }
        let room = max - (replacing ? 0 : judgment.oldLength)
        if text.count > room { throw .actionFailed("the field's maxlength is shorter than the text, so nothing was typed") }
    }

    static func pasteSummary(_ reply: Any?, ref: String, cleared: Bool) throws(EngineError) -> String {
        guard let object = reply as? [String: Any] else { throw .scriptFailed("the text entry script returned nothing") }
        try throwIfStale(object, ref: ref)
        switch object["status"] as? String {
        case "ok": break
        case "disabled": throw .targetRefused(ref, reason: .disabled)
        case "read-only": throw .targetRefused(ref, reason: .notEditable)
        case "file": throw untypeable(kind: "file", role: "")
        case "not-text": throw untypeable(kind: "none", role: "")
        case "too-long": throw .actionFailed("the field's maxlength is shorter than the text, so nothing was typed")
        case "focus-moved": throw .actionFailed("the field did not keep the focus (a page handler moved it), so nothing was typed")
        default: throw .scriptFailed("the text entry script's reply had no status")
        }
        var text = cleared ? "Cleared the field with \(ActionRoute.scriptEditing.summary)."
            : "Entered the text paste-style with \(ActionRoute.scriptEditing.summary)."
        if object["canceled"] as? Bool == true { text += " The page canceled the beforeinput event and handled the input itself." }
        return text
    }

    static func perKeySentence(_ typing: PerKeyTyping, target: TextEntryReport.Target, route: ActionRoute = .spi) -> String {
        let into = switch target {
        case .oneTimeCodeGroup(let boxes): "the one-time-code group's \(boxes) boxes, from the first, the page moving the focus"
        case .oneTimeCodeField: "the one-time-code field"
        case .field: "the field"
        }
        if typing.notCleared { return "Could not empty the field, so nothing was typed per key." }
        let keys = "\(typing.keys) key\(typing.keys == 1 ? "" : "s")"
        return eraseSentence(typing) + "Typed \(keys) into \(into), one trusted key event sequence each, with \(route.summary)."
            + guardSentence(typing)
    }

    /// The Backspace keys that emptied the field first, when the page undid the editing command's deletion (ofs-m0j).
    static func eraseSentence(_ typing: PerKeyTyping) -> String {
        guard typing.erasedByKey > 0 else { return "" }
        return "The page undid the deletion of the field's old value, so Offstage emptied it with \(typing.erasedByKey) Backspace "
            + "key\(typing.erasedByKey == 1 ? "" : "s") first. "
    }

    /// What the key guard did, when it canceled anything, and the canceled keys typed again.
    static func guardSentence(_ typing: PerKeyTyping) -> String {
        guard typing.stopped > 0 else { return "" }
        let again = typing.retyped == 0 ? ""
            : typing.retyped == typing.stopped ? ", and typed \(typing.stopped == 1 ? "it" : "them") again once the focus was back"
            : ", and typed \(typing.retyped) of them again once the focus was back"
        return " The page moved the focus away as \(typing.stopped == 1 ? "a key was" : "keys were") sent, so Offstage canceled "
            + "\(typing.stopped) key\(typing.stopped == 1 ? "" : "s") that reached another element" + again + "."
    }

    static func retrySentence(_ typing: PerKeyTyping) -> String {
        if typing.notCleared { return "The value did not match, and the field could not be emptied, so nothing was typed per key." }
        return "The value did not match, so Offstage emptied the field and typed the text again per key (\(typing.keys) key\(typing.keys == 1 ? "" : "s"))."
            + (typing.erasedByKey > 0 ? " " + eraseSentence(typing).trimmingCharacters(in: .whitespaces) : "") + guardSentence(typing)
    }

    static func againSentence(_ typing: PerKeyTyping) -> String {
        if typing.notCleared { return "The value did not match, and the field could not be emptied, so it was not typed again." }
        return "The value did not match, so Offstage emptied the field and typed it again per key, more slowly (\(typing.keys) key\(typing.keys == 1 ? "" : "s"))."
            + (typing.erasedByKey > 0 ? " " + eraseSentence(typing).trimmingCharacters(in: .whitespaces) : "") + guardSentence(typing)
    }

    static let perKeyDetail = "the script route (untrusted script events) cannot type per key: synthetic key events type nothing; "
        + "per-key entry needs \(SPIFeature.interactionKeyPress.rawValue). Fill it paste-style instead"

    static let editableAppendDetail = "WebKit's text input inserts at its own click point in editable content, so appending paste-style "
        + "on the SPI route would put the text mid-content; the script route appends after the content with WebKit's editing command"

    static func groupNeedsKeysDetail(_ route: ActionRoute, inFrame: Bool = false) -> String {
        let why = if route != .spi && route != .nsevent { "the script route cannot type per key" }
            else if inFrame && route == .nsevent { "the group is inside a frame, where the NSEvent route's per-key entry does not type" }
            else if inFrame { "the group is inside a frame, where WebKit's key press does not reach (it goes to the main frame's document)" }
            else { "\(SPIFeature.interactionKeyPress.rawValue) is unavailable" }
        return "the target is a box of a one-time-code group, which is typed per key from its first box, and \(why)"
            + "; a paste-style fill would put only the first character in the first box. Fill each box by its own ref instead"
    }

    static let perKeyFrameDetail = "per-key entry cannot type into a field inside a frame: WebKit's key press goes to the main frame's "
        + "document, not the frame's focused field, so nothing was typed. Fill it paste-style instead"

    static let fixedPerKeyRefusal = EngineError.invalidRequest(
        "per-key entry does not apply to a date, time, color or range field, which takes its value whole; fill it paste-style")

    static func groupTooShort(_ boxes: Int) -> EngineError {
        .invalidRequest("the text has more characters than the one-time-code group has boxes (\(boxes)), so nothing was typed")
    }
}
