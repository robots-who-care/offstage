import Foundation

// The settle signals (ofs-vhe.14) and the wait built on them. The wait takes its signals, quiet window and cap as
// parameters; the defaults are the measured ones (ofs-1t4.5), which every action tool sends after its action
// (MCPTools' `SettleAfterAction`, ofs-vhe.15; docs/architecture.md, "Settle signals" and "Settle after action"). A tab
// remembers a document that polls and settles it without the request count (`SettlePolling.swift`, ofs-5uz.29).

/// One thing a settle wait can wait on.
public enum SettleSignal: String, Sendable, Hashable, CaseIterable, Codable, Comparable {
    /// The main frame is not loading (`WKWebView.isLoading` false: the load event has run).
    case navigation
    /// No counted request has been in flight for the quiet window. Event streams never count, and
    /// WebSocket connections are never seen; see `SettleOpenRequest.Exclusion`.
    case network
    /// No frame's DOM has changed for the quiet window.
    case dom

    public static func < (lhs: SettleSignal, rhs: SettleSignal) -> Bool {
        allCases.firstIndex(of: lhs)! < allCases.firstIndex(of: rhs)!
    }
}

/// What a settle wait waits for, and for how long. `decided` holds the defaults: the composition, quiet window and
/// cap chosen from spike 3's measurement (ofs-1t4.5, after ofs-1t4.4).
public struct SettleRequest: Sendable, Equatable {
    /// The signals to wait on. A requested signal the engine cannot observe is skipped, with its reason in
    /// `SettleOutcome.skipped`, and the wait runs on the others.
    public var signals: Set<SettleSignal>
    /// How long the network and the DOM must each stay quiet. Navigation has no window: it is met while
    /// the main frame is not loading.
    public var quietWindow: Duration
    /// The longest the wait runs. At the cap it returns `.cap`, not settled.
    public var cap: Duration
    /// When set, a counted request open longer than this stops holding the wait back (it is reported as
    /// `isLong`). Nil (the default): an open request always counts, so a long poll, or a request the page
    /// aborted (WebKit reports no end for those), runs the wait to the cap. Kept as a provisional default when
    /// ofs-1t4.5 was decided (no capped wait in spike 3 was held by one long request); revisit if the v1 history
    /// shows waits capped by long polls or event streams.
    public var longRequestLimit: Duration?
    /// Turn off hidden-page DOM timer throttling while the wait runs, and restore it after. In a hidden
    /// view WebKit runs page timers about once a second, so without this a page that changes its DOM every
    /// 100 ms looks quiet between ticks (docs/architecture.md, "Settle signals"). Default: on.
    public var unthrottlesTimers: Bool
    /// False (the default): quiet counts from the later of the wait's start and the last activity, so
    /// the shortest settle is one quiet window. True: activity before the start counts too, so a page
    /// already quiet settles at once; with a zero cap this is a snapshot of the signals (the probe's
    /// fixed-sleep comparison).
    public var countsQuietBeforeStart: Bool
    /// Use and feed the tab's polling memory (ofs-5uz.29). A
    /// wait for all three signals that reaches the cap only because the page kept making short requests
    /// (`SettlePolling.pagePolls`) marks the tab's document as polling, and says so in `SettleOutcome.polling`. While the
    /// mark holds, such a wait sets the network signal aside and runs on navigation and DOM quiet, still capped. The mark
    /// ends with the document: a main-frame commit (a navigation, a reload, back or forward) clears it. Default: on. The
    /// probe's measurements turn it off, so each of their waits is the full rule.
    public var remembersPolling: Bool

    public init(signals: Set<SettleSignal> = Set(SettleSignal.allCases), quietWindow: Duration = Self.decidedQuietWindow,
                cap: Duration = Self.decidedCap, longRequestLimit: Duration? = nil, unthrottlesTimers: Bool = true,
                countsQuietBeforeStart: Bool = false, remembersPolling: Bool = true) {
        self.signals = signals
        self.quietWindow = quietWindow
        self.cap = cap
        self.longRequestLimit = longRequestLimit
        self.unthrottlesTimers = unthrottlesTimers
        self.countsQuietBeforeStart = countsQuietBeforeStart
        self.remembersPolling = remembersPolling
    }

    /// Decided (ofs-1t4.5): 500 ms of quiet. Longer windows (1 s, 2 s) were rejected
    /// because every action would wait at least that long; the cost is that content a page timer adds later than the
    /// window, with no request or DOM change before it, is not waited for (docs/architecture.md, "Settle signals").
    public static let decidedQuietWindow: Duration = .milliseconds(500)
    /// Decided (ofs-1t4.5): 10 s. The slowest real wait that settled in spike 3 took about 8 s; a 5 s cap would have
    /// called it not settled, and 15 s would cost every polling page 15 s.
    public static let decidedCap: Duration = .seconds(10)
    /// The decided request (ofs-1t4.5): navigation finished, no counted request in flight
    /// and the DOM quiet, all together for 500 ms, capped at 10 s, with no long-request limit and hidden-page timers
    /// unthrottled while it runs. An engine that cannot count requests skips the network signal and names why in
    /// `SettleOutcome.skipped`, so the wait runs on the page's load and DOM quiet: the decided fallback. On a document
    /// known to poll, the wait runs on navigation and DOM quiet too (`remembersPolling`, ofs-5uz.29).
    public static let decided = SettleRequest()

    /// The signals as of now, without waiting: quiet counted from before the call, zero cap, the polling memory left alone.
    public static func snapshot(signals: Set<SettleSignal> = Set(SettleSignal.allCases),
                                quietWindow: Duration = Self.decidedQuietWindow) -> SettleRequest {
        SettleRequest(signals: signals, quietWindow: quietWindow, cap: .zero, unthrottlesTimers: false, countsQuietBeforeStart: true,
                      remembersPolling: false)
    }
}

/// A request open when the wait ended. No URL: settle results go to logs.
public struct SettleOpenRequest: Sendable, Equatable {
    /// Why an open request does not hold the wait back.
    public enum Exclusion: String, Sendable, Equatable {
        /// An `EventSource` (the request asked for `text/event-stream`): it stays open for as long as the
        /// page wants, so it never counts. WebSocket connections are not reported at all.
        case eventStream
    }

    /// WebKit's kind for the load (`document`, `xhr`, `fetch`, `script`, `image`, `beacon`, `other`, ...).
    public var kind: String
    public var method: String
    /// How long it had been open when the wait ended.
    public var age: Duration
    /// Nil when it counts toward the in-flight number.
    public var excludedAs: Exclusion?
    /// Open longer than `SettleRequest.longRequestLimit`, so it no longer held the wait back.
    public var isLong: Bool
    /// Open when the main frame last committed a document, and kept open through the commit because the committed
    /// document sent it: the document's own load, or a load it sent before the commit reached the app
    /// (docs/architecture.md, "Settle signals").
    public var keptAcrossCommit: Bool

    public init(kind: String, method: String, age: Duration, excludedAs: Exclusion? = nil, isLong: Bool = false,
                keptAcrossCommit: Bool = false) {
        self.kind = kind
        self.method = method
        self.age = age
        self.excludedAs = excludedAs
        self.isLong = isLong
        self.keptAcrossCommit = keptAcrossCommit
    }
}

/// One change of the in-flight count during a wait: `count` counted requests open from `offset` (after the
/// wait's start) on. The first entry, at offset zero, is the count when the wait began.
public struct NetworkCountChange: Sendable, Equatable {
    public var offset: Duration
    public var count: Int

    public init(offset: Duration, count: Int) {
        self.offset = offset
        self.count = count
    }
}

/// What a settle wait found (`BrowserEngine.waitForSettle(in:_:)`).
public struct SettleOutcome: Sendable, Equatable {
    /// Why the wait ended without settling.
    public enum Reason: Sendable, Equatable {
        /// The cap passed with a signal still busy (`unmet` says which).
        case cap
        /// A confirm or prompt pauses the page (its own, or one sharing its process). The wait returns at
        /// once, as every call that needs the page does (docs/architecture.md, "Page policies").
        case heldDialog(PageDialog)
        /// The tab closed during the wait.
        case tabClosed
        /// No requested signal can be observed, so there is nothing to wait on.
        case noSignals
    }

    /// Why a DOM read could not read the main frame.
    public enum DOMReadFailure: String, Sendable, Equatable {
        /// The frame did not answer in time: a page busy in a long script, or suspended.
        case timedOut
        /// The read failed or answered something unexpected: the frame was navigating, for one.
        case failed
    }

    /// Nil when the page settled.
    public var reason: Reason?
    public var isSettled: Bool { reason == nil }
    public var request: SettleRequest
    /// Requested signals met when the wait ended.
    public var met: Set<SettleSignal>
    /// Requested signals the engine could not observe, with the reason. The wait ran without them.
    public var skipped: [SettleSignal: String]
    /// Requested, observed and not met when the wait ended. The network signal set aside on a polling page is not
    /// among them (`polling` is `.setAside`).
    public var unmet: Set<SettleSignal> {
        let unmet = request.signals.subtracting(met).subtracting(skipped.keys)
        return polling == .setAside ? unmet.subtracting([.network]) : unmet
    }
    /// The polling memory's part in the wait (ofs-5uz.29): `.found` when this capped wait showed the page polls and the
    /// tab now remembers it, `.setAside` when the tab already knew and the wait ran without the network signal; nil
    /// otherwise.
    public var polling: SettlePolling?
    /// When the wait began (wall clock), so a log can line its offsets up with a server's.
    public var startedAt: Date
    public var elapsed: Duration
    /// Whether the main frame was loading when the wait ended.
    public var isLoading: Bool
    /// Counted requests in flight when the wait ended (long ones included); nil when the network signal was
    /// not requested, was skipped or was set aside.
    public var inFlight: Int?
    /// How requests came and went during the wait on the current document (`SettlePolling.pagePolls` reads it); nil when
    /// the network signal was not observed.
    public var requestChurn: RequestChurn?
    /// Every request open when the wait ended, counted or not, oldest first (at most 20).
    public var openRequests: [SettleOpenRequest]
    /// How long since the last DOM change in any frame read, at the last read; nil when the DOM signal was
    /// not requested, was skipped or could not be read.
    public var sinceLastMutation: Duration?
    /// Frames the last DOM read reached, and frames it left out (past the frame bounds or not answering).
    public var framesRead: Int
    public var framesOmitted: Int
    /// DOM reads the wait made.
    public var domReads: Int
    /// DOM reads that could not read the main frame. Such a read says nothing about quiet, so the DOM signal
    /// stays unmet until a read succeeds.
    public var domReadFailures: Int
    /// Why the last DOM read failed; nil when it succeeded or none was made. With `unmet` holding `dom`, it
    /// tells a page that could not be read from one that kept changing.
    public var lastDOMReadFailure: DOMReadFailure?
    /// For each signal met at the end, how long after the wait's start it became met (zero when it already
    /// was). For measurements: what a composition without the other signals would have waited.
    public var metAt: [SettleSignal: Duration]
    /// In-flight count changes during the wait (at most 100; later ones are counted in
    /// `droppedNetworkChanges`).
    public var networkChanges: [NetworkCountChange]
    public var droppedNetworkChanges: Int
    /// Whether hidden-page timer throttling was off for the wait (`SettleRequest.unthrottlesTimers`, when
    /// the engine can change it).
    public var timersUnthrottled: Bool
    /// The rendering a hidden page waited on when the wait reached its cap, when the engine could not make the tab live for
    /// it (`RenderingWait.stayedHiddenBecause`, ofs-57v.15); nil otherwise, always for a wait that settled (ofs-24d), and
    /// always when going live on demand is off.
    public var renderingWait: RenderingWait?
    /// The network-quiet wait that followed a settle that settled (ofs-78w, MCPTools' `SettleAfterAction`): how long the
    /// page's data requests took to finish after it, or that they had not finished at its cap. Nil when none ran (the
    /// engine's own settle never sets it).
    public var dataRequests: NetworkQuietOutcome?

    public init(reason: Reason?, request: SettleRequest, met: Set<SettleSignal> = [], skipped: [SettleSignal: String] = [:],
                startedAt: Date = Date(), elapsed: Duration = .zero, isLoading: Bool = false, inFlight: Int? = nil,
                openRequests: [SettleOpenRequest] = [], sinceLastMutation: Duration? = nil, framesRead: Int = 0,
                framesOmitted: Int = 0, domReads: Int = 0, domReadFailures: Int = 0, lastDOMReadFailure: DOMReadFailure? = nil,
                metAt: [SettleSignal: Duration] = [:], networkChanges: [NetworkCountChange] = [], droppedNetworkChanges: Int = 0,
                timersUnthrottled: Bool = false, polling: SettlePolling? = nil, requestChurn: RequestChurn? = nil,
                renderingWait: RenderingWait? = nil, dataRequests: NetworkQuietOutcome? = nil) {
        self.reason = reason
        self.request = request
        self.met = met
        self.skipped = skipped
        self.startedAt = startedAt
        self.elapsed = elapsed
        self.isLoading = isLoading
        self.inFlight = inFlight
        self.openRequests = openRequests
        self.sinceLastMutation = sinceLastMutation
        self.framesRead = framesRead
        self.framesOmitted = framesOmitted
        self.domReads = domReads
        self.domReadFailures = domReadFailures
        self.lastDOMReadFailure = lastDOMReadFailure
        self.metAt = metAt
        self.networkChanges = networkChanges
        self.droppedNetworkChanges = droppedNetworkChanges
        self.timersUnthrottled = timersUnthrottled
        self.polling = polling
        self.requestChurn = requestChurn
        self.renderingWait = renderingWait
        self.dataRequests = dataRequests
    }
}

extension BrowserEngine {
    /// An engine that cannot observe its pages has no signal to wait on.
    public func waitForSettle(in tab: TabID, _ request: SettleRequest) async throws(EngineError) -> SettleOutcome {
        let reason = "this engine cannot observe its pages"
        return SettleOutcome(reason: .noSignals, request: request,
                             skipped: Dictionary(uniqueKeysWithValues: request.signals.map { ($0, reason) }))
    }
}
