import Foundation
import OffstageEngine
import WebKit

/// The navigation half of the local network fence (ofs-1r4, `LocalNetworkRules`): the loads the rule list cannot judge.
///
/// WebKit judges a main-frame navigation's own load with its destination as the top-level address, so a rule list lets
/// every main-frame navigation through, a public page's `location = 'http://192.168.1.1/...'`, link or form included.
/// The tab's navigation delegate therefore refuses, in the navigation policy, a navigation to a local target that
///
/// - is not one Offstage started (`NavigationTracker.noteOwnNavigation`: the navigate tool's load and its redirects,
///   back, forward, reload, the restores' loads), which WebKit names through `WKNavigationAction.mainFrameNavigation`
///   (public, macOS 27);
/// - is not a back or forward move (a page's `history.back()` and the restores through `interactionState`, which WebKit
///   types back-forward): a history entry was allowed when it was made;
/// - comes while neither the tab's top-level page (its last committed address) nor the frame that started it is itself
///   local or loopback;
/// - and, outside a frame, goes to a host the person has not allowed for the rest of the session (Allow for This Session in
///   the question a refusal raises, ofs-e3o; `LocalNavigationQuestions`). A frame stays refused: the rule list, which knows
///   nothing of the answer, would block its load anyway, and the refusal at least tells the agent.
///
/// Subframe navigations and new windows are judged the same way, so each has two layers: a subframe's document load meets
/// this check before the rule list, and a `window.open` address meets the list first (WebKit checks it against the rule
/// lists before it asks the UI delegate, measured on macOS 27.3), with the UI delegate's check (`TabUIDelegate`) behind it,
/// so no tab is made. The agent's own navigate to a local address is unchanged: it still goes out, and macOS still asks the
/// person for Local Network access the first time.
enum LocalNetworkPolicy {
    /// What a page tried to open.
    enum Route: String, Sendable, Equatable {
        case navigation
        case frame
        case newWindow = "new window"
    }

    /// Whether to refuse a navigation to `destination`. `isOwn`: Offstage started it. `topPage`: the tab's last committed
    /// main-frame address (nil before the first commit). `sourcePage`: the address of the frame that started it.
    /// `isAllowedHost`: whether the person allowed a local host (`host(of:)`) for the rest of the session (ofs-e3o).
    static func refuses(destination: URL?, route: Route, navigationType: WKNavigationType, isOwn: Bool, topPage: URL?,
                        sourcePage: URL?, targets: LocalNetworkRules.Targets = .product,
                        isAllowedHost: (String) -> Bool = { _ in false }) -> Bool {
        guard LocalNetworkRules.isLocalTarget(destination, in: targets), !isOwn, navigationType != .backForward else { return false }
        if LocalNetworkRules.isExemptPage(topPage, in: targets) { return false }
        // A subframe is judged by its top-level page alone, as the rule list judges its loads.
        if route != .frame, LocalNetworkRules.isExemptPage(sourcePage, in: targets) { return false }
        if route != .frame, let host = host(of: destination), isAllowedHost(host) { return false }
        return true
    }

    /// The host of `url` as the person's question names it and Allow for This Session remembers it (ofs-e3o): lowercase,
    /// with no scheme, port, path or query, and an IPv6 address in brackets. Nil for an address with no host.
    static func host(of url: URL?) -> String? {
        guard let host = url?.host(percentEncoded: false)?.lowercased(), !host.isEmpty else { return nil }
        return host.contains(":") && !host.hasPrefix("[") ? "[\(host)]" : host
    }

    /// What the person's Allow opens for a refused navigation to `url` (ofs-e3o): its scheme, host and port at the path `/`,
    /// with no user, password, query or fragment. The question names the host alone, so the rest of the address, which the
    /// page chose, is never sent on the person's answer: a path and query can be a request that changes the device (a
    /// router's `apply.cgi?dns1=...`), which a GET to it would make. Nil for an address with no host.
    static func hostRoot(of url: URL?) -> URL? {
        guard let url, host(of: url) != nil,
              var parts = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return nil }
        parts.user = nil
        parts.password = nil
        parts.percentEncodedPath = "/"
        parts.percentEncodedQuery = nil
        parts.percentEncodedFragment = nil
        return parts.url
    }

    /// How the page asked, for the notice (ofs-4h1): a link click, a form submission, or otherwise a script (`location = ...`,
    /// a meta refresh). A redirect hop is asked about with the type of the navigation it redirects (measured on macOS 27.3:
    /// a link's redirect to a local address says a link), so it counts as whatever started it.
    static func kind(route: Route, navigationType: WKNavigationType) -> LocalNavigationRefusal.Kind {
        switch route {
        case .newWindow: return .newWindow
        case .frame: return .frame
        case .navigation:
            switch navigationType {
            case .linkActivated: return .link
            case .formSubmitted, .formResubmitted: return .form
            default: return .script
            }
        }
    }

    /// The route of one of WebKit's navigation actions.
    @MainActor
    static func route(of action: WKNavigationAction) -> Route {
        guard let target = action.targetFrame else { return .newWindow }
        return target.isMainFrame ? .navigation : .frame
    }

    /// The address of the frame that started `action`. Read through key-value coding: the SDK declares `sourceFrame`
    /// non-null, but older WebKit releases returned nil for some loads, which Swift cannot test for on a non-optional.
    @MainActor
    static func sourcePage(of action: WKNavigationAction) -> URL? {
        (action.value(forKey: "sourceFrame") as? WKFrameInfo)?.request.url
    }
}
