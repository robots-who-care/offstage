/// What a hidden page is waiting on that a hidden tab never does: rendering (ofs-od0). A tab hosted hidden runs no
/// animation frames and holds every animation at its start, so a page that adds its next control from a
/// `requestAnimationFrame` callback, an animation's or transition's end event, or a script animation's finished promise
/// never adds it while the tab stays hidden; once the tab is live the waiting callbacks run (measured on macOS 27.3,
/// docs/architecture.md, "Pages that wait on rendering"). Timers and IntersectionObserver and ResizeObserver callbacks run
/// in a hidden tab and are not counted.
///
/// Reported only for a hidden tab, and only when one of the counts is above zero. With going live on demand (ofs-57v.15)
/// the engine makes such a tab live in place instead, and reports this only when it could not (`stayedHiddenBecause`).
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
    /// window open, another call holds the page, the switch was refused. Nil when going live on demand is off.
    public var stayedHiddenBecause: String?

    public init(framesAsked: Int, heldAnimations: Int, framesRead: Int = 1, stayedHiddenBecause: String? = nil) {
        self.framesAsked = framesAsked
        self.heldAnimations = heldAnimations
        self.framesRead = framesRead
        self.stayedHiddenBecause = stayedHiddenBecause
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
