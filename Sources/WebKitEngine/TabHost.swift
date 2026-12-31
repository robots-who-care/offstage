import AppKit
import OffstageEngine
import SPIGuard
import WebKit

/// Where one tab's web view lives. Hidden is no window at all; live is the session's one host window (`SessionWindow`,
/// ofs-ml8.2): a borderless window far beyond every display that holds every live view of the session, with occlusion
/// detection off so the page renders and reports itself visible (spike 1's `offscreen-noocclusion` recipe), and
/// hidden-page timer throttling off.
///
/// Moving a view back to hidden here (`apply(.hidden, to:)`) is the in-place path: the view leaves the session window
/// (which closes with its last view), the page reports hidden and its timers are throttled again, but a view that has
/// been live never reaches `suspended` (the idle-transition spike), so the hosting switch replaces the view instead whenever
/// it is asked to go hidden and that is safe (`WebKitSession.replaceView`, ofs-3jg.3).
@MainActor
final class TabHost {
    /// Far enough left and down to clear any realistic display arrangement: where the session window is parked.
    static var liveWindowOrigin: NSPoint { SessionWindow.parkedOrigin }

    private(set) var mode = HostingMode.hidden
    /// The session's host window, shared by every tab of the session. A host made on its own gets a window of its own.
    let sessionWindow: SessionWindow

    init(sessionWindow: SessionWindow = SessionWindow()) {
        self.sessionWindow = sessionWindow
    }

    /// The session window while this tab is live; nil while it is hidden.
    var window: NSWindow? { mode == .live ? sessionWindow.window : nil }

    /// Moves `webView` into `mode`. A no-op when it is already there.
    func apply(_ newMode: HostingMode, to webView: WKWebView) {
        guard newMode != mode else { return }
        switch newMode {
        case .live:
            prepareForLive(webView)
            sessionWindow.attach(webView)
        case .hidden:
            sessionWindow.detach(webView)
            // Back to the hidden settings: occlusion detection on (WebKit's default) and the page's timers throttled
            // (applies at once on a loaded page, the idle-transition spike).
            try? SPIWebView(webView).setOcclusionDetectionEnabled(true)
            try? SPIConfiguration.setHiddenPageTimerThrottling(true, in: webView.configuration.preferences,
                                                               features: SPIFeatures.of(webView))
        }
        mode = newMode
    }

    /// Takes the view out of the session window, for a closing tab or a view the hosting switch replaced. The view's
    /// settings are left alone: a replacement shares its preferences object.
    func tearDown(webView: WKWebView) {
        sessionWindow.detach(webView)
        mode = .hidden
    }

    /// The hosting switch's swap of a live view for a live replacement: the replacement takes the old view's place in the
    /// session window, which stays open. Any other pair goes through `tearDown` and `apply`.
    func replace(_ old: WKWebView, with replacement: WKWebView, hosting: HostingMode) {
        guard mode == .live, hosting == .live else {
            tearDown(webView: old)
            apply(hosting, to: replacement)
            return
        }
        prepareForLive(replacement)
        sessionWindow.replace(old, with: replacement)
    }

    /// Whether the session window shows this tab's view (its frontmost view).
    func isShown(_ webView: WKWebView) -> Bool { mode == .live && sessionWindow.shownView === webView }

    /// The live settings, before the view enters the window so the attach sees them. Without the SPI the window stays
    /// occluded and the page reports hidden; nothing public can change that, and the page still works. A live page's
    /// timers run at full rate; it applies at once (the idle-transition spike).
    private func prepareForLive(_ webView: WKWebView) {
        try? SPIWebView(webView).setOcclusionDetectionEnabled(false)
        try? SPIConfiguration.setHiddenPageTimerThrottling(false, in: webView.configuration.preferences,
                                                           features: SPIFeatures.of(webView))
    }
}

/// What every Offstage window gets. `transient` and `ignoresCycle` keep it out of Mission Control
/// and the window cycle. Sharing type `.none` does not keep it out of ScreenCaptureKit's window list:
/// every window an app creates is listed, shown or not. In the capture-exclusion spike, parking off every
/// display and alpha 0 kept page content out of captures: a capture of a parked window failed, an
/// alpha-0 window on a display captured transparent, and with `.none` such a capture became a blank
/// placeholder, which is why `.none` stays as a second guard. All three were measured on 27.3 with
/// captures by the owning process; offstage-capture-check is the cross-process test (M1 exit
/// criterion 3).
@MainActor
public enum HostWindowPolicy {
    public static let collectionBehavior: NSWindow.CollectionBehavior = [.transient, .ignoresCycle]
    public static let sharingType = NSWindow.SharingType.none

    /// Applies the policy. Call it on every window the app creates.
    public static func apply(to window: NSWindow) {
        window.collectionBehavior = collectionBehavior
        window.sharingType = sharingType
        // Closing an ordered-in window runs AppKit's close animation, which leaves the window
        // server listing it after the NSWindow is gone: one leaked window per closed live tab,
        // and after about 63 of them pages stopped loading (ofs-bls).
        window.animationBehavior = .none
    }

    /// Gives the policy to windows AppKit creates on the app's behalf once a page is hosted in a
    /// window: a 500 x 500 text-input window at the bottom-left of the main display (ofs-iz7;
    /// its class is named in docs/architecture.md). It is never ordered in, and the policy is
    /// the second guard: should the system ever show it, it still stays out of Mission Control and
    /// the window cycle, with the same sharing type as the host window.
    ///
    /// Only windows that are not visible and sit at the normal level qualify, so the status item
    /// and its menus are left alone. Safe to call repeatedly.
    public static func adoptStrayWindows(in application: NSApplication = .shared) {
        for window in application.windows where isStray(window) { apply(to: window) }
    }

    private static func isStray(_ window: NSWindow) -> Bool {
        !(window is NativePopupSuppression.HostWindow) && !window.isVisible && window.level == .normal
    }
}
