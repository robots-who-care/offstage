/// What a hidden page is waiting on that a hidden tab never does: rendering (ofs-od0). A tab hosted hidden runs no
/// animation frames and holds every animation at its start, so a page that adds its next control from a
/// `requestAnimationFrame` callback, an animation's or transition's end event, or a script animation's finished promise
/// never adds it while the tab stays hidden; once the tab is live the waiting callbacks run (measured on macOS 27.3,
/// docs/architecture.md, "Pages that wait on rendering"). Timers and IntersectionObserver and ResizeObserver callbacks run
/// in a hidden tab and are not counted.
///
/// Reported only for a hidden tab, and only when one of the counts is above zero.
public struct RenderingWait: Sendable, Equatable {
    /// Animation frames the page asked for while hidden (its `requestAnimationFrame` calls, a call it canceled included),
    /// in every frame read. None of them has run.
    public var framesAsked: Int
    /// Animations (CSS animations and transitions, script animations) held at their start that will end, so something can
    /// be waiting for that end, in every frame read.
    public var heldAnimations: Int
    /// The frames the counts cover, the main frame included.
    public var framesRead: Int

    public init(framesAsked: Int, heldAnimations: Int, framesRead: Int = 1) {
        self.framesAsked = framesAsked
        self.heldAnimations = heldAnimations
        self.framesRead = framesRead
    }
}
