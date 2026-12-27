import Foundation
import OffstageEngine
import WebKit

/// Reports a page's URL and title as they change, by key-value observation of the web view.
///
/// Navigation callbacks only cover loads; a script that calls `history.pushState` changes the URL
/// with none, and titles change at any time. Both come from KVO, so the ledger and the menubar
/// follow the page rather than the last load.
@MainActor
final class PageStateObserver {
    private var urlObservation: NSKeyValueObservation?
    private var titleObservation: NSKeyValueObservation?
    private var urlWaiters: [URLWaiter] = []

    private struct URLWaiter {
        let url: URL
        let completion: @Sendable (()) -> Void
    }

    init(webView: WKWebView, tab: TabID, emit: @escaping EventSink) {
        urlObservation = webView.observe(\.url, options: [.new]) { [weak self] webView, _ in
            MainActor.assumeIsolated {
                emit(.urlChanged(tab, url: webView.url))
                self?.resolveURLWaiters(currentURL: webView.url)
            }
        }
        titleObservation = webView.observe(\.title, options: [.new]) { webView, _ in
            MainActor.assumeIsolated { emit(.titleChanged(tab, title: webView.title)) }
        }
    }

    /// Calls `completion` once the page's URL equals `url`: at once when it already does. A
    /// same-document navigation (a fragment change) has no delegate callback, only this change.
    func whenURL(is url: URL, currentURL: URL?, completion: @escaping @Sendable (()) -> Void) {
        if currentURL == url { return completion(()) }
        urlWaiters.append(URLWaiter(url: url, completion: completion))
    }

    private func resolveURLWaiters(currentURL: URL?) {
        let ready = urlWaiters.filter { $0.url == currentURL }
        urlWaiters.removeAll { $0.url == currentURL }
        for waiter in ready { waiter.completion(()) }
    }

    /// Stops observing, so the web view can be released.
    func invalidate() {
        urlObservation?.invalidate()
        titleObservation?.invalidate()
        urlObservation = nil
        titleObservation = nil
        urlWaiters.removeAll()
    }
}
