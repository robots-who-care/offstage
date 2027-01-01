import AppKit

/// Puts the status icon's state on the button: its image, the dimming and the accessibility label, with the beam's wave
/// while an agent acts (ofs-ml8.23).
///
/// **The acting hold.** When the state leaves acting for waiting or no sessions, the button keeps showing acting for
/// `actingHold` and only then shows the new state. An agent's back-to-back calls leave gaps of a fraction of a second to
/// a second or two between them; a call that starts within the hold cancels it, so the wave goes on across the gap as
/// one, never restarting and never dropping to the static image. The hold is the button's alone: the icon state the
/// shell assesses, the counters and `status`'s `icon_state` follow the calls as they are, and `status` shows the hold as
/// `icon_shown`. A state that outranks acting (needs you, paused or an error) shows at once, as does any state the dev
/// hook forces. The one-shot timer exists only during a hold.
@MainActor
public final class StatusIconPresenter {
    /// How long acting stays on the button after the last call ends. A Claude Code agent's calls in one turn follow each
    /// other with gaps of about 0.2 to 1 s (the helper's round trip and the model's next tool call), and a screen
    /// recording of back-to-back calls showed 0.35 s; a longer gap is the agent thinking, and the icon may say so. One
    /// second joins the first without holding a finished agent's icon long.
    public static let actingHold = Duration.seconds(1)

    private let button: NSButton
    private let renderer: StatusIconRenderer?
    private let setAppearsDisabled: (Bool) -> Void
    private let scheduler: any BeamScheduling
    private var hold: (any BeamTimerHandle)?

    /// The acting state's wave; nil without the glyphs.
    public let beam: StatusBeamAnimator?
    /// The state the button shows now: acting during a hold. Nil before the first `show`.
    public private(set) var shownState: StatusIconState?
    /// The state that shows when the hold ends; nil when no hold is running.
    public private(set) var heldState: StatusIconState?

    /// - Parameters:
    ///   - button: The status button (a plain `NSButton` in tests, never in a window).
    ///   - renderer: The glyphs; nil leaves the button's image alone in every state.
    ///   - setAppearsDisabled: Dims the icon (`NSStatusBarButton.appearsDisabled`).
    public init(
        button: NSButton, renderer: StatusIconRenderer?, drawing: BeamDrawing = .layers,
        setAppearsDisabled: @escaping (Bool) -> Void = { _ in },
        reducesMotion: @escaping () -> Bool = { NSWorkspace.shared.accessibilityDisplayShouldReduceMotion },
        scheduler: any BeamScheduling = RunLoopBeamScheduler()
    ) {
        self.button = button
        self.renderer = renderer
        self.setAppearsDisabled = setAppearsDisabled
        self.scheduler = scheduler
        beam = renderer.map {
            StatusBeamAnimator(button: button, renderer: $0, drawing: drawing, reducesMotion: reducesMotion, scheduler: scheduler)
        }
    }

    /// Whether the acting hold is running.
    public var isHolding: Bool { hold != nil }

    /// Shows `state`, after the acting hold when it follows acting. An unchanged state leaves the button alone: the shell
    /// calls this once a second, and setting the status button's image costs CPU out of process (ofs-sdx).
    ///
    /// - Parameter immediately: Skip the hold (a state the dev hook forces).
    public func show(_ state: StatusIconState, immediately: Bool = false) {
        if state == shownState {
            cancelHold()
            return
        }
        if shownState == .acting, !immediately, Self.isHeld(state) {
            heldState = state
            if hold == nil {
                hold = scheduler.schedule(after: Self.actingHold) { [weak self] in self?.holdEnded() }
            }
            return
        }
        cancelHold()
        present(state)
    }

    /// Reduce Motion changed.
    public func motionSettingChanged() {
        beam?.motionSettingChanged()
    }

    /// The button's menu opened or closed, which highlights or unhighlights it.
    public func highlightMayHaveChanged() {
        beam?.highlightMayHaveChanged()
    }

    /// Takes the wave and the hold down, for the status item's removal.
    public func stop() {
        cancelHold()
        beam?.stop()
    }

    /// The states the hold delays: the quiet ones. Needs you and paused or error outrank acting and show at once.
    static func isHeld(_ state: StatusIconState) -> Bool {
        state == .waiting || state == .noSessions
    }

    private func holdEnded() {
        hold = nil
        guard let next = heldState else { return }
        heldState = nil
        present(next)
    }

    private func cancelHold() {
        hold?.cancel()
        hold = nil
        heldState = nil
    }

    private func present(_ state: StatusIconState) {
        guard state != shownState else { return }
        shownState = state
        button.setAccessibilityLabel(state.accessibilityDescription)
        // The wave ends before the new image is set, so nothing of it outlives the change.
        if state != .acting { beam?.stop() }
        guard let renderer else { return }
        if state == .acting, let beam {
            setAppearsDisabled(false)
            beam.start()
            return
        }
        let icon = renderer.icon(for: state)
        icon.image.accessibilityDescription = state.accessibilityDescription
        button.image = icon.image
        setAppearsDisabled(icon.appearsDisabled)
    }
}
