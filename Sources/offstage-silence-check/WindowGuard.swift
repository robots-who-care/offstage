import AppKit
import CoreGraphics
import Darwin
import Foundation
import SPIGuard
import WebKitEngine

/// Aborts the run (exit 3) the moment a window of this process could be seen: the checks must stay invisible to the user,
/// who is often working on this Mac while they run.
///
/// The rule is the test suite's (`SessionWindowTests.DisplaySentinel`, and the AppKit check of `NSEventInputTests` and
/// `HostingSwitchTests`): a window of this process that the window server lists as ordered in, below the status bar level,
/// counts when it is not transparent (alpha above 0.01) or when it meets any online display (asleep ones too, ofs-coo); and AppKit must list no
/// visible window other than a live tab's parked host window (`NativePopupSuppression.HostWindow`) at alpha 0. So the
/// parked host window of the live case is allowed (alpha 0, off every display, never key), and nothing else is.
enum WindowGuard {
    /// Samples the window server every 10 ms for the life of the process, from a background queue.
    nonisolated(unsafe) private static var sentinel: DispatchSourceTimer?

    /// Starts the background sentinel. Idempotent.
    @MainActor
    static func startSentinel() {
        guard sentinel == nil else { return }
        let timer = DispatchSource.makeTimerSource(queue: DispatchQueue.global(qos: .userInitiated))
        timer.schedule(deadline: .now(), repeating: .milliseconds(10))
        // Sendable and nonisolated: it runs on a background queue, never the main actor.
        timer.setEventHandler(handler: { @Sendable in sample() })
        timer.resume()
        sentinel = timer
    }

    /// One background sample.
    nonisolated private static func sample() {
        let seen = ownWindowsAPersonCouldSee()
        if !seen.isEmpty { abort(seen, during: "the background sample") }
    }

    /// The step check: the window server's rule and AppKit's, at once.
    @MainActor
    static func abortIfAnyWindowIsOnScreen(during step: String) {
        var seen = ownWindowsAPersonCouldSee()
        seen += NSApp.windows.filter { $0.isVisible && !isParkedHostWindow($0) }.map { "AppKit window \($0.windowNumber) \($0.frame) alpha \($0.alphaValue)" }
        if !seen.isEmpty { abort(seen, during: step) }
    }

    /// A live tab's host window as the engine parks it: transparent.
    @MainActor
    static func isParkedHostWindow(_ window: NSWindow) -> Bool {
        window is NativePopupSuppression.HostWindow && window.alphaValue == 0
    }

    /// This process's ordered-in windows below the status bar level that are not transparent or meet a display.
    nonisolated static func ownWindowsAPersonCouldSee() -> [String] {
        // Online displays, asleep ones included: a window on a sleeping display shows when it wakes (ofs-coo).
        let displays = DisplayGeometry.frames()
        let statusBarLevel = Int(CGWindowLevelForKey(.statusWindow))
        let listed = CGWindowListCopyWindowInfo([.optionOnScreenOnly], kCGNullWindowID) as? [[String: Any]] ?? []
        return listed.compactMap { window in
            guard (window[kCGWindowOwnerPID as String] as? Int32) == getpid(),
                  (window[kCGWindowLayer as String] as? Int ?? 0) < statusBarLevel else { return nil }
            let bounds = (window[kCGWindowBounds as String] as? NSDictionary).flatMap { CGRect(dictionaryRepresentation: $0) } ?? .null
            let alpha = window[kCGWindowAlpha as String] as? Double ?? 1
            guard alpha > 0.01 || DisplayGeometry.isOnDisplay(bounds, displays: displays) else { return nil }
            return "window \(window[kCGWindowNumber as String] as? Int ?? -1) \(bounds) alpha \(alpha)"
        }
    }

    nonisolated private static func abort(_ seen: [String], during step: String) -> Never {
        FileHandle.standardError.write(Data("ABORT: a window of this process could be seen during \(step): \(seen)\n".utf8))
        exit(3)
    }
}
