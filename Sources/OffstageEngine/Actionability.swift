import Foundation

/// One actionability check (ofs-vhe.13; docs/architecture.md, "Actionability"): what an action at a ref waits for before
/// any input, after Playwright's actionability table without animation frames (a hidden page renders none).
public enum ActionabilityCheck: String, Sendable, Equatable, CaseIterable {
    /// A box with area, its own or its content's, and computed visibility not hidden or collapse. Opacity 0 counts as
    /// visible, as in Playwright. An element out of view is visible: the point route scrolls it in.
    case visible
    /// Not disabled: native `:disabled` (a control in a disabled fieldset, outside its first legend, included) on it or an
    /// ancestor other than a fieldset, or `aria-disabled="true"` on it or an ancestor.
    case enabled
    /// Enabled and not read-only: no `readonly` attribute on an input or text area, no `aria-readonly="true"`.
    case editable
    /// Its boxes held still across the stable check's samples, taken with the page's timers (ofs-vhe.4).
    case stable
    /// The point route's hit test lands on it or inside it, and the input's first event did too (its guard).
    case receivesEvents = "receives events"

    /// The checks `action` waits for, in the order they run: the element's state in one page call (visible, enabled,
    /// editable), then the stable check, then the hit test as the input route sends. Empty for an action that checks
    /// nothing beyond resolving its target: a scroll, a key press into the focus or at an element WebKit can focus by node
    /// id. `pressClicksFirst`: the key press's element has no WebKit node id, so the route clicks its point first, and that
    /// click gets the click's checks.
    public static func checks(for action: PageAction, pressClicksFirst: Bool = false) -> [ActionabilityCheck] {
        switch action {
        case .click: [.visible, .enabled, .stable, .receivesEvents]
        case .hover: [.visible, .stable, .receivesEvents]
        case .fill: [.visible, .enabled, .editable]
        case .select: [.visible, .enabled]
        case .press(_, let target): target != nil && pressClicksFirst ? [.visible, .enabled, .stable, .receivesEvents] : []
        case .scroll: []
        }
    }
}

/// An action whose element did not become actionable before the actionability cap ran out (ofs-vhe.13,
/// `EngineError.notActionable`): the check that failed last, what it found, how long the action waited and how often it
/// checked. Nothing was sent, unless the last finding is `intercepted`: then the input's first event landed elsewhere and
/// Offstage's guard stopped it and the rest of the sequence before any handler on the page's elements ran.
public struct NotActionable: Sendable, Equatable {
    /// The ref the action was at (a role or text target's resolved ref).
    public let ref: String
    /// What the last pass found: a `TargetRefusal` with an `actionabilityCheck` (`hidden`, `noBox`, `outOfView`, `disabled`,
    /// `notEditable`, `unstable`, `covered`, `intercepted`). A cover's name is page text: a tool shows it only in the
    /// untrusted block (`ActionabilityReply` in MCPTools).
    public let finding: TargetRefusal
    /// From the first check to the failure.
    public let waited: Duration
    /// Passes of the checks: 1 when the first one failed and the cap allowed no other.
    public let attempts: Int
    /// The finding came from the read, not the page: the reader cannot reach the element (a uid line the read's join
    /// missed), so its state is what the read's JSON carried, and waiting cannot change it; the action failed at once.
    public let judgedFromRead: Bool

    public init(ref: String, finding: TargetRefusal, waited: Duration, attempts: Int, judgedFromRead: Bool = false) {
        self.ref = ref
        self.finding = finding
        self.waited = waited
        self.attempts = attempts
        self.judgedFromRead = judgedFromRead
    }

    /// The check that failed last.
    public var check: ActionabilityCheck { finding.actionabilityCheck ?? .receivesEvents }

    /// What covered the element, or took its input, when that is what the last pass found (page text in its name).
    public var cover: CoveringElement? { finding.cover }

    /// "5.0 s": the wait, to a tenth of a second.
    public var waitedText: String { Self.seconds(waited) }

    /// A duration to a tenth of a second: "0.3 s".
    public static func seconds(_ duration: Duration) -> String {
        let parts = duration.components
        let seconds = Double(parts.seconds) + Double(parts.attoseconds) / 1e18
        return String(format: "%.1f s", max(0, seconds))
    }
}

/// How an action's actionability checks went (ofs-vhe.13, `ActionOutcome.actionability`). Offstage's own facts only: no
/// page text, so a tool may show all of it outside the untrusted block.
public struct ActionabilityReport: Sendable, Equatable {
    /// The checks the action passed, in the order they ran.
    public let checks: [ActionabilityCheck]
    /// From the first check to the start of the input route's pass that landed: every pass's state and stable checks and
    /// the waits between passes. The hit test belongs to the input route and is not in it.
    public let elapsed: Duration
    /// How long the action waited for its element: `elapsed` when a check failed first and passed later, or when the
    /// stable check saw the element move before it held still; nil when everything passed at once.
    public let waited: Duration?
    /// Passes of the checks: 1 when nothing was tried again.
    public let attempts: Int
    /// The check that failed last before they all passed, when one did.
    public let waitedFor: ActionabilityCheck?

    public init(checks: [ActionabilityCheck], elapsed: Duration, waited: Duration?, attempts: Int, waitedFor: ActionabilityCheck?) {
        self.checks = checks
        self.elapsed = elapsed
        self.waited = waited
        self.attempts = attempts
        self.waitedFor = waitedFor
    }
}
