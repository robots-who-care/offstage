import Foundation
import Synchronization

/// How a handoff to the person ended, as `request_human` reports it (ofs-ml8.6).
public enum HandoffResult: String, Sendable, Equatable, CaseIterable {
    /// The person handed the page back: they closed the session's window or pressed Hand Back.
    case handedBack = "handed_back"
    /// The person pressed Couldn't Do It: they took the page over and could not do what the agent asked.
    case couldntDoIt = "couldnt_do_it"
    /// Nobody took the page over before the call's time limit.
    case timedOut = "timed_out"
    /// The call was canceled while it waited, or its session ended.
    case canceled
}

/// How one `request_human` call's handoff ended.
public struct HandoffEnd: Sendable, Equatable {
    public var result: HandoffResult
    /// Whether the person opened the session's window during the handoff.
    public var tookOver: Bool
    /// How long the call waited.
    public var waited: Duration
    /// For a canceled handoff, why, in words for the reply ("the session ended"); nil for the call's own cancellation.
    public var reason: String?
    /// The tab the person last showed in the window (`HumanHandoffs.personShowedTab`); nil when none was noted.
    public var personShowedTab: String?
    /// The handoff's time limit for taking the page over: the first call's, which a call that joined the handoff shares; nil
    /// for a call that ended before its handoff began.
    public var timeout: Duration?

    public init(result: HandoffResult, tookOver: Bool, waited: Duration, reason: String? = nil, personShowedTab: String? = nil,
                timeout: Duration? = nil) {
        self.result = result
        self.tookOver = tookOver
        self.waited = waited
        self.reason = reason
        self.personShowedTab = personShowedTab
        self.timeout = timeout
    }
}

/// A handoff waiting for the person: what the menu's handoff card and the person's window show.
public struct PendingHandoff: Sendable, Equatable, Identifiable {
    /// Unique for the life of the process.
    public let id: Int
    /// The Claude session whose agent asked.
    public let session: String
    /// What the agent asked the person to do, in its own words, sanitized to one line (`RequestHumanTool.reason`).
    public let reason: String
    public let askedAt: Date
    /// When the call gives up unless the person takes the page over first.
    public let deadline: Date
    /// The time limit `deadline` comes from: the first call's, which a call that joined the handoff shares.
    public let timeout: Duration
    /// When the first call began waiting, on the clock `HandoffEnd.waited` is measured on.
    let started: ContinuousClock.Instant
    /// When the person opened the session's window; nil until they do. From then on the deadline no longer applies: the call
    /// waits until they hand the page back, or press Couldn't Do It.
    public internal(set) var takenOverAt: Date?

    /// Whether the person has the page now.
    public var isTakenOver: Bool { takenOverAt != nil }
}

/// One row of the handoffs' history (ofs-ml8.6, ofs-ml8.4): a handoff's start and end, and each time the person gave a page
/// back. Kept in memory for the life of the app (the newest `HumanHandoffs.historyLimit`) and logged; no reason, page, site
/// or value is in a row.
public struct HandoffRecord: Sendable, Equatable {
    public enum Event: String, Sendable, Equatable {
        /// A `request_human` call began waiting for the person.
        case requested
        /// The person opened the session's window during the handoff.
        case takenOver = "taken_over"
        /// A handoff's end, one of these four.
        case handedBack = "handed_back"
        case couldntDoIt = "couldnt_do_it"
        case timedOut = "timed_out"
        case canceled
        /// The person gave a page back: the session's window closed, whether or not a handoff waited (the human lease's
        /// row, ofs-ml8.4). `refusedActions` counts the agent's actions refused while they held it.
        case pageReturned = "page_returned"
    }

    public let session: String
    /// The handoff the row belongs to; nil for a page returned with no handoff waiting.
    public let handoff: Int?
    public let event: Event
    public let at: Date
    /// For a handoff's end, how long it waited; for a page returned, how long the person held it.
    public let seconds: Double?
    /// For a page returned, the agent's actions refused while the person held it.
    public let refusedActions: Int?

    public init(session: String, handoff: Int?, event: Event, at: Date, seconds: Double? = nil, refusedActions: Int? = nil) {
        self.session = session
        self.handoff = handoff
        self.event = event
        self.at = at
        self.seconds = seconds
        self.refusedActions = refusedActions
    }
}

/// The app's handoffs to the person (ofs-ml8.6; docs/architecture.md, "request_human"): the `request_human` calls waiting for
/// the person to take a session's page over and hand it back, one handoff per Claude session at a time.
///
/// - **Wait.** `wait` makes the session's handoff pending (the menu's handoff card shows its reason and deadline, the icon
///   shows needs you, and its system notification posts) and the call waits. A second call of the same session while one
///   waits joins it: one handoff is shown, with the first call's reason and deadline, and its end goes to both.
/// - **Take over.** The person takes the page over by opening the session's window (the reveal, `SessionReveals`): the
///   handoff is marked taken over, and from then on its deadline no longer applies, so a person working in the page is never
///   cut short; the call waits until the page comes back.
/// - **Ends.** The person's hand-back (they close the window or press Hand Back: `handBack`, or the reveal's end) ends it
///   `handedBack`; Couldn't Do It (`couldntDoIt`) ends it `couldntDoIt`; the deadline, before anyone took over, `timedOut`; a
///   canceled call stops waiting (`canceled`, and a handoff nobody waits on any more is taken off the menu), as does every
///   call of a session that ends (`endSession`). A pause does not end a handoff: the person can still take the page over,
///   and the agent's actions after the hand-back meet the pause.
/// - **History.** Each start, take-over and end is a row (`history()`), and so is each time the person gives a page back
///   (the reveal's end, with the actions refused meanwhile), kept in memory and logged in words that name no session,
///   reason or page. A page given back names the handoff the person held it for, whether the window's close ended that
///   handoff or a button ended it first (Hand Back and Couldn't Do It end the handoff, then take the window down).
///
/// `onChange` (set once by the app) is called after every change of the pending handoffs, on whatever thread made it, with no
/// lock held; it must only schedule work.
public final class HumanHandoffs: Sendable {
    /// How many history rows are kept, the newest.
    public static let historyLimit = 200

    private struct Waiter: Sendable {
        var id: Int
        var continuation: CheckedContinuation<HandoffEnd, Never>
    }

    private struct Entry: Sendable {
        var pending: PendingHandoff
        var waiters: [Waiter]
        var timer: Task<Void, Never>?
        var shownTab: String?
    }

    private struct State: Sendable {
        var nextID = 0
        var nextWaiter = 0
        /// Pending handoffs by Claude session.
        var entries: [String: Entry] = [:]
        var history: [HandoffRecord] = []
        /// Waiters numbered but not yet registered, and those of them canceled meanwhile.
        var unregistered: Set<Int> = []
        var canceledEarly: Set<Int> = []
        /// By session, the taken-over handoff that ended while the person still had the session's window open: the row of
        /// the page they give back names it.
        var endedInReveal: [String: Int] = [:]
        var onChange: (@Sendable () -> Void)?
    }

    /// What a change leaves to do once the lock is released.
    private struct Effects: Sendable {
        var resumes: [(CheckedContinuation<HandoffEnd, Never>, HandoffEnd)] = []
        var changed = false
        var onChange: (@Sendable () -> Void)?
        var lines: [String] = []

        func run(log: @Sendable (String) -> Void) {
            for line in lines { log(line) }
            for (continuation, end) in resumes { continuation.resume(returning: end) }
            if changed { onChange?() }
        }
    }

    private let state = Mutex(State())
    private let reveals: SessionReveals?
    private let now: @Sendable () -> Date
    private let log: @Sendable (String) -> Void

    /// - Parameters:
    ///   - reveals: The person's reveals: a reveal of a session with a handoff waiting takes it over, and the reveal's end
    ///     hands the page back. Nil (tests of the handoffs alone) leaves both to `personTookOver` and `handBack`.
    ///   - now: The wall-clock date of a handoff, its deadline and its rows.
    ///   - log: One line per event, in words that name no session, reason, site or value.
    public init(reveals: SessionReveals? = nil, now: @escaping @Sendable () -> Date = { Date() },
                log: @escaping @Sendable (String) -> Void = { _ in }) {
        self.reveals = reveals
        self.now = now
        self.log = log
        reveals?.addObserver { [weak self] change in
            switch change {
            case .revealed(let session, _): self?.revealBegan(session)
            case .handedBack(let session, let lease): self?.pageReturned(session, lease: lease)
            case .refused: break
            }
        }
    }

    /// Sets what is called after every change of the pending handoffs.
    public func setChangeHandler(_ handler: @escaping @Sendable () -> Void) {
        state.withLock { $0.onChange = handler }
    }

    // MARK: Reading

    /// Every pending handoff, oldest first.
    public func pending() -> [PendingHandoff] {
        state.withLock { $0.entries.values.map(\.pending) }.sorted { $0.id < $1.id }
    }

    /// The session's pending handoff, or nil.
    public func pending(in session: String) -> PendingHandoff? {
        state.withLock { $0.entries[session]?.pending }
    }

    /// The history rows, oldest first.
    public func history() -> [HandoffRecord] {
        state.withLock { $0.history }
    }

    /// The session's history rows, oldest first.
    public func history(of session: String) -> [HandoffRecord] {
        history().filter { $0.session == session }
    }

    // MARK: Waiting

    /// Makes the session's handoff pending, or joins the one pending, and waits for its end: the person's hand-back,
    /// Couldn't Do It, `timeout` before anyone took over, the call's cancellation or the session's end.
    public func wait(session: String, reason: String, timeout: Duration) async -> HandoffEnd {
        let started = ContinuousClock.now
        if Task.isCancelled { return HandoffEnd(result: .canceled, tookOver: false, waited: .zero) }
        let waiter = state.withLock { state in
            state.nextWaiter += 1
            state.unregistered.insert(state.nextWaiter)
            return state.nextWaiter
        }
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                register(session: session, reason: reason, timeout: timeout, started: started,
                         waiter: Waiter(id: waiter, continuation: continuation))
            }
        } onCancel: {
            cancel(waiter: waiter)
        }
    }

    private func register(session: String, reason: String, timeout: Duration, started: ContinuousClock.Instant, waiter: Waiter) {
        let effects: Effects = state.withLock { state in
            var effects = Effects(onChange: state.onChange)
            state.unregistered.remove(waiter.id)
            if state.canceledEarly.remove(waiter.id) != nil {
                effects.resumes.append((waiter.continuation, HandoffEnd(result: .canceled, tookOver: false, waited: .zero)))
                return effects
            }
            if state.entries[session] != nil {
                state.entries[session]?.waiters.append(waiter)
                effects.lines.append("handoff: a second call joined the handoff waiting for the person")
                return effects
            }
            state.nextID += 1
            let id = state.nextID
            let asked = now()
            var pending = PendingHandoff(id: id, session: session, reason: reason, askedAt: asked,
                                         deadline: asked.addingTimeInterval(PersonApprovals.seconds(timeout)), timeout: timeout,
                                         started: started)
            Self.append(HandoffRecord(session: session, handoff: id, event: .requested, at: asked), to: &state)
            effects.lines.append("handoff: waiting for the person to take over, at most \(Int(PersonApprovals.seconds(timeout).rounded())) s")
            // The person may have opened the window already (a reveal that began while this call was on its way): the page
            // is theirs from the start.
            var timer: Task<Void, Never>?
            if reveals?.isRevealed(session) == true {
                pending.takenOverAt = asked
                Self.append(HandoffRecord(session: session, handoff: id, event: .takenOver, at: asked), to: &state)
                effects.lines.append("handoff: the person has the session's window open already, so the page is theirs")
            } else {
                timer = Task { [weak self] in
                    try? await Task.sleep(for: timeout)
                    guard !Task.isCancelled else { return }
                    self?.expire(session, id: id)
                }
            }
            state.entries[session] = Entry(pending: pending, waiters: [waiter], timer: timer)
            effects.changed = true
            return effects
        }
        effects.run(log: log)
    }

    private func cancel(waiter: Int) {
        let effects: Effects = state.withLock { state in
            var effects = Effects(onChange: state.onChange)
            guard let found = state.entries.first(where: { $0.value.waiters.contains { $0.id == waiter } }) else {
                if state.unregistered.contains(waiter) { state.canceledEarly.insert(waiter) }
                return effects
            }
            let (session, entry) = (found.key, found.value)
            var remaining = entry.waiters
            if let index = remaining.firstIndex(where: { $0.id == waiter }) {
                effects.resumes.append((remaining.remove(at: index).continuation, end(of: entry, .canceled)))
            }
            if remaining.isEmpty {
                entry.timer?.cancel()
                state.entries[session] = nil
                // Canceled while the person holds the window: the page given back later names this handoff.
                if entry.pending.isTakenOver, reveals?.isRevealed(session) == true { state.endedInReveal[session] = entry.pending.id }
                Self.append(record(of: entry, .canceled), to: &state)
                effects.changed = true
                effects.lines.append("handoff: the waiting call was canceled, so the handoff was taken off the menu")
            } else {
                state.entries[session]?.waiters = remaining
            }
            return effects
        }
        effects.run(log: log)
    }

    // MARK: The person

    /// A reveal of the session began: a page given back later belongs to no handoff ended before it, and a pending handoff is
    /// taken over.
    private func revealBegan(_ session: String) {
        state.withLock { _ = $0.endedInReveal.removeValue(forKey: session) }
        personTookOver(session)
    }

    /// The person opened the session's window (their reveal): a pending handoff is taken over, and its deadline no longer
    /// applies. Returns whether a handoff was taken over.
    @discardableResult
    public func personTookOver(_ session: String) -> Bool {
        let effects: Effects? = state.withLock { state in
            guard var entry = state.entries[session], entry.pending.takenOverAt == nil else { return nil }
            var effects = Effects(changed: true, onChange: state.onChange)
            entry.timer?.cancel()
            entry.timer = nil
            let at = now()
            entry.pending.takenOverAt = at
            state.entries[session] = entry
            Self.append(HandoffRecord(session: session, handoff: entry.pending.id, event: .takenOver, at: at), to: &state)
            effects.lines.append("handoff: the person took the page over")
            return effects
        }
        guard let effects else { return false }
        effects.run(log: log)
        return true
    }

    /// The tab the person showed in the window: another of the session's tabs they chose there, or the tab in front as they
    /// close it. The handoff's reply names the last one when it is not the handed-over tab.
    public func personShowedTab(_ tab: String, in session: String) {
        state.withLock { state in
            guard state.entries[session] != nil else { return }
            state.entries[session]?.shownTab = tab
        }
    }

    /// The person handed the session's page back (Hand Back in the window, or the dev hook, which `origin` names in the log):
    /// the pending handoff ends `handedBack`. Returns false, changing nothing, when none is pending.
    @discardableResult
    public func handBack(_ session: String, from origin: String = "the window") -> Bool {
        finish(session, .handedBack, line: "handoff: the person handed the page back from \(origin)")
    }

    /// The person pressed Couldn't Do It (in the window, or the dev hook, which `origin` names in the log): the pending handoff
    /// ends `couldntDoIt`. Returns false, changing nothing, when none is pending.
    @discardableResult
    public func couldntDoIt(_ session: String, from origin: String = "the window") -> Bool {
        finish(session, .couldntDoIt, line: "handoff: the person could not do it, from \(origin)")
    }

    /// The Claude session ended: its handoff's calls end `canceled`, saying the session ended.
    public func endSession(_ session: String) {
        let effects: Effects? = state.withLock { state in
            state.endedInReveal[session] = nil
            guard let entry = state.entries.removeValue(forKey: session) else { return nil }
            var effects = Effects(changed: true, onChange: state.onChange)
            entry.timer?.cancel()
            // The window still open: the page given back after this names the handoff it was held for.
            if entry.pending.isTakenOver, reveals?.isRevealed(session) == true { state.endedInReveal[session] = entry.pending.id }
            let ended = end(of: entry, .canceled, reason: "the session ended")
            effects.resumes = entry.waiters.map { ($0.continuation, ended) }
            Self.append(record(of: entry, .canceled), to: &state)
            effects.lines.append("handoff: the session ended while its handoff waited for the person")
            return effects
        }
        effects?.run(log: log)
    }

    // MARK: Ends

    /// The reveal ended: a handoff the person took over ends `handedBack`, and a row says the page came back, naming the
    /// handoff it was held for: the one this ends, or the one a button ended while the window was still open.
    private func pageReturned(_ session: String, lease: SessionReveals.Lease) {
        let effects: Effects = state.withLock { state in
            var effects = Effects(onChange: state.onChange)
            let at = now()
            var handoff = state.endedInReveal.removeValue(forKey: session)
            if let entry = state.entries[session], entry.pending.isTakenOver {
                handoff = entry.pending.id
                effects = finished(session, entry, .handedBack, in: &state)
                effects.lines.append("handoff: the person's window closed, which hands the page back")
            }
            let held = max(0, at.timeIntervalSince(lease.revealedAt))
            Self.append(HandoffRecord(session: session, handoff: handoff, event: .pageReturned, at: at, seconds: held,
                                      refusedActions: lease.refusedActions), to: &state)
            effects.lines.append("handoff: the person gave a page back after \(Int(held.rounded())) s; the agent tried \(lease.refusedActions) action(s) meanwhile")
            return effects
        }
        effects.run(log: log)
    }

    private func finish(_ session: String, _ result: HandoffResult, line: String) -> Bool {
        let effects: Effects? = state.withLock { state in
            guard let entry = state.entries[session] else { return nil }
            var effects = finished(session, entry, result, in: &state)
            effects.lines.append(line)
            return effects
        }
        guard let effects else { return false }
        effects.run(log: log)
        return true
    }

    /// The handoff's deadline passed before anyone took the page over.
    private func expire(_ session: String, id: Int) {
        let effects: Effects? = state.withLock { state in
            guard let entry = state.entries[session], entry.pending.id == id, !entry.pending.isTakenOver else { return nil }
            var effects = finished(session, entry, .timedOut, in: &state)
            effects.lines.append("handoff: nobody took the page over in time")
            return effects
        }
        effects?.run(log: log)
    }

    /// Ends `entry` with `result` for every call waiting on it, under the lock. A taken-over handoff that ends while the
    /// session's window is still open is remembered for the row of the page given back.
    private func finished(_ session: String, _ entry: Entry, _ result: HandoffResult, in state: inout State) -> Effects {
        var effects = Effects(changed: true, onChange: state.onChange)
        entry.timer?.cancel()
        state.entries[session] = nil
        if entry.pending.isTakenOver, reveals?.isRevealed(session) == true { state.endedInReveal[session] = entry.pending.id }
        let ended = end(of: entry, result)
        effects.resumes = entry.waiters.map { ($0.continuation, ended) }
        Self.append(record(of: entry, Self.event(result)), to: &state)
        return effects
    }

    private func end(of entry: Entry, _ result: HandoffResult, reason: String? = nil) -> HandoffEnd {
        HandoffEnd(result: result, tookOver: entry.pending.isTakenOver, waited: ContinuousClock.now - entry.pending.started, reason: reason,
                   personShowedTab: entry.shownTab, timeout: entry.pending.timeout)
    }

    private func record(of entry: Entry, _ event: HandoffRecord.Event) -> HandoffRecord {
        let at = now()
        return HandoffRecord(session: entry.pending.session, handoff: entry.pending.id, event: event, at: at,
                             seconds: max(0, at.timeIntervalSince(entry.pending.askedAt)))
    }

    private static func event(_ result: HandoffResult) -> HandoffRecord.Event {
        switch result {
        case .handedBack: .handedBack
        case .couldntDoIt: .couldntDoIt
        case .timedOut: .timedOut
        case .canceled: .canceled
        }
    }

    private static func append(_ record: HandoffRecord, to state: inout State) {
        state.history.append(record)
        if state.history.count > historyLimit { state.history.removeFirst(state.history.count - historyLimit) }
    }
}
