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
/// **The reveal (ofs-ml8.3; docs/architecture.md, "Reveal and hide").** The window itself never moves: it stays parked, alpha 0
/// and click-through, and `park()` stays the one place that decides where it is. A reveal lends its content instead: the
/// stage, with every live view of the session in it, leaves the parked window for a window the person sees (the shell's
/// reveal panel), and every view on the stage is marked revealed (`NativePopupSuppression.setRevealed`), a view that enters
/// it meanwhile (a popup the page opens) included. `conceal()` brings the stage back into the parked window and marks every
/// view hidden again. Moving the stage is a reparent of the same views, as moving a view in or out of the window is: no
/// navigation. The parked window keeps an empty view meanwhile, so it holds no web view and every check of host windows
/// stays as it was. When the window closes while revealed (its last view left: the tab closed, the session unloaded, the app
/// quit), the reveal ends with it and `onRevealEnded` tells whoever showed the stage.
@MainActor
final class SessionWindow {
    /// Far enough left and down to clear any realistic display arrangement.
    static let parkedOrigin = NSPoint(x: -30_000, y: -30_000)

    /// The window's content view: the session's live web views, each filling it, the frontmost shown.
    ///
    /// A view entering or leaving it (`addSubview`, `removeFromSuperview`) is reported as a change of `subviews`, which
    /// AppKit reports only for the setter: the person's window observes `subviews` and so sees a popup the page opens the
    /// moment it enters, not at the next event or refresh.
    final class Stage: NSView {
        override func didAddSubview(_ subview: NSView) {
            super.didAddSubview(subview)
            willChangeValue(for: \.subviews)
            didChangeValue(for: \.subviews)
        }

        override func willRemoveSubview(_ subview: NSView) {
            super.willRemoveSubview(subview)
            willChangeValue(for: \.subviews)
            didChangeValue(for: \.subviews)
        }
    }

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
    /// True between `reveal()` and `conceal()` (or the window closing): the stage is lent to a window the person sees.
    private(set) var isRevealed = false
    /// Called once when a reveal ends without `conceal()`: the window closed with its last view while revealed.
    var onRevealEnded: (@MainActor () -> Void)?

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
        // A view entering a stage the person sees (a popup the revealed page opened) is theirs too.
        if isRevealed { NativePopupSuppression.setRevealed(true, for: webView) }
        // AppKit makes a text-input window the first time a page is hosted in a window (ofs-iz7).
        HostWindowPolicy.adoptStrayWindows()
    }

    /// Takes `webView` out of the window, back to the frame it had outside it. The window closes with its last view.
    func detach(_ webView: WKWebView) {
        guard holds(webView) else { return }
        let layout = outsideLayout.removeValue(forKey: ObjectIdentifier(webView))
        webView.removeFromSuperview()
        // A view leaving a revealed stage goes back out of the person's sight.
        if isRevealed { NativePopupSuppression.setRevealed(false, for: webView) }
        webView.autoresizingMask = layout?.mask ?? []
        webView.frame = CGRect(origin: .zero, size: layout?.size ?? webView.frame.size)
        if views.isEmpty, holds == 0 { closeWindow() }
    }

    /// Runs `body` with the window held open: views may leave and enter meanwhile without the window closing when it is
    /// empty for a moment (the hosting switch changing the session's live tab). The window closes afterward if no view is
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
        if isRevealed { NativePopupSuppression.setRevealed(true, for: replacement) }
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

    // MARK: The reveal (ofs-ml8.3)

    /// Lends the stage, with every live view of the session in it, to a window the person sees: the parked window keeps an
    /// empty view of the same size, every view on the stage is marked revealed, and the caller makes the returned stage the
    /// content of its window. Nil when the session has no window (no live page) or is revealed already. Nothing is ordered,
    /// moved or made key here; the parked window stays where it is.
    func reveal() -> Stage? {
        guard let window, let stage, !isRevealed else { return nil }
        isRevealed = true
        window.contentView = NSView(frame: stage.frame)
        for view in views { NativePopupSuppression.setRevealed(true, for: view) }
        return stage
    }

    /// Brings the stage back into the parked window, at the parked window's size, and marks every view on it hidden again.
    /// The window holding the stage meanwhile gets an empty view in its place. Does nothing when not revealed.
    func conceal() {
        guard isRevealed else { return }
        isRevealed = false
        guard let stage else { return }
        for view in views { NativePopupSuppression.setRevealed(false, for: view) }
        if let lender = stage.window, lender.contentView === stage { lender.contentView = NSView(frame: stage.frame) }
        guard let window else { return }
        let size = window.contentView?.frame.size ?? stage.frame.size
        stage.frame = CGRect(origin: .zero, size: size)
        window.contentView = stage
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
    /// click-through from here on, and kept there by the guard. Nothing in the engine moves the window: a reveal (ofs-ml8.3)
    /// lends the window's content to the person's window instead (`reveal()`).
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
        // A window that closes while revealed ends the reveal: no page is left to show.
        if isRevealed {
            isRevealed = false
            let ended = onRevealEnded
            onRevealEnded = nil
            ended?()
        }
    }
}
