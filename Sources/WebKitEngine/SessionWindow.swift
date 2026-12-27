import AppKit
import OffstageEngine
import SPIGuard
import WebKit

/// One session's host window (ofs-ml8.2; docs/architecture.md, "Session window"): the one window a session's live pages
/// share, so a session with live pages has exactly one window and an all-hidden session has none.
///
/// - **What it is.** A borderless `NativePopupSuppression.HostWindow` with `HostWindowPolicy` (transient, ignoresCycle,
///   sharing type none, no close animation), parked at `parkedOrigin` far beyond every display, ordered in to the back
///   and never front, alpha 0 and click-through under `ParkedWindowGuard`. The borderless host window can never become
///   key. Nothing here orders it front, makes it key, reveals it or activates the app.
/// - **What it holds.** The session's live web views: the live tab and, under the hosting switch's exception (ofs-3jg.3),
///   its live popups. Each fills the window's content view (`Stage`); the last subview is the one shown, the others stay in
///   the window behind it. A view enters at the front (a popup opening covers its opener, as a browser shows a new window)
///   and `show(_:)` brings another to the front by reordering the stage's subviews, which does not move any view in or
///   out of the window. The NSEvent route brings its target to the front before it sends (`bringToFront`), since
///   `-[NSWindow sendEvent:]` hit-tests the frontmost view.
/// - **Its life.** Made when the session first has a live view (`attach`), closed when the last live view leaves
///   (`detach`), so also when the session's tabs close, when the session unloads, and at quit
///   (`WebKitEngine.closeSessionWindows`). A switch that changes the session's live tab holds it open while the old tab
///   leaves and the new one enters (`keepingOpen`), so the session keeps one window instead of closing it and making
///   another. Hidden tabs stay windowless: a view must have no window to be suspended.
///
/// **The reveal seam (ofs-ml8.3).** `park()` is the one place that decides where the window is: the parked origin, alpha 0
/// and click-through (through the guard). A reveal moves the window on screen there, through `ParkedWindowGuard.reveal()`
/// and a frame on a display, and must mark every view of the window revealed (`NativePopupSuppression.setRevealed`), since
/// a window holds more than one. Nothing in this type reveals anything.
@MainActor
final class SessionWindow {
    /// Far enough left and down to clear any realistic display arrangement.
    static let parkedOrigin = NSPoint(x: -30_000, y: -30_000)

    /// The window's content view: the session's live web views, each filling it, the frontmost shown.
    final class Stage: NSView {}

    private(set) var window: NativePopupSuppression.HostWindow?
    private var stage: Stage?
    /// Moves the window back out of sight after a display change (ofs-faf.23), and keeps it transparent and click-through.
    private(set) var parkingGuard: ParkedWindowGuard?
    /// Each attached view's frame size and autoresizing mask before it entered the window, put back when it leaves.
    private var outsideLayout: [ObjectIdentifier: (size: CGSize, mask: NSView.AutoresizingMask)] = [:]
    /// Windows this session has had since it was made, for tests.
    private(set) var windowsMade = 0
    /// Open holds (`keepingOpen`): while any is held, the window stays open with no view in it.
    private var holds = 0

    /// The live views in the window, back to front.
    var views: [WKWebView] { stage?.subviews.compactMap { $0 as? WKWebView } ?? [] }

    /// The view the window shows: its frontmost view.
    var shownView: WKWebView? { views.last }

    /// Whether `webView` is one of the window's views.
    func holds(_ webView: WKWebView) -> Bool {
        guard let stage else { return false }
        return webView.superview === stage
    }

    /// Puts `webView` into the window at the front, making the window first if the session has none. A view already in
    /// the window is only brought to the front. The view fills the window's content area; the caller sets the view's
    /// hosting settings (occlusion detection, timer throttling) before, so the attach sees them.
    func attach(_ webView: WKWebView) {
        if holds(webView) {
            show(webView)
            return
        }
        let stage = stage ?? openWindow(size: webView.frame.size)
        outsideLayout[ObjectIdentifier(webView)] = (webView.frame.size, webView.autoresizingMask)
        webView.removeFromSuperview()
        webView.frame = stage.bounds
        webView.autoresizingMask = [.width, .height]
        stage.addSubview(webView)
        // AppKit makes a text-input window the first time a page is hosted in a window (ofs-iz7).
        HostWindowPolicy.adoptStrayWindows()
    }

    /// Takes `webView` out of the window, back to the frame it had outside it. The window closes with its last view.
    func detach(_ webView: WKWebView) {
        guard holds(webView) else { return }
        let layout = outsideLayout.removeValue(forKey: ObjectIdentifier(webView))
        webView.removeFromSuperview()
        webView.autoresizingMask = layout?.mask ?? []
        webView.frame = CGRect(origin: .zero, size: layout?.size ?? webView.frame.size)
        if views.isEmpty, holds == 0 { closeWindow() }
    }

    /// Runs `body` with the window held open: views may leave and enter meanwhile without the window closing when it is
    /// empty for a moment (the hosting switch changing the session's live tab). The window closes afterwards if no view is
    /// left. Nothing is made: a session with no window gets one only when a view is attached.
    func keepingOpen<Value>(_ body: () async throws(EngineError) -> Value) async throws(EngineError) -> Value {
        holds += 1
        defer {
            holds -= 1
            if holds == 0, views.isEmpty { closeWindow() }
        }
        return try await body()
    }

    /// Puts `replacement` where `old` is in the window (the same place in the order) and takes `old` out, for the hosting
    /// switch's replacement of a live view. The window stays open throughout. When `old` is not in the window,
    /// `replacement` is attached at the front.
    func replace(_ old: WKWebView, with replacement: WKWebView) {
        guard let stage, holds(old), !holds(replacement) else {
            attach(replacement)
            detach(old)
            return
        }
        outsideLayout[ObjectIdentifier(replacement)] = (replacement.frame.size, replacement.autoresizingMask)
        replacement.removeFromSuperview()
        replacement.frame = stage.bounds
        replacement.autoresizingMask = [.width, .height]
        stage.addSubview(replacement, positioned: .above, relativeTo: old)
        detach(old)
    }

    /// Brings `webView`, one of the window's views, to the front, so the window shows it. Returns whether the order
    /// changed. No view moves in or out of the window: the stage's subviews are reordered in place.
    @discardableResult
    func show(_ webView: WKWebView) -> Bool {
        Self.bringToFront(webView)
    }

    /// Brings `webView` to the front of its session window when it is in one (the NSEvent route, before it sends: the
    /// window's hit test goes to the frontmost view). Returns whether the order changed; false for a view in no session
    /// window or already at the front.
    @discardableResult
    static func bringToFront(_ webView: WKWebView) -> Bool {
        guard let stage = webView.superview as? Stage, stage.subviews.last !== webView else { return false }
        // Setting `subviews` to the same views in another order reorders them; views in both lists are not removed and
        // added again, so none leaves the window (measured: no visibility change, no lost scroll; SessionWindowTests).
        stage.subviews = stage.subviews.filter { $0 !== webView } + [webView]
        return true
    }

    /// The web views of a session window, back to front; empty for any other window.
    static func views(in window: NSWindow) -> [WKWebView] {
        guard let stage = window.contentView as? Stage else { return [] }
        return stage.subviews.compactMap { $0 as? WKWebView }
    }

    /// Takes every view out and closes the window (quit, or a session going away with views still in it).
    func close() {
        for view in views { detach(view) }
        if window != nil { closeWindow() }
    }

    // MARK: The window

    private func openWindow(size: CGSize) -> Stage {
        let window = NativePopupSuppression.HostWindow(
            contentRect: CGRect(origin: Self.parkedOrigin, size: size), styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        HostWindowPolicy.apply(to: window)
        // Transparent and click-through before it is ever ordered in (ofs-8j0).
        ParkedWindowGuard.setConcealed(true, window)
        let stage = Stage(frame: CGRect(origin: .zero, size: size))
        stage.autoresizesSubviews = true
        window.contentView = stage
        self.window = window
        self.stage = stage
        windowsMade += 1
        park(window)
        return stage
    }

    /// Where the window is: ordered in, to the back and never front (a window the server never lists reports its page
    /// hidden), then moved to the parked origin (ordering can constrain the frame back toward a display), alpha 0 and
    /// click-through from here on, and kept there by the guard. The reveal seam (ofs-ml8.3): a reveal changes this, and
    /// nothing else in the engine moves the window.
    private func park(_ window: NSWindow) {
        window.orderBack(nil)
        window.setFrameOrigin(Self.parkedOrigin)
        let guardian = ParkedWindowGuard(window: window, parkedOrigin: Self.parkedOrigin)
        guardian.start()
        parkingGuard = guardian
    }

    private func closeWindow() {
        guard let window else { return }
        parkingGuard?.stop()
        parkingGuard = nil
        window.contentView = nil
        window.close()
        self.window = nil
        stage = nil
        outsideLayout.removeAll()
    }
}
