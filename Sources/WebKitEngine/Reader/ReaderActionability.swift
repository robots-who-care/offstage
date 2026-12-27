import Foundation
import OffstageEngine
import WebKit

/// The element-state half of the actionability checks (ofs-vhe.13; docs/architecture.md, "Actionability"): visible,
/// enabled and editable, and whether a fill's element can take typing at all, judged in one call in the element's frame
/// and Offstage's private world (`offstageReader.actionState`), on the element the ref names now. The stable check is
/// `stability(of:bound:timeout:unthrottlesTimers:)`; the hit test is the point route's, inside the input route.
extension ReaderBridge {
    /// One pass of the state checks for `ref`. Returns when every check named passes; otherwise throws the finding as
    /// `targetRefused` (`hidden` or `noBox` for visible, `disabled`, `notEditable`), which the actionability loop retries,
    /// or `invalidRequest` for a fill at an element that can never take typing (`typeable`), which no wait changes, or what
    /// resolving the ref throws (`staleRef`, `invalidRequest`), or, for a line judged from the read, `notActionable`
    /// (`judgedFromRead`), which the loop ends the action with at once.
    ///
    /// A uid line the join did not reach (no script ref) is judged from the read, not live (`readFinding`): no script can
    /// find its element. Only fill and select at such a line get here: the point route refuses a click or hover at it as
    /// `unreachable`, and a key press at a uid checks nothing.
    func checkActionState(_ ref: String, checks: [ActionabilityCheck], typeable: Bool, timeout: Duration) async throws(EngineError) {
        let deadline = ContinuousClock.now + timeout
        let target = try await resolve(ref, timeout: timeout)
        let wantsEnabled = checks.contains(.enabled) || checks.contains(.editable)
        guard let scriptRef = target.scriptRef, let frame = target.frame else {
            // Waiting cannot change what the read says, so a finding ends the action at once (`judgedFromRead`).
            switch Self.readFinding(target.line, ref: ref, checks: checks, typeable: typeable) {
            case nil: return
            case .targetRefused(_, let reason)?:
                throw .notActionable(NotActionable(ref: ref, finding: reason, waited: .zero, attempts: 1, judgedFromRead: true))
            case let other?: throw other
            }
        }
        let wanted: [String: Bool] = [
            "typeable": typeable, "visible": checks.contains(.visible), "enabled": wantsEnabled, "editable": checks.contains(.editable),
        ]
        let left = ContinuousClock.now.duration(to: deadline)
        guard left > .zero else { throw .timedOut(operation: "actionability check") }
        let reply = try await callInFrame("offstageReader.actionState(ref, wanted)", ["ref": scriptRef, "wanted": wanted], frame: frame,
                                          ref: ref, timeout: left)
        guard let object = reply as? [String: Any] else { throw .scriptFailed("the reader script returned no actionability state") }
        try Self.throwIfStale(object, ref: ref)
        switch object["status"] as? String {
        case "ok": return
        case "untypeable":
            throw Self.untypeable(kind: object["kind"] as? String ?? "none", role: object["role"] as? String ?? "")
        case "hidden": throw .targetRefused(ref, reason: .hidden)
        case "no-box": throw .targetRefused(ref, reason: .noBox)
        case "disabled": throw .targetRefused(ref, reason: .disabled)
        case "read-only": throw .targetRefused(ref, reason: .notEditable)
        default: throw .scriptFailed("the reader script's actionability state had no status")
        }
    }

    /// The state checks for a uid line the join did not reach, judged from the read (`ReaderLine.ReadState`: what WebKit's
    /// JSON carries of `disabled`, `readonly`, `aria-disabled`, `aria-readonly`, the input's type and the editing host), in
    /// the order `offstageReader.actionState` runs them: can it take typing (a fill), then enabled, then editable. Visible
    /// passes: the read had the element. The same findings as the live check; only a new read could change them, so the
    /// caller fails the action at once rather than wait. Nil when every check passes.
    static func readFinding(_ line: ReaderLine, ref: String, checks: [ActionabilityCheck], typeable: Bool) -> EngineError? {
        guard let state = line.element?.readState else { return nil }
        if typeable, state.typing == .none || state.typing == .file { return untypeable(kind: state.typing.rawValue, role: line.role) }
        let disabled = state.disabled || line.states.contains("disabled")
        if (checks.contains(.enabled) || checks.contains(.editable)) && disabled { return .targetRefused(ref, reason: .disabled) }
        if checks.contains(.editable) && state.readOnly { return .targetRefused(ref, reason: .notEditable) }
        return nil
    }

    /// Why a fill cannot type into an element that never takes typing (`offstageReader.typingKind` says `file` or `none`):
    /// the actionability check's answer, and the script route's when its dispatcher finds the same. `role` comes from the
    /// page, so the message names it only when it is a WAI-ARIA role (`CoveringElement.standardRoles`).
    static func untypeable(kind: String, role: String) -> EngineError {
        if kind == "file" { return .invalidRequest("a file input takes files, not text, and Offstage does not upload files yet") }
        let token = CoveringElement(role: role, name: "", tag: "").role
        let shown = CoveringElement.standardRoles.contains(token) ? token : "with a role outside the standard list"
        return .invalidRequest("fill needs a text field, a text area or an editing host; this element (\(shown)) takes no text")
    }
}
