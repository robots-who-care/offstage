import Foundation
import RelayWire
import Synchronization

/// The app-wide side of idle tier 2 (ofs-3jg.8, ofs-3jg.11): the loaded-session cap (and the dev hook's value for it), the
/// restore times over the app's run, the cap's last choice, and the session records on disk. The registry keeps one.
public final class IdleUnloadBook: Sendable {
    /// At most this many restore times are kept for the percentiles; the oldest go first.
    static let keptRestoreTimes = 10_000

    private struct State {
        var capOverride: Int?
        var restoreTimes: [Double] = []
        var lastCapRelease: IdleUnloadStatus.CapRelease?
        var records: SessionRecordsFile?
        var restoredAtLaunch = 0
    }

    private let state = Mutex(State())

    public init() {}

    /// The loaded-session cap in force: the dev hook's, else `IdleTimeouts.loadedSessionCap`.
    public var cap: Int { state.withLock { $0.capOverride ?? IdleTimeouts.loadedSessionCap } }

    /// `standard`, or `dev` while the dev hook's cap is in force.
    var capSource: String { state.withLock { $0.capOverride == nil ? "standard" : "dev" } }

    /// The dev hook's cap (`offstage-mcp --dev-idle cap=<n>`); nil puts the product's back.
    func setCap(_ cap: Int?) {
        state.withLock { $0.capOverride = cap }
    }

    /// The session records kept on disk; nil when the app keeps none (tests, a report run).
    var records: SessionRecordsFile? { state.withLock { $0.records } }

    func useRecords(_ records: SessionRecordsFile) {
        state.withLock { $0.records = records }
    }

    /// Adds one restore's time and returns the times so far.
    @discardableResult
    func noteRestore(milliseconds: Double) -> IdleUnloadStatus.RestoreTimes {
        state.withLock { state in
            state.restoreTimes.append(milliseconds)
            if state.restoreTimes.count > Self.keptRestoreTimes { state.restoreTimes.removeFirst(state.restoreTimes.count - Self.keptRestoreTimes) }
            return Self.times(state.restoreTimes)!
        }
    }

    /// The restore times over the app's run; nil before the first restore.
    var restoreTimes: IdleUnloadStatus.RestoreTimes? { state.withLock { Self.times($0.restoreTimes) } }

    /// How many sessions this launch brought back from their records (ofs-3jg.19).
    var restoredAtLaunch: Int {
        get { state.withLock { $0.restoredAtLaunch } }
    }

    func noteRestoredAtLaunch(_ count: Int) {
        state.withLock { $0.restoredAtLaunch += count }
    }

    func noteCapRelease(_ release: IdleUnloadStatus.CapRelease) {
        state.withLock { $0.lastCapRelease = release }
    }

    var lastCapRelease: IdleUnloadStatus.CapRelease? { state.withLock { $0.lastCapRelease } }

    /// Count, p50, p95 and the last of `times`, by the nearest-rank percentile; nil when empty.
    static func times(_ times: [Double]) -> IdleUnloadStatus.RestoreTimes? {
        guard let last = times.last else { return nil }
        let sorted = times.sorted()
        return IdleUnloadStatus.RestoreTimes(count: times.count, p50Milliseconds: percentile(50, of: sorted),
                                             p95Milliseconds: percentile(95, of: sorted), lastMilliseconds: last)
    }

    /// The nearest-rank percentile of `sorted` (ascending, not empty): the smallest value at or above `percent` of them.
    static func percentile(_ percent: Double, of sorted: [Double]) -> Double {
        let rank = Int((percent / 100 * Double(sorted.count)).rounded(.up))
        return sorted[min(max(rank, 1), sorted.count) - 1]
    }
}
