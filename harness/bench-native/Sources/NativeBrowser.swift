import AppKit
import WebKit

/// How the native "browser" configures its hidden pages. Each field maps to
/// one WebKit switch, so a run's engine label can say exactly what it measured.
struct EngineSettings {
    var schedulingPolicy: WKPreferences.InactiveSchedulingPolicy = .suspend
    /// SPI `_windowOcclusionDetectionEnabled`; false makes an offscreen window count as visible.
    var occlusionDetection = true
    /// SPI `_hiddenPageDOMTimerThrottlingEnabled`.
    var hiddenPageTimerThrottling = true
    /// SPI `_pageVisibilityBasedProcessSuppressionEnabled`.
    var visibilityBasedSuppression = true
    /// SPI `_backgroundTextExtractionEnabled`; spike 1 found it keeps hidden pages rendering.
    var backgroundExtraction = false

    var json: [String: Any] {
        [
            "schedulingPolicy": schedulingPolicy.rawValue,
            "occlusionDetection": occlusionDetection,
            "hiddenPageTimerThrottling": hiddenPageTimerThrottling,
            "visibilityBasedSuppression": visibilityBasedSuppression,
            "backgroundExtraction": backgroundExtraction,
        ]
    }
}

/// A browsing context: one website data store and the pages using it. The
/// native counterpart of a Playwright `BrowserContext` (one Claude session).
@MainActor
final class BrowsingContext {
    let dataStore: WKWebsiteDataStore
    fileprivate(set) var pages: [WKWebView] = []

    init(dataStore: WKWebsiteDataStore) {
        self.dataStore = dataStore
    }
}

/// The smallest native browser that can run the Playwright benchmark's
/// scenarios: ephemeral data stores, one offscreen window per page, and a
/// load that waits for the `load` event.
@MainActor
final class NativeBrowser: NSObject, WKNavigationDelegate {
    private let settings: EngineSettings
    private var windows: [ObjectIdentifier: NSWindow] = [:]
    private var loadCompletions: [ObjectIdentifier: (String?) -> Void] = [:]
    private var contexts: [BrowsingContext] = []

    init(settings: EngineSettings) {
        self.settings = settings
    }

    func newContext(sharing other: BrowsingContext? = nil) -> BrowsingContext {
        let context = BrowsingContext(dataStore: other?.dataStore ?? .nonPersistent())
        contexts.append(context)
        return context
    }

    func newPage(in context: BrowsingContext) -> WKWebView {
        let webView = WKWebView(frame: NSRect(x: 0, y: 0, width: 1280, height: 720),
                                configuration: makeConfiguration(for: context))
        webView.navigationDelegate = self
        if !settings.occlusionDetection,
           webView.responds(to: NSSelectorFromString("_setWindowOcclusionDetectionEnabled:")) {
            webView._windowOcclusionDetectionEnabled = false
        }
        muteAudio(of: webView)
        windows[ObjectIdentifier(webView)] = makeOffscreenWindow(containing: webView)
        context.pages.append(webView)
        return webView
    }

    /// Loads `url` and waits for the load event. Returns an error message, or nil on success.
    func load(_ url: URL, in webView: WKWebView, timeout: TimeInterval = 45) async -> String? {
        let key = ObjectIdentifier(webView)
        let outcome = await awaitCallback(timeout: timeout) { (done: @escaping (String?) -> Void) in
            loadCompletions[key] = done
            webView.load(URLRequest(url: url))
        }
        loadCompletions[key] = nil
        return outcome ?? "\(url.absoluteString): Timeout \(Int(timeout * 1000))ms exceeded"
    }

    func close(_ context: BrowsingContext) {
        for webView in context.pages { closePage(webView) }
        context.pages.removeAll()
        contexts.removeAll { $0 === context }
    }

    func closeAll() {
        for context in contexts { close(context) }
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        loadCompletions[ObjectIdentifier(webView)]?(nil)
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        loadCompletions[ObjectIdentifier(webView)]?(error.localizedDescription)
    }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        loadCompletions[ObjectIdentifier(webView)]?(error.localizedDescription)
    }

    /// Page audio stays muted: WebKit's page mute (SPI `_setPageMuted:`, audio bit) where it exists.
    /// Playback that needs a user gesture is also refused by the configuration.
    private func muteAudio(of webView: WKWebView) {
        let selector = NSSelectorFromString("_setPageMuted:")
        guard webView.responds(to: selector) else { return }
        typealias SetPageMuted = @convention(c) (AnyObject, Selector, UInt) -> Void
        let call = unsafeBitCast(webView.method(for: selector), to: SetPageMuted.self)
        call(webView, selector, 1 << 0)
    }

    private func makeConfiguration(for context: BrowsingContext) -> WKWebViewConfiguration {
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = context.dataStore
        // Sites serve Safari's content only to a user agent that names Safari,
        // as Playwright's WebKit does.
        configuration.applicationNameForUserAgent = "Version/27.0 Safari/605.1.15"
        // Muted autoplay is allowed, as in browsers; sound never plays on the user's Mac.
        configuration.mediaTypesRequiringUserActionForPlayback = .audio
        configuration.preferences.inactiveSchedulingPolicy = settings.schedulingPolicy
        applyPrivatePreferences(to: configuration)
        return configuration
    }

    private func applyPrivatePreferences(to configuration: WKWebViewConfiguration) {
        let preferences = configuration.preferences
        if preferences.responds(to: NSSelectorFromString("_setHiddenPageDOMTimerThrottlingEnabled:")) {
            preferences._hiddenPageDOMTimerThrottlingEnabled = settings.hiddenPageTimerThrottling
        }
        if preferences.responds(to: NSSelectorFromString("_setPageVisibilityBasedProcessSuppressionEnabled:")) {
            preferences._pageVisibilityBasedProcessSuppressionEnabled = settings.visibilityBasedSuppression
        }
        if settings.backgroundExtraction,
           configuration.responds(to: NSSelectorFromString("_setBackgroundTextExtractionEnabled:")) {
            preferences._textExtractionEnabled = true
            configuration._backgroundTextExtractionEnabled = true
        }
    }

    private func makeOffscreenWindow(containing webView: WKWebView) -> NSWindow {
        let window = NSWindow(contentRect: webView.frame, styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = webView
        window.setFrameOrigin(NSPoint(x: -30_000, y: -30_000))
        window.orderFrontRegardless()
        window.setFrameOrigin(NSPoint(x: -30_000, y: -30_000))
        return window
    }

    private func closePage(_ webView: WKWebView) {
        webView.stopLoading()
        webView.navigationDelegate = nil
        webView.removeFromSuperview()
        let key = ObjectIdentifier(webView)
        windows[key]?.orderOut(nil)
        windows[key]?.close()
        windows[key] = nil
    }
}
