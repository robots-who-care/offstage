import AppKit

/// Keeps a parked window parked. macOS moves a window that lies beyond every display back onto a
/// display when the display arrangement changes or a display wakes: the input gate saw a
/// borderless 800 x 600 window parked at (-30000, -30000) listed on a display at (240, 34), and
/// the idle spike saw 30 of them at (240, 56) after a display sleep (ofs-faf.23). Each time one of
/// those events arrives the guard moves the window back, at once and again half a second later
/// in case AppKit settles after the notification. The window server may show the window for the
/// moments in between, which is why the window is also never ordered to the front.
///
/// While parked the window is also alpha 0 and click-through (ofs-8j0), so a window caught on a
/// display in that gap is neither seen nor hit. The page still reports itself visible: the
/// window server lists the window and occlusion detection is off. Only `reveal()` undoes this; the product's reveal of a
/// session (ofs-ml8.3) does not call it, since it lends the session window's content to the person's window and leaves the
/// parked window where it is.
@MainActor
final class ParkedWindowGuard {
    /// How long after an event the guard checks again.
    static let settleDelay: Duration = .milliseconds(500)

    private let window: NSWindow
    private let parkedOrigin: NSPoint
    private var observers: [(center: NotificationCenter, token: NSObjectProtocol)] = []
    private var settleTask: Task<Void, Never>?
    /// How many times the guard found the window away from its parking spot and moved it back.
    private(set) var repositionCount = 0
    /// True between `reveal()` and `conceal()`; the guard then leaves alpha and mouse handling alone.
    private(set) var isRevealed = false

    init(window: NSWindow, parkedOrigin: NSPoint) {
        self.window = window
        self.parkedOrigin = parkedOrigin
    }

    func start() {
        conceal()
        guard observers.isEmpty else { return }
        let workspace = NSWorkspace.shared.notificationCenter
        let events: [(NotificationCenter, Notification.Name)] = [
            (.default, NSApplication.didChangeScreenParametersNotification),
            (workspace, NSWorkspace.screensDidSleepNotification),
            (workspace, NSWorkspace.screensDidWakeNotification),
            (workspace, NSWorkspace.didWakeNotification),
        ]
        observers = events.map { center, name in
            let token = center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.handleDisplayEvent() }
            }
            return (center, token)
        }
    }

    func stop() {
        observers.forEach { $0.center.removeObserver($0.token) }
        observers = []
        settleTask?.cancel()
        settleTask = nil
    }

    /// Makes the window transparent and click-through, and parks it again.
    func conceal() {
        isRevealed = false
        Self.setConcealed(true, window)
        repark()
    }

    /// The explicit reveal: opaque and clickable again. The caller moves the window itself.
    func reveal() {
        isRevealed = true
        Self.setConcealed(false, window)
    }

    /// Alpha 0 and click-through when `concealed`; opaque and clickable otherwise.
    static func setConcealed(_ concealed: Bool, _ window: NSWindow) {
        window.alphaValue = concealed ? 0 : 1
        window.ignoresMouseEvents = concealed
    }

    /// Moves the window back to its parking spot if it is anywhere else, and puts alpha 0 and
    /// click-through back if anything undid them. Returns whether it moved. A revealed window is
    /// left where it is.
    @discardableResult
    func repark() -> Bool {
        guard !isRevealed else { return false }
        if window.alphaValue != 0 || !window.ignoresMouseEvents { Self.setConcealed(true, window) }
        guard window.frame.origin != parkedOrigin else { return false }
        window.setFrameOrigin(parkedOrigin)
        repositionCount += 1
        return true
    }

    private func handleDisplayEvent() {
        repark()
        settleTask?.cancel()
        settleTask = Task { [weak self] in
            try? await Task.sleep(for: Self.settleDelay)
            guard !Task.isCancelled else { return }
            self?.repark()
        }
    }
}
