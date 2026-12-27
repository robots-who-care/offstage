import AppKit
import CoreGraphics

/// Checks that the harness stays out of the user's way: it never becomes the
/// active app and never puts a visible window on a display.
@MainActor
final class FocusWatch {
    /// How many times this process became the active app since the watch started.
    private(set) var activationCount = 0
    /// How many times it stopped being the active app (`didResignActive`, ofs-5uz.1): a process that was active without
    /// AppKit announcing it (as an app-global active-app override makes it) would show here when it resigns.
    private(set) var resignationCount = 0
    private var observers: [NSObjectProtocol] = []

    init() {
        observers.append(NotificationCenter.default.addObserver(
            forName: NSApplication.didBecomeActiveNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.activationCount += 1 }
        })
        observers.append(NotificationCenter.default.addObserver(
            forName: NSApplication.didResignActiveNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.resignationCount += 1 }
        })
    }

    static func frontmostName(_ processID: pid_t?) -> String {
        guard let processID,
              let app = NSRunningApplication(processIdentifier: processID) else { return "none" }
        return app.bundleIdentifier ?? app.localizedName ?? "pid \(processID)"
    }

    static func frontmostProcessID() -> pid_t? {
        NSWorkspace.shared.frontmostApplication?.processIdentifier
    }
}

// MARK: Displays

/// One active display, in the window server's coordinates (origin top-left of the main display).
struct DisplayInfo {
    let id: CGDirectDisplayID
    let index: Int
    let bounds: CGRect
    let isMain: Bool

    var json: [String: Any] {
        ["id": id, "index": index, "bounds": NSStringFromRect(bounds), "isMain": isMain]
    }
}

func activeDisplays() -> [DisplayInfo] {
    var count: UInt32 = 0
    guard CGGetActiveDisplayList(0, nil, &count) == .success, count > 0 else { return [] }
    var ids = [CGDirectDisplayID](repeating: 0, count: Int(count))
    guard CGGetActiveDisplayList(count, &ids, &count) == .success else { return [] }
    return ids.enumerated().map { index, id in
        DisplayInfo(id: id, index: index, bounds: CGDisplayBounds(id), isMain: CGDisplayIsMain(id) != 0)
    }
}

func currentDisplays() -> [[String: Any]] { activeDisplays().map(\.json) }

/// Display events the system sent while the gate ran. A window that was parked off every display
/// is moved back onto one when the display arrangement changes, which looks exactly like the
/// gate putting a window on screen (ofs-faf.23); recording the events tells the two apart.
@MainActor
final class DisplayWatch {
    private(set) var events: [(seconds: Double, name: String)] = []
    private let start = Date()
    private var observers: [(center: NotificationCenter, token: NSObjectProtocol)] = []

    init() {
        let named: [(NotificationCenter, Notification.Name)] = [
            (.default, NSApplication.didChangeScreenParametersNotification),
            (NSWorkspace.shared.notificationCenter, NSWorkspace.screensDidSleepNotification),
            (NSWorkspace.shared.notificationCenter, NSWorkspace.screensDidWakeNotification),
            (NSWorkspace.shared.notificationCenter, NSWorkspace.willSleepNotification),
            (NSWorkspace.shared.notificationCenter, NSWorkspace.didWakeNotification),
            (NSWorkspace.shared.notificationCenter, NSWorkspace.activeSpaceDidChangeNotification),
        ]
        for (center, name) in named {
            let token = center.addObserver(forName: name, object: nil, queue: .main) { [weak self] note in
                MainActor.assumeIsolated { self?.record(note.name.rawValue) }
            }
            observers.append((center, token))
        }
        CGDisplayRegisterReconfigurationCallback(
            { display, flags, _ in
                guard !flags.contains(.beginConfigurationFlag) else { return }
                DisplayWatch.recordFromCallback("CGDisplayReconfiguration display=\(display) flags=\(flags.rawValue)")
            },
            nil
        )
    }

    /// The events since `mark`, as JSON. `mark` is `eventCount` read earlier.
    func events(since mark: Int) -> [[String: Any]] {
        drainCallbackEvents()
        return events.dropFirst(mark).map { ["atSeconds": $0.seconds, "name": $0.name] }
    }

    var eventCount: Int {
        drainCallbackEvents()
        return events.count
    }

    private func record(_ name: String) {
        events.append((Date().timeIntervalSince(start), name))
    }

    private func drainCallbackEvents() {
        for name in DisplayWatch.takeCallbackEvents() { record(name) }
    }

    // The CoreGraphics callback runs on an arbitrary thread; it parks names here until the main actor drains them.
    private nonisolated(unsafe) static var callbackNames: [String] = []
    private nonisolated static let callbackLock = NSLock()

    private nonisolated static func recordFromCallback(_ name: String) {
        callbackLock.lock()
        callbackNames.append(name)
        callbackLock.unlock()
    }

    private nonisolated static func takeCallbackEvents() -> [String] {
        callbackLock.lock()
        defer { callbackLock.unlock() }
        let names = callbackNames
        callbackNames = []
        return names
    }
}

// MARK: Window audit

/// Windows owned by this process that the window server reports as on screen. Each entry says
/// which window it is (number, AppKit class and title when AppKit knows it), where it is
/// (window server bounds, the display it overlaps and that display's index), and whether the
/// user could see it (non-zero alpha on a display).
@MainActor
func ownOnScreenWindows() -> [[String: Any]] {
    let options: CGWindowListOption = [.optionOnScreenOnly]
    guard let windows = CGWindowListCopyWindowInfo(options, kCGNullWindowID) as? [[String: Any]] else {
        return []
    }
    let displays = activeDisplays()
    let ownProcessID = ProcessInfo.processInfo.processIdentifier
    return windows.compactMap { info in
        guard (info[kCGWindowOwnerPID as String] as? Int32) == ownProcessID,
              let boundsInfo = info[kCGWindowBounds as String] as? NSDictionary,
              let bounds = CGRect(dictionaryRepresentation: boundsInfo) else {
            return nil
        }
        let alpha = info[kCGWindowAlpha as String] as? Double ?? 1
        let layer = info[kCGWindowLayer as String] as? Int ?? 0
        let display = displays.first { $0.bounds.intersects(bounds) }
        var entry: [String: Any] = [
            "bounds": NSStringFromRect(bounds),
            "alpha": alpha,
            "onDisplay": display != nil,
            "display": display?.json ?? NSNull(),
            "visibleToUser": display != nil && alpha > 0.01 && !isChrome(layer: layer),
            "isChrome": isChrome(layer: layer),
            "layer": layer,
            "windowServerName": info[kCGWindowName as String] as? String ?? NSNull(),
        ]
        let number = info[kCGWindowNumber as String] as? Int ?? -1
        entry["windowNumber"] = number
        entry["appKit"] = NSApp.window(withWindowNumber: number).map(describe) ?? NSNull()
        return entry
    }
}

/// The status item and its menus live at the status-bar level or above. Inside the app they are
/// chrome the user asked for, not a hidden session showing; the gate's own windows are lower.
func isChrome(layer: Int) -> Bool {
    layer >= Int(CGWindowLevelForKey(.statusWindow))
}

/// Every window AppKit holds, visible or not: the audit's second half, so a window the server
/// lists can be matched to the code that made it.
@MainActor
func appKitWindows() -> [[String: Any]] {
    NSApp.windows.map(describe)
}

/// The runtime name of the product's live host window, `WebKitEngine.NativePopupSuppression.HostWindow` (a nested Swift
/// class, so `NSStringFromClass` gives its mangled name). The product's reply says the same as `productHostWindow`.
let productHostWindowClassName = "_TtCO12WebKitEngine22NativePopupSuppression10HostWindow"

@MainActor
private func describe(_ window: NSWindow) -> [String: Any] {
    [
        "number": window.windowNumber,
        "class": String(describing: type(of: window)),
        "title": window.title,
        "frame": NSStringFromRect(window.frame),
        "isVisible": window.isVisible,
        // The gate's own host window, or the product's live window: exactly `NativePopupSuppression.HostWindow`, matched
        // by its runtime class name, since the gate's dylib cannot see the app's types.
        "isHostWindow": window is HostWindow || NSStringFromClass(type(of: window)) == productHostWindowClassName,
        "level": window.level.rawValue,
        "alpha": window.alphaValue,
        "screen": window.screen.map { NSStringFromRect($0.frame) } ?? NSNull(),
    ]
}

// MARK: Sampler

/// Watches for a window on a display while a cell runs, every 100 ms, so the finding names the
/// step that was running when it appeared instead of only that it was there at the end. On the
/// first sighting it records the full audit and takes every visible window of the process off
/// screen at once; the cell then stops (the run is aborted, never carried on while visible).
@MainActor
final class WindowSampler {
    private(set) var violation: [String: Any]?
    private(set) var sampleCount = 0
    /// What the cell is doing now; set by the runner at each step.
    var currentStep = "setup"
    private let displayWatch: DisplayWatch
    private let displayEventMark: Int
    private let start = Date()
    private var task: Task<Void, Never>?

    init(displayWatch: DisplayWatch) {
        self.displayWatch = displayWatch
        displayEventMark = displayWatch.eventCount
    }

    func begin() {
        task = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                self?.sample()
                try? await Task.sleep(nanoseconds: 100_000_000)
            }
        }
    }

    func end() {
        task?.cancel()
        sample()
    }

    private func sample() {
        sampleCount += 1
        guard violation == nil else { return }
        let seen = ownOnScreenWindows()
        guard seen.contains(where: { $0["visibleToUser"] as? Bool == true }) else { return }
        violation = [
            "atSeconds": Date().timeIntervalSince(start),
            "step": currentStep,
            "windows": seen,
            "appKitWindows": appKitWindows(),
            "displays": currentDisplays(),
            "displayEventsDuringTrial": displayWatch.events(since: displayEventMark),
        ]
        for window in NSApp.windows where window.isVisible && !isChrome(layer: window.level.rawValue) {
            window.orderOut(nil)
        }
    }
}
