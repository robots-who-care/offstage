import Foundation
import Synchronization

/// Which `ProcessInfo` activity the process holds, chosen by what the calls in flight are doing.
public enum ActivityKind: Sendable, Equatable {
    /// A call is working: App Nap off and the Mac kept awake.
    case active
    /// Every call in flight is blocked on the human (`request_human`): App Nap stays off so the
    /// hand-back is noticed promptly, but the Mac may go to idle sleep, so a wait of hours does
    /// not keep it awake.
    case waitingForHuman

    /// `.userInitiated` also holds PreventUserIdleSystemSleep, which `pmset -g assertions` shows;
    /// the waiting kind is the same activity without that assertion.
    public var options: ProcessInfo.ActivityOptions {
        switch self {
        case .active: .userInitiated
        case .waitingForHuman: .userInitiatedAllowingIdleSystemSleep
        }
    }

    /// True when this kind keeps the Mac from idle sleep.
    public var preventsIdleSystemSleep: Bool { options.contains(.idleSystemSleepDisabled) }
}

/// Keeps the process out of App Nap for exactly as long as a tool call is in flight, and the Mac
/// awake for as long as one is working.
///
/// The app is an accessory with no visible windows, which App Nap throttles hard: timers and IPC
/// slow down while an agent waits for a page. One `ProcessInfo` activity is held from the first
/// call that starts until the last one ends, however many run at once, and none otherwise. Its
/// kind follows the calls: `.active` while any call is working, `.waitingForHuman` while every
/// call is blocked on the human. While held, `pmset -g assertions` lists it under the app's name.
///
/// It also counts calls per Claude session, which the menubar shows.
final class ToolCallActivity: Sendable {
    /// Begins an activity of `kind` and returns the token that ends it. Injected so tests can count.
    typealias BeginKind = @Sendable (_ reason: String, _ kind: ActivityKind) -> any NSObjectProtocol
    typealias Begin = @Sendable (_ reason: String) -> any NSObjectProtocol
    typealias End = @Sendable (any NSObjectProtocol) -> Void

    /// What one call in flight is doing.
    enum Phase: Sendable, Equatable { case working, waitingForHuman }

    /// One session's calls in flight.
    struct SessionCalls: Sendable, Equatable {
        var working = 0
        var waitingForHuman = 0
        /// The calls among `waitingForHuman` that are handoffs (`request_human`): the person takes the page over, which is
        /// a wait of its own, not a question under the row (ofs-ml8.5).
        var waitingForHandoff = 0
        /// The calls among `waitingForHuman` that wait on the password manager's own approval (1Password's panel, sign_in
        /// and fill_totp), counted apart from a question or a handoff: the person answers in the password manager, and the
        /// wait posts a notification of its own (ofs-ml8.30).
        var waitingForPasswordManager = 0
    }

    /// A call's handle, passed to the body of `hold` so the call can say it is waiting for the human.
    struct Call: Sendable {
        fileprivate let activity: ToolCallActivity
        fileprivate let id: Int

        /// Runs `body`, the wait for the human, with the call marked as waiting: the Mac may
        /// idle-sleep meanwhile. The call is working again afterward, even when `body` throws.
        func waitingForHuman<Result>(_ body: () async throws -> Result) async rethrows -> Result {
            activity.setPhase(.waitingForHuman, ofCall: id)
            defer { activity.setPhase(.working, ofCall: id) }
            return try await body()
        }

        /// Marks the call as waiting for the human (true) or working again (false): the tool layer's `HumanWait.mark`, which a
        /// call waiting for the person's approval sets around its wait (ofs-ml8.8).
        func setWaitingForHuman(_ waiting: Bool) {
            activity.setPhase(waiting ? .waitingForHuman : .working, ofCall: id)
        }

        /// Marks the call's wait as one on the password manager's approval (ofs-ml8.30): `HumanWait.markPasswordManager`,
        /// set before the wait is marked and cleared after it ends.
        func setWaitingForPasswordManager(_ waiting: Bool) {
            activity.setPasswordManager(waiting, ofCall: id)
        }
    }

    private struct Entry {
        var session: String?
        var phase: Phase
        var isHandoff = false
        var isPasswordManager = false
    }

    private struct State {
        var nextID = 0
        var calls: [Int: Entry] = [:]
        var token: (kind: ActivityKind, object: any NSObjectProtocol)?
    }

    private let state = Mutex(State())
    /// Fired after every call start, end and phase change, with no lock held (ofs-ml8.1).
    let changes = ActivityChangeSignal()
    /// Fired as each call of a Claude session begins and ends, with no lock held: the idle clock (ofs-3jg.4).
    let sessionCalls = SessionCallSignal()
    private let begin: BeginKind
    private let end: End

    init(
        begin: @escaping BeginKind = { ProcessInfo.processInfo.beginActivity(options: $1.options, reason: $0) },
        end: @escaping End = { ProcessInfo.processInfo.endActivity($0) }
    ) {
        self.begin = begin
        self.end = end
    }

    /// For tests that count activities and do not care about their kind.
    convenience init(begin: @escaping Begin, end: @escaping End) {
        self.init(begin: { reason, _ in begin(reason) }, end: end)
    }

    /// Calls in flight right now, working or waiting for the human.
    var callsInFlight: Int { state.withLock { $0.calls.count } }

    /// The kind of activity held now; nil when no call is in flight.
    var heldKind: ActivityKind? { state.withLock { $0.token?.kind } }

    /// Calls in flight per Claude session. Calls with no session id are not listed.
    func callsBySession() -> [String: SessionCalls] {
        state.withLock { state in
            var result: [String: SessionCalls] = [:]
            for entry in state.calls.values {
                guard let session = entry.session else { continue }
                switch entry.phase {
                case .working: result[session, default: SessionCalls()].working += 1
                case .waitingForHuman:
                    result[session, default: SessionCalls()].waitingForHuman += 1
                    if entry.isHandoff { result[session, default: SessionCalls()].waitingForHandoff += 1 }
                    if entry.isPasswordManager { result[session, default: SessionCalls()].waitingForPasswordManager += 1 }
                }
            }
            return result
        }
    }

    /// Runs `body` with the activity held, ending it afterward even when `body` throws or is canceled.
    func hold<Result>(for reason: String, _ body: () async throws -> Result) async rethrows -> Result {
        try await hold(for: reason, session: nil) { _ in try await body() }
    }

    /// Like `hold(for:_:)`, for a call of `session`; `body` gets the call's handle. `handoff`: the call is a handoff
    /// (`request_human`), so its wait for the human is counted as one (`SessionCalls.waitingForHandoff`).
    func hold<Result>(
        for reason: String, session: String?, handoff: Bool = false, _ body: (Call) async throws -> Result
    ) async rethrows -> Result {
        let call = enter(reason: reason, session: session, handoff: handoff)
        changes.fire()
        if let session { sessionCalls.fire(session, began: true) }
        defer {
            leave(call)
            changes.fire()
            if let session { sessionCalls.fire(session, began: false) }
        }
        return try await body(call)
    }

    private func enter(reason: String, session: String?, handoff: Bool) -> Call {
        state.withLock { state in
            let id = state.nextID
            state.nextID += 1
            state.calls[id] = Entry(session: session, phase: .working, isHandoff: handoff)
            reconcileToken(in: &state, reason: reason)
            return Call(activity: self, id: id)
        }
    }

    fileprivate func setPhase(_ phase: Phase, ofCall id: Int) {
        let changed: Bool = state.withLock { state in
            guard state.calls[id] != nil else { return false }
            state.calls[id]?.phase = phase
            reconcileToken(in: &state, reason: "request_human wait")
            return true
        }
        if changed { changes.fire() }
    }

    fileprivate func setPasswordManager(_ waiting: Bool, ofCall id: Int) {
        let changed: Bool = state.withLock { state in
            guard state.calls[id] != nil, state.calls[id]?.isPasswordManager != waiting else { return false }
            state.calls[id]?.isPasswordManager = waiting
            return true
        }
        if changed { changes.fire() }
    }

    private func leave(_ call: Call) {
        state.withLock { state in
            state.calls[call.id] = nil
            reconcileToken(in: &state, reason: "tool call")
        }
    }

    /// Makes the held activity match the calls: the stronger kind wins, and none is held when no
    /// call is. A replacement begins before the old one ends, so there is never a gap.
    private func reconcileToken(in state: inout State, reason: String) {
        let wanted = Self.kind(for: state.calls.values.map(\.phase))
        guard state.token?.kind != wanted else { return }
        let old = state.token
        state.token = wanted.map { kind in (kind, begin("Offstage: \(reason)", kind)) }
        if let old { end(old.object) }
    }

    private static func kind(for phases: [Phase]) -> ActivityKind? {
        if phases.isEmpty { return nil }
        return phases.contains(.working) ? .active : .waitingForHuman
    }
}
