import Foundation
import os
import SPIGuard
import WebKit

/// When a persistent store's cookie changes are flushed (ofs-9q7): a trailing quiet period with a longest delay, and at
/// most one flush asked of WebKit at a time. Pure, so the timing is tested without WebKit; `CookieChangeFlush` does what
/// it says.
///
/// - A change is flushed once `quiet` has passed with no further change, or `maxLatency` after the first change no flush
///   has been asked for yet, whichever comes first. A burst therefore costs one flush, and a page that never stops
///   changing cookies costs one flush per `maxLatency`.
/// - A change that comes while a flush is out waits for that flush to end; it is then due at once if it has already
///   waited `maxLatency`. A flush that WebKit has not confirmed after `stall` counts as failed, and the next one may go.
struct CookieFlushPlan: Sendable, Equatable {
    struct Schedule: Sendable, Equatable {
        var quiet: Duration
        var maxLatency: Duration
        var stall: Duration

        static let standard = Schedule(quiet: CookieWriteWindow.changeFlushQuiet, maxLatency: CookieWriteWindow.changeFlushLatency,
                                       stall: CookieWriteWindow.changeFlushStall)
    }

    enum Step: Equatable {
        /// Nothing to flush.
        case idle
        /// Look again at this instant (or earlier, when a flush ends).
        case wake(at: ContinuousClock.Instant)
        /// Ask WebKit for a flush now; report its end with this number.
        case flush(Int)
    }

    let schedule: Schedule
    /// The first change no flush has been asked for since.
    private(set) var firstUnflushed: ContinuousClock.Instant?
    /// The newest change no flush has been asked for since.
    private(set) var lastChange: ContinuousClock.Instant?
    /// The flush asked of WebKit and not yet ended: its number and when it was asked.
    private(set) var inFlight: (number: Int, askedAt: ContinuousClock.Instant)?
    private var flushes = 0
    /// Flushes given up on after `stall`.
    private(set) var stalled = 0

    init(schedule: Schedule) {
        self.schedule = schedule
    }

    mutating func changed(at now: ContinuousClock.Instant) -> Step {
        if firstUnflushed == nil { firstUnflushed = now }
        lastChange = max(lastChange ?? now, now)
        return next(at: now)
    }

    /// What to do at `now`: also what a timer does when it wakes.
    mutating func next(at now: ContinuousClock.Instant) -> Step {
        guard let first = firstUnflushed, let last = lastChange else { return .idle }
        if let flight = inFlight {
            let givesUp = flight.askedAt + schedule.stall
            if now < givesUp { return .wake(at: givesUp) }
            inFlight = nil
            stalled += 1
        }
        let due = min(last + schedule.quiet, first + schedule.maxLatency)
        guard now >= due else { return .wake(at: due) }
        flushes += 1
        firstUnflushed = nil
        lastChange = nil
        inFlight = (flushes, now)
        return .flush(flushes)
    }

    /// The flush numbered `number` ended (confirmed or failed). An answer to a flush already given up on changes nothing.
    mutating func flushEnded(_ number: Int, at now: ContinuousClock.Instant) -> Step {
        if inFlight?.number == number { inFlight = nil }
        return next(at: now)
    }

    /// Drops the changes not yet flushed: a flush that covers them is being asked for elsewhere (the unload's, the quit's).
    mutating func cancelPending() {
        firstUnflushed = nil
        lastChange = nil
    }

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.schedule == rhs.schedule && lhs.firstUnflushed == rhs.firstUnflushed && lhs.lastChange == rhs.lastChange
            && lhs.inFlight?.number == rhs.inFlight?.number && lhs.inFlight?.askedAt == rhs.inFlight?.askedAt
            && lhs.flushes == rhs.flushes && lhs.stalled == rhs.stalled
    }
}

/// Writes a persistent store's cookies to disk shortly after each change (ofs-9q7), so that a SIGKILL of the network
/// process (loginwindow kills it before it quits Offstage at a logout or restart; a crash; jetsam) loses at most the
/// changes of the last moment instead of the last 2 s (`CookieWriteWindow`).
///
/// One per session on a persistent store, and only when the guarded flush (`persistence.cookie-flush`) is usable: without
/// it nothing is observed and nothing is added, and the quit's wait stays the fallback. It observes the store's cookie
/// changes (`WKHTTPCookieStoreObserver`, which WebKit fires for a `Set-Cookie` header and for `document.cookie` alike)
/// only while the session has a page open: from its first tab until its last closes, an unload, or the session goes.
/// Each change goes through `CookieFlushPlan`, and a due flush is `SPIConfiguration.startCookieFlush`. A confirmed flush
/// is recorded on the session (`noteCookieFlush`), as the unload's and the quit's are.
///
/// WebKit observes the store's changes in its network process, and a network process started after the old one ended
/// (a crash, jetsam, a SIGKILL) is not told to: measured on macOS 27.3, no callback came for any later change until the
/// observer was added again. So while it observes, the change flush watches the network process's exit (a kernel
/// process-exit source on the pid `SPIProcesses.networkingProcesses` lists, `process.info`), and after one it observes
/// again at the session's next page call (`resumeIfNetworkProcessEnded`). Adding the observer starts a network process
/// if none runs (`CookieChangeFlushTests.flushWithNoNetworkProcess`), so this is lazy on purpose: a network process
/// that jetsam ended under memory pressure is not started again for nothing, and neither is the one loginwindow kills
/// at a logout. Without `process.info` there is no watch, and after such an exit the store is observed again only once
/// the session's last page has closed and a tab opens; the last page's closing flush still writes what changed
/// meanwhile (`CookieChangeFlushTests.noExitWatchWithoutProcessInfo`).
///
/// Nothing runs while nothing changes: no timer exists until a change, and none outlives its flush.
@MainActor
final class CookieChangeFlush: NSObject, WKHTTPCookieStoreObserver {
    /// What the flush did, for tests and the measurement.
    struct Stats: Sendable, Equatable {
        /// Changes seen: the store's change callbacks and changes made without a page (an import, a closing tab).
        var changes = 0
        /// Flushes asked of WebKit.
        var flushes = 0
        /// Flushes WebKit confirmed.
        var confirmed = 0
        /// Flushes the wrapper refused (the feature went away), that were given up on after the stall timeout, or whose
        /// network process ended before they were answered.
        var failed = 0
        /// Time from asking to WebKit's confirmation, summed over the confirmed flushes, and the longest.
        var flushTime: Duration = .zero
        var longestFlush: Duration = .zero
    }

    /// One step, when `recordsEvents` is on (tests and the measurement).
    struct Event: Sendable, Equatable {
        enum Kind: Sendable, Equatable { case change, asked, confirmed, failed }
        let kind: Kind
        let at: ContinuousClock.Instant
    }

    private let dataStore: WKWebsiteDataStore
    private let isUsable: @MainActor () -> Bool
    private let features: SPIFeatures
    private let flushConfirmed: @MainActor (ContinuousClock.Instant) -> Void
    private var plan: CookieFlushPlan
    /// The cookie store this observes, while it does.
    private var observed: WKHTTPCookieStore?
    private var timer: Task<Void, Never>?
    private var timerDeadline: ContinuousClock.Instant?
    private(set) var stats = Stats()
    var recordsEvents = false
    private(set) var events: [Event] = []
    /// The network processes' exit sources while the store is observed, and whether one of them exited since.
    private var exitWatches: [pid_t: DispatchSourceProcess] = [:]
    private(set) var networkProcessEnded = false
    /// How many network process exits it saw, so a flush's answer can tell whether its network process ended meanwhile.
    private var exitsSeen = 0
    /// How many times the store was observed again after its network process ended.
    private(set) var reobservations = 0
    /// The pids of the network processes WebKit runs for this app, or nil when it cannot list them (`process.info`
    /// unavailable: then there is no exit watch). Tests replace it to see that fallback while they still find the process
    /// to kill through `SPIProcesses` themselves.
    var listNetworkProcesses: @MainActor () -> [pid_t]? = { try? SPIProcesses.networkingProcesses().map(\.pid) }

    /// `flushConfirmed` gets the instant a confirmed flush was asked for: the changes before it are on disk.
    /// `features` is the session's SPI view (`WebKitSession.spiFeatures`), which the flush call reads.
    init(dataStore: WKWebsiteDataStore, schedule: CookieFlushPlan.Schedule, features: SPIFeatures = .processWide,
         isUsable: @escaping @MainActor () -> Bool, flushConfirmed: @escaping @MainActor (ContinuousClock.Instant) -> Void) {
        self.dataStore = dataStore
        self.features = features
        self.isUsable = isUsable
        self.flushConfirmed = flushConfirmed
        plan = CookieFlushPlan(schedule: schedule)
    }

    isolated deinit {
        timer?.cancel()
        observed?.remove(self)
        for watch in exitWatches.values { watch.cancel() }
    }

    var isObserving: Bool { observed != nil }

    /// Whether a flush is due or out.
    var hasWork: Bool { timer != nil || plan.inFlight != nil }

    /// Starts observing the store, if the flush is usable and it does not already. The session's first tab calls it.
    func startObserving() {
        guard observed == nil, isUsable() else { return }
        let store = dataStore.httpCookieStore
        store.add(self)
        observed = store
        watchNetworkProcess()
    }

    /// Observes the store again if its network process ended since it was last observed: the session calls it before
    /// each page call, which needs a network process anyway. Also takes up the exit watch if it could not be set yet.
    func resumeIfNetworkProcessEnded() {
        guard let store = observed else { return }
        if networkProcessEnded {
            networkProcessEnded = false
            reobservations += 1
            store.remove(self)
            store.add(self)
        }
        watchNetworkProcess()
    }

    /// Stops observing. With `flushingLast`, the moment counts as a change, so a cookie the closing page set just before
    /// (whose callback may still be on its way) is flushed too. The session's last tab closing calls it.
    func stopObserving(flushingLast: Bool) {
        guard let store = observed else { return }
        store.remove(self)
        observed = nil
        stopWatchingNetworkProcess()
        networkProcessEnded = false
        if flushingLast { changed() }
    }

    /// A change made without a page: an import.
    func changed() {
        guard isUsable() else { return }
        stats.changes += 1
        record(.change)
        perform(plan.changed(at: .now))
    }

    /// Drops the changes not yet flushed, because the caller is about to flush the store itself (the unload, the quit).
    /// A flush already out is left to finish.
    func cancelPending() {
        plan.cancelPending()
        if plan.inFlight == nil { stopTimer() }
    }

    /// WebKit calls it on the main thread, for every change to the store's jar: a `Set-Cookie` header, `document.cookie`,
    /// a cookie set through the API (measured in `CookieChangeFlushTests`).
    func cookiesDidChange(in cookieStore: WKHTTPCookieStore) {
        guard observed != nil else { return }
        changed()
        watchNetworkProcess()
    }

    // MARK: The network process's exit

    /// Watches every network process WebKit lists (one, in practice: every store of the process shares it), unless it
    /// already does or there is none yet (the one adding the observer started may not be listed for a few milliseconds;
    /// the next change or page call looks again). Without `process.info` there is nothing to watch.
    private func watchNetworkProcess() {
        guard observed != nil, exitWatches.isEmpty, !networkProcessEnded,
              let pids = listNetworkProcesses()?.filter({ $0 > 0 && $0 != getpid() }), !pids.isEmpty
        else { return }
        for pid in Set(pids) {
            let source = DispatchSource.makeProcessSource(identifier: pid, eventMask: .exit, queue: .main)
            source.setEventHandler { [weak self] in
                MainActor.assumeIsolated { self?.networkProcessDidExit() }
            }
            source.resume()
            exitWatches[pid] = source
        }
        // A process that ended before its source was set up never fires it.
        if exitWatches.keys.contains(where: Self.hasEnded) { networkProcessDidExit() }
    }

    /// Whether the process has ended or is on its way out: gone, a zombie, or inside `exit` (public libproc).
    nonisolated static func hasEnded(_ pid: pid_t) -> Bool {
        var info = proc_bsdinfo()
        let size = Int32(MemoryLayout<proc_bsdinfo>.size)
        guard proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size) == size else { return true }
        return info.pbi_status == UInt32(SZOMB) || info.pbi_flags & UInt32(PROC_FLAG_INEXIT) != 0
    }

    /// The changes not yet flushed were in the ended process's memory only, so they are gone, and a flush now has nothing
    /// of theirs to write: with no network process running WebKit answers a flush at once, as if written, and starts none
    /// (`CookieChangeFlushTests.flushWithNoNetworkProcess`). They are dropped, so no flush is counted as writing them. A
    /// flush already out is counted as failed when its answer comes (`flushDidEnd`).
    private func networkProcessDidExit() {
        stopWatchingNetworkProcess()
        exitsSeen += 1
        if observed != nil { networkProcessEnded = true }
        cancelPending()
    }

    private func stopWatchingNetworkProcess() {
        for watch in exitWatches.values { watch.cancel() }
        exitWatches.removeAll()
    }

    private func perform(_ step: CookieFlushPlan.Step) {
        switch step {
        case .idle:
            stopTimer()
        case .wake(let deadline):
            wake(at: deadline)
        case .flush(let number):
            stopTimer()
            flush(number)
        }
    }

    private func flush(_ number: Int) {
        let askedAt = plan.inFlight?.askedAt ?? .now
        let exitsBefore = exitsSeen
        let askedOf = Array(exitWatches.keys)
        guard isUsable() else {
            stats.failed += 1
            record(.failed)
            perform(plan.flushEnded(number, at: .now))
            return
        }
        stats.flushes += 1
        record(.asked)
        do {
            try SPIConfiguration.startCookieFlush(of: dataStore, features: features) { [weak self] in
                let ended: @MainActor @Sendable () -> Void = {
                    self?.flushDidEnd(number, askedAt: askedAt, exitsBefore: exitsBefore, askedOf: askedOf)
                }
                // WebKit answers on the main thread; anything else goes through the run loop, as the quit's flush does.
                if Thread.isMainThread { MainActor.assumeIsolated(ended) } else { MainRunLoopWait.perform(ended) }
            }
        } catch {
            stats.failed += 1
            record(.failed)
            Self.log.notice("cookie change flush refused: \(String(describing: error), privacy: .public)")
            perform(plan.flushEnded(number, at: .now))
        }
    }

    /// WebKit also answers a flush when its network process ends before writing: measured 0.1-0.2 ms after a SIGKILL, so
    /// before the exit source fires. A flush whose network process (`askedOf`, the processes watched when it was asked)
    /// has ended, or is ending, is therefore counted as failed, and the exit taken as seen.
    private func flushDidEnd(_ number: Int, askedAt: ContinuousClock.Instant, exitsBefore: Int, askedOf: [pid_t]) {
        let now = ContinuousClock.now
        if plan.inFlight?.number == number, exitsSeen > exitsBefore || askedOf.contains(where: Self.hasEnded) {
            stats.failed += 1
            record(.failed)
            Self.log.notice("cookie change flush answered as its network process ended: not counted as written")
            if exitsSeen == exitsBefore, !exitWatches.isEmpty { networkProcessDidExit() }
        } else if plan.inFlight?.number == number {
            let took = now - askedAt
            stats.confirmed += 1
            stats.flushTime += took
            stats.longestFlush = max(stats.longestFlush, took)
            record(.confirmed)
            flushConfirmed(askedAt)
        }
        perform(plan.flushEnded(number, at: now))
    }

    /// One timer at most. A later deadline than the timer's is left to the timer, which looks again when it wakes; an
    /// earlier one (a flush ended with changes waiting) replaces it.
    private func wake(at deadline: ContinuousClock.Instant) {
        if timer != nil, let current = timerDeadline, current <= deadline { return }
        timer?.cancel()
        timerDeadline = deadline
        timer = Task { @MainActor [weak self] in
            try? await Task.sleep(until: deadline, tolerance: .milliseconds(2), clock: .continuous)
            guard !Task.isCancelled, let self else { return }
            self.timer = nil
            self.timerDeadline = nil
            self.timerFired()
        }
    }

    private func timerFired() {
        let before = plan.stalled
        let step = plan.next(at: .now)
        if plan.stalled > before {
            stats.failed += plan.stalled - before
            record(.failed)
            Self.log.notice("cookie change flush not confirmed within \(String(describing: self.plan.schedule.stall), privacy: .public): asking again")
        }
        perform(step)
    }

    private func stopTimer() {
        timer?.cancel()
        timer = nil
        timerDeadline = nil
    }

    private func record(_ kind: Event.Kind) {
        guard recordsEvents else { return }
        events.append(Event(kind: kind, at: .now))
    }

    private static let log = Logger(subsystem: Bundle.main.bundleIdentifier ?? "WebKitEngine", category: "cookies")
}
