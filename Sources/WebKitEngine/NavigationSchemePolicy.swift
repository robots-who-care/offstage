import Foundation
import WebKit

/// Which navigations a page may start, by the address's scheme: no page ever hands an address to another app (ofs-ml8.28).
///
/// A navigation delegate that answers none of WebKit's navigation-action policy methods gets WebKit's own default, and on
/// macOS that default passes every address WebKit cannot load itself (`mailto:`, `zoommtg:`, Offstage's own `offstage:`)
/// to `-[NSWorkspace openURL:]`, with no user gesture required: a page's script alone could open another app, or send
/// Offstage one of its own links (pause, reveal, settings). So every product navigation delegate answers the policy, with
/// WebKit's default rule minus that step: what WebKit loads (an address `NSURLConnection` can load, `blob:`, a scheme with
/// a handler on the view) goes ahead, as a download where WebKit's default would download, and anything else is refused,
/// which is what WebKit's default does once the hand-off has been made.
enum NavigationSchemePolicy {
    enum Decision: Equatable, Sendable {
        case allow
        case download
        /// The address would have gone to another app (or nowhere): the navigation is canceled.
        case refuse
    }

    /// `url`: the navigation's address. `isNewWindow`: the action has no target frame (`window.open`, a `target=_blank`
    /// link). `shouldPerformDownload`: the action is a download (`<a download>`). `hasSchemeHandler`: the view's
    /// configuration has a handler for the scheme. `canLoad`: whether the URL loading system can load the request.
    static func decide(url: URL?, isNewWindow: Bool, shouldPerformDownload: Bool, hasSchemeHandler: Bool,
                       canLoad: (URLRequest) -> Bool = NSURLConnection.canHandle) -> Decision {
        guard let url, let scheme = url.scheme?.lowercased(), !scheme.isEmpty else {
            // An empty new window (`window.open('')`) loads nothing; its later loads are decided in the new tab.
            return isNewWindow ? .allow : .refuse
        }
        guard scheme == "blob" || hasSchemeHandler || canLoad(URLRequest(url: url)) else { return .refuse }
        return shouldPerformDownload ? .download : .allow
    }

    /// The decision for one of WebKit's navigation actions in `webView`.
    @MainActor
    static func decide(_ action: WKNavigationAction, in webView: WKWebView) -> Decision {
        let url = action.request.url
        let hasHandler = url?.scheme.map { webView.configuration.urlSchemeHandler(forURLScheme: $0) != nil } ?? false
        return decide(url: url, isNewWindow: action.targetFrame == nil, shouldPerformDownload: action.shouldPerformDownload,
                      hasSchemeHandler: hasHandler)
    }

    /// WebKit's answer for a decision.
    static func policy(_ decision: Decision) -> WKNavigationActionPolicy {
        switch decision {
        case .allow: .allow
        case .download: .download
        case .refuse: .cancel
        }
    }
}
