import AppKit
import WebKit

/// Observes one case's web view and any popups it opens, and records what the
/// app-side delegates saw. Nothing here ever shows UI: dialogs are answered
/// synthetically, permissions are denied, downloads go to a temp directory.
@MainActor
final class FixtureObserver: NSObject, WKNavigationDelegate, WKUIDelegate, WKDownloadDelegate {
    private(set) var dialogs: [[String: Any]] = []
    private(set) var popups: [[String: Any]] = []
    private(set) var permissionRequests: [[String: Any]] = []
    private(set) var downloads: [[String: Any]] = []
    private(set) var beforeUnloadPanels: [[String: Any]] = []
    private(set) var openPanelRequests = 0
    private(set) var popupsClosed = 0
    private(set) var mainFrameLoads = 0
    /// Why the last main-frame load failed, for the case error.
    private(set) var lastLoadError: String?
    private var popupViews: [WKWebView] = []
    private var loadCompletion: ((Bool) -> Void)?
    private let uploadFile: URL
    private let downloadDirectory: URL
    private let beforeUnloadPolicy: BeforeUnloadPolicy
    private static let beforeUnloadSelector =
        NSSelectorFromString("_webView:runBeforeUnloadConfirmPanelWithMessage:initiatedByFrame:completionHandler:")

    /// What the delegate does with WebKit's private beforeunload confirm panel.
    /// `.absent` leaves the method out entirely (WebKit checks for it when the delegate is set).
    enum BeforeUnloadPolicy: String { case leave, stay, absent }

    init(uploadFile: URL, downloadDirectory: URL, beforeUnloadPolicy: BeforeUnloadPolicy = .leave) {
        self.uploadFile = uploadFile
        self.downloadDirectory = downloadDirectory
        self.beforeUnloadPolicy = beforeUnloadPolicy
    }

    override func responds(to aSelector: Selector!) -> Bool {
        if aSelector == Self.beforeUnloadSelector && beforeUnloadPolicy == .absent { return false }
        return super.responds(to: aSelector)
    }

    var nativeReport: [String: Any] {
        [
            "dialogs": dialogs, "popups": popups, "popupsClosed": popupsClosed,
            "openPanels": openPanelRequests, "permissions": permissionRequests,
            "downloads": downloads, "mainFrameLoads": mainFrameLoads,
            "beforeUnloadPanels": beforeUnloadPanels,
        ]
    }

    func load(_ webView: WKWebView, url: URL, timeout: TimeInterval) async -> Bool {
        await loadAfter(timeout: timeout) { webView.load(URLRequest(url: url)) }
    }

    /// Runs `trigger` (which starts a main-frame navigation) and waits for it to finish or fail.
    func loadAfter(timeout: TimeInterval, _ trigger: () -> Void) async -> Bool {
        let didLoad = await awaitCallback(timeout: timeout) { (done: @escaping (Bool) -> Void) in
            loadCompletion = done
            trigger()
        }
        loadCompletion = nil
        return didLoad ?? false
    }

    func closePopups() {
        popupViews.forEach { $0.removeFromSuperview() }
        popupViews.removeAll()
    }

    // MARK: Navigation

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        if popupViews.contains(webView) { return }
        mainFrameLoads += 1
        loadCompletion?(true)
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        guard !popupViews.contains(webView) else { return }
        lastLoadError = "\((error as NSError).domain) \((error as NSError).code): \(error.localizedDescription)"
        loadCompletion?(false)
    }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        guard !popupViews.contains(webView) else { return }
        lastLoadError = "\((error as NSError).domain) \((error as NSError).code): \(error.localizedDescription)"
        loadCompletion?(false)
    }

    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        lastLoadError = "web content process terminated"
    }

    func webView(
        _ webView: WKWebView,
        decidePolicyFor navigationResponse: WKNavigationResponse,
        decisionHandler: @escaping (WKNavigationResponsePolicy) -> Void
    ) {
        let disposition = (navigationResponse.response as? HTTPURLResponse)?
            .value(forHTTPHeaderField: "Content-Disposition") ?? ""
        decisionHandler(disposition.lowercased().contains("attachment") ? .download : .allow)
    }

    func webView(_ webView: WKWebView, navigationResponse: WKNavigationResponse, didBecome download: WKDownload) {
        download.delegate = self
    }

    func webView(_ webView: WKWebView, navigationAction: WKNavigationAction, didBecome download: WKDownload) {
        download.delegate = self
    }

    // MARK: Downloads

    func download(
        _ download: WKDownload,
        decideDestinationUsing response: URLResponse,
        suggestedFilename: String,
        completionHandler: @escaping (URL?) -> Void
    ) {
        downloads.append(["filename": suggestedFilename, "mimeType": response.mimeType ?? NSNull(), "finished": false])
        completionHandler(downloadDirectory.appendingPathComponent(UUID().uuidString + "-" + suggestedFilename))
    }

    func downloadDidFinish(_ download: WKDownload) {
        guard !downloads.isEmpty else { return }
        downloads[downloads.count - 1]["finished"] = true
    }

    // MARK: UI delegate

    func webView(_ webView: WKWebView, runJavaScriptAlertPanelWithMessage message: String,
                 initiatedByFrame frame: WKFrameInfo, completionHandler: @escaping () -> Void) {
        dialogs.append(["type": "alert", "message": message])
        completionHandler()
    }

    /// Dismiss by default: the product decision for confirm().
    func webView(_ webView: WKWebView, runJavaScriptConfirmPanelWithMessage message: String,
                 initiatedByFrame frame: WKFrameInfo, completionHandler: @escaping (Bool) -> Void) {
        dialogs.append(["type": "confirm", "message": message])
        completionHandler(false)
    }

    func webView(_ webView: WKWebView, runJavaScriptTextInputPanelWithPrompt prompt: String,
                 defaultText: String?, initiatedByFrame frame: WKFrameInfo,
                 completionHandler: @escaping (String?) -> Void) {
        dialogs.append(["type": "prompt", "message": prompt, "defaultText": defaultText ?? NSNull()])
        completionHandler(nil)
    }

    /// WKUIDelegatePrivate. `true` lets the navigation proceed, `false` keeps the page.
    @objc(_webView:runBeforeUnloadConfirmPanelWithMessage:initiatedByFrame:completionHandler:)
    func webView(_ webView: WKWebView, runBeforeUnloadConfirmPanelWithMessage message: String,
                 initiatedByFrame frame: WKFrameInfo, completionHandler: @escaping (Bool) -> Void) {
        beforeUnloadPanels.append(["message": message, "isMainFrame": frame.isMainFrame])
        completionHandler(beforeUnloadPolicy != .stay)
    }

    func webView(_ webView: WKWebView, createWebViewWith configuration: WKWebViewConfiguration,
                 for navigationAction: WKNavigationAction, windowFeatures: WKWindowFeatures) -> WKWebView? {
        popups.append(["url": navigationAction.request.url?.absoluteString ?? NSNull()])
        let popup = WKWebView(frame: CGRect(x: 0, y: 0, width: 400, height: 300), configuration: configuration)
        popup.navigationDelegate = self
        popup.uiDelegate = self
        popupViews.append(popup)
        return popup
    }

    func webViewDidClose(_ webView: WKWebView) {
        popupsClosed += 1
        popupViews.removeAll { $0 === webView }
    }

    func webView(_ webView: WKWebView, runOpenPanelWith parameters: WKOpenPanelParameters,
                 initiatedByFrame frame: WKFrameInfo, completionHandler: @escaping ([URL]?) -> Void) {
        openPanelRequests += 1
        completionHandler([uploadFile])
    }

    func webView(_ webView: WKWebView, requestMediaCapturePermissionFor origin: WKSecurityOrigin,
                 initiatedByFrame frame: WKFrameInfo, type: WKMediaCaptureType,
                 decisionHandler: @escaping (WKPermissionDecision) -> Void) {
        permissionRequests.append(["kind": "media-capture", "origin": origin.host])
        decisionHandler(.deny)
    }
}
