import Foundation
import Synchronization

/// Waits for a completion-handler call, giving up after `timeout`.
///
/// A hidden or suspended page can leave a WebKit completion handler pending forever, so every
/// guarded asynchronous call goes through this (productionized from the spikes' Async.swift, now
/// harness/lib/spi/Async.swift).
/// `start` receives a `done` callback to call once with a Sendable value; later calls, and a
/// call after the timeout, are ignored. Public because the engine's public WebKit calls need
/// the same guard.
///
/// The timeout is a main-actor task, like WebKit's completions, which come on the main thread. While the main thread is
/// blocked neither can run and each waits its turn there, so a completion that reached the main thread's queue before the
/// deadline is not overtaken by a timeout decided elsewhere. ofs-5uz.23 tried a detached timeout that decided at the deadline from any thread, and
/// measured its cost: the caller resumes on the main actor after the block either way, so nothing returned sooner, and a
/// completion waiting behind a 4.4 s main-thread stall lost to it (`CookieDurabilityTests.flushForQuit` reported a cookie
/// flush that had finished as not completed). For evaluate the same would report a script that finished, side effects
/// and all, as timed out. Under load the main-actor timeout runs late (a 500 ms evaluate timeout ended its call 3.2 to
/// 4.6 s in under full-suite load), and a completion that comes meanwhile wins: the caller gets a real answer, late. The
/// evaluate case where that answer was WebKit's error for a collected promise now gets its own message
/// (`AgentScript.failure`). `CallbackTimeoutTests` pins both sides.
@MainActor
public func awaitCallback<Value: Sendable>(
    _ operation: String,
    timeout: Duration,
    _ start: (_ done: @escaping @Sendable (Value) -> Void) -> Void
) async throws(SPIError) -> Value {
    let gate = OneShotContinuation<Value>()
    let value = await withCheckedContinuation { (continuation: CheckedContinuation<Value?, Never>) in
        gate.arm(continuation)
        start { value in gate.resume(with: value) }
        let tolerance = callbackTimeoutTolerance(for: timeout)
        gate.armTimeout(Task { @MainActor in
            // Cancelled when the callback came first.
            guard (try? await Task.sleep(for: timeout, tolerance: tolerance)) != nil else { return }
            gate.resume(with: nil)
        })
    }
    guard let value else {
        CallbackTimeouts.observer?(operation)
        throw .timedOut(operation: operation, seconds: timeout.seconds)
    }
    return value
}

/// Who hears that `awaitCallback` gave up, in the task that waited (and the tasks it started): the operation behind the
/// callback may still run after the caller has moved on, as a script call WebKit has queued for a busy page does, with the
/// user gesture every public script call carries. The engine sets it around a read, so that a read leaving such a call
/// behind counts as a call that may give the page a gesture after it ends (`ClipboardCapture`, ofs-vhe.35). Called before
/// the timeout is thrown, also when the caller swallows it.
public enum CallbackTimeouts {
    @TaskLocal public static var observer: (@MainActor @Sendable (_ operation: String) -> Void)?
}

/// The timer tolerance for a callback timeout: a twentieth of it, at most 50 ms. Explicit because the system's default
/// can be much larger for a background process (a 60 s sleep with none was seen to end 2.1 s late, ofs-faf.38).
func callbackTimeoutTolerance(for timeout: Duration) -> Duration {
    min(timeout / 20, .milliseconds(50))
}

/// Resumes a continuation exactly once, whichever of the callback and the timeout comes first.
private final class OneShotContinuation<Value: Sendable>: Sendable {
    private struct State {
        var continuation: CheckedContinuation<Value?, Never>?
        var timeoutTask: Task<Void, Never>?
        var isFinished = false
    }

    private let state = Mutex(State())

    func arm(_ continuation: CheckedContinuation<Value?, Never>) {
        state.withLock { $0.continuation = continuation }
    }

    func armTimeout(_ task: Task<Void, Never>) {
        let isAlreadyFinished = state.withLock { state in
            if !state.isFinished { state.timeoutTask = task }
            return state.isFinished
        }
        if isAlreadyFinished { task.cancel() }
    }

    func resume(with value: Value?) {
        let (continuation, timeoutTask) = state.withLock { state -> (CheckedContinuation<Value?, Never>?, Task<Void, Never>?) in
            guard !state.isFinished else { return (nil, nil) }
            state.isFinished = true
            defer { state.continuation = nil; state.timeoutTask = nil }
            return (state.continuation, state.timeoutTask)
        }
        timeoutTask?.cancel()
        continuation?.resume(returning: value)
    }
}

extension Duration {
    /// The duration in seconds, for messages.
    var seconds: Double {
        let (seconds, attoseconds) = components
        return Double(seconds) + Double(attoseconds) / 1e18
    }
}
