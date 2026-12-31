import Foundation
import OffstageSPI
import WebKit

/// The read-only switch's private layers (ofs-5uz.32). Neither is needed for the switch to work: without them it refuses
/// writes with its public layers (the navigation policy, the rule list and the page wrapper), and status says which layers
/// are missing.
///
/// - `WriteAPIFlags` (`network.write-apis-off`): six WebKit feature flags turned off on a view's preferences before its
///   first load, which removes `navigator.serviceWorker`, `sendBeacon`, `WebSocket`, `WebTransport`, `RTCPeerConnection`
///   and `SharedWorker` from its pages. Set on preferences whose view has already loaded a page, they apply from the next
///   document, and `sendBeacon` may stay (measured on macOS 27.3), so the switch builds a new view for each open tab, or
///   reloads it, after setting them.
/// - `ContentRuleListReportingDelegate` (`network.content-rule-list-reports`): WebKit's report of each load a content
///   rule list blocked, which names the list and the URL only.
@MainActor
public enum WriteAPIFlags {
    /// WebKit's keys for the six flags, in the order status lists them.
    public static let keys = ["ServiceWorkersEnabled", "BeaconAPIEnabled", "WebSocketEnabled", "WebTransportEnabled",
                              "PeerConnectionEnabled", "SharedWorkerEnabled"]

    /// Turns each flag off in `preferences` and returns the keys WebKit does not list, which stay as they are. Throws when
    /// the feature is unavailable or WebKit lists none of the six.
    @discardableResult
    public static func turnOff(in preferences: WKPreferences) throws(SPIError) -> [String] {
        let found = try features()
        for key in keys { if let feature = found[key] { preferences._setEnabled(false, for: feature) } }
        return keys.filter { found[$0] == nil }
    }

    /// Puts each flag back to its value in a fresh `WKPreferences`, WebKit's default for an app. Does nothing when the
    /// flags are unavailable.
    public static func restoreDefaults(in preferences: WKPreferences) {
        guard let found = try? features() else { return }
        let fresh = WKPreferences()
        for key in keys {
            if let feature = found[key] { preferences._setEnabled(fresh._isEnabled(for: feature), for: feature) }
        }
    }

    /// The keys that are off in `preferences`, in `keys` order, or nil when the flags cannot be read.
    public static func keysOff(in preferences: WKPreferences) -> [String]? {
        guard let found = try? features() else { return nil }
        return keys.filter { key in found[key].map { !preferences._isEnabled(for: $0) } ?? false }
    }

    /// Why the flags cannot be set, or nil when they can.
    public static var problem: String? {
        do {
            let found = try features()
            let missing = keys.filter { found[$0] == nil }
            return missing.isEmpty ? nil : "WebKit lists no feature flag " + missing.joined(separator: ", ")
        } catch {
            return error.description
        }
    }

    /// WebKit's flag objects by key, found once.
    private static var cached: [String: _WKFeature]?

    private static func features() throws(SPIError) -> [String: _WKFeature] {
        try SPIRegistry.require(.writeAPIsOff)
        if let cached { return cached }
        var found: [String: _WKFeature] = [:]
        for feature in WKPreferences._features() where keys.contains(feature.key) { found[feature.key] = feature }
        guard !found.isEmpty else {
            throw .unavailable(.writeAPIsOff, reasons: ["WebKit lists none of the feature flags " + keys.joined(separator: ", ")])
        }
        cached = found
        return found
    }
}

/// The base class for a navigation delegate that hears of loads a content rule list blocked
/// (`network.content-rule-list-reports`). WebKit reports blocked documents, fetches, XHRs, a worker's fetches, pings and
/// beacons, in popups too; never a blocked WebSocket, a blocked worker script or a service worker's own fetch (measured on
/// macOS 27.3). The report names the list and the URL, not the method or the kind of load.
///
/// The callback is withheld from WebKit when the feature is unavailable, so a subclass simply hears nothing. Subclasses add
/// the public WKNavigationDelegate methods.
@MainActor
open class ContentRuleListReportingDelegate: NSObject, OffstageNavigationDelegate {
    /// Private callbacks hidden from WebKit because their feature is unavailable. Fixed at creation.
    nonisolated private let withheldCallbacks: Set<String>

    /// Whether WebKit is told this delegate hears the reports, as the registry stood when it was made.
    public let hearsRuleListReports: Bool

    override public init() {
        withheldCallbacks = SPIDelegateCallbacks.withheldCallbacks(of: .contentRuleListReports)
        hearsRuleListReports = withheldCallbacks.isEmpty
        super.init()
    }

    /// A content rule list blocked a load of `url` in `webView`. The default does nothing.
    open func contentRuleList(_ identifier: String, blockedLoadOf url: URL, in webView: WKWebView) {}

    public func _webView(_ webView: WKWebView, contentRuleListWithIdentifier identifier: String,
                         performedAction action: _WKContentRuleListAction, for url: URL) {
        guard action.blockedLoad else { return }
        contentRuleList(identifier, blockedLoadOf: url, in: webView)
    }

    /// WebKit asks with respondsToSelector: when the delegate is set, before it ever calls a private callback.
    override nonisolated open func responds(to selector: Selector!) -> Bool {
        guard let selector, withheldCallbacks.contains(NSStringFromSelector(selector)) else {
            return super.responds(to: selector)
        }
        return false
    }
}
