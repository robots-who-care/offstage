import Credentials
import Foundation
import Synchronization

/// How a watched call ended for its caller.
enum WatchedOutcome<Value: Sendable>: Sendable {
    /// The call returned before its deadline.
    case finished(Value)
    /// The deadline passed first. The call keeps running on its thread; its result goes to `late`.
    case timedOut
    /// The caller's task was cancelled first; the result goes to `late`.
    case cancelled
}

/// Runs blocking bridge calls off the caller's thread with a watchdog (ofs-57v.2). The SDK may ignore its context
/// while 1Password's IPC library blocks (spike 4), so the deadline is enforced here too: at the deadline the caller
/// gets `.timedOut` at once, and the call, which cannot be stopped, keeps its own thread until it returns. Its late
/// result is handed to `late` and never to the caller.
struct DeadlineRunner: Sendable {
    let clock: any CredentialClock
    /// Starts a blocking body on its own thread. A thread per call, not a queue: calls are rare (fills), and one stuck
    /// for half an hour must not hold a shared pool's thread.
    let spawn: @Sendable (@escaping @Sendable () -> Void) -> Void

    init(clock: any CredentialClock,
         spawn: @escaping @Sendable (@escaping @Sendable () -> Void) -> Void = { body in Thread.detachNewThread(body) }) {
        self.clock = clock
        self.spawn = spawn
    }

    /// Runs `work` on its own thread and waits at most `deadline` for it.
    ///
    /// `late` is called exactly once for every outcome but `.finished`: with the result of a call whose caller already
    /// got `.timedOut` or `.cancelled` (on the call's thread, when it returns), or with nil when the caller's task was
    /// cancelled before the call started (then `work` never runs). It must not deliver or log the result.
    func run<Value: Sendable>(
        deadline: Duration, _ work: @escaping @Sendable () -> Value, late: @escaping @Sendable (Value?) -> Void
    ) async -> WatchedOutcome<Value> {
        let gate = OutcomeGate<Value>()
        let end = clock.now() + deadline
        let clock = clock
        let spawn = spawn
        return await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<WatchedOutcome<Value>, Never>) in
                guard gate.install(continuation) else {
                    late(nil)
                    return
                }
                let timer = Task {
                    do { try await clock.sleep(until: end) } catch { return }
                    gate.resolve(.timedOut)
                }
                spawn {
                    let value = work()
                    timer.cancel()
                    if !gate.resolve(.finished(value)) { late(value) }
                }
            }
        } onCancel: {
            gate.resolve(.cancelled)
        }
    }
}

extension DeadlineRunner {
    /// Waits for `task`'s value, or returns nil at once when the caller's task is cancelled; `task` keeps running for
    /// its other waiters (a client creation that several calls wait for).
    static func value<Value: Sendable>(of task: Task<Value, Never>) async -> Value? {
        let gate = OutcomeGate<Value>()
        let outcome = await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<WatchedOutcome<Value>, Never>) in
                guard gate.install(continuation) else { return }
                Task { gate.resolve(.finished(await task.value)) }
            }
        } onCancel: {
            gate.resolve(.cancelled)
        }
        if case .finished(let value) = outcome { return value }
        return nil
    }
}

/// Delivers the first of a result, the deadline and a cancellation to the waiting caller, once.
private final class OutcomeGate<Value: Sendable>: Sendable {
    private struct State {
        var continuation: CheckedContinuation<WatchedOutcome<Value>, Never>?
        /// The outcome that came before the continuation was installed (a cancellation racing the start).
        var early: WatchedOutcome<Value>?
        var resolved = false
    }

    private enum Resolution {
        case lost
        case deliver(CheckedContinuation<WatchedOutcome<Value>, Never>)
        case stored
    }

    private let state = Mutex(State())

    /// Installs the caller's continuation. When an outcome came first, delivers it at once and returns false: the
    /// call must not start.
    func install(_ continuation: CheckedContinuation<WatchedOutcome<Value>, Never>) -> Bool {
        let early: WatchedOutcome<Value>? = state.withLock { state in
            guard let early = state.early else {
                state.continuation = continuation
                return nil
            }
            state.early = nil
            return early
        }
        guard let early else { return true }
        continuation.resume(returning: early)
        return false
    }

    /// Delivers `outcome` if nothing was delivered yet; returns whether it was.
    @discardableResult
    func resolve(_ outcome: WatchedOutcome<Value>) -> Bool {
        let resolution: Resolution = state.withLock { state in
            guard !state.resolved else { return .lost }
            state.resolved = true
            guard let continuation = state.continuation else {
                state.early = outcome
                return .stored
            }
            state.continuation = nil
            return .deliver(continuation)
        }
        switch resolution {
        case .lost: return false
        case .stored: return true
        case .deliver(let continuation):
            continuation.resume(returning: outcome)
            return true
        }
    }
}
