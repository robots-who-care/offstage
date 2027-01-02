import AppKit
import WebKit

/// The page in front of the session window, as its toolbar and keys use it (ofs-0rs): its address and history, Back,
/// Forward, Reload and the page zoom. The app's pages are web views (`WebViewRevealPage`); tests stand one in.
@MainActor
protocol RevealPage: AnyObject {
    /// The address of the document on screen: never one a navigation has not committed yet.
    var url: URL? { get }
    var title: String? { get }
    var canGoBack: Bool { get }
    var canGoForward: Bool { get }
    var pageZoom: CGFloat { get set }
    func goBack()
    func goForward()
    func reload()
    /// Calls `changed` after each change of the address, title or history, and as a load commits or ends; the observation
    /// lasts as long as the returned token.
    func observe(_ changed: @escaping @MainActor () -> Void) -> AnyObject
}

/// A view on the stage that stands for a page without being a web view (tests).
@MainActor
protocol RevealPageProviding: NSView {
    var revealPage: any RevealPage { get }
}

/// A web view as the window's page: key-value observation of `url`, `title`, `canGoBack`, `canGoForward`, `isLoading` and
/// `serverTrust`, popups included; nothing is polled.
///
/// WebKit changes the view's `url` as a navigation starts, before the new document commits: a page that sends itself to a
/// server that never answers would have the address it asked for shown over its own document. So `url` here is the back-
/// forward list's current item while the view loads (that item moves at the commit), and none while nothing has committed
/// yet. A history move sets the current item as it starts, so the window prefers the app's own committed address for a page
/// the app lists (`RevealTab.url`); this is the stand-in for a page it does not. The observation of `title` (which WebKit
/// empties at the commit), `serverTrust` and `isLoading` notices the commit or the end of the load, when `url` does not
/// change then.
@MainActor
final class WebViewRevealPage: RevealPage {
    private weak var webView: WKWebView?

    init(_ webView: WKWebView) {
        self.webView = webView
    }

    var url: URL? {
        guard let webView else { return nil }
        return Self.documentURL(url: webView.url, isLoading: webView.isLoading, currentItemURL: webView.backForwardList.currentItem?.url)
    }

    /// The address of the document on screen from what the view says: its `url` when it is not loading, else the back-forward
    /// list's current item (nil before the first commit).
    nonisolated static func documentURL(url: URL?, isLoading: Bool, currentItemURL: URL?) -> URL? {
        isLoading ? currentItemURL : url
    }

    var title: String? { webView?.title }
    var canGoBack: Bool { webView?.canGoBack ?? false }
    var canGoForward: Bool { webView?.canGoForward ?? false }
    var pageZoom: CGFloat {
        get { webView?.pageZoom ?? 1 }
        set { webView?.pageZoom = newValue }
    }
    func goBack() { webView?.goBack() }
    func goForward() { webView?.goForward() }
    func reload() { webView?.reload() }

    func observe(_ changed: @escaping @MainActor () -> Void) -> AnyObject {
        guard let webView else { return NSObject() }
        let notify: @Sendable () -> Void = { DispatchQueue.main.async { MainActor.assumeIsolated { changed() } } }
        return Observations([
            webView.observe(\.url) { _, _ in notify() },
            webView.observe(\.title) { _, _ in notify() },
            webView.observe(\.canGoBack) { _, _ in notify() },
            webView.observe(\.canGoForward) { _, _ in notify() },
            webView.observe(\.isLoading) { _, _ in notify() },
            webView.observe(\.serverTrust) { _, _ in notify() },
        ])
    }

    private final class Observations {
        let tokens: [NSKeyValueObservation]
        init(_ tokens: [NSKeyValueObservation]) { self.tokens = tokens }
        deinit { tokens.forEach { $0.invalidate() } }
    }
}

/// The pages on the session window's stage (the lent view holding the session's live pages), back to front: the last is
/// the one shown, as the engine keeps them.
@MainActor
enum RevealStagePages {
    static func pages(in stage: NSView) -> [(view: NSView, page: any RevealPage)] {
        stage.subviews.compactMap { view in
            if let webView = view as? WKWebView { return (view, WebViewRevealPage(webView)) }
            if let provider = view as? any RevealPageProviding { return (view, provider.revealPage) }
            return nil
        }
    }

    /// Brings `view` to the front of `stage` by reordering its subviews (no remove and add, so no page notices the move),
    /// as the engine shows a tab. False when `view` is not on the stage.
    @discardableResult
    static func bringToFront(_ view: NSView, in stage: NSView) -> Bool {
        var order = stage.subviews
        guard let index = order.firstIndex(where: { $0 === view }) else { return false }
        guard index != order.count - 1 else { return true }
        order.remove(at: index)
        order.append(view)
        stage.subviews = order
        return true
    }
}

/// Safari's page zoom steps (⌘+ and ⌘−).
enum RevealZoom {
    static let steps: [CGFloat] = [0.5, 0.75, 0.85, 1, 1.15, 1.25, 1.5, 1.75, 2, 2.5, 3]

    static func larger(than zoom: CGFloat) -> CGFloat { steps.first { $0 > zoom + 0.001 } ?? steps.last ?? zoom }
    static func smaller(than zoom: CGFloat) -> CGFloat { steps.last { $0 < zoom - 0.001 } ?? steps.first ?? zoom }
    static func isActualSize(_ zoom: CGFloat) -> Bool { abs(zoom - 1) < 0.001 }
}
