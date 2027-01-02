import AppKit

/// What the person's answer in the status menu did to the open menu (ofs-ly1), for `status --json`: where it was chosen,
/// how the menu followed it, what took the card's place, and how it moved.
public struct StatusMenuSwap: Sendable, Equatable {
    /// How the menu followed the answer.
    public enum Route: String, Sendable, Equatable {
        /// The menu stayed open and changed in place: a click on an answer drawn by the card's or a submenu's view.
        case inPlace = "in_place"
        /// AppKit closed the menu to send a standard item's action (the plain drawing, Return, a press through an
        /// assistive technology), so the menu opened again at once with the next card.
        case reopened
    }

    /// Where the answer was chosen.
    public enum Origin: String, Sendable, Equatable {
        case card
        case submenu
    }

    /// What took the card's place.
    public enum Next: String, Sendable, Equatable {
        /// The next waiting question.
        case question
        /// A handoff.
        case handoff
        /// Nothing waits any more: the Waiting for You section went away.
        case none
        /// The answer was in a submenu, and the card stayed as it was.
        case unchanged
    }

    public var route: Route
    public var origin: Origin
    public var next: Next
    /// How the answered card left and the next came in.
    public var motion: MenuCardMotion
    /// The sessions still waiting on a decision after it, as the header then says.
    public var waitingSessions: Int

    public init(route: Route, origin: Origin, next: Next, motion: MenuCardMotion, waitingSessions: Int) {
        self.route = route
        self.origin = origin
        self.next = next
        self.motion = motion
        self.waitingSessions = waitingSessions
    }
}

/// How the card's swap moves (ofs-ly1): the answered card drops and fades and the next fades in sliding down into place;
/// under Reduce Motion a cross-fade with no motion; in the plain drawing (and when no card is drawn) nothing animates.
public enum MenuCardMotion: String, Sendable, Equatable {
    case drop
    case fade
    case none
}

/// Where a card view draws its content during a swap: moved down by `offset` points and drawn at `alpha`.
struct CardTransition: Equatable {
    var offset: CGFloat = 0
    var alpha: CGFloat = 1

    static let identity = CardTransition()

    /// How far the answered card drops, and how far above its place the next one starts, in points.
    static let dropDistance: CGFloat = 14
    static let enterDistance: CGFloat = 8

    /// The answered card at `progress` (0 to 1) of its leaving: it drops faster as it goes and fades out.
    static func leaving(_ progress: Double, motion: MenuCardMotion) -> CardTransition {
        let t = CGFloat(min(max(progress, 0), 1))
        switch motion {
        case .drop: return CardTransition(offset: dropDistance * t * t, alpha: 1 - t)
        case .fade: return CardTransition(offset: 0, alpha: 1 - t)
        case .none: return .identity
        }
    }

    /// The next card at `progress` (0 to 1) of its coming in: it slides down into place, slowing, and fades in.
    static func entering(_ progress: Double, motion: MenuCardMotion) -> CardTransition {
        let t = CGFloat(min(max(progress, 0), 1))
        let eased = 1 - (1 - t) * (1 - t)
        switch motion {
        case .drop: return CardTransition(offset: -enterDistance * (1 - eased), alpha: t)
        case .fade: return CardTransition(offset: 0, alpha: t)
        case .none: return .identity
        }
    }

    /// Runs `draw` moved and faded as this transition says; the identity draws as is.
    func apply(_ draw: () -> Void) {
        guard self != .identity, let context = NSGraphicsContext.current?.cgContext else {
            draw()
            return
        }
        context.saveGState()
        context.setAlpha(alpha)
        context.beginTransparencyLayer(auxiliaryInfo: nil)
        context.translateBy(x: 0, y: offset)
        draw()
        context.endTransparencyLayer()
        context.restoreGState()
    }
}

/// A view of the card that draws itself through a swap (ofs-ly1).
@MainActor
protocol CardTransitionDrawing: NSView {
    var transition: CardTransition { get set }
}

/// Steps a card's swap over time (ofs-ly1). The status menu's runs a timer in the common modes, which run while the menu
/// tracks; tests step it by hand.
@MainActor
protocol MenuCardAnimating: AnyObject {
    /// Calls `step` with the progress (0 to 1) about sixty times a second for `duration`, then `step(1)` and `done`.
    /// Starting another run, or `stop()`, ends this one without calling `done`.
    func run(duration: TimeInterval, step: @escaping @MainActor (Double) -> Void, done: @escaping @MainActor () -> Void)
    /// Ends the run in progress without calling its `done`.
    func stop()
    /// Whether a run is in progress.
    var isRunning: Bool { get }
}

/// The real stepping: a repeating timer in the common run loop modes, so it runs while the menu tracks.
@MainActor
final class TimerMenuCardAnimator: MenuCardAnimating {
    static let frameInterval: TimeInterval = 1.0 / 60
    private var timer: Timer?
    private let now: () -> Date

    init(now: @escaping () -> Date = Date.init) {
        self.now = now
    }

    var isRunning: Bool { timer != nil }

    func run(duration: TimeInterval, step: @escaping @MainActor (Double) -> Void, done: @escaping @MainActor () -> Void) {
        stop()
        let start = now()
        step(0)
        let timer = Timer(timeInterval: Self.frameInterval, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                let progress = duration > 0 ? self.now().timeIntervalSince(start) / duration : 1
                guard progress < 1 else {
                    self.stop()
                    step(1)
                    done()
                    return
                }
                step(progress)
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
    }

    func stop() {
        timer?.invalidate()
        timer = nil
    }
}

/// After the person's answer changed the open menu in place, or opened it again (ofs-ly1): what the change brought under
/// the resting pointer must not take a click or a key meant for what was there. A click on an answer drawn by a view is
/// held back by the menu's pointer guard, re-armed at the swap, as is a click on the icon row's buttons. This gate covers
/// every other item the menu sends an action for (an answer reached by Return or as a standard item in the plain drawing,
/// Show Session, End Session, the saved-logins switch, Pause Agents, a Recent Sessions row): once armed, an item acts only
/// when the pointer has moved past the tolerance since the gate armed, or when the person highlighted that very item after
/// it armed. A highlight in the first `settling` seconds with the pointer where it was is AppKit's own, highlighting what
/// came to lie under the pointer, and does not count; nor does one made with a mouse button down and the pointer still,
/// which is AppKit highlighting the item under a click. One later, with the pointer still and no button down, came from
/// the keys. Items are known by a key the menu gives them (the item's object). Pure logic over the pointer's place, the
/// highlighted item, the mouse button and the time.
struct MenuAnswerGate: Equatable {
    static let tolerance = MenuPointerGuard.tolerance
    static let settling: TimeInterval = MenuHighlightHold.settling

    /// When the gate armed; nil while it is not armed (the menu's first opening keeps its own rules).
    private(set) var armedAt: Date?
    private(set) var origin: CGPoint = .zero
    /// Whether the pointer has moved past the tolerance since the gate armed.
    private(set) var pointerMoved = false
    /// The item the person highlighted after the gate armed, as far as it counts.
    private(set) var personHighlight: AnyHashable?

    var isArmed: Bool { armedAt != nil }

    /// Arms the gate with the pointer at `pointer`. `highlighted` is an item the person highlighted just before, which
    /// counts until the next highlight: the keys' move that switched the card's answers to rows (ofs-a69), so Return on
    /// the item they chose acts at once. Any later highlight in the first `settling` seconds with the pointer still is
    /// AppKit's own, as after every arming, and replaces it.
    mutating func arm(pointer: CGPoint, now: Date, highlighted: AnyHashable? = nil) {
        armedAt = now
        origin = pointer
        pointerMoved = false
        personHighlight = highlighted
    }

    mutating func disarm() {
        self = MenuAnswerGate()
    }

    /// Looks at the pointer now.
    mutating func sample(pointer: CGPoint) {
        guard isArmed, !pointerMoved else { return }
        if MenuPointerGuard.distance(pointer, origin) > Self.tolerance { pointerMoved = true }
    }

    /// The menu is about to highlight the item known by `key` (nil: nothing), with a mouse button down or not.
    mutating func highlighted(_ key: AnyHashable?, pointer: CGPoint, now: Date, mouseButtonDown: Bool = false) {
        guard let armedAt else { return }
        sample(pointer: pointer)
        let counts = pointerMoved || (!mouseButtonDown && now.timeIntervalSince(armedAt) >= Self.settling)
        personHighlight = counts ? key : nil
    }

    /// Whether the item known by `key` may act now.
    func allows(_ key: AnyHashable?) -> Bool {
        guard isArmed else { return true }
        if pointerMoved { return true }
        guard let key else { return false }
        return personHighlight == key
    }
}
