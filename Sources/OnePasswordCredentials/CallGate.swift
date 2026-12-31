import Credentials
import Synchronization

/// Lets one call through at a time, in the order the calls came (ofs-cel). The 1Password provider passes every item
/// list through one gate for all accounts: at a sitting with two accounts, a candidate search that listed both accounts
/// at once failed every time, while one account's list beside the other's item reads, and one list at a time, worked.
///
/// - A waiter gives up at its deadline (on the provider's clock), or at once when its task is canceled, without ever
///   having held the gate; it then holds nothing and must not `leave()`.
/// - The holder calls `leave()` exactly once, which hands the gate to the oldest waiter.
final class CallGate: Sendable {
    private struct Waiter {
        let id: Int
        let continuation: CheckedContinuation<Bool, Never>
        let timer: Task<Void, Never>
    }

    private struct State {
        var held = false
        var waiters: [Waiter] = []
        var nextID = 0
        /// Waiters whose task was canceled before they were queued.
        var canceledEarly: Set<Int> = []
    }

    private let state = Mutex(State())
    private let clock: any CredentialClock

    init(clock: any CredentialClock) {
        self.clock = clock
    }

    /// Waits for the gate until `end` on the clock. True: the caller holds the gate and must `leave()`. False: the
    /// deadline passed, or the caller's task was canceled, first.
    func enter(until end: Duration) async -> Bool {
        let id: Int? = state.withLock { state in
            guard state.held else {
                state.held = true
                return nil
            }
            state.nextID += 1
            return state.nextID
        }
        guard let id else { return true }
        let clock = clock
        let granted = await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<Bool, Never>) in
                // The timer exists before the waiter is queued, so a grant can always cancel it.
                let timer = Task { [weak self] in
                    do { try await clock.sleep(until: end) } catch { return }
                    self?.giveUp(id, canceled: false)
                }
                enum Step { case queued, granted, refused }
                let step: Step = state.withLock { state in
                    if state.canceledEarly.remove(id) != nil { return .refused }
                    if !state.held {
                        state.held = true
                        return .granted
                    }
                    if clock.now() >= end { return .refused }
                    state.waiters.append(Waiter(id: id, continuation: continuation, timer: timer))
                    return .queued
                }
                switch step {
                case .queued: break
                case .granted:
                    timer.cancel()
                    continuation.resume(returning: true)
                case .refused:
                    timer.cancel()
                    continuation.resume(returning: false)
                }
            }
        } onCancel: {
            giveUp(id, canceled: true)
        }
        // The handler cannot run after this point: forget a cancellation recorded for a waiter that was already past
        // queueing (granted, or refused for its deadline), so the set never keeps an id.
        state.withLock { _ = $0.canceledEarly.remove(id) }
        return granted
    }

    /// Hands the gate to the oldest waiter, or frees it when none waits.
    func leave() {
        let next: Waiter? = state.withLock { state in
            guard !state.waiters.isEmpty else {
                state.held = false
                return nil
            }
            // The gate stays held: it passes to the waiter.
            return state.waiters.removeFirst()
        }
        guard let next else { return }
        next.timer.cancel()
        next.continuation.resume(returning: true)
    }

    /// A waiter's deadline passed or its task was canceled: it leaves the queue without the gate. A cancellation that
    /// comes before the waiter is queued is remembered, so it is refused when it gets there.
    private func giveUp(_ id: Int, canceled: Bool) {
        let waiter: Waiter? = state.withLock { state in
            if let index = state.waiters.firstIndex(where: { $0.id == id }) { return state.waiters.remove(at: index) }
            if canceled { state.canceledEarly.insert(id) }
            return nil
        }
        guard let waiter else { return }
        waiter.timer.cancel()
        waiter.continuation.resume(returning: false)
    }

    /// For tests: whether a call holds the gate, and how many wait.
    var snapshot: (held: Bool, waiting: Int) {
        state.withLock { ($0.held, $0.waiters.count) }
    }
}
