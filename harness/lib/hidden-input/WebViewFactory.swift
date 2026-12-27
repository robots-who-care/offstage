import AppKit
import WebKit

/// Observes one web view: page loads, popup requests and file-chooser requests.
///
/// Popups and file choosers are only granted to pages with a user gesture, so
/// whether these delegate calls arrive is evidence that synthesized input
/// counted as a real user action.
@MainActor
final class WebViewObserver: NSObject, WKNavigationDelegate, WKUIDelegate {
    private(set) var popupRequests = 0
    private(set) var openPanelRequests = 0
    private(set) var confirmRequests = 0
    private var popups: [WKWebView] = []
    private var loadCompletion: ((Bool) -> Void)?
    private let uploadFile: URL

    init(uploadFile: URL) {
        self.uploadFile = uploadFile
    }

    /// Loads `html` and waits for the load to finish. Returns false on failure or timeout.
    func load(_ webView: WKWebView, html: String, baseURL: URL, timeout: TimeInterval) async -> Bool {
        let didLoad = await awaitCallback(timeout: timeout) { (done: @escaping (Bool) -> Void) in
            loadCompletion = done
            webView.loadHTMLString(html, baseURL: baseURL)
        }
        loadCompletion = nil
        return didLoad ?? false
    }

    func resetCounters() {
        popupRequests = 0
        openPanelRequests = 0
        confirmRequests = 0
    }

    /// Answers every `confirm()` with OK, without showing anything.
    func webView(
        _ webView: WKWebView,
        runJavaScriptConfirmPanelWithMessage message: String,
        initiatedByFrame frame: WKFrameInfo,
        completionHandler: @escaping (Bool) -> Void
    ) {
        confirmRequests += 1
        completionHandler(true)
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        loadCompletion?(true)
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        loadCompletion?(false)
    }

    func webView(
        _ webView: WKWebView,
        didFailProvisionalNavigation navigation: WKNavigation!,
        withError error: Error
    ) {
        loadCompletion?(false)
    }

    func webView(
        _ webView: WKWebView,
        createWebViewWith configuration: WKWebViewConfiguration,
        for navigationAction: WKNavigationAction,
        windowFeatures: WKWindowFeatures
    ) -> WKWebView? {
        popupRequests += 1
        let popup = WKWebView(frame: .zero, configuration: configuration)
        popups.append(popup)
        return popup
    }

    func webView(
        _ webView: WKWebView,
        runOpenPanelWith parameters: WKOpenPanelParameters,
        initiatedByFrame frame: WKFrameInfo,
        completionHandler: @escaping ([URL]?) -> Void
    ) {
        openPanelRequests += 1
        completionHandler([uploadFile])
    }
}

/// Settings for the web view under test.
struct WebViewSettings {
    let schedulingPolicy: WKPreferences.InactiveSchedulingPolicy
    let disablesOcclusionDetection: Bool
    let enablesBackgroundTextExtraction: Bool
}

/// Builds a web view with an ephemeral data store. Popups are not allowed
/// without a user gesture, matching Safari's default.
@MainActor
func makeWebView(_ settings: WebViewSettings, observer: WebViewObserver) -> WKWebView {
    let configuration = WKWebViewConfiguration()
    configuration.websiteDataStore = .nonPersistent()
    configuration.preferences.inactiveSchedulingPolicy = settings.schedulingPolicy
    configuration.preferences.javaScriptCanOpenWindowsAutomatically = false
    if configuration.preferences.responds(to: NSSelectorFromString("_setTextExtractionEnabled:")) {
        configuration.preferences._textExtractionEnabled = true
    }
    if settings.enablesBackgroundTextExtraction,
       configuration.responds(to: NSSelectorFromString("_setBackgroundTextExtractionEnabled:")) {
        configuration._backgroundTextExtractionEnabled = true
    }

    let webView = WKWebView(frame: NSRect(origin: .zero, size: viewportSize), configuration: configuration)
    webView.navigationDelegate = observer
    webView.uiDelegate = observer
    if settings.disablesOcclusionDetection,
       webView.responds(to: NSSelectorFromString("_setWindowOcclusionDetectionEnabled:")) {
        webView._windowOcclusionDetectionEnabled = false
    }
    return webView
}
