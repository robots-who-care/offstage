import AppKit
import CoreGraphics
import Foundation
import SPIGuard

/// What the window server lists of this process's windows on a display. Same test as
/// offstage-webview-check's `WindowAudit`: on screen, below the status bar level, not
/// transparent, and intersecting an online display, asleep ones included (a window there shows when the display wakes, ofs-coo).
enum WindowCensus {
    struct ListedWindow {
        let number: Int
        let bounds: CGRect
        var description: String { "window \(number) at \(bounds)" }
    }

    static func ownWindowsOnDisplay() -> [String] {
        listedOwnWindowsOnDisplay().map(\.description)
    }

    static func listedOwnWindowsOnDisplay() -> [ListedWindow] {
        let statusBarLevel = Int(CGWindowLevelForKey(.statusWindow))
        let displays = DisplayGeometry.frames()
        let listed = CGWindowListCopyWindowInfo([.optionOnScreenOnly], kCGNullWindowID) as? [[String: Any]] ?? []
        return listed.compactMap { window in
            guard (window[kCGWindowOwnerPID as String] as? Int32) == getpid(),
                  (window[kCGWindowLayer as String] as? Int ?? 0) < statusBarLevel,
                  (window[kCGWindowAlpha as String] as? Double ?? 1) > 0.01,
                  let boundsDictionary = window[kCGWindowBounds as String] as? NSDictionary,
                  let bounds = CGRect(dictionaryRepresentation: boundsDictionary),
                  DisplayGeometry.isOnDisplay(bounds, displays: displays) else { return nil }
            return ListedWindow(number: window[kCGWindowNumber as String] as? Int ?? -1, bounds: bounds)
        }
    }

    /// The windows that count against the revealed ones. While `revealed` sessions are shown, the
    /// largest `revealed` windows are theirs, and a small window inside one of them (with a margin)
    /// is system UI the user's typing or clicking opened there: the input-source indicator, the
    /// accent and candidate pop-ups, a select menu. It is tolerated, since it belongs to this
    /// process but not to the probe (M2 sitting, 2026-12-22). Anywhere else, it still counts.
    static func countedWindows(_ windows: [ListedWindow], revealed: Int) -> [ListedWindow] {
        guard revealed > 0 else { return windows }
        let byArea = windows.sorted { $0.bounds.width * $0.bounds.height > $1.bounds.width * $1.bounds.height }
        let revealedFrames = byArea.prefix(revealed).map(\.bounds)
        return byArea.enumerated().filter { index, window in
            index < revealed || !revealedFrames.contains { isSystemUI(window.bounds, insideRevealed: $0) }
        }.map(\.element)
    }

    private static func isSystemUI(_ bounds: CGRect, insideRevealed frame: CGRect) -> Bool {
        let isSmall = bounds.width * bounds.height <= frame.width * frame.height / 4
        return isSmall && frame.insetBy(dx: -100, dy: -100).contains(bounds)
    }
}

/// Keeps the probe invisible: the user works on this Mac while it runs. Every 250 ms, and at
/// once on a display change, it counts this process's windows on a display. More than the
/// revealed sessions account for, outside a short grace after a hide, ends the process with
/// status 3 after writing `abort.json`. A display change first re-parks every parked window,
/// because display sleep can move parked windows on screen (the idle-transition spike).
@MainActor
final class WindowWatchdog {
    private var allowedOnDisplay: () -> Int = { 0 }
    private var repark: () -> Void = {}
    private var abortFile: URL?
    private var graceEnds = ContinuousClock.now
    private var observers: [NSObjectProtocol] = []

    func start(abortFile: URL, allowedOnDisplay: @escaping () -> Int, repark: @escaping () -> Void) {
        self.abortFile = abortFile
        self.allowedOnDisplay = allowedOnDisplay
        self.repark = repark
        observeDisplayChanges()
        Task { [weak self] in
            while !Task.isCancelled {
                guard let self else { return }
                self.check()
                try? await Task.sleep(for: .milliseconds(250))
            }
        }
    }

    /// Tolerates a window that is leaving the display for `seconds`: the window server's list
    /// lags an ordering change slightly.
    func allowTransition(seconds: Double) {
        graceEnds = .now + .milliseconds(Int(seconds * 1000))
    }

    /// Aborts if more windows are on a display than are revealed. System UI the user opens inside
    /// a revealed window does not count (`WindowCensus.countedWindows`).
    func check() {
        let allowed = allowedOnDisplay()
        let onDisplay = WindowCensus.listedOwnWindowsOnDisplay()
        let counted = WindowCensus.countedWindows(onDisplay, revealed: allowed)
        guard counted.count > allowed, ContinuousClock.now >= graceEnds else { return }
        abort(onDisplay.map(\.description))
    }

    private func observeDisplayChanges() {
        let names = [NSApplication.didChangeScreenParametersNotification]
        let workspaceNames = [NSWorkspace.screensDidWakeNotification, NSWorkspace.didWakeNotification]
        let handler: @Sendable (Notification) -> Void = { [weak self] _ in
            MainActor.assumeIsolated {
                self?.repark()
                self?.check()
            }
        }
        observers += names.map { NotificationCenter.default.addObserver(forName: $0, object: nil, queue: .main, using: handler) }
        observers += workspaceNames.map {
            NSWorkspace.shared.notificationCenter.addObserver(forName: $0, object: nil, queue: .main, using: handler)
        }
    }

    private func abort(_ windows: [String]) -> Never {
        let report: [String: Any] = ["abort": "a probe window was on a display outside a reveal",
                                     "windows": windows, "at": ISO8601DateFormatter().string(from: Date())]
        if let abortFile { try? JSONValues.encode(report).write(to: abortFile) }
        FileHandle.standardError.write(Data("ABORT: \(windows.count) probe window(s) on a display: \(windows)\n".utf8))
        exit(3)
    }
}

/// Counts the app becoming active. Outside a reveal it must stay 0.
@MainActor
final class FocusLedger {
    private(set) var activations = 0
    private(set) var activationsOutsideReveal = 0
    private(set) var lastActivation: Date?
    private var isRevealing: () -> Bool = { false }
    private var observer: NSObjectProtocol?

    func start(isRevealing: @escaping () -> Bool) {
        self.isRevealing = isRevealing
        observer = NotificationCenter.default.addObserver(
            forName: NSApplication.didBecomeActiveNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.recordActivation() }
        }
    }

    var json: [String: Any] {
        ["activations": activations, "activationsOutsideReveal": activationsOutsideReveal,
         "lastActivation": lastActivation as Any]
    }

    private func recordActivation() {
        activations += 1
        lastActivation = Date()
        if !isRevealing() { activationsOutsideReveal += 1 }
    }
}
