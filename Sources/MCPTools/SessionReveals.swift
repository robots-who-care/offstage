import Foundation
import OffstageEngine
import Synchronization

/// The sessions a person is looking at in a window they opened from Offstage's menu bar icon (ofs-ml8.3; docs/architecture.md,
/// "Reveal and hide"): one per app process, shared by every connection's tool calls, like `SessionPause`.
///
/// While a session is revealed, `ContractToolHandler` holds every call of that session that `PauseClass` names an action for
/// the human lease (ofs-ml8.4, docs/architecture.md "The human lease"): it waits up to `leaseWait` for the person to hand the
/// page back, goes on if they do, and is otherwise refused with `refusal`, before the session gate or any tool runs: input,
/// navigation, scripts, dialog answers, opening and closing tabs or the session, requests through its login, the credential
/// tools and a handoff. It checks again once the gate has admitted the call, right before the tool runs, so a call that
/// waited in the gate while the reveal began is held and refused too. A call already past both checks when the reveal begins
/// meets the engine's own lease where it reaches a page (`EngineError.humanActive`, the same words, after the engine's
/// brief wait). Reads run as usual (read, wait, the tab list and selection, screenshot). Other sessions are not affected. A
/// steps call is refused whole when it starts while its session is revealed (after the lease's wait); one that is running
/// when the reveal begins goes on, and each of its later action steps is held and refused as a call alone would be, which
/// ends the call there.
///
/// Each reveal keeps its lease (`Lease`): when the person took the page, and how many of the agent's actions were refused
/// since, with the first and last time, which the person's window and the session's menu row show ("You hold this page ·
/// the agent tried 3 times"). Observers (`addObserver`) hear of each reveal, each refusal and each hand-back, with the lease.
///
/// Only the person's choice in the status menu marks a session revealed (the app's reveal controller), and closing the
/// window unmarks it. Nothing an agent can call marks one: no tool and no host command reveals a session.
public final class SessionReveals: Sendable {
    /// What a refused call answers: the kind first, as every refusal of Offstage's begins, then what was done (nothing),
    /// what still works, what will change it, and that calling again will not. It is the engine's refusal for the same
    /// state with its hint (`EngineError.humanActive`), so a call the engine refuses answers the same words.
    public static let refusal = EngineToolCall.message(for: .humanActive)

    /// The guidance the refusal ends with.
    static let nextStep = "Reading the page still works. Wait for them to close the window, or ask them; retrying an action gets the "
        + "same answer until then."

    /// How long an action of a revealed session waits for the person to hand the page back before it is refused (the human
    /// lease, ofs-ml8.4). The engine waits as long before its own refusal.
    public static let defaultLeaseWait: Duration = .seconds(2)

    /// How often a wait for the hand-back looks at the reveal.
    static let handBackPoll: Duration = .milliseconds(25)

    /// The reveals and their refusals, as `status` reports them.
    public struct Snapshot: Sendable, Equatable {
        /// The Claude sessions revealed now, sorted.
        public var revealed: [String]
        /// Calls refused since the app started because their session was revealed.
        public var refusedCalls: Int
        /// `refusedCalls` by tool name.
        public var refusedByTool: [String: Int]

        public init(revealed: [String] = [], refusedCalls: Int = 0, refusedByTool: [String: Int] = [:]) {
            self.revealed = revealed
            self.refusedCalls = refusedCalls
            self.refusedByTool = refusedByTool
        }
    }

    /// One reveal's lease (ofs-ml8.4): when the person took the page, and the agent's actions refused since. What the
    /// person's window and the session's menu row read ("You hold this page · the agent tried 3 times").
    public struct Lease: Sendable, Equatable {
        /// When the session was marked revealed.
        public var revealedAt: Date
        /// The agent's actions refused during this reveal: by the handler after the lease's wait, and by the engine.
        public var refusedActions: Int
        /// When the first and the last of them were refused; nil while none was.
        public var firstRefusal: Date?
        public var lastRefusal: Date?

        public init(revealedAt: Date, refusedActions: Int = 0, firstRefusal: Date? = nil, lastRefusal: Date? = nil) {
            self.revealedAt = revealedAt
            self.refusedActions = refusedActions
            self.firstRefusal = firstRefusal
            self.lastRefusal = lastRefusal
        }
    }

    /// What an observer hears.
    public enum Change: Sendable, Equatable {
        /// The person took the session's page into their window.
        case revealed(session: String, lease: Lease)
        /// One of the agent's actions was refused while the person held the page; `lease` counts it.
        case refused(session: String, lease: Lease)
        /// The person gave the page back (they closed the window, or pressed Hand Back), or the page went away; `lease` is the
        /// reveal's final one.
        case handedBack(session: String, lease: Lease)
    }

    private struct State {
        var revealed: [String: Lease] = [:]
        var refusedByTool: [String: Int] = [:]
        var observers: [Int: @Sendable (Change) -> Void] = [:]
        var nextObserver = 0
    }

    private let state = Mutex(State())
    /// How long an action of a revealed session waits for the hand-back before it is refused.
    public let leaseWait: Duration
    private let now: @Sendable () -> Date

    /// - Parameters:
    ///   - leaseWait: How long an action waits for the person to hand the page back before it is refused; `.zero` refuses
    ///     at once.
    ///   - now: The wall-clock time a lease records.
    public init(leaseWait: Duration = SessionReveals.defaultLeaseWait, now: @escaping @Sendable () -> Date = { Date() }) {
        self.leaseWait = leaseWait
        self.now = now
    }

    /// Marks the Claude session revealed (true) or no longer revealed (false). Returns whether anything changed. A new reveal
    /// starts a new lease; observers hear of the change after it is made.
    @discardableResult
    public func set(_ isRevealed: Bool, claudeSession claudeSessionID: String) -> Bool {
        let (change, observers): (Change?, [@Sendable (Change) -> Void]) = state.withLock { state in
            if isRevealed {
                guard state.revealed[claudeSessionID] == nil else { return (nil, []) }
                let lease = Lease(revealedAt: now())
                state.revealed[claudeSessionID] = lease
                return (.revealed(session: claudeSessionID, lease: lease), Array(state.observers.values))
            }
            guard let lease = state.revealed.removeValue(forKey: claudeSessionID) else { return (nil, []) }
            return (.handedBack(session: claudeSessionID, lease: lease), Array(state.observers.values))
        }
        guard let change else { return false }
        for observer in observers { observer(change) }
        return true
    }

    /// Whether the Claude session is revealed now.
    public func isRevealed(_ claudeSessionID: String) -> Bool {
        state.withLock { $0.revealed[claudeSessionID] != nil }
    }

    /// The session's lease while it is revealed; nil otherwise.
    public func lease(of claudeSessionID: String) -> Lease? {
        state.withLock { $0.revealed[claudeSessionID] }
    }

    /// The reveals and their refusal counts now.
    public var snapshot: Snapshot {
        state.withLock { state in
            Snapshot(revealed: state.revealed.keys.sorted(), refusedCalls: state.refusedByTool.values.reduce(0, +),
                     refusedByTool: state.refusedByTool)
        }
    }

    /// Adds an observer of the reveals, called after each change on whatever thread made it, with no lock held; it must only
    /// record or schedule work. Returns its number, for `removeObserver`.
    @discardableResult
    public func addObserver(_ observer: @escaping @Sendable (Change) -> Void) -> Int {
        state.withLock { state in
            state.nextObserver += 1
            state.observers[state.nextObserver] = observer
            return state.nextObserver
        }
    }

    public func removeObserver(_ number: Int) {
        state.withLock { _ = $0.observers.removeValue(forKey: number) }
    }

    /// Whether `call` must be refused now: its caller's session is revealed and the call is an action. A refusal is counted,
    /// in the totals and the reveal's lease. No wait: `refusesAfterLease` is the handler's check.
    /// A caller with no Claude session id has no session to reveal and is never refused here.
    public func refuses(_ call: ToolCall) -> Bool {
        guard let claudeSessionID = call.caller.claudeSessionID, PauseClass.of(call) == .action else { return false }
        return countRefusal(claudeSessionID, tool: call.tool)
    }

    /// The human lease (ofs-ml8.4): whether `call` must be refused because the person holds its session's page. An action of
    /// a revealed session waits up to `leaseWait` for the person to hand the page back; false as soon as they do (the call
    /// goes on), true, counted, when the wait runs out with the page still theirs. False at once for a read, for a session
    /// that is not revealed and for a caller with no Claude session id. A canceled call stops waiting and is refused.
    public func refusesAfterLease(_ call: ToolCall) async -> Bool {
        guard let claudeSessionID = call.caller.claudeSessionID, PauseClass.of(call) == .action,
              isRevealed(claudeSessionID) else { return false }
        if await waitForHandBack(claudeSessionID, upTo: leaseWait) { return false }
        return countRefusal(claudeSessionID, tool: call.tool)
    }

    /// The engine refused one of the session's calls with `humanActive` (its own lease ran out in the page): counted in the
    /// reveal's lease as the handler's refusals are, and by tool. Nothing is counted for a session no longer revealed.
    public func noteEngineRefusal(_ call: ToolCall) {
        guard let claudeSessionID = call.caller.claudeSessionID else { return }
        _ = countRefusal(claudeSessionID, tool: call.tool)
    }

    /// Waits until the session is no longer revealed or `limit` passes, and returns whether it is no longer revealed. True at
    /// once for a session that is not revealed; false for a canceled wait.
    public func waitForHandBack(_ claudeSessionID: String, upTo limit: Duration) async -> Bool {
        let deadline = ContinuousClock.now + limit
        while isRevealed(claudeSessionID) {
            let left = ContinuousClock.now.duration(to: deadline)
            guard left > .zero, !Task.isCancelled else { return false }
            try? await Task.sleep(for: min(Self.handBackPoll, left))
        }
        return true
    }

    /// Counts a refused action of a revealed session; false, counting nothing, when the session is not revealed.
    private func countRefusal(_ claudeSessionID: String, tool: V1Tool) -> Bool {
        let (change, observers): (Change?, [@Sendable (Change) -> Void]) = state.withLock { state in
            guard var lease = state.revealed[claudeSessionID] else { return (nil, []) }
            let at = now()
            lease.refusedActions += 1
            lease.firstRefusal = lease.firstRefusal ?? at
            lease.lastRefusal = at
            state.revealed[claudeSessionID] = lease
            state.refusedByTool[tool.rawValue, default: 0] += 1
            return (.refused(session: claudeSessionID, lease: lease), Array(state.observers.values))
        }
        guard let change else { return false }
        for observer in observers { observer(change) }
        return true
    }
}
