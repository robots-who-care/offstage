import Foundation

// Network quiet (ofs-78w): a wait until a page's own data requests have finished. It completes the settle after an action
// (the action tools run it after a settle that settled, so an app's fetch that the settle did not hold for is waited for
// too), runs before the read tool reads, and is the wait tool's `loaded` condition. docs/architecture.md, "Network
// quiet", has the design.

/// What a network-quiet wait waits for, and for how long (`BrowserEngine.waitForNetworkQuiet(in:_:)`).
///
/// The page is quiet when its main frame is not loading, no data request (a fetch or an XMLHttpRequest) is open by either
/// count the engine keeps, WebKit's own count of the page's loads (the settle's network signal, where it is available) and
/// the page's own `fetch` and `XMLHttpRequest` calls, and `quietWindow` has passed since the page's last request activity
/// (any request WebKit counts ending, or a data request starting or ending). Quiet counts from that activity, not from the
/// wait's start, so a page already quiet answers at once. A request open longer than `longRequestLimit` stops holding the
/// wait (a long poll, a streaming response); event streams and WebSocket connections never hold it.
public struct NetworkQuietRequest: Sendable, Equatable {
    /// How long no request may have been open.
    public var quietWindow: Duration
    /// The longest the wait runs. At the cap it returns `.cap`, not quiet.
    public var cap: Duration
    /// A request open longer than this no longer holds the wait.
    public var longRequestLimit: Duration
    /// Use and feed the tab's polling memory (ofs-5uz.29), as the settle does: on a document known to poll the wait sets the
    /// request counts aside and answers at once (`NetworkQuietOutcome.polling` is `.setAside`), and a wait that reaches the
    /// cap only because the page kept making short requests marks the document (`.found`).
    public var remembersPolling: Bool

    public init(quietWindow: Duration = Self.defaultQuietWindow, cap: Duration = Self.defaultCap,
                longRequestLimit: Duration = Self.defaultLongRequestLimit, remembersPolling: Bool = true) {
        self.quietWindow = quietWindow
        self.cap = cap
        self.longRequestLimit = longRequestLimit
        self.remembersPolling = remembersPolling
    }

    /// 500 ms, the settle's window (`SettleRequest.decidedQuietWindow`).
    public static let defaultQuietWindow: Duration = SettleRequest.decidedQuietWindow
    /// 5 s: after a settle (which has taken at least its own window already) and before a read, a page whose data takes
    /// longer is read as it stands and the reply says so.
    public static let defaultCap: Duration = .seconds(5)
    /// 4 s: a data request that slow is still waited for; a long poll or a streaming response older than that is not.
    public static let defaultLongRequestLimit: Duration = .seconds(4)

    /// The defaults: 500 ms of quiet, capped at 5 s, requests older than 4 s left out, the polling memory used.
    public static let standard = NetworkQuietRequest()
}

/// What a network-quiet wait found.
public struct NetworkQuietOutcome: Sendable, Equatable {
    public enum End: Sendable, Equatable {
        /// Quiet: the main frame had loaded and no counted request was open for the window (or the counts were set aside).
        case quiet
        /// The cap passed with the main frame loading or a request open.
        case cap
        /// A confirm or prompt paused the page; the wait stopped at once.
        case heldDialog(PageDialog)
        /// The tab closed during the wait.
        case tabClosed
    }

    /// A count of requests the engine kept during the wait.
    public enum Source: String, Sendable, Hashable, CaseIterable, Comparable {
        /// WebKit's count of the page's loads (the settle's network signal): documents, scripts, images, fetch and XHR.
        case requestCount
        /// The page's own `fetch` and `XMLHttpRequest` calls, counted in the page as it makes them.
        case pageRequests

        public static func < (lhs: Source, rhs: Source) -> Bool {
            allCases.firstIndex(of: lhs)! < allCases.firstIndex(of: rhs)!
        }
    }

    /// Requests of one kind still open at the end that held the wait (long ones left out). No URL.
    public struct OpenKind: Sendable, Equatable {
        /// WebKit's kind for the load (`fetch`, `xhr`, `document`, `script`, ...), or `fetch` and `xhr` from the page's count.
        public var kind: String
        public var count: Int

        public init(kind: String, count: Int) {
            self.kind = kind
            self.count = count
        }
    }

    public var end: End
    public var isQuiet: Bool { end == .quiet }
    public var request: NetworkQuietRequest
    public var elapsed: Duration
    /// A data request or the main frame's load held the wait at some look, or a data request came and went during it: the
    /// wait waited for the page. False when the page was quiet at the first look, or when the wait only ran out the rest of
    /// a quiet window after other requests (a document, a script, an image) ended, which a reply does not mention.
    public var waited: Bool
    /// The main frame was loading when the wait ended.
    public var isLoading: Bool
    /// The counts the wait had. Empty: it could see neither, and ran on the main frame's load alone.
    public var observed: Set<Source>
    /// The requests still open at the end that held the wait, by kind, most first (empty when quiet).
    public var openRequests: [OpenKind]
    /// The requests still open at the end that did not hold it because they had been open longer than the long-request
    /// limit (a long poll, a streaming response, or a slow request), by kind, most first. Event streams are never listed.
    public var leftOut: [OpenKind]
    /// The polling memory's part (`SettlePolling`): `.setAside` when the document was known to poll and the counts were set
    /// aside, `.found` when this capped wait showed that it polls; nil otherwise.
    public var polling: SettlePolling?

    public init(end: End, request: NetworkQuietRequest, elapsed: Duration = .zero, waited: Bool = false, isLoading: Bool = false,
                observed: Set<Source> = [], openRequests: [OpenKind] = [], leftOut: [OpenKind] = [], polling: SettlePolling? = nil) {
        self.end = end
        self.request = request
        self.elapsed = elapsed
        self.waited = waited
        self.isLoading = isLoading
        self.observed = observed
        self.openRequests = openRequests
        self.leftOut = leftOut
        self.polling = polling
    }

    /// Requests still open at the end, all kinds together.
    public var openCount: Int { openRequests.reduce(0) { $0 + $1.count } }
}

extension BrowserEngine {
    /// An engine that cannot see its pages' requests has nothing to wait for: quiet at once, with no count observed.
    public func waitForNetworkQuiet(in tab: TabID, _ request: NetworkQuietRequest) async throws(EngineError) -> NetworkQuietOutcome {
        NetworkQuietOutcome(end: .quiet, request: request)
    }
}
