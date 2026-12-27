import AppKit
import CoreGraphics
import Darwin
import Foundation
import SPIGuard

/// What the window server says about this process's windows.
struct WindowAuditResult: Codable {
    /// Windows of this process the server lists at all, including unordered helper windows.
    var listed: Int
    /// Windows of this process whose frame intersects a display, and that are not transparent.
    var onDisplay: Int
    /// Windows the server marks on screen, wherever they are. A hidden session has none.
    var markedOnScreen: Int
    /// One line per listed window: layer, on-screen flag, alpha and bounds.
    var details: [String] = []
    /// One line per `NSApp.windows` entry: window number, class, frame, visibility and policy. The
    /// window number joins this to the server's listing, which names no class.
    var appKitWindows: [String] = []
}

/// Keeps the check invisible: the user is often working on this Mac while it runs.
enum WindowAudit {
    /// Counts this process's windows, including the status-level ones the app itself would own.
    static func measure() -> WindowAuditResult {
        let statusBarLevel = Int(CGWindowLevelForKey(.statusWindow))
        // Online displays, asleep ones included: a window on a sleeping display shows when it wakes (ofs-coo).
        let displays = DisplayGeometry.frames()
        let all = windows(options: [.optionAll]).filter { ($0[kCGWindowOwnerPID as String] as? Int32) == getpid() }
        let onDisplay = all.filter { window in
            guard (window[kCGWindowLayer as String] as? Int ?? 0) < statusBarLevel,
                  (window[kCGWindowAlpha as String] as? Double ?? 1) > 0.01,
                  (window[kCGWindowIsOnscreen as String] as? Bool ?? false),
                  let boundsDictionary = window[kCGWindowBounds as String] as? NSDictionary,
                  let bounds = CGRect(dictionaryRepresentation: boundsDictionary) else { return false }
            return DisplayGeometry.isOnDisplay(bounds, displays: displays)
        }
        let details = all.map { "layer \($0[kCGWindowLayer as String] ?? "?") onscreen \($0[kCGWindowIsOnscreen as String] ?? "?") alpha \($0[kCGWindowAlpha as String] ?? "?") bounds \($0[kCGWindowBounds as String] ?? "?")" }
        let markedOnScreen = all.filter { $0[kCGWindowIsOnscreen as String] as? Bool ?? false }.count
        return WindowAuditResult(listed: all.count, onDisplay: onDisplay.count, markedOnScreen: markedOnScreen,
                                 details: details, appKitWindows: MainActor.assumeIsolated { appKitWindowDescriptions() })
    }

    /// Names every window AppKit holds, with its creating class, so an unexplained entry in the
    /// server's listing can be matched by window number (ofs-iz7).
    @MainActor
    private static func appKitWindowDescriptions() -> [String] {
        NSApp.windows.map { window in
            let frame = window.frame
            return "number \(window.windowNumber) class \(type(of: window)) frame \(frame) visible \(window.isVisible) "
                + "collection \(window.collectionBehavior.rawValue) sharing \(window.sharingType.rawValue) title \(window.title.debugDescription)"
        }
    }

    /// Exits with status 3 the moment a window of this process is on a display.
    static func abortIfOnDisplay(during step: String) {
        let result = measure()
        guard result.onDisplay > 0 else { return }
        FileHandle.standardError.write(Data("ABORT: \(result.onDisplay) window(s) on a display during \(step)\n".utf8))
        exit(3)
    }

    private static func windows(options: CGWindowListOption) -> [[String: Any]] {
        CGWindowListCopyWindowInfo(options, kCGNullWindowID) as? [[String: Any]] ?? []
    }
}
