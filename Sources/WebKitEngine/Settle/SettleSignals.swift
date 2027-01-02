import Foundation
import OffstageEngine
import os
import SPIGuard
import WebKit

/// One tab's settle signals (ofs-vhe.14): the main frame's loading state (public KVO), the requests in flight (the
/// guarded resource-load observer, `ResourceLoadTracker`) and the DOM-quiet script's readings (`DOMQuietReader`), plus
/// the wait that composes them and the tab's polling memory (ofs-5uz.29). docs/architecture.md, "Settle signals", has the
/// design and the decided numbers (ofs-1t4.5).
@MainActor
final class SettleSignals {
    let requests = ResourceLoadTracker()
    private weak var webView: WKWebView?
    /// The tab's preferences, held for the timer-throttling lease (a popup may share its opener's).
    private var preferences: WKPreferences
    private var loadingObservation: NSKeyValueObservation?
    /// When the main frame last stopped loading (or the signals began).
    private(set) var loadingEndedAt: ContinuousClock.Instant = .now
    private(set) var isClosed = false
    let changes = ChangeSignal()
    /// The polling memory (ofs-5uz.29): a wait that remembers
    /// polling reached the cap only because the current document kept making short requests (`SettlePolling.pagePolls`).
    /// While it holds, such waits set the request count aside. It ends with the document: a main-frame commit (a
    /// navigation, a reload, back or forward, a page-cache restore), a process end and the hosting switch's new view each
    /// clear it. Each tab has its own.
    private(set) var documentPolls = false

    init(webView: WKWebView) {
        self.webView = webView
        preferences = webView.configuration.preferences
        requests.attach(to: webView)
        requests.onChange = { [weak self] in self?.changes.notify() }
        loadingObservation = observeLoading(of: webView)
    }

    private func observeLoading(of webView: WKWebView) -> NSKeyValueObservation {
        webView.observe(\.isLoading, options: [.new]) { [weak self] webView, _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                if !webView.isLoading {
                    self.loadingEndedAt = .now
                    self.requests.mainFrameStoppedLoading()
                }
                self.changes.notify()
            }
        }
    }

    /// The tab's web view was replaced by the hosting switch (ofs-3jg.3): the observers come off the old view and go on
    /// the new one before its first load, and the old page's open requests end with it. Never during a settle wait: the
    /// switch is refused while a call into the page runs.
    func rebind(to webView: WKWebView) {
        loadingObservation?.invalidate()
        if let old = self.webView { requests.detach(from: old) }
        requests.processEnded()
        self.webView = webView
        preferences = webView.configuration.preferences
        requests.attach(to: webView)
        loadingObservation = observeLoading(of: webView)
        loadingEndedAt = .now
        documentPolls = false
        changes.notify()
    }

    var isLoading: Bool { webView?.isLoading ?? false }

    /// The main frame committed a document, at `url` when known (the request log drops headers at a change of site).
    func mainFrameCommitted(url: URL? = nil) {
        let endsPolling = documentPolls
        documentPolls = false
        requests.mainFrameCommitted(url: url)
        // Normally still loading here; if not, the committed document's own load has already ended.
        if webView?.isLoading == false { requests.mainFrameStoppedLoading() }
        // A wait that set the request count aside for the old document takes it back now (`SettleWait.run`).
        if endsPolling { changes.notify() }
    }

    func processEnded() {
        let endsPolling = documentPolls
        documentPolls = false
        requests.processEnded()
        if endsPolling { changes.notify() }
    }

    /// A capped wait showed the current document polls (`SettleWait`, or a network-quiet wait, `NetworkQuietWait`): later
    /// waits that remember polling set the request count aside until the document ends.
    func noteDocumentPolls() { documentPolls = true }

    /// One DOM-quiet read of every frame (which also carries the page's own request count, ofs-78w), or nil as soon as the
    /// tab closes or the calling task is canceled, so neither waits out a read that can take up to its timeout (a page that
    /// stopped answering). The read itself runs on to its own end.
    func readDOM(from webView: WKWebView, within timeout: Duration) async -> DOMQuietReading? {
        let race = DOMReadRace()
        let signals = self
        return await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<DOMQuietReading?, Never>) in
                race.continuation = continuation
                guard !Task.isCancelled, !signals.isClosed else { return race.finish(nil) }
                Task { @MainActor in race.finish(await DOMQuietReader(webView: webView).read(within: timeout)) }
                race.closeWatch = Task { @MainActor in
                    while !signals.isClosed, !Task.isCancelled { await signals.changes.wait(until: .now + timeout + .seconds(1)) }
                    if signals.isClosed { race.finish(nil) }
                }
            }
        } onCancel: {
            Task { @MainActor in race.finish(nil) }
        }
    }

    /// The tab is closing: waits end with `.tabClosed`, the observers come off the web view, and the request log drops
    /// the headers it held (ofs-5uz.35).
    func close() {
        isClosed = true
        loadingObservation?.invalidate()
        loadingObservation = nil
        if let webView { requests.detach(from: webView) }
        requests.dropHeaders()
        changes.notify()
    }

    /// A wait for `request`. Run it with `SettleWait.run()`; `outcome(endingWith:)` describes it at any moment.
    func makeWait(_ request: SettleRequest) -> SettleWait {
        SettleWait(signals: self, request: request, webView: webView, preferences: preferences)
    }

    /// A network-quiet wait for `request` (ofs-78w). Run it with `NetworkQuietWait.run()`.
    func makeNetworkQuietWait(_ request: NetworkQuietRequest) -> NetworkQuietWait {
        NetworkQuietWait(signals: self, request: request, webView: webView, preferences: preferences)
    }

    /// Why `signal` cannot be observed on this tab, or nil when it can.
    func skipReason(for signal: SettleSignal) -> String? {
        switch signal {
        case .navigation: return webView == nil ? "the tab has no web view" : nil
        case .network: return requests.unavailableReason ?? (requests.isObserving ? nil : "the resource-load observer is not installed")
        case .dom: return webView == nil ? "the tab has no web view" : nil
        }
    }
}

/// One settle wait on a tab. See `BrowserEngine.waitForSettle(in:_:)` and docs/architecture.md, "Settle signals".
///
/// The loop is woken by the signals themselves (a request starting or ending, the main frame starting or stopping
/// its load, the tab closing) and by its own deadlines: the moment every signal could next be quiet, the cap, and the
/// DOM re-read gap. The DOM is read on demand: at the start, to confirm quiet once navigation and network are met and
/// the last reading says the DOM has been quiet long enough, and at least every `maximumReadGap`, which also keeps a
/// hidden page from being suspended while the wait runs.
@MainActor
final class SettleWait {
    /// The longest the wait goes without reading the DOM. A hidden page is suspended a few seconds after its last
    /// activity (the idle-transition spike: 3.9 to 4.7 s), and a suspended page cannot handle a response, so a read
    /// at least this often keeps it running. Kept at 1 s when ofs-1t4.5 fixed the window and cap:
    /// not part of that measurement, and open to change with the v1 history.
    static let maximumReadGap: Duration = .seconds(1)
    /// The least time a DOM read is given, even at the cap, so the cap can be overrun by up to this much. Kept at 1 s
    /// with `maximumReadGap` (ofs-1t4.5).
    static let minimumReadTime: Duration = .seconds(1)
    static let maximumOpenRequests = 20
    static let maximumNetworkChanges = 100

    private let signals: SettleSignals
    private let request: SettleRequest
    private weak var webView: WKWebView?
    private let preferences: WKPreferences
    private let start = ContinuousClock.now
    private let startedAt = Date()
    /// The signals the wait runs on: the requested ones it can observe, less the network signal while it is set aside.
    private var observed: Set<SettleSignal>
    private let skipped: [SettleSignal: String]
    /// `.setAside` while the wait runs without the network signal because the document was known to poll as it began
    /// (`init`); nil once that document has ended and the wait has the signal back.
    private var polling: SettlePolling?
    private var reading: DOMQuietReading?
    private var domReads = 0
    private var domReadFailures = 0
    private var timersUnthrottled = false
    private var holdsTimerLease = false

    fileprivate init(signals: SettleSignals, request: SettleRequest, webView: WKWebView?, preferences: WKPreferences) {
        self.signals = signals
        self.request = request
        self.webView = webView
        self.preferences = preferences
        var skipped: [SettleSignal: String] = [:]
        for signal in request.signals {
            if let reason = signals.skipReason(for: signal) { skipped[signal] = reason }
        }
        self.skipped = skipped
        var observed = request.signals.subtracting(skipped.keys)
        // A document known to poll settles on navigation and DOM quiet (ofs-5uz.29): only for a wait that would otherwise
        // run on all three, so the request count is what it sets aside, never the only signal left.
        if request.remembersPolling, signals.documentPolls, observed.isSuperset(of: [.navigation, .network, .dom]) {
            observed.remove(.network)
            polling = .setAside
        } else {
            polling = nil
        }
        self.observed = observed
        for (signal, reason) in skipped.sorted(by: { $0.key < $1.key }) {
            SettleLog.once("settle runs without the \(signal.rawValue) signal: \(reason)")
        }
    }

    private var deadline: ContinuousClock.Instant { start + request.cap }

    /// Gives the timer-throttling lease back, once. `run()` does it as it returns; the engine does it at once when a
    /// dialog ends the wait, because the canceled loop may still be finishing a DOM read.
    func endTimerLease() {
        guard holdsTimerLease else { return }
        holdsTimerLease = false
        TimerThrottlingLeases.release(preferences)
    }

    /// Waits until every observed signal is quiet, the cap passes, or the tab closes. Canceling the task (a dialog
    /// opened, through `WebKitSession.whileUnblocked`) ends it at once; the caller then reports the dialog.
    func run() async -> SettleOutcome {
        guard !observed.isEmpty else { return outcome(endingWith: .noSignals) }
        guard let webView else { return outcome(endingWith: .tabClosed) }
        if request.unthrottlesTimers {
            timersUnthrottled = TimerThrottlingLeases.acquire(preferences)
            holdsTimerLease = timersUnthrottled
        }
        defer { endTimerLease() }
        while true {
            if signals.isClosed { return outcome(endingWith: .tabClosed) }
            // Canceled: a dialog opened, and `whileUnblocked` has already answered with it; this result is dropped.
            if Task.isCancelled { return outcome(endingWith: .cap) }
            takeBackRequestCountIfDocumentEnded()
            var now = ContinuousClock.now
            var state = evaluate(at: now)
            var readNow = false
            if observed.contains(.dom) {
                let isStale = reading.map { now - $0.at >= Self.maximumReadGap } ?? true
                if isStale || (state.othersMet && state.domLooksQuiet) {
                    // At least `minimumReadTime`, so a snapshot (a zero cap) or a read just before the cap still gets an
                    // answer from a busy page; so the cap can be overrun by up to that much.
                    let remaining = max(.zero, now.duration(to: deadline))
                    guard let fresh = await readDOM(from: webView, within: min(max(remaining, Self.minimumReadTime), .seconds(3))) else {
                        return outcome(endingWith: signals.isClosed ? .tabClosed : .cap)
                    }
                    reading = fresh
                    domReads += 1
                    if fresh.failure != nil { domReadFailures += 1 }
                    readNow = true
                    if signals.isClosed { return outcome(endingWith: .tabClosed) }
                    if Task.isCancelled { return outcome(endingWith: .cap) }
                    takeBackRequestCountIfDocumentEnded()
                    now = .now
                    state = evaluate(at: now)
                }
            }
            // The DOM counts as quiet only on a fresh read that shows the window by itself: `evaluate` measures quiet up
            // to now, which decides when to read, but the time since the read's answer is not the page's word
            // (`DOMQuietReading.showsQuiet`, ofs-faf.37).
            let readShowsQuiet = readNow && reading?.showsQuiet(for: request.quietWindow,
                                                                  countingFrom: request.countsQuietBeforeStart ? nil : start) == true
            if state.othersMet && (!observed.contains(.dom) || (state.domLooksQuiet && readShowsQuiet)) {
                return outcome(endingWith: nil, at: now)
            }
            if now >= deadline { return capped(at: now) }
            // Quiet by this side's clock but not by the read: the main actor was held after the answer, or the read began
            // less than the window after the start and took the rest, and the page may have changed meanwhile. Read again
            // at once; if it has not changed, that read shows the window.
            if readNow && state.othersMet && state.domLooksQuiet { continue }
            var wake = min(state.nextCandidate ?? deadline, deadline)
            if observed.contains(.dom), let reading { wake = min(wake, reading.at + Self.maximumReadGap) }
            await signals.changes.wait(until: wake)
        }
    }

    /// The document the request count was set aside for has ended (a click that navigated, for one): the wait takes the
    /// network signal back, so the new document's data requests hold it, as the full rule says (ofs-5uz.29). Checked at
    /// each turn of the loop and after each DOM read, the wait's only suspension points; a commit wakes the loop.
    private func takeBackRequestCountIfDocumentEnded() {
        guard polling == .setAside, !signals.documentPolls else { return }
        observed.insert(.network)
        polling = nil
    }

    /// One DOM read, or nil as soon as the tab closes or the wait is canceled (`SettleSignals.readDOM`).
    private func readDOM(from webView: WKWebView, within timeout: Duration) async -> DOMQuietReading? {
        await signals.readDOM(from: webView, within: timeout)
    }

    // MARK: State

    private struct State {
        var othersMet = true
        var domLooksQuiet = false
        var metSince: [SettleSignal: ContinuousClock.Instant] = [:]
        /// The earliest moment every unmet signal could be met, when each has one (nil: wait for a change).
        var nextCandidate: ContinuousClock.Instant?
    }

    /// Quiet counts from here: the wait's start, unless `countsQuietBeforeStart`.
    private func counted(_ instant: ContinuousClock.Instant) -> ContinuousClock.Instant {
        request.countsQuietBeforeStart ? instant : max(instant, start)
    }

    private func evaluate(at now: ContinuousClock.Instant) -> State {
        var state = State()
        var candidates: [ContinuousClock.Instant] = []
        var waitsOnChange = false
        let window = request.quietWindow
        if observed.contains(.navigation) {
            if signals.isLoading {
                state.othersMet = false
                waitsOnChange = true
            } else {
                state.metSince[.navigation] = counted(signals.loadingEndedAt)
            }
        }
        if observed.contains(.network) {
            let tracker = signals.requests
            let counted = tracker.open.values.filter(\.counts)
            let limit = request.longRequestLimit
            let holding = counted.filter { record in limit.map { now - record.start < $0 } ?? true }
            // Requests past the record bound are counted by id only, with no start time: they always hold.
            let overflow = tracker.inFlight - counted.count
            if holding.isEmpty && overflow == 0 {
                var quietSince = tracker.lastCountedEnd
                if let limit { for record in counted { quietSince = max(quietSince, record.start + limit) } }
                quietSince = self.counted(quietSince)
                if now - quietSince >= window {
                    state.metSince[.network] = quietSince + window
                } else {
                    state.othersMet = false
                    candidates.append(quietSince + window)
                }
            } else {
                state.othersMet = false
                if let limit, overflow == 0, let latest = holding.map(\.start).max() {
                    candidates.append(latest + limit + window)
                } else {
                    waitsOnChange = true
                }
            }
        }
        if observed.contains(.dom) {
            if let lastChange = reading?.lastChange {
                let quietSince = counted(lastChange)
                if now - quietSince >= window {
                    state.domLooksQuiet = true
                    state.metSince[.dom] = quietSince + window
                } else {
                    candidates.append(quietSince + window)
                }
            }
        }
        if !waitsOnChange, !candidates.isEmpty { state.nextCandidate = candidates.max() }
        return state
    }

    // MARK: Outcome

    /// The outcome of a wait that ran to the cap. A wait that remembers polling and shows the page polls
    /// (`SettlePolling.pagePolls`) marks the document, there and then, and says so in the outcome. Only the cap itself
    /// marks: a wait canceled by a dialog, or ended by a read the close or the cancellation cut short, never does.
    private func capped(at instant: ContinuousClock.Instant) -> SettleOutcome {
        var outcome = outcome(endingWith: .cap, at: instant)
        if request.remembersPolling, SettlePolling.pagePolls(outcome) {
            signals.noteDocumentPolls()
            outcome.polling = .found
        }
        return outcome
    }

    /// The wait as of now, ending for `reason` (nil: settled).
    func outcome(endingWith reason: SettleOutcome.Reason?, at instant: ContinuousClock.Instant = .now) -> SettleOutcome {
        let state = evaluate(at: instant)
        // Met at the end: navigation not loading, the network quiet for the window, and the DOM quiet for the window as of
        // the last reading. A settled wait met every observed signal.
        let met = reason == nil ? observed : Set(state.metSince.keys)
        let tracker = signals.requests
        let network = observed.contains(.network)
        var changes: [NetworkCountChange] = []
        var dropped = 0
        if network {
            let initial = tracker.countChanges.last { $0.at <= start }?.count ?? 0
            changes.append(NetworkCountChange(offset: .zero, count: initial))
            for change in tracker.countChanges where change.at > start {
                if changes.count < Self.maximumNetworkChanges { changes.append(NetworkCountChange(offset: change.at - start, count: change.count)) } else { dropped += 1 }
            }
        }
        let limit = request.longRequestLimit
        let open = tracker.open.values.sorted { $0.start < $1.start }.prefix(Self.maximumOpenRequests).map { record in
            SettleOpenRequest(kind: record.kind.rawValue, method: record.method, age: instant - record.start,
                              excludedAs: record.isEventStream ? .eventStream : nil,
                              isLong: record.counts && limit.map { instant - record.start >= $0 } == true,
                              keptAcrossCommit: record.keptAcrossCommit)
        }
        var metAt: [SettleSignal: Duration] = [:]
        for signal in met { if let since = state.metSince[signal] { metAt[signal] = max(.zero, since - start) } }
        let sinceLastMutation: Duration? = observed.contains(.dom) ? reading.flatMap { reading in reading.lastChange.map { reading.at - $0 } } : nil
        return SettleOutcome(
            reason: reason, request: request, met: met, skipped: skipped, startedAt: startedAt, elapsed: instant - start,
            isLoading: signals.isLoading, inFlight: network ? tracker.inFlight : nil, openRequests: Array(open),
            sinceLastMutation: sinceLastMutation, framesRead: reading?.framesRead ?? 0, framesOmitted: reading?.framesOmitted ?? 0,
            domReads: domReads, domReadFailures: domReadFailures, lastDOMReadFailure: reading?.failure.map(Self.failureKind),
            metAt: metAt, networkChanges: changes, droppedNetworkChanges: dropped, timersUnthrottled: timersUnthrottled,
            polling: polling, requestChurn: network ? tracker.churn(since: start) : nil)
    }
}

extension SettleWait {
    fileprivate static func failureKind(_ error: EngineError) -> SettleOutcome.DOMReadFailure {
        if case .timedOut = error { return .timedOut }
        return .failed
    }
}

/// The first of a DOM read's answer, the tab closing and the wait's cancellation (`SettleWait.readDOM`).
@MainActor
private final class DOMReadRace {
    var continuation: CheckedContinuation<DOMQuietReading?, Never>?
    var closeWatch: Task<Void, Never>?

    func finish(_ reading: DOMQuietReading?) {
        guard let continuation else { return }
        self.continuation = nil
        closeWatch?.cancel()
        continuation.resume(returning: reading)
    }
}

/// Wakes waiters when a settle signal changes. `wait(until:)` returns at the change, at the deadline, or when the
/// task is canceled, whichever comes first.
@MainActor
final class ChangeSignal {
    private var waiters: [UUID: (continuation: CheckedContinuation<Void, Never>, timer: Task<Void, Never>)] = [:]

    func notify() {
        let all = waiters
        waiters.removeAll()
        for waiter in all.values {
            waiter.timer.cancel()
            waiter.continuation.resume()
        }
    }

    func wait(until deadline: ContinuousClock.Instant) async {
        guard deadline > .now, !Task.isCancelled else { return }
        let id = UUID()
        await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                let timer = Task { @MainActor [weak self] in
                    try? await Task.sleep(until: deadline, clock: .continuous)
                    self?.resume(id)
                }
                waiters[id] = (continuation, timer)
            }
        } onCancel: {
            Task { @MainActor [weak self] in self?.resume(id) }
        }
    }

    private func resume(_ id: UUID) {
        guard let waiter = waiters.removeValue(forKey: id) else { return }
        waiter.timer.cancel()
        waiter.continuation.resume()
    }
}

/// Turns hidden-page DOM timer throttling off while at least one settle wait runs on a page, and restores the
/// previous setting when the last one ends. Counted per preferences object, because a popup can share its opener's.
/// In a hidden view WebKit runs page timers about once a second (measured on macOS 27.3: a 100 ms interval ticked
/// at 1 s gaps while the page was read every 100 ms, and about 9 times a second with throttling off).
@MainActor
enum TimerThrottlingLeases {
    private static var leases: [ObjectIdentifier: (preferences: WKPreferences, count: Int, previous: Bool)] = [:]

    /// True when the page's timers are unthrottled for the lease (they may already have been); false when the
    /// setting cannot be read or changed (`hosting.hidden-page-throttling` unavailable).
    static func acquire(_ preferences: WKPreferences) -> Bool {
        let key = ObjectIdentifier(preferences)
        if var lease = leases[key] {
            lease.count += 1
            leases[key] = lease
            return true
        }
        guard let previous = SPIConfiguration.isHiddenPageTimerThrottlingEnabled(in: preferences) else { return false }
        if previous {
            do { try SPIConfiguration.setHiddenPageTimerThrottling(false, in: preferences) } catch { return false }
        }
        leases[key] = (preferences, 1, previous)
        return true
    }

    static func release(_ preferences: WKPreferences) {
        let key = ObjectIdentifier(preferences)
        guard var lease = leases[key] else { return }
        lease.count -= 1
        guard lease.count == 0 else {
            leases[key] = lease
            return
        }
        leases[key] = nil
        if lease.previous { try? SPIConfiguration.setHiddenPageTimerThrottling(true, in: preferences) }
    }

    /// Whether `acquire` would unthrottle the page's timers now: a lease is held, or the setting can be read. The
    /// actionability loop (ofs-vhe.13) sizes its stable checks by it.
    static func canUnthrottle(_ preferences: WKPreferences) -> Bool {
        leases[ObjectIdentifier(preferences)] != nil || SPIConfiguration.isHiddenPageTimerThrottlingEnabled(in: preferences) != nil
    }

    /// Leases held now, for tests.
    static var activeCount: Int { leases.values.reduce(0) { $0 + $1.count } }

    /// Leases held now on `preferences` (one tab's), for tests: suites run side by side, and the settle wait and the
    /// stable check (ofs-vhe.4) both lease, so a test checks only its own tab's.
    static func activeCount(for preferences: WKPreferences) -> Int { leases[ObjectIdentifier(preferences)]?.count ?? 0 }
}

/// The settle signals' log: each message once per process, so a missing signal is reported once, not on every
/// action. Tests capture it with `sink` and clear the record with `reset`.
@MainActor
enum SettleLog {
    private static var logged: Set<String> = []
    static var sink: @MainActor (String) -> Void = { message in
        Logger(subsystem: Bundle.main.bundleIdentifier ?? "WebKitEngine", category: "settle").notice("\(message, privacy: .public)")
    }

    static func once(_ message: String) {
        guard logged.insert(message).inserted else { return }
        sink(message)
    }

    static func reset() { logged.removeAll() }
}
