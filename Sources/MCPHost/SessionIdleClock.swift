import Dispatch
import Foundation
import MCPTools
import OffstageEngine
import RelayWire
import Synchronization

/// What one tier 1 did for a session (ofs-3jg.5): when it ran, how long the session had been idle, and each page's hosting
/// switch report, or why the switch did not run.
public struct IdleTierOnePass: Sendable, Equatable {
    public var at: Date
    public var idleFor: Duration
    public var reports: [HostingSwitchReport]
    /// Why the switch did not run, in Offstage's words; nil when it ran (or there was nothing to switch).
    public var problem: String?

    public init(at: Date, idleFor: Duration, reports: [HostingSwitchReport], problem: String? = nil) {
        self.at = at
        self.idleFor = idleFor
        self.reports = reports
        self.problem = problem
    }
}

/// Arms the idle clock's one wake: the earliest time any session reaches its next tier.
public protocol IdleWakeScheduling: Sendable {
    /// Arms the wake for `date`, replacing the one armed before; nil disarms it. `wake` runs later on a queue of the
    /// scheduler's own, never inside this call.
    func arm(at date: Date?, _ wake: @escaping @Sendable () -> Void)
}

/// The app's wake: one wall-clock dispatch timer for every session, made at the first arm and rescheduled after, armed for
/// the earliest tier due, so the clock costs nothing between tiers (no polling) and a Mac that slept through a tier's time
/// reaches it as it wakes.
public final class DispatchIdleWake: IdleWakeScheduling {
    /// How late the wake may come, so the system can coalesce it with other work: tiers are a minute to hours apart.
    static let leeway: DispatchTimeInterval = .milliseconds(500)

    private struct State {
        var source: DispatchSourceTimer?
        var wake: (@Sendable () -> Void)?
    }

    private let state = Mutex(State())
    private let queue = DispatchQueue(label: "offstage.idle-clock", qos: .utility)

    public init() {}

    deinit { state.withLock { $0.source?.cancel() } }

    public func arm(at date: Date?, _ wake: @escaping @Sendable () -> Void) {
        state.withLock { state in
            state.wake = date == nil ? nil : wake
            if state.source == nil {
                guard date != nil else { return }
                let source = DispatchSource.makeTimerSource(queue: queue)
                source.setEventHandler { [weak self] in
                    let wake = self?.state.withLock { $0.wake }
                    wake?()
                }
                source.activate()
                state.source = source
            }
            state.source?.schedule(wallDeadline: date.map(Self.wallTime) ?? .distantFuture, leeway: Self.leeway)
        }
    }

    static func wallTime(_ date: Date) -> DispatchWallTime {
        let seconds = max(0, date.timeIntervalSince1970)
        let whole = seconds.rounded(.down)
        return DispatchWallTime(timespec: timespec(tv_sec: Int(whole), tv_nsec: Int((seconds - whole) * 1_000_000_000)))
    }
}

/// Each Claude session's idle clock (ofs-3jg.4; docs/architecture.md, "Idle timer and tier 1"): how long the session has had
/// nothing happen, and the idle tiers it reaches on schedule.
///
/// - **An idle period** begins at the end of the session's last tool call, or of the person's last interaction with it: a
///   reveal that ends (they closed its window), a handoff that ends (its `request_human` call ends), an answer to its
///   question. The dev hook's setting starts one too.
/// - **Paused.** The clock does not run while a call of the session is in flight (`callBegan`, `callEnded`, from the host's
///   call counting), while the person has the session open in its window (`SessionReveals`), while a handoff is open for it
///   (whose `request_human` call is in flight, and which a tier also checks before it runs), or while a question of the
///   session waits for the person (`questionsChanged`). When the last of them ends, a new idle period begins.
/// - **Tiers** come at the period's start plus each tier's delay (`IdleTimeouts`, one place; the dev hook may set a session's
///   own), each once per idle period, in order; a session's tier actions run one at a time, and each runs only while the
///   period that reached it still runs (`TierHandler`'s `stillIdle`): a call that begins just after the wake, or while an
///   earlier tier's action runs, skips it. The registry acts on them
///   (`SessionRegistry.startIdleClock`): tier 1 returns the session's live pages to hidden hosting (ofs-3jg.5), tier 2
///   releases its views and records its tabs for a restore (ofs-3jg.8); tier 3 is a named hook that only logs until its task
///   (ofs-3jg.10).
/// - **One wake** for every session (`IdleWakeScheduling`), armed for the earliest tier due, and only once `start` ran: the
///   app's own launch starts it, so a report run arms nothing.
/// - A session that ends is forgotten (`forget`), which cancels its clock; a session the registry no longer knows is dropped
///   at the next wake.
public final class SessionIdleClock: Sendable {
    /// What the registry does when a session reaches `tier` after `idleFor`: tier 1's pass, nil for the other tiers and for a
    /// tier it skipped. `stillIdle` says whether the idle period that reached the tier still runs (nothing holds the clock and
    /// no new period began); the clock asks it before it calls the handler, and the action asks it again just before it
    /// changes anything, since a call can begin while the action makes its way to the engine.
    public typealias TierHandler = @Sendable (_ claudeSessionID: String, _ tier: IdleTier, _ idleFor: Duration,
                                              _ stillIdle: @escaping @Sendable () -> Bool) async -> IdleTierOnePass?

    private struct Entry {
        /// When the current idle period began; nil while the clock does not run.
        var idleSince: Date?
        /// Whether an idle period ever began: a call ended, a reveal or a question ended, or the dev hook set timeouts.
        var started = false
        var calls = 0
        var revealed = false
        var question = false
        /// The tiers reached in the current idle period, and when.
        var reached: [IdleTier: Date] = [:]
        /// The dev hook's timeouts for this session; nil uses the clock's.
        var override: IdleTimeouts?
        var lastTierOne: IdleTierOnePass?
        /// The session's last tier actions, which the next ones wait for.
        var tail: Task<Void, Never>?

        var isHeld: Bool { calls > 0 || revealed || question }
    }

    private struct State {
        var entries: [String: Entry] = [:]
        var handler: TierHandler?
        var isKnown: (@Sendable (String) -> Bool)?
        var isStarted = false
        var armed: Date?
        var questionSessions: Set<String> = []
    }

    /// How early a wake may come and still count as on time: the timer's deadline is rounded from the due date.
    static let earlyWake: TimeInterval = 0.01

    /// The timeouts every session uses unless the dev hook set its own.
    public let timeouts: IdleTimeouts
    /// One line per tier action, in words that name no Claude session: the registry's hooks log through it too.
    public let log: @Sendable (String) -> Void
    private let state = Mutex(State())
    private let now: @Sendable () -> Date
    private let wake: any IdleWakeScheduling
    private let handoffOpen: @Sendable (String) -> Bool

    /// - Parameters:
    ///   - timeouts: The tiers' delays (`IdleTimeouts.standard` in the product).
    ///   - reveals: The person's reveals: a reveal holds the session's clock, and its end begins a new idle period. Nil leaves
    ///     reveals out (tests of the other pauses).
    ///   - handoffOpen: Whether a `request_human` handoff is open for the session (`HumanHandoffs.pending(in:)`).
    ///   - now: The wall-clock time.
    ///   - wake: The one wake; `DispatchIdleWake` in the app, a hand-fired one in tests.
    ///   - log: One line per tier action, naming no Claude session.
    public init(timeouts: IdleTimeouts = .standard, reveals: SessionReveals? = nil,
                handoffOpen: @escaping @Sendable (String) -> Bool = { _ in false },
                now: @escaping @Sendable () -> Date = { Date() }, wake: any IdleWakeScheduling = DispatchIdleWake(),
                log: @escaping @Sendable (String) -> Void = { _ in }) {
        self.timeouts = timeouts
        self.handoffOpen = handoffOpen
        self.now = now
        self.wake = wake
        self.log = log
        reveals?.addObserver { [weak self] change in
            switch change {
            case .revealed(let session, _): self?.update(session) { $0.revealed = true }
            case .handedBack(let session, _): self?.update(session) { entry in
                entry.revealed = false
                entry.started = true
            }
            case .refused: break
            }
        }
    }

    // MARK: Starting

    /// Starts the wake: from now on the clock arms it for the earliest tier due and calls `handler` for each tier reached.
    /// `isKnown` says whether a Claude session still exists; edges for one that does not are dropped.
    public func start(isKnown: @escaping @Sendable (String) -> Bool, handler: @escaping TierHandler) {
        state.withLock { state in
            state.handler = handler
            state.isKnown = isKnown
            state.isStarted = true
            state.armed = nil
            rearm(&state)
        }
    }

    /// Stops the wake; the clock keeps following the sessions but calls no handler until `start` runs again.
    public func stop() {
        state.withLock { state in
            state.isStarted = false
            state.armed = nil
            wake.arm(at: nil) {}
        }
    }

    // MARK: What holds and restarts the clock

    /// A call of the session began: the clock stops until the last call in flight ends.
    public func callBegan(_ claudeSessionID: String) {
        update(claudeSessionID) { $0.calls += 1 }
    }

    /// A call of the session ended: with no other call in flight and nothing else holding the clock, a new idle period begins.
    public func callEnded(_ claudeSessionID: String) {
        update(claudeSessionID) { entry in
            entry.calls = max(0, entry.calls - 1)
            entry.started = true
        }
    }

    /// After any change to the questions waiting for the person: `waiting` reads the sessions that have one now
    /// (`PersonApprovals.pending()`; read under the clock's lock, so changes that race apply in order, and it must not call
    /// back into the clock). A question holds its session's clock, and its end (the person's answer, or its time running
    /// out) begins a new idle period.
    public func questionsChanged(waitingIn waiting: () -> Set<String>) {
        state.withLock { state in
            let sessions = waiting()
            let began = sessions.subtracting(state.questionSessions), ended = state.questionSessions.subtracting(sessions)
            state.questionSessions = sessions
            for session in began { apply(session, in: &state) { $0.question = true } }
            for session in ended {
                apply(session, in: &state) { entry in
                    entry.question = false
                    entry.started = true
                }
            }
        }
    }

    /// The dev hook (`offstage-mcp --dev-idle`): the session's own timeouts, or nil for the clock's. A new idle period begins
    /// now unless something holds the clock.
    public func setTimeouts(_ timeouts: IdleTimeouts?, for claudeSessionID: String) {
        update(claudeSessionID, restart: true) { entry in
            entry.override = timeouts
            entry.started = true
        }
    }

    /// The session ended: its clock stops and is forgotten.
    public func forget(_ claudeSessionID: String) {
        state.withLock { state in
            state.entries[claudeSessionID] = nil
            state.questionSessions.remove(claudeSessionID)
            rearm(&state)
        }
    }

    /// Changes one session's entry and, when nothing holds its clock any more (or `restart`), begins a new idle period.
    private func update(_ claudeSessionID: String, restart: Bool = false, _ change: (inout Entry) -> Void) {
        state.withLock { state in apply(claudeSessionID, restart: restart, in: &state, change) }
    }

    /// `update` under the lock.
    private func apply(_ claudeSessionID: String, restart: Bool = false, in state: inout State, _ change: (inout Entry) -> Void) {
        if let isKnown = state.isKnown, !isKnown(claudeSessionID) {
            state.entries[claudeSessionID] = nil
            rearm(&state)
            return
        }
        var entry = state.entries[claudeSessionID] ?? Entry()
        let wasHeld = entry.isHeld
        change(&entry)
        if entry.isHeld {
            entry.idleSince = nil
        } else if entry.started, wasHeld || restart || entry.idleSince == nil {
            entry.idleSince = now()
            entry.reached = [:]
        }
        state.entries[claudeSessionID] = entry
        rearm(&state)
    }

    // MARK: Tiers

    /// The session's next tier and when it comes; nil while its clock does not run or after its last tier.
    private func nextDue(_ entry: Entry) -> (tier: IdleTier, at: Date)? {
        guard let since = entry.idleSince, !entry.isHeld,
              let tier = IdleTier.allCases.first(where: { entry.reached[$0] == nil }) else { return nil }
        let timeouts = entry.override ?? self.timeouts
        return (tier, since.addingTimeInterval(IdleTimeouts.seconds(timeouts.delay(of: tier))))
    }

    /// Arms the wake for the earliest tier due, when that changed, or always after a wake (`force`): the timer fires once, so
    /// a wake that came early must be armed again for the same time. Under the lock: the wake never calls back inside `arm`.
    private func rearm(_ state: inout State, force: Bool = false) {
        guard state.isStarted else { return }
        let next = state.entries.values.compactMap { nextDue($0)?.at }.min()
        guard force || next != state.armed else { return }
        state.armed = next
        wake.arm(at: next) { [weak self] in self?.reachDueTiers() }
    }

    /// The wake: every session whose next tier is due reaches it (and any later tier due as well, in order), once; the wake
    /// is armed again for what comes next.
    func reachDueTiers() {
        let sessions = state.withLock { Array($0.entries.keys) }
        let handoffs = Set(sessions.filter(handoffOpen))
        let at = now()
        let (firing, handler): ([Firing], TierHandler?) = state.withLock { state in
            var firing: [Firing] = []
            for session in sessions {
                guard var entry = state.entries[session] else { continue }
                if let isKnown = state.isKnown, !isKnown(session) {
                    state.entries[session] = nil
                    continue
                }
                guard let since = entry.idleSince, !entry.isHeld else { continue }
                if handoffs.contains(session) {
                    // A handoff holds the clock. Its call holds it too and begins a new idle period as it ends, so this only
                    // guards a handoff without one: the period starts again from now.
                    entry.idleSince = at
                    entry.reached = [:]
                    state.entries[session] = entry
                    continue
                }
                var tiers: [IdleTier] = []
                while let due = nextDue(entry), due.at.timeIntervalSince(at) <= Self.earlyWake {
                    entry.reached[due.tier] = at
                    tiers.append(due.tier)
                }
                guard !tiers.isEmpty else { continue }
                if state.handler != nil {
                    let idleFor = Duration.milliseconds(Int64((at.timeIntervalSince(since) * 1000).rounded()))
                    firing.append(Firing(session: session, tiers: tiers, since: since, idleFor: idleFor))
                }
                state.entries[session] = entry
            }
            rearm(&state, force: true)
            return (firing, state.handler)
        }
        guard let handler else { return }
        for fired in firing { run(fired, handler: handler) }
    }

    /// The tiers one wake reached for a session, in the idle period that began at `since`.
    private struct Firing {
        var session: String
        var tiers: [IdleTier]
        var since: Date
        var idleFor: Duration
    }

    /// Runs the session's tier actions in order, after the ones already running for it. Each runs only while the idle period
    /// that reached it still runs (`isStillIdle`): a call may begin between the wake and the action, or while an earlier
    /// action runs (a restore can take many seconds), and it then starts a new period, whose tiers come again. The handler
    /// gets the same check for the last moment before it changes anything.
    private func run(_ fired: Firing, handler: @escaping TierHandler) {
        let (session, since, idleFor) = (fired.session, fired.since, fired.idleFor)
        state.withLock { state in
            guard var entry = state.entries[session] else { return }
            let previous = entry.tail
            entry.tail = Task { [weak self] in
                await previous?.value
                for (index, tier) in fired.tiers.enumerated() {
                    guard self?.isStillIdle(session, since: since) == true else {
                        let skipped = fired.tiers[index...].map { String($0.rawValue) }
                        self?.log("idle: \(skipped.count == 1 ? "tier" : "tiers") \(skipped.joined(separator: ", ")) skipped: the "
                            + "session stopped being idle (a call began or the person acted) before the tier's action ran")
                        return
                    }
                    let stillIdle: @Sendable () -> Bool = { [weak self] in self?.isStillIdle(session, since: since) == true }
                    guard let pass = await handler(session, tier, idleFor, stillIdle) else { continue }
                    self?.state.withLock { $0.entries[session]?.lastTierOne = pass }
                }
            }
            state.entries[session] = entry
        }
    }

    /// Whether the idle period that began at `since` still runs for the session: the clock still follows it, nothing holds it
    /// (a call, a reveal, a question, an open handoff) and no new period began. The handoff is read before the clock's lock,
    /// as at the wake.
    private func isStillIdle(_ claudeSessionID: String, since: Date) -> Bool {
        guard !handoffOpen(claudeSessionID) else { return false }
        return state.withLock { state in
            guard let entry = state.entries[claudeSessionID] else { return false }
            return !entry.isHeld && entry.idleSince == since
        }
    }

    /// When the session's current idle period began, while it is idle: nothing holds its clock (a call, a reveal, a question,
    /// an open handoff). Nil while something holds it, before its first idle period, and for a session the clock does not
    /// follow. The loaded-session cap picks the least recently used idle session by it (ofs-3jg.8).
    public func idleSince(of claudeSessionID: String) -> Date? {
        guard !handoffOpen(claudeSessionID) else { return nil }
        return state.withLock { state in
            guard let entry = state.entries[claudeSessionID], !entry.isHeld else { return nil }
            return entry.idleSince
        }
    }

    /// A check that the idle period that began at `since` still runs for the session, as a tier action's `stillIdle`: for an
    /// action the clock did not start (the loaded-session cap's tier 2).
    public func stillIdleCheck(for claudeSessionID: String, since: Date) -> @Sendable () -> Bool {
        { [weak self] in self?.isStillIdle(claudeSessionID, since: since) == true }
    }

    /// Waits until every tier action started so far has finished: for tests.
    func tierActionsFinished() async {
        let tails = state.withLock { $0.entries.values.compactMap(\.tail) }
        for tail in tails { await tail.value }
    }

    // MARK: Status

    /// The session's idle state for `status --json`.
    public func status(of claudeSessionID: String) -> SessionIdleStatus {
        let handoff = handoffOpen(claudeSessionID)
        return state.withLock { state in
            let entry = state.entries[claudeSessionID] ?? Entry()
            let timeouts = entry.override ?? self.timeouts
            var pauses: [SessionIdleStatus.Pause] = []
            if entry.calls > 0 { pauses.append(.call) }
            if entry.revealed { pauses.append(.revealed) }
            if handoff { pauses.append(.handoff) }
            if entry.question { pauses.append(.question) }
            let due = pauses.isEmpty ? nextDue(entry) : nil
            let clock: SessionIdleStatus.State = if !pauses.isEmpty {
                .paused
            } else if entry.idleSince == nil {
                .notStarted
            } else {
                due == nil ? .done : .running
            }
            let reached = entry.reached.sorted { $0.key < $1.key }.map { SessionIdleStatus.Reached(tier: $0.key.rawValue, at: $0.value) }
            return SessionIdleStatus(
                state: clock, idleSince: pauses.isEmpty ? entry.idleSince : nil, pausedBecause: pauses.isEmpty ? nil : pauses,
                nextTier: due?.tier.rawValue, dueAt: due?.at, reached: reached.isEmpty ? nil : reached,
                timeouts: SessionIdleStatus.Timeouts(
                    tier1Seconds: IdleTimeouts.seconds(timeouts.tierOne), tier2Seconds: IdleTimeouts.seconds(timeouts.tierTwo),
                    tier3Seconds: IdleTimeouts.seconds(timeouts.tierThree), source: entry.override == nil ? "standard" : "dev"),
                lastTier1: entry.lastTierOne.map(Self.tierOneStatus))
        }
    }

    /// The wire form of a tier 1 pass.
    static func tierOneStatus(_ pass: IdleTierOnePass) -> SessionIdleStatus.TierOne {
        SessionIdleStatus.TierOne(at: pass.at, idleSeconds: IdleTimeouts.seconds(pass.idleFor),
                                  tabs: pass.reports.map(StatusReporter.automaticSwitch(from:)), problem: pass.problem)
    }
}
