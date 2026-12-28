import AppKit
import CoreGraphics
import SPIGuard

/// Counts the distinct Offstage windows the window server reports visible on a display.
///
/// The status item's window and its menu are chrome the user asked for, so windows at the status
/// bar level or above are ignored. A window the person asked for (`HostCounters.attributePersonWindow(_:)`: the reopen
/// fallback window, the first run, ofs-ml8.18) is counted apart, as attributed. Windows are polled, not observed,
/// because the window server's answer is the ground truth the invisibility claim is about.
///
/// The poll rate follows the need (ofs-o0a): every 100 ms while an attribution scope is open,
/// when an agent action may be making windows, and once a second otherwise, which costs a few
/// hundredths of a percent of a core. Any AppKit window update also triggers a poll at once, so
/// a window that appears and goes at idle is still caught.
@MainActor
final class WindowWatcher: CounterWatcher {
    /// How often the window list is read while an attribution scope is open. A window that
    /// appears and goes in less time is missed, unless AppKit's window notifications catch it.
    static let activePollInterval: DispatchTimeInterval = .milliseconds(100)
    /// How often the window list is read with no scope open.
    static let idlePollInterval: DispatchTimeInterval = .seconds(1)
    /// Window notifications closer together than this share one poll.
    private static let notificationCoalescing: TimeInterval = 0.05

    private unowned let counters: HostCounters
    private var timer: DispatchSourceTimer?
    private var windowObserver: NSObjectProtocol?
    private var tally = WindowTally()
    private var lastPoll = Date.distantPast
    private var isStarted = false

    init(counters: HostCounters) {
        self.counters = counters
    }

    /// The interval the timer currently runs at, or nil when it is stopped.
    var currentInterval: DispatchTimeInterval? { timer == nil ? nil : interval(forActive: counters.scopes.isAnyOpen) }

    func start() {
        guard !isStarted else { return }
        isStarted = true
        counters.scopes.observeAnyOpen { [weak self] isOpen in
            self?.schedule(forActive: isOpen)
        }
        windowObserver = NotificationCenter.default.addObserver(
            forName: NSWindow.didUpdateNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.pollUnlessJustPolled() }
        }
        schedule(forActive: counters.scopes.isAnyOpen)
    }

    func stop() {
        isStarted = false
        timer?.cancel()
        timer = nil
        windowObserver.map(NotificationCenter.default.removeObserver)
        windowObserver = nil
    }

    private func interval(forActive isActive: Bool) -> DispatchTimeInterval {
        isActive ? Self.activePollInterval : Self.idlePollInterval
    }

    private func schedule(forActive isActive: Bool) {
        guard isStarted else { return }
        timer?.cancel()
        let interval = interval(forActive: isActive)
        let timer = DispatchSource.makeTimerSource(queue: .main)
        timer.schedule(deadline: .now() + interval, repeating: interval, leeway: isActive ? .milliseconds(20) : .milliseconds(250))
        timer.setEventHandler { [weak self] in
            MainActor.assumeIsolated { self?.poll() }
        }
        timer.activate()
        self.timer = timer
    }

    private func pollUnlessJustPolled() {
        guard Date().timeIntervalSince(lastPoll) > Self.notificationCoalescing else { return }
        poll()
    }

    private func poll() {
        lastPoll = Date()
        tally.record(visible: OnScreenWindows.ownVisibleWindowNumbers(), personWindows: counters.personWindowNumbers())
        counters.setOwnWindowsOnDisplay(tally.unattributed.count)
        counters.setAttributedWindowsOnDisplay(tally.attributed.count)
    }
}

/// The distinct window numbers seen on a display, split into the person's windows and the rest.
struct WindowTally: Equatable {
    /// Windows nobody asked to see: each one is a steal.
    private(set) var unattributed: Set<Int> = []
    /// Windows the person asked for. A number stays here once seen, so the window still counts as theirs while the
    /// window server lists it after the NSWindow is gone.
    private(set) var attributed: Set<Int> = []

    /// Adds one poll: `visible`, the numbers on a display now, and `personWindows`, the numbers of the windows the
    /// person asked for that exist now. A number counted as unattributed before it was marked stays counted.
    mutating func record(visible: Set<Int>, personWindows: Set<Int>) {
        attributed.formUnion(visible.intersection(personWindows))
        unattributed.formUnion(visible.subtracting(attributed))
    }
}

/// Reads the window server's list of this process's windows.
enum OnScreenWindows {
    /// One window of this process, as the window server describes it.
    private struct Entry {
        let number: Int
        let level: Int
        let isOnDisplay: Bool
        let isTransparent: Bool
    }

    /// The level of status item windows and of menus above it.
    private static let statusBarLevel = Int(CGWindowLevelForKey(.statusWindow))
    /// Windows with less alpha than this cannot be seen.
    private static let minimumVisibleAlpha = 0.01

    /// The window numbers of this process's windows that are on a display, not transparent, and
    /// below the status bar level.
    static func ownVisibleWindowNumbers(provider: DisplayGeometry.Provider = .system) -> Set<Int> {
        let options: CGWindowListOption = [.optionOnScreenOnly, .excludeDesktopElements]
        guard let windows = CGWindowListCopyWindowInfo(options, kCGNullWindowID) as? [[String: Any]] else { return [] }
        return ownVisibleWindowNumbers(
            in: windows, ownProcessID: ProcessInfo.processInfo.processIdentifier, displays: displayBounds(provider))
    }

    /// The same count over a given window list and display frames, so a test can model a display that is
    /// online but asleep without sleeping one.
    static func ownVisibleWindowNumbers(in windows: [[String: Any]], ownProcessID: Int32, displays: [CGRect]) -> Set<Int> {
        Set(ownEntries(in: windows, ownProcessID: ownProcessID, displays: displays)
            .filter { $0.level < statusBarLevel && $0.isOnDisplay && !$0.isTransparent }.map(\.number))
    }

    private static func ownEntries(in windows: [[String: Any]], ownProcessID: Int32, displays: [CGRect]) -> [Entry] {
        windows.compactMap { info in
            guard (info[kCGWindowOwnerPID as String] as? Int32) == ownProcessID,
                  let number = info[kCGWindowNumber as String] as? Int,
                  let boundsInfo = info[kCGWindowBounds as String] as? NSDictionary,
                  let bounds = CGRect(dictionaryRepresentation: boundsInfo) else { return nil }
            return Entry(
                number: number, level: info[kCGWindowLayer as String] as? Int ?? 0,
                isOnDisplay: DisplayGeometry.isOnDisplay(bounds, displays: displays),
                isTransparent: (info[kCGWindowAlpha as String] as? Double ?? 1) <= minimumVisibleAlpha)
        }
    }

    /// Every online display, asleep ones included: a window on a display that is asleep shows when it wakes, and
    /// CGGetActiveDisplayList would leave that display out (ofs-coo).
    private static func displayBounds(_ provider: DisplayGeometry.Provider) -> [CGRect] {
        DisplayGeometry.frames(provider)
    }
}
