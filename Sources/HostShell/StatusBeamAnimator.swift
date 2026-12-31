import AppKit

/// A repeating timer the animator starts and cancels; tests replace it with one they fire by hand.
@MainActor
public protocol BeamScheduling {
    /// Calls `fire` every `interval` until the returned handle is canceled.
    func schedule(every interval: Duration, _ fire: @escaping @MainActor () -> Void) -> any BeamTimerHandle
}

@MainActor
public protocol BeamTimerHandle: AnyObject {
    func cancel()
}

/// The real timer: a repeating `Timer` in the common run loop modes (so the sweep also runs while a menu is open),
/// with a tolerance of a quarter of the interval so the system can batch its wake-ups.
@MainActor
public struct RunLoopBeamScheduler: BeamScheduling {
    public init() {}

    private final class Handle: BeamTimerHandle {
        let timer: Timer
        init(_ timer: Timer) { self.timer = timer }
        func cancel() { timer.invalidate() }
    }

    public func schedule(every interval: Duration, _ fire: @escaping @MainActor () -> Void) -> any BeamTimerHandle {
        let seconds = interval.timeInterval
        let timer = Timer(timeInterval: seconds, repeats: true) { _ in MainActor.assumeIsolated { fire() } }
        timer.tolerance = seconds / 4
        RunLoop.main.add(timer, forMode: .common)
        return Handle(timer)
    }
}

/// Sweeps the menubar beam while an agent acts (ofs-ml8.23).
///
/// A timer exists only while the state is acting and Reduce Motion is off: it is created by the change into acting
/// and canceled by the change out of it, so an idle app has no timer and no display link. Each tick sets one frame,
/// once. `setActing(false)` cancels the timer at once, before the next tick can fire; the caller then shows the new
/// state's own image, which is the one restore. When Reduce Motion turns on mid-sweep, the animator cancels the timer
/// and gives back the static acting image once. It never touches the button's accessibility label, which belongs to
/// the state.
@MainActor
public final class StatusBeamAnimator {
    /// The time between frames: two a second.
    public static let interval = Duration.milliseconds(500)

    private let makeFrames: () -> [NSImage]
    private let apply: (NSImage) -> Void
    private let restoreStatic: () -> Void
    private let reducesMotion: () -> Bool
    private let scheduler: any BeamScheduling
    private var frames: [NSImage]?
    private var timer: (any BeamTimerHandle)?
    private var acting = false
    private var frameShowing = false

    /// The index of the frame shown last (or about to be, before the first tick); nil when none.
    public private(set) var frameIndex: Int?
    /// How many frames were set since the animator was made.
    public private(set) var framesSet = 0

    /// - Parameters:
    ///   - makeFrames: The sweep's frames, built once when the first sweep starts.
    ///   - apply: Sets one frame on the button.
    ///   - restoreStatic: Sets the static acting image again, called only when Reduce Motion ends a sweep.
    ///   - reducesMotion: Whether Reduce Motion is on now.
    public init(
        makeFrames: @escaping () -> [NSImage], apply: @escaping (NSImage) -> Void, restoreStatic: @escaping () -> Void,
        reducesMotion: @escaping () -> Bool = { NSWorkspace.shared.accessibilityDisplayShouldReduceMotion },
        scheduler: any BeamScheduling = RunLoopBeamScheduler()
    ) {
        self.makeFrames = makeFrames
        self.apply = apply
        self.restoreStatic = restoreStatic
        self.reducesMotion = reducesMotion
        self.scheduler = scheduler
    }

    /// Whether a timer exists now.
    public var isRunning: Bool { timer != nil }

    /// The icon state changed to or from acting. The caller shows the state's static image itself.
    public func setActing(_ value: Bool) {
        guard value != acting else { return }
        acting = value
        if value {
            frameIndex = nil
            frameShowing = false
        } else {
            stop()
            frameShowing = false
            frameIndex = nil
        }
        reconcile()
    }

    /// Reduce Motion changed (the shell calls this from the accessibility display notification).
    public func motionSettingChanged() {
        reconcile()
    }

    private func reconcile() {
        let shouldRun = acting && !reducesMotion()
        if shouldRun, timer == nil {
            if frames == nil { frames = makeFrames() }
            guard let frames, !frames.isEmpty else { return }
            timer = scheduler.schedule(every: Self.interval) { [weak self] in self?.tick() }
        } else if !shouldRun, timer != nil {
            stop()
            if acting, frameShowing {
                frameShowing = false
                frameIndex = nil
                restoreStatic()
            }
        }
    }

    private func tick() {
        guard acting, !reducesMotion(), let frames, !frames.isEmpty else {
            reconcile()
            return
        }
        let next = ((frameIndex ?? -1) + 1) % frames.count
        frameIndex = next
        frameShowing = true
        framesSet += 1
        apply(frames[next])
    }

    private func stop() {
        timer?.cancel()
        timer = nil
    }
}
