import AppKit
import Synchronization
import WebKit

/// Counts swallowed alert beeps per web view, so a session's diagnostics can say which of its
/// tabs tried to beep. `AppKitPatches.suppressAlertBeeps()` calls `record(receiver:)` for each
/// swallowed beep; views register themselves with `track(_:)` and unregister on close.
///
/// A beep with no tracked owner (a view of some other kind, a call off the main thread) still
/// counts in the process-wide total and is simply not attributed.
public enum BeepAttribution {
    private static let counts = Mutex<[ObjectIdentifier: Int]>([:])

    /// Starts counting beeps that reach `webView`, or any view inside it. Idempotent.
    @MainActor
    public static func track(_ webView: WKWebView) {
        counts.withLock { $0[ObjectIdentifier(webView)] = $0[ObjectIdentifier(webView)] ?? 0 }
    }

    /// Stops counting for `webView` and forgets its count.
    @MainActor
    public static func untrack(_ webView: WKWebView) {
        counts.withLock { _ = $0.removeValue(forKey: ObjectIdentifier(webView)) }
    }

    /// Beeps swallowed on `webView` since `track(_:)`.
    @MainActor
    public static func suppressedBeepCount(for webView: WKWebView) -> Int {
        counts.withLock { $0[ObjectIdentifier(webView)] ?? 0 }
    }

    /// Credits one swallowed beep to the tracked web view that contains `receiver`, if any.
    /// Responder chains run on the main thread; anything else is left unattributed rather than
    /// walking AppKit's view tree from another thread.
    static func record(receiver: AnyObject) {
        guard Thread.isMainThread else { return }
        // Safe to share with the closure: it runs now, on the main thread this call is on.
        nonisolated(unsafe) let receiver = receiver
        MainActor.assumeIsolated {
            guard let owner = trackedWebView(containing: receiver) else { return }
            counts.withLock { $0[ObjectIdentifier(owner), default: 0] += 1 }
        }
    }

    /// The tracked web view `receiver` is, or sits inside. A receiver outside every web view but in a window that holds
    /// tracked web views (the window itself, or a session window's content view, which holds a session's live views,
    /// ofs-ml8.2) goes to the one whose page has the window's first responder, else the frontmost one.
    @MainActor
    private static func trackedWebView(containing receiver: AnyObject) -> WKWebView? {
        let tracked = counts.withLock { Set($0.keys) }
        guard !tracked.isEmpty else { return nil }
        if let owner = enclosingTrackedWebView(receiver as? NSView, tracked: tracked) { return owner }
        guard let window = (receiver as? NSWindow) ?? (receiver as? NSView)?.window else { return nil }
        if let owner = enclosingTrackedWebView(window.firstResponder as? NSView, tracked: tracked) { return owner }
        let content = window.contentView
        let candidates = (content as? WKWebView).map { [$0] } ?? content?.subviews.compactMap { $0 as? WKWebView } ?? []
        return candidates.last { tracked.contains(ObjectIdentifier($0)) }
    }

    @MainActor
    private static func enclosingTrackedWebView(_ start: NSView?, tracked: Set<ObjectIdentifier>) -> WKWebView? {
        var view = start
        while let current = view {
            if let webView = current as? WKWebView, tracked.contains(ObjectIdentifier(webView)) { return webView }
            view = current.superview
        }
        return nil
    }
}
