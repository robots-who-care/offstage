import AppKit
import os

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
///
/// **The window server's copy (ofs-n7m).** AppKit's frame is not always where the window server has the window. Test
/// processes saw parked windows listed by the window server at (0, 0) on the main display, at alpha 0, for their whole
/// life (0.6 to over 1 s) while AppKit's frame said (-30000, -30000), with no display event: during such a spell every
/// window the process made was listed at (0, 0), session windows and plain ones alike. AppKit sends a frame only when it
/// changes, and `repark()` compares AppKit's frame, so nothing moved such a window. So after `start()`, and after each
/// display event, the guard also asks the window server where the window is (`checkServer()`, every `serverCheckInterval`
/// until it has seen the window off every display twice running, at most `serverCheckSpan`), and when the server has it on
/// a display while AppKit has it parked, sends the frame again, moved by one point and back. A window the server still
/// lists on a display after `serverResends` of those is ordered out (its pages then report hidden) rather than left there,
/// until the next display event orders it back in and looks again.
@MainActor
final class ParkedWindowGuard {
    /// How long after an event the guard checks again.
    static let settleDelay: Duration = .milliseconds(500)
    /// How often the guard asks the window server where the window is while it checks.
    static let serverCheckInterval: Duration = .milliseconds(20)
    /// How long the guard goes on asking after a start or a display event when the window server never lists the window.
    static let serverCheckSpan: Duration = .seconds(2)
    /// How many times the guard sends the frame again before it orders a window the server keeps on a display out.
    static let serverResends = 3

    private static let log = Logger(subsystem: Bundle.main.bundleIdentifier ?? "WebKitEngine", category: "parking")

    /// What one look at the window server found.
    enum ServerCheck: Equatable {
        /// The window is not ordered in, revealed, or not where AppKit parks it: nothing to compare.
        case notParked
        /// The window server does not list the window (yet: AppKit sends a new window at the end of the run loop's turn).
        case notListed
        /// Listed off every display.
        case offDisplay
        /// Listed on a display: the frame was sent again.
        case resent
        /// Listed on a display after every resend: the window was ordered out.
        case orderedOut
    }

    /// What the guard asks of the window server and AppKit for its check of the server's copy; tests replace it, so their
    /// windows are never ordered in.
    struct WindowServer {
        /// Where the window server has a window, in its global coordinates; nil when it does not list it.
        var bounds: @MainActor (NSWindow) -> CGRect? = { ParkedWindowGuard.windowServerBounds(of: $0) }
        /// Whether a rectangle in the window server's coordinates meets a display.
        var meetsDisplay: @MainActor (CGRect) -> Bool = { ParkedWindowGuard.meetsAnyDisplay($0) }
        var isOrderedIn: @MainActor (NSWindow) -> Bool = { $0.isVisible }
        var orderOut: @MainActor (NSWindow) -> Void = { $0.orderOut(nil) }
        var orderBack: @MainActor (NSWindow) -> Void = { $0.orderBack(nil) }
    }

    var windowServer = WindowServer()
    /// How many times the guard found the window on a display in the window server's list while AppKit had it parked, and
    /// sent the frame again.
    private(set) var serverResendCount = 0
    /// How many times the guard ordered the window out because the window server kept it on a display.
    private(set) var orderedOutCount = 0
    /// Resends since the window server last listed the window off every display.
    private var resendsInARow = 0
    /// True while the window is ordered out by `checkServer()`: the next display event orders it back in and checks again.
    private(set) var isOrderedOutOffDisplay = false
    /// True while the guard goes on asking the window server (`checkServerUntilConfirmed()`).
    private(set) var isCheckingServer = false
    private var serverTask: Task<Void, Never>?
    private var serverCheckRun = 0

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
        checkServerUntilConfirmed()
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
        serverTask?.cancel()
        serverTask = nil
        isCheckingServer = false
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
        if isOrderedOutOffDisplay, !isRevealed {
            // The arrangement changed since the window server kept the window on a display: order it in again and look.
            isOrderedOutOffDisplay = false
            resendsInARow = 0
            windowServer.orderBack(window)
        }
        checkServerUntilConfirmed()
        settleTask?.cancel()
        settleTask = Task { [weak self] in
            try? await Task.sleep(for: Self.settleDelay)
            guard !Task.isCancelled else { return }
            self?.repark()
        }
    }

    // MARK: The window server's copy (ofs-n7m)

    /// Asks the window server where the window is every `serverCheckInterval`, from the next turn of the run loop, until it
    /// has listed the window off every display twice running, the window is not parked, `serverCheckSpan` has passed with
    /// no listing, or the window was ordered out. A new call starts the count again.
    func checkServerUntilConfirmed() {
        serverTask?.cancel()
        serverCheckRun += 1
        let run = serverCheckRun
        isCheckingServer = true
        serverTask = Task { [weak self] in
            let started = ContinuousClock.now
            var confirmed = 0
            while !Task.isCancelled {
                // The first look comes after a turn of the run loop, when AppKit has sent the window to the server.
                try? await Task.sleep(for: Self.serverCheckInterval)
                guard !Task.isCancelled, let self else { return }
                let done: Bool
                switch self.checkServer() {
                case .offDisplay:
                    confirmed += 1
                    done = confirmed >= 2
                case .notListed:
                    confirmed = 0
                    done = ContinuousClock.now - started > Self.serverCheckSpan
                case .resent:
                    confirmed = 0
                    done = false
                case .notParked, .orderedOut:
                    done = true
                }
                if done {
                    if self.serverCheckRun == run { self.isCheckingServer = false }
                    return
                }
            }
        }
    }

    /// One look at where the window server has the window: when it lists the window on a display while AppKit has it
    /// parked (ordered in, concealed, at the parked origin), sends the frame again, moved by one point and back, since AppKit
    /// sends no frame that did not change; after `serverResends` of those in a row, orders the window out until the next
    /// display event.
    @discardableResult
    func checkServer() -> ServerCheck {
        guard !isRevealed, windowServer.isOrderedIn(window), window.frame.origin == parkedOrigin else { return .notParked }
        guard let bounds = windowServer.bounds(window) else { return .notListed }
        guard windowServer.meetsDisplay(bounds) else {
            resendsInARow = 0
            return .offDisplay
        }
        if resendsInARow >= Self.serverResends {
            orderedOutCount += 1
            isOrderedOutOffDisplay = true
            Self.log.fault("""
                parked window \(self.window.windowNumber, privacy: .public) still listed on a display at \(String(describing: bounds), privacy: .public) \
                after \(Self.serverResends, privacy: .public) resends; ordered out
                """)
            windowServer.orderOut(window)
            return .orderedOut
        }
        serverResendCount += 1
        resendsInARow += 1
        Self.log.error("""
            parked window \(self.window.windowNumber, privacy: .public) listed on a display at \(String(describing: bounds), privacy: .public) \
            while AppKit has it at \(String(describing: self.window.frame), privacy: .public); screens \
            \(NSScreen.screens.map { String(describing: $0.frame) }.joined(separator: " "), privacy: .public); frame sent again
            """)
        window.setFrameOrigin(NSPoint(x: parkedOrigin.x + 1, y: parkedOrigin.y))
        window.setFrameOrigin(parkedOrigin)
        return .resent
    }

    /// Where the window server has `window`, in its global coordinates (the main display's top-left at the origin); nil when
    /// the window has no number yet or the server does not list it.
    static func windowServerBounds(of window: NSWindow) -> CGRect? {
        guard window.windowNumber > 0,
              let listed = CGWindowListCopyWindowInfo([.optionIncludingWindow], CGWindowID(window.windowNumber)) as? [[String: Any]],
              let entry = listed.first,
              let bounds = (entry[kCGWindowBounds as String] as? NSDictionary).flatMap({ CGRect(dictionaryRepresentation: $0) })
        else { return nil }
        return bounds
    }

    /// Whether `bounds`, in the window server's global coordinates, meets any online display, asleep ones included: a
    /// window on a sleeping display shows when it wakes.
    static func meetsAnyDisplay(_ bounds: CGRect) -> Bool {
        var count: UInt32 = 0
        guard CGGetOnlineDisplayList(0, nil, &count) == .success, count > 0 else { return false }
        var displays = [CGDirectDisplayID](repeating: 0, count: Int(count))
        guard CGGetOnlineDisplayList(count, &displays, &count) == .success else { return false }
        return displays.prefix(Int(count)).contains { CGDisplayBounds($0).intersects(bounds) }
    }
}
