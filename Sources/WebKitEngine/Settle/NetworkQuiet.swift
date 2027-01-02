import Foundation
import OffstageEngine
import SPIGuard
import WebKit

/// One network-quiet wait on a tab (ofs-78w; `BrowserEngine.waitForNetworkQuiet(in:_:)`, docs/architecture.md, "Network
/// quiet"): until the main frame is not loading, no fetch or XMLHttpRequest younger than the long-request limit is open by
/// WebKit's count of the page's loads (`ResourceLoadTracker`, when the observer is there, its `fetch` and `xhr` records) or
/// by the page's own count (`PageRequestsScript`, carried by every DOM-quiet read), and the quiet window has passed since the
/// page's last request activity; or until the cap. Only data requests hold the wait. The end of any request WebKit counts
/// (a document, a script, an image) before the wait began is activity too, so a wait right after a load gives the page the
/// quiet window to send the data requests its scripts start then; during the wait only data requests count.
///
/// Quiet counts from the last start or end, never from the wait's start, so a page that is already quiet answers after one
/// read. The page's count is read at least every `readGap` while the wait runs (a read is one agent-world call per frame,
/// as the settle's DOM reads), which also keeps a hidden page from being suspended; WebKit's count wakes the wait itself.
/// Timers run unthrottled while it runs, as in a settle. A read that cannot read the main frame leaves the page's count out
/// of that turn rather than holding the wait, so a page that cannot be read costs no time.
@MainActor
final class NetworkQuietWait {
    /// The longest the wait goes without reading the page's count.
    static let readGap: Duration = .milliseconds(200)
    /// The least time a read is given, even at the cap.
    static let minimumReadTime: Duration = .milliseconds(250)
    /// The most time a read is given.
    static let maximumReadTime: Duration = .seconds(1)
    /// The kinds of WebKit's records that hold the wait: the page's data requests.
    static let dataKinds: Set<ResourceLoadKind> = [.fetch, .xmlHTTPRequest]

    private let signals: SettleSignals
    private let request: NetworkQuietRequest
    private weak var webView: WKWebView?
    private let preferences: WKPreferences
    private let start = ContinuousClock.now
    private let countsRequests: Bool
    private var page: PageRequestsReading?
    private var pageHeard = false
    private var waited = false
    private var holdsTimerLease = false
    /// When any request WebKit counts last ended before the wait began: the page's load activity, after which it gets the
    /// quiet window to start its data requests. Requests other than data requests that end during the wait do not extend
    /// it, so a page that keeps loading images or pixels is not held for them.
    private let loadActivity: ContinuousClock.Instant?

    init(signals: SettleSignals, request: NetworkQuietRequest, webView: WKWebView?, preferences: WKPreferences) {
        self.signals = signals
        self.request = request
        self.webView = webView
        self.preferences = preferences
        countsRequests = signals.skipReason(for: .network) == nil
        // Without WebKit's count there is no load activity to read: the wait's own start stands for it, so the page still
        // gets the quiet window after a load to start its fetches.
        loadActivity = countsRequests ? signals.requests.lastCountedEnd : start
    }

    private var deadline: ContinuousClock.Instant { start + request.cap }

    /// Gives the timer-throttling lease back, once: `run()` does it as it returns; the engine does it at once when a dialog
    /// ends the wait.
    func endTimerLease() {
        guard holdsTimerLease else { return }
        holdsTimerLease = false
        TimerThrottlingLeases.release(preferences)
    }

    func run() async -> NetworkQuietOutcome {
        if request.remembersPolling, signals.documentPolls { return outcome(.quiet, polling: .setAside) }
        guard let webView, !signals.isClosed else { return outcome(.tabClosed) }
        holdsTimerLease = TimerThrottlingLeases.acquire(preferences)
        defer { endTimerLease() }
        while true {
            if signals.isClosed { return outcome(.tabClosed) }
            // Canceled: a dialog opened, and `whileUnblocked` has already answered with it; this result is dropped.
            if Task.isCancelled { return outcome(.cap) }
            let remaining = max(.zero, ContinuousClock.now.duration(to: deadline))
            let within = min(max(remaining, Self.minimumReadTime), Self.maximumReadTime)
            guard let reading = await signals.readDOM(from: webView, within: within) else {
                return outcome(signals.isClosed ? .tabClosed : .cap)
            }
            page = reading.failure == nil ? reading.requests : nil
            if page != nil { pageHeard = true }
            let now = ContinuousClock.now
            let state = evaluate(at: now)
            // Waited for the page: held by a data request or the load, or a data request came and went during the wait.
            // Only running out the rest of a quiet window after other requests is not said.
            if state.holding || state.sawData { waited = true }
            if state.quiet { return outcome(.quiet, at: now) }
            if now >= deadline { return capped(at: now) }
            var wake = min(state.candidate ?? deadline, deadline)
            wake = min(wake, now + Self.readGap)
            await signals.changes.wait(until: wake)
        }
    }

    // MARK: State

    private struct State {
        var quiet = false
        /// The earliest moment the page could be quiet, when nothing open holds it.
        var candidate: ContinuousClock.Instant?
        /// Open requests that held the wait, by kind, from each count, and those left out as long.
        var requestCount: [String: Int] = [:]
        var pageRequests: [String: Int] = [:]
        var longRequestCount: [String: Int] = [:]
        var longPageRequests: [String: Int] = [:]
        var isLoading = false
        /// Something held the wait at this look: a data request or the main frame's load.
        var holding = false
        /// The page's own count saw a data request start or end since the wait began.
        var sawData = false
    }

    private func evaluate(at now: ContinuousClock.Instant) -> State {
        var state = State()
        let limit = request.longRequestLimit
        var holding = false
        var quietSince: ContinuousClock.Instant?
        func note(_ instant: ContinuousClock.Instant) { quietSince = max(quietSince ?? instant, instant) }
        if signals.isLoading {
            holding = true
            state.isLoading = true
        }
        if countsRequests {
            let tracker = signals.requests
            let counted = tracker.open.values.filter(\.counts)
            for record in counted where Self.dataKinds.contains(record.kind) {
                if now - record.start < limit {
                    holding = true
                    state.requestCount[record.kind.rawValue, default: 0] += 1
                } else {
                    state.longRequestCount[record.kind.rawValue, default: 0] += 1
                    note(record.start + limit)
                }
            }
            // Requests past the record bound are counted by id only, with no kind or start time: they always hold.
            let overflow = tracker.inFlight - counted.count
            if overflow > 0 {
                holding = true
                state.requestCount["other", default: 0] += overflow
            }
            // The page's load activity before the wait, then data requests' ends during it.
            if let ended = tracker.finished.last(where: { Self.dataKinds.contains($0.kind) })?.end, ended >= start {
                note(ended)
                state.sawData = true
            }
        }
        if let loadActivity { note(loadActivity) }
        if let page {
            for entry in page.open {
                if now - entry.start < limit {
                    holding = true
                    state.pageRequests[entry.kind, default: 0] += 1
                } else {
                    state.longPageRequests[entry.kind, default: 0] += 1
                    note(entry.start + limit)
                }
            }
            // Requests a frame did not list are younger than the ones it listed: they hold.
            let unlisted = page.openCount - page.open.count
            if unlisted > 0 {
                holding = true
                state.pageRequests["fetch", default: 0] += unlisted
            }
            if let last = page.lastActivity {
                note(last)
                if last >= start { state.sawData = true }
            }
        }
        state.holding = holding
        guard !holding else { return state }
        // No request seen at all: nothing to be quiet after.
        let since = quietSince ?? start - request.quietWindow
        if now - since >= request.quietWindow {
            state.quiet = true
        } else {
            state.candidate = since + request.quietWindow
        }
        return state
    }

    // MARK: Outcome

    private var observed: Set<NetworkQuietOutcome.Source> {
        var sources: Set<NetworkQuietOutcome.Source> = []
        if countsRequests { sources.insert(.requestCount) }
        if pageHeard { sources.insert(.pageRequests) }
        return sources
    }

    /// The outcome at the cap. A wait that remembers polling and saw the page keep making short requests marks the
    /// document, as a settle at its cap does (`SettlePolling`): at least `minimumFinishedRequests` finished during the wait,
    /// none of them, nor any request open at the end, as long as `longestPoll`, and the main frame not loading.
    private func capped(at instant: ContinuousClock.Instant) -> NetworkQuietOutcome {
        var finished = 0
        var longest: Duration = .zero
        if countsRequests {
            let churn = signals.requests.churn(since: start)
            finished = churn.finished
            longest = churn.longest
        }
        if let page {
            let during = page.finished.filter { $0.ended >= start }
            finished = max(finished, during.count)
            for entry in during { longest = max(longest, entry.length) }
            for entry in page.open { longest = max(longest, instant - entry.start) }
            if page.openCount > page.open.count { longest = max(longest, instant - start) }
        }
        let polls = request.remembersPolling && !signals.isLoading && finished >= SettlePolling.minimumFinishedRequests
            && longest < SettlePolling.longestPoll
        if polls { signals.noteDocumentPolls() }
        return outcome(.cap, at: instant, polling: polls ? .found : nil)
    }

    /// The wait as of `instant`, ending with `end`.
    func outcome(_ end: NetworkQuietOutcome.End, at instant: ContinuousClock.Instant = .now, polling: SettlePolling? = nil) -> NetworkQuietOutcome {
        guard polling != .setAside else {
            return NetworkQuietOutcome(end: end, request: request, elapsed: instant - start, isLoading: signals.isLoading, polling: polling)
        }
        let state = evaluate(at: instant)
        return NetworkQuietOutcome(end: end, request: request, elapsed: instant - start, waited: waited, isLoading: signals.isLoading,
                                   observed: observed, openRequests: end == .quiet ? [] : Self.merged(state.requestCount, state.pageRequests),
                                   leftOut: Self.merged(state.longRequestCount, state.longPageRequests), polling: polling)
    }

    /// The two counts' kinds as one list, most first. The same fetch or XMLHttpRequest is usually in both counts, so each
    /// kind is listed once, at the larger count.
    private static func merged(_ first: [String: Int], _ second: [String: Int]) -> [NetworkQuietOutcome.OpenKind] {
        var kinds = first
        for (kind, count) in second { kinds[kind] = max(kinds[kind] ?? 0, count) }
        return kinds.map { NetworkQuietOutcome.OpenKind(kind: $0.key, count: $0.value) }
            .sorted { $0.count != $1.count ? $0.count > $1.count : $0.kind < $1.kind }
    }
}
