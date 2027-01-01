import AppKit
import QuartzCore

/// The timers the status icon uses; tests replace them with a clock they move by hand.
@MainActor
public protocol BeamScheduling {
    /// Calls `fire` every `interval` until the returned handle is canceled.
    func schedule(every interval: Duration, _ fire: @escaping @MainActor () -> Void) -> any BeamTimerHandle
    /// Calls `fire` once, `delay` from now, unless the returned handle is canceled first.
    func schedule(after delay: Duration, _ fire: @escaping @MainActor () -> Void) -> any BeamTimerHandle
}

@MainActor
public protocol BeamTimerHandle: AnyObject {
    func cancel()
}

/// The real timers: `Timer`s on the main run loop in the common modes, so they also fire while a menu is open.
@MainActor
public struct RunLoopBeamScheduler: BeamScheduling {
    public init() {}

    final class Handle: BeamTimerHandle {
        let timer: Timer
        init(_ timer: Timer) { self.timer = timer }
        func cancel() { timer.invalidate() }
    }

    /// The fallback's frame timer, with no tolerance: the system may not batch its wake-ups into uneven steps.
    public func schedule(every interval: Duration, _ fire: @escaping @MainActor () -> Void) -> any BeamTimerHandle {
        let timer = Timer(timeInterval: interval.timeInterval, repeats: true) { _ in MainActor.assumeIsolated { fire() } }
        timer.tolerance = 0
        RunLoop.main.add(timer, forMode: .common)
        return Handle(timer)
    }

    /// A one-shot (the acting hold), with a tenth of its delay as tolerance.
    public func schedule(after delay: Duration, _ fire: @escaping @MainActor () -> Void) -> any BeamTimerHandle {
        let seconds = delay.timeInterval
        let timer = Timer(timeInterval: seconds, repeats: false) { _ in MainActor.assumeIsolated { fire() } }
        timer.tolerance = seconds / 10
        RunLoop.main.add(timer, forMode: .common)
        return Handle(timer)
    }
}

/// How the beam's wave is drawn.
public enum BeamDrawing: String, Sendable, CaseIterable {
    /// The rays are layers over the status button whose opacity Core Animation animates in the render server: no
    /// main-thread work per frame and no timer. The default.
    case layers
    /// The fallback: whole template frames set on the button by a main-thread timer, 20 a second. Chosen with the app's
    /// `beamDrawing` default set to `frames`, read when the status item is made.
    case frames

    /// The app's default that picks the drawing.
    public static let defaultsKey = "beamDrawing"

    /// The drawing the default names; `layers` when it is unset or names neither.
    public static func chosen(by lookup: (String) -> Any?) -> BeamDrawing {
        (lookup(defaultsKey) as? String).flatMap(BeamDrawing.init(rawValue:)) ?? .layers
    }
}

/// One ray of the beam over the status button (`BeamDrawing.layers`).
///
/// It draws its ray's template image with the status button's own cell, the way the cell draws the button's image, so
/// the ray takes whatever tint the button gives its body: the light or dark menu bar, the highlighted button while the
/// menu is open, Increase Contrast. AppKit calls `viewDidChangeEffectiveAppearance()` when the menu bar's appearance
/// changes, and the ray draws again once. Its layer's opacity carries the wave, in the render server. It takes no clicks
/// and is not an accessibility element: the button's label speaks for the icon.
@MainActor
final class BeamRayView: NSView {
    let ray: Int
    private let image: NSImage
    /// How many times the ray was drawn, for the tests.
    private(set) var draws = 0
    /// How many times the ray was marked to draw again, for the tests.
    private(set) var redrawRequests = 0

    init(ray: Int, image: NSImage, frame: NSRect) {
        self.ray = ray
        self.image = image
        super.init(frame: frame)
        wantsLayer = true
        setAccessibilityElement(false)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    override var allowsVibrancy: Bool { superview?.allowsVibrancy ?? false }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override func draw(_ dirtyRect: NSRect) {
        draws += 1
        guard let cell = (superview as? NSButton)?.cell as? NSButtonCell else { return }
        cell.drawImage(image, withFrame: bounds, in: self)
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        redraw()
    }

    /// Marks the ray to draw again with the cell's current tint.
    func redraw() {
        redrawRequests += 1
        needsDisplay = true
    }
}

/// Draws the menu bar beam's wave on the status button while the acting state shows (ofs-ml8.23).
///
/// `start()` puts the wave up and `stop()` takes it down; the caller sets the next state's image after `stop()`. With
/// `BeamDrawing.layers` the button's image becomes the glyph's body (`StatusIconRenderer.beamBody()`) and three
/// `BeamRayView`s over it carry the rays, each with the `StatusBeamWave` opacity animation: Core Animation runs it in the
/// render server at the display's pace, so a busy main thread cannot make it stutter, and no timer exists. With
/// `BeamDrawing.frames` a timer sets one template frame every 50 ms. Under Reduce Motion the button shows the static
/// acting image and nothing moves. Outside acting there are no ray views, no animations and no timer. It never touches
/// the button's accessibility label, which belongs to the state.
@MainActor
public final class StatusBeamAnimator {
    /// What the beam shows now.
    public enum Style: String, Sendable {
        /// Not acting: nothing of the beam exists.
        case none
        /// The ray layers and their animations.
        case layers
        /// The fallback's frame timer.
        case frames
        /// Reduce Motion: the static acting image.
        case still
    }

    /// The fallback's time between frames: 20 a second.
    public static let frameInterval = Duration.milliseconds(50)
    /// `frameInterval` in seconds, for the frame table.
    nonisolated static let frameIntervalSeconds = 0.05

    private let button: NSButton
    private let renderer: StatusIconRenderer
    public let drawing: BeamDrawing
    private let reducesMotion: () -> Bool
    private let scheduler: any BeamScheduling
    private let description = StatusIconState.acting.accessibilityDescription
    private var acting = false
    private var images: (body: NSImage, rays: [NSImage])?
    private var frames: [NSImage]?
    private var timer: (any BeamTimerHandle)?
    private var waveBegan: CFTimeInterval = 0

    /// What the beam shows now.
    public private(set) var style = Style.none
    /// The ray views over the button while the style is `layers`; empty otherwise.
    private(set) var rayViews: [BeamRayView] = []
    /// The fallback's frame shown last; nil when none is showing.
    public private(set) var frameIndex: Int?
    /// How many fallback frames were set since the animator was made.
    public private(set) var framesSet = 0

    /// - Parameters:
    ///   - button: The status button (a plain `NSButton` in tests, never in a window).
    ///   - reducesMotion: Whether Reduce Motion is on now.
    public init(
        button: NSButton, renderer: StatusIconRenderer, drawing: BeamDrawing = .layers,
        reducesMotion: @escaping () -> Bool = { NSWorkspace.shared.accessibilityDisplayShouldReduceMotion },
        scheduler: any BeamScheduling = RunLoopBeamScheduler()
    ) {
        self.button = button
        self.renderer = renderer
        self.drawing = drawing
        self.reducesMotion = reducesMotion
        self.scheduler = scheduler
    }

    /// Whether the fallback's frame timer exists now.
    public var isTimerRunning: Bool { timer != nil }

    /// The acting state began showing: puts up the wave, or the static acting image under Reduce Motion. It sets the
    /// button's image itself.
    public func start() {
        guard !acting else { return }
        acting = true
        reconcile()
    }

    /// The acting state stopped showing: takes down the rays and their animations, or the timer, at once. The caller
    /// then sets the next state's image.
    public func stop() {
        guard acting else { return }
        acting = false
        reconcile()
    }

    /// Reduce Motion changed (the shell calls this from the accessibility display notification).
    public func motionSettingChanged() {
        reconcile()
    }

    /// The button may have been highlighted or unhighlighted (its menu opened or closed): the rays draw again with the
    /// cell's new state, and a ray whose animation went missing gets it back in step with the others.
    public func highlightMayHaveChanged() {
        for view in rayViews {
            view.redraw()
            if let layer = view.layer, layer.animation(forKey: StatusBeamWave.animationKey) == nil {
                layer.add(StatusBeamWave.animation(ray: view.ray, beginTime: waveBegan), forKey: StatusBeamWave.animationKey)
            }
        }
    }

    private var wanted: Style {
        guard acting else { return .none }
        if reducesMotion() { return .still }
        return drawing == .layers ? .layers : .frames
    }

    private func reconcile() {
        let next = wanted
        guard next != style else { return }
        tearDown()
        style = next
        switch next {
        case .none: break
        case .still, .frames:
            setImage(renderer.icon(for: .acting).image)
            if next == .frames { startFrames() }
        case .layers:
            let images = images ?? (renderer.beamBody(), (0..<StatusIconRenderer.beamRayRegions.count).map(renderer.beamRay))
            self.images = images
            setImage(images.body)
            installRays(images.rays)
        }
    }

    private func tearDown() {
        timer?.cancel()
        timer = nil
        frameIndex = nil
        for view in rayViews {
            view.layer?.removeAnimation(forKey: StatusBeamWave.animationKey)
            view.removeFromSuperview()
        }
        rayViews = []
    }

    private func setImage(_ image: NSImage) {
        image.accessibilityDescription = description
        button.image = image
    }

    /// Puts the three rays over the rectangle where the cell draws the button's image, each with its animation, all
    /// from the same moment. The margins stretch, so the rays stay centered if the button is resized.
    private func installRays(_ rays: [NSImage]) {
        let frame = (button.cell as? NSButtonCell)?.imageRect(forBounds: button.bounds)
            ?? NSRect(origin: .zero, size: StatusIconRenderer.pointSize)
        waveBegan = CACurrentMediaTime()
        rayViews = rays.enumerated().map { ray, image in
            let view = BeamRayView(ray: ray, image: image, frame: frame)
            view.autoresizingMask = [.minXMargin, .maxXMargin, .minYMargin, .maxYMargin]
            button.addSubview(view)
            view.layer?.add(StatusBeamWave.animation(ray: ray, beginTime: waveBegan), forKey: StatusBeamWave.animationKey)
            return view
        }
    }

    private func startFrames() {
        if frames == nil { frames = renderer.actingFrames().map(\.image) }
        guard let frames, !frames.isEmpty else { return }
        timer = scheduler.schedule(every: Self.frameInterval) { [weak self] in self?.tick() }
    }

    private func tick() {
        guard style == .frames, let frames, !frames.isEmpty else { return }
        if reducesMotion() {
            reconcile()
            return
        }
        let next = ((frameIndex ?? -1) + 1) % frames.count
        frameIndex = next
        framesSet += 1
        setImage(frames[next])
    }
}
