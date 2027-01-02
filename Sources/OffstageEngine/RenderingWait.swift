/// What a hidden page is waiting on that a hidden tab never does: rendering (ofs-od0). A tab hosted hidden runs no
/// animation frames and holds every animation at its start, so a page that adds its next control from a
/// `requestAnimationFrame` callback, an animation's or transition's end event, or a script animation's finished promise
/// never adds it while the tab stays hidden; once the tab is live the waiting callbacks run (measured on macOS 27.3,
/// docs/architecture.md, "Pages that wait on rendering"). Timers and IntersectionObserver and ResizeObserver callbacks run
/// in a hidden tab and are not counted.
///
/// Reported only for a hidden tab, and only when one of the counts is above zero. A read reports it and leaves the tab
/// hidden. With going live on demand (ofs-57v.15, ofs-24d) an action whose target is missing or not ready, a condition wait
/// still unmet, a settle that reached its cap, a screenshot or an action that fills a secret makes such a tab live in place
/// instead, and those report it only when the switch could not be made (`stayedHiddenBecause`).
public struct RenderingWait: Sendable, Equatable {
    /// Animation frames the page asked for while hidden (its `requestAnimationFrame` calls, a call it canceled included),
    /// in every frame read. None of them has run.
    public var framesAsked: Int
    /// Animations (CSS animations and transitions, script animations) held at their start that will end, so something can
    /// be waiting for that end, in every frame read.
    public var heldAnimations: Int
    /// The frames the counts cover, the main frame included.
    public var framesRead: Int
    /// Why the engine did not make the tab live for it, in Offstage's words (ofs-57v.15): the person has the session's
    /// window open, another call holds the page, the switch was refused. On a read, which never tries, only while the person
    /// has the session's window open, when nothing takes the tab live. Nil when going live on demand is off.
    public var stayedHiddenBecause: String?
    /// Whether an action on something missing or not ready, or a condition wait still unmet, would take the tab live in
    /// place: going live on demand is on for the session and the person does not have its window open. Set on a read, which
    /// leaves the tab hidden (ofs-24d); false elsewhere.
    public var goesLiveOnDemand: Bool
    /// Whether a screenshot would take the tab live in place too (with `goesLiveOnDemand`; the engine renders for
    /// screenshots, as the app does). Set on a read.
    public var screenshotGoesLive: Bool

    public init(framesAsked: Int, heldAnimations: Int, framesRead: Int = 1, stayedHiddenBecause: String? = nil,
                goesLiveOnDemand: Bool = false, screenshotGoesLive: Bool = false) {
        self.framesAsked = framesAsked
        self.heldAnimations = heldAnimations
        self.framesRead = framesRead
        self.stayedHiddenBecause = stayedHiddenBecause
        self.goesLiveOnDemand = goesLiveOnDemand
        self.screenshotGoesLive = screenshotGoesLive
    }

    /// What the page waits on, in Offstage's words: `asked for 1 animation frame`, `has 2 animations waiting to end`, or
    /// both joined by "and".
    public var waitedOn: String {
        var parts: [String] = []
        if framesAsked > 0 { parts.append("asked for \(Self.count(framesAsked, "animation frame"))") }
        if heldAnimations > 0 { parts.append("has \(Self.count(heldAnimations, "animation")) waiting to end") }
        return parts.joined(separator: " and ")
    }

    private static func count(_ value: Int, _ noun: String) -> String {
        "\(value) \(noun)\(value == 1 ? "" : "s")"
    }
}
