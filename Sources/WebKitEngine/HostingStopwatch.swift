import Foundation
import OffstageEngine

/// Adds up how long a session has spent hidden, live, and with no page open.
///
/// The session reports its current state after every change (`enter`); the stopwatch charges the
/// time since the previous report to the state that was in force. Reading (`times`) charges the
/// open interval without closing it.
struct HostingStopwatch {
    /// A session with no tab is unloaded; otherwise it is in its hosting mode.
    enum State: Equatable {
        case unloaded
        case hosted(HostingMode)
    }

    private var state = State.unloaded
    private var since: Date
    private var totals = HostingTimes()

    init(startedAt start: Date = Date()) {
        since = start
    }

    /// Records that the session is now in `newState`.
    mutating func enter(_ newState: State, at moment: Date = Date()) {
        guard newState != state else { return }
        charge(to: state, until: moment)
        state = newState
        since = moment
    }

    /// The totals so far, including the interval still open.
    func times(at moment: Date = Date()) -> HostingTimes {
        var copy = self
        copy.charge(to: state, until: moment)
        return copy.totals
    }

    private mutating func charge(to state: State, until moment: Date) {
        let elapsed = max(0, moment.timeIntervalSince(since))
        switch state {
        case .unloaded: totals.unloaded += elapsed
        case .hosted(.hidden): totals.hidden += elapsed
        case .hosted(.live): totals.live += elapsed
        }
        since = moment
    }
}
