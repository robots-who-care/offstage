import MCP
import OffstageEngine

/// The replies for the actionability checks (ofs-vhe.13; docs/architecture.md, "Actionability"), for the click and fill
/// tools (ofs-vhe.18, ofs-vhe.19) and the press tool (ofs-vhe.20). Offstage's own words go in the trusted lines: the check
/// that failed, how long the action waited, the ref and what to do. What covers the element, or took its input, is page
/// text (its role, name and tag come from the page), so it goes only in the untrusted page block, one line, as
/// `TargetArgument.failureReply` keeps candidate names there.
public enum ActionabilityReply {
    /// The reply for an action whose element was not actionable (`EngineError.notActionable`), or whose input at a ref was
    /// refused at once (`targetRefused`); nil for any other error. The calling tool adds the page notices.
    public static func failureReply(for error: EngineError) -> ToolReply? {
        switch error {
        case .notActionable(let failure) where failure.judgedFromRead:
            let element = elementPhrase(failure.ref)
            let outcome = "\(element) is not actionable as the read describes it, so nothing was sent: "
                + "the \(failure.check.rawValue) check failed, because \(because(failure.finding))."
            return ToolReply(outcome: outcome, isError: true, details: [
                "check: \(failure.check.rawValue) (\(failure.finding.check)), judged from the read",
                "waited: no; the reader cannot reach this element on the page, so its state is what the read saw, and waiting would not change that",
                readJudgedHint,
            ])
        case .notActionable(let failure):
            let element = elementPhrase(failure.ref)
            let sent = isIntercepted(failure.finding) ? "Offstage stopped the input before any handler on the page's elements ran"
                : "nothing was sent"
            let outcome = "\(element) did not become actionable in \(failure.waitedText), so \(sent): "
                + "the \(failure.check.rawValue) check failed last, because \(because(failure.finding))."
            var details = ["check: \(failure.check.rawValue) (\(failure.finding.check))"]
            details.append("waited: \(failure.waitedText) over \(failure.attempts) \(failure.attempts == 1 ? "try" : "tries"); "
                + "Offstage checks again until the element is actionable, for up to 5 s or the action's timeout if that is sooner")
            if failure.cover != nil { details.append("cover: in the page block: the element on top of it, as the page names it") }
            details.append(hint(for: failure.check))
            return ToolReply(outcome: outcome, isError: true, page: coverBlock(failure.finding), details: details)
        case .targetRefused(let ref, let reason):
            let element = elementPhrase(ref)
            let sent = isIntercepted(reason) ? "Offstage stopped the input before any handler on the page's elements ran" : "nothing was sent"
            let outcome = "Input at \(element.prefix(1).lowercased() + element.dropFirst()) was refused, so \(sent): \(because(reason))."
            var details = ["refused: \(reason.check); waiting would not change it, so Offstage did not wait"]
            if reason.cover != nil { details.append("cover: in the page block: the element the input would land on, as the page names it") }
            details.append(EngineToolCall.hint(forRefusal: reason))
            return ToolReply(outcome: outcome, isError: true, page: coverBlock(reason), details: details)
        default:
            return nil
        }
    }

    /// Offstage's line for an action that waited for its element (`ActionabilityReport.waited`), for the click and fill
    /// tools' details; nil when it did not wait.
    public static func waitedDetail(_ outcome: ActionOutcome) -> String? {
        guard let report = outcome.actionability, let waited = report.waited else { return nil }
        var line = "actionability: waited \(NotActionable.seconds(waited)) until the element passed its checks"
        line += " (\(report.attempts) \(report.attempts == 1 ? "try" : "tries")"
        if let check = report.waitedFor { line += "; the last check to pass was \(check.rawValue)" }
        return line + ")"
    }

    /// What the agent can do when a check failed as the read describes the element (`NotActionable.judgedFromRead`).
    public static let readJudgedHint =
        "Read the page again to see its state now, then try again; if the read still shows it so, the element is not ready for this action."

    /// What the agent can do when a check kept failing.
    public static func hint(for check: ActionabilityCheck) -> String {
        switch check {
        case .visible: "The element is not visible: read the page to see its state, or open what contains it first."
        case .enabled: "The element stayed disabled: read the page to see what enables it (a required field, a choice), then try again."
        case .editable: "The field stayed read-only: read the page to see what makes it editable, or use another field."
        case .stable: "The element kept moving (an animation, a carousel, a page still laying out): read the page once it has settled, then try again."
        case .receivesEvents: "Something stayed on top of the element: read the page, close or answer what covers it (a dialog, banner or menu), then try again."
        }
    }

    // MARK: Parts

    private static func isIntercepted(_ finding: TargetRefusal) -> Bool {
        if case .intercepted = finding { return true }
        return false
    }

    /// "The element at ref 212", or "The element" for a ref that does not look like one of the engine's.
    private static func elementPhrase(_ ref: String) -> String {
        TargetArgument.isRefShaped(ref) ? "The element at ref \(ref)" : "The element"
    }

    /// Why, in Offstage's words only: never a cover's role, name or tag.
    static func because(_ finding: TargetRefusal) -> String {
        switch finding {
        case .hidden: "its computed visibility is hidden"
        case .noBox: "it has no box with area (it is not rendered, collapsed, or empty)"
        case .outOfView: "no point of it could be scrolled into view"
        case .disabled: "it is disabled"
        case .notEditable: "it is read-only"
        case .unstable(let movedBy?): "it kept moving (up to \(TargetRefusal.pixels(movedBy)) between two samples)"
        case .unstable(nil): "the page did not answer the stable check in the time left"
        case .covered(let cover):
            cover.inParentFrame ? "an element in a frame above it covers it, named in the page block"
                : "another element covers it where it would be clicked, named in the page block"
        case .intercepted:
            "the page moved or covered it as the input was sent, and the input's first event landed on another element, named in the page block"
        case .clipped:
            "every point found for it lands on an element that contains it, named in the page block: it is clipped or truncated there, or takes no pointer input"
        case .unreachable: "the reader cannot reach it to check a point of it"
        case .identityMismatch: "it is no longer the element the read named (WebKit's identity check)"
        case .frameUnmapped: "its frame cannot be placed in the page"
        }
    }

    /// The untrusted page block for a finding with a cover: one line, `- role "name" (tag) [what it did]`.
    static func coverBlock(_ finding: TargetRefusal) -> PageContent? {
        guard let cover = finding.cover else { return nil }
        var line = "- " + cover.role
        if !cover.name.isEmpty { line += " " + SnapshotReply.quote(cover.name) }
        line += " (\(cover.tag))"
        switch finding {
        case .covered: line += " [covers the element]"
        case .intercepted: line += " [took the input]"
        case .clipped: line += " [contains the element]"
        default: break
        }
        if cover.inParentFrame { line += " [in a frame above it]" }
        return PageContent(body: line)
    }
}
