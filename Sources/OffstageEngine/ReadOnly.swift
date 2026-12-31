import Foundation

/// The read-only switch (ofs-5uz.32): while it is on, a session's pages may load and read, and Offstage refuses the
/// requests that write (any method but GET and HEAD) and the routes it cannot check. An agent may turn it on for its
/// session; only the person turns it off, from the session's row in the menu bar menu. Several layers do the refusing, and
/// each says in status whether it is active.
public enum ReadOnlyLayer: String, Sendable, Codable, CaseIterable, Comparable {
    /// The navigation policy cancels every navigation whose method is not GET or HEAD, in every frame and for new windows,
    /// a redirect's next request included. Public API.
    case navigationPolicy = "navigation-policy"
    /// One content rule list on every tab and popup: document loads with POST, PUT, PATCH or DELETE, new WebSockets, pings,
    /// and loads WebKit types as "other" (beacons, worker and service-worker scripts, event streams). Public API.
    case ruleList = "rule-list"
    /// WebKit's report of each load the rule list blocked, for the agent's notices. Private API, guarded.
    case ruleListReports = "rule-list-reports"
    /// Service workers, sendBeacon, WebSocket, WebTransport, RTCPeerConnection and SharedWorker turned off before a view's
    /// first load. Private API, guarded.
    case featureFlags = "feature-flags"
    /// A script in the page's own world, in every frame from document start, that refuses non-GET fetch and XHR, beacons,
    /// WebSockets, workers and non-GET form submits, and reports each refusal. Public API; a page's own code runs beside it.
    case pageWrapper = "page-wrapper"
    /// The resource-load observer: any request with another method than GET or HEAD that still went out is reported as
    /// sent. It refuses nothing. Private API, guarded.
    case requestObserver = "request-observer"

    public static func < (lhs: ReadOnlyLayer, rhs: ReadOnlyLayer) -> Bool {
        allCases.firstIndex(of: lhs)! < allCases.firstIndex(of: rhs)!
    }

    /// Whether the layer refuses anything (the reports and the observer only tell).
    public var refuses: Bool {
        switch self {
        case .navigationPolicy, .ruleList, .featureFlags, .pageWrapper: true
        case .ruleListReports, .requestObserver: false
        }
    }
}

/// Which layers a read-only session has, and why any is missing.
public struct ReadOnlyLayers: Sendable, Equatable, Codable {
    /// A layer that is not in place, and why.
    public struct Missing: Sendable, Equatable, Codable {
        public var layer: ReadOnlyLayer
        public var reason: String

        public init(layer: ReadOnlyLayer, reason: String) {
            self.layer = layer
            self.reason = reason
        }
    }

    /// The layers in place, in `ReadOnlyLayer` order.
    public var active: [ReadOnlyLayer]
    public var missing: [Missing]

    public init(active: [ReadOnlyLayer], missing: [Missing] = []) {
        self.active = active.sorted()
        self.missing = missing.sorted { $0.layer < $1.layer }
    }
}

/// What turning read-only on did to one open tab. A page loaded before the switch keeps its open sockets, workers and
/// service workers, and the page wrapper cannot reach it, so each loaded tab gets a new view or is loaded again.
public enum ReadOnlyTabChange: Sendable, Equatable {
    /// The hidden tab's view was replaced by a new one built with every layer, and its history restored.
    case replaced(TabID)
    /// The tab's page was loaded again, with the layers its view could take while open (popups, and tabs in the person's
    /// or the session's window, keep their view; WebKit's feature flags then apply from that next document).
    case reloaded(TabID)
    /// The tab had loaded nothing, so there was nothing to end.
    case blank(TabID)
    /// The page was left as it is, for `reason`; its earlier sockets and workers may stay open until it loads another page.
    case kept(TabID, reason: String)

    public var tab: TabID {
        switch self {
        case .replaced(let tab), .reloaded(let tab), .blank(let tab), .kept(let tab, _): tab
        }
    }
}

/// What a request to turn read-only on did.
public struct ReadOnlyChange: Sendable, Equatable {
    /// Read-only was on already; nothing changed.
    public var wasAlreadyOn: Bool
    public var layers: ReadOnlyLayers
    /// What happened to each tab open when it went on, oldest first. Empty when it was on already.
    public var tabs: [ReadOnlyTabChange]

    public init(wasAlreadyOn: Bool, layers: ReadOnlyLayers, tabs: [ReadOnlyTabChange] = []) {
        self.wasAlreadyOn = wasAlreadyOn
        self.layers = layers
        self.tabs = tabs
    }
}

/// One write the read-only switch refused, or one that went out despite it (the observer backstop). Never a body, a path
/// or a query: the target's origin only.
public struct WriteRefusal: Sendable, Equatable, Codable {
    public var tab: TabID
    public var route: Route
    /// The request's method in capitals, when the layer knows it.
    public var method: String?
    /// The target's origin, `scheme://host[:port]`, when known. Chosen by the page: untrusted.
    public var origin: String?
    /// The layer that refused it, or saw it go out.
    public var layer: ReadOnlyLayer
    /// True when the request went out: only the observer reports these.
    public var wentOut: Bool
    /// For a request that went out, WebKit's kind of load (fetch, xhr, beacon, ping, document, ...).
    public var kind: String?
    /// How many times the same refusal came before the reply that reports it.
    public var count: Int

    public init(tab: TabID, route: Route, method: String? = nil, origin: String? = nil, layer: ReadOnlyLayer,
                wentOut: Bool = false, kind: String? = nil, count: Int = 1) {
        self.tab = tab
        self.route = route
        self.method = method
        self.origin = origin
        self.layer = layer
        self.wentOut = wentOut
        self.kind = kind
        self.count = count
    }

    /// The way a refused or reported write would have left the page.
    public enum Route: String, Sendable, Codable, CaseIterable {
        /// A navigation (a form submit, mostly) in the page or one of its frames.
        case navigation
        /// A navigation into a new window (a form with `target="_blank"`).
        case newWindow = "new window"
        case fetch
        case xhr = "XHR"
        case beacon
        case webSocket = "WebSocket"
        /// A form submitted by script (`submit()`, `requestSubmit()`) or by its submit event, refused before it navigated.
        case form = "form submit"
        /// A dedicated worker, refused because its requests cannot be checked.
        case worker
        case sharedWorker = "shared worker"
        case serviceWorker = "service worker"
        case webRTC = "WebRTC"
        case webTransport = "WebTransport"
        /// A load the rule list blocked; WebKit's report does not say which kind (a ping, a beacon, a document, ...).
        case blockedLoad = "load"
        /// A request the observer saw go out; its kind as WebKit typed it is in `WriteRefusal.kind`.
        case request
    }

    /// True when `other` is the same refusal again: everything but the count.
    public func isRepeat(of other: WriteRefusal) -> Bool {
        var copy = other
        copy.count = count
        return copy == self
    }

    /// `scheme://host[:port]` of `url`, or nil when it has no host (about:, data:, blob: without one).
    public static func origin(of url: URL?) -> String? {
        guard let url, let scheme = url.scheme?.lowercased(), let host = url.host(percentEncoded: false), !host.isEmpty else {
            return nil
        }
        let shownHost = host.contains(":") ? "[\(host)]" : host
        return "\(scheme)://\(shownHost)" + (url.port.map { ":\($0)" } ?? "")
    }

    /// Whether `method` writes: anything but GET and HEAD. A missing method is a GET.
    public static func isWrite(_ method: String?) -> Bool {
        !["GET", "HEAD"].contains((method ?? "GET").uppercased())
    }
}

/// What a read-only session's agent calls are refused (`EngineError.readOnly`).
public enum ReadOnlyRefusal: String, Sendable, Equatable {
    /// The agent's own scripts (`evaluate`), in either world: the page wrapper does not reach an isolated world.
    case script = "the agent's scripts"
    /// A sign-in or one-time code from the password manager: both fill a form to submit it, which read-only refuses.
    case secretFill = "password manager fills"
    /// A fetch with a method that writes (any but GET and HEAD, ofs-5uz.9): it goes out on Offstage's own route, which none
    /// of the page's layers reaches.
    case writeFetch = "fetch requests that write (any method but GET and HEAD)"
}

/// A session's read-only state, as the engine has it.
public struct ReadOnlyState: Sendable, Equatable {
    public var since: Date
    public var layers: ReadOnlyLayers

    public init(since: Date, layers: ReadOnlyLayers) {
        self.since = since
        self.layers = layers
    }
}

/// The read-only switch at the engine (ofs-5uz.32), its own protocol so engines without it are unaffected.
public protocol SessionReadOnlyControl: BrowserEngine {
    /// Turns read-only on for the session: every layer the engine has goes on every tab and popup, those opened later
    /// included, and each loaded tab gets a new view or is loaded again. On already, it changes nothing.
    func turnOnReadOnly(in session: SessionID) async throws(EngineError) -> ReadOnlyChange

    /// Turns it off: the layers come off every tab, and pages loaded while it was on keep their missing APIs and the page
    /// wrapper until they load another page. Only the person's control calls this; no agent call reaches it.
    func turnOffReadOnly(in session: SessionID) async throws(EngineError)

    /// The session's read-only state, or nil while it is off.
    func readOnlyState(of session: SessionID) async throws(EngineError) -> ReadOnlyState?
}
