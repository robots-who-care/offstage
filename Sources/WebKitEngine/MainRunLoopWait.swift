import CoreFoundation
import Foundation

/// Waits on the main thread, without returning to the caller's caller, by running the main run
/// loop in short slices (ofs-285.11).
///
/// It exists for the one answer AppKit wants synchronously: `applicationShouldTerminate` for a
/// logout, restart or shutdown, which must not be cancelled, yet must not end the process before
/// the persistent stores are written (ofs-1t4.22).
///
/// What runs while it waits, measured in `MainRunLoopWaitTests` and in the app's quit log:
/// - **Run-loop sources, timers and blocks queued with `CFRunLoopPerformBlock`** run in every case.
///   WebKit's cookie-flush completion arrives this way, not through the main queue: the flush
///   completes during a wait started inside a main-queue block (`CookieDurabilityTests`).
/// - **The main dispatch queue, and so Swift tasks on the main actor,** run only when the caller is
///   not itself running inside a main-queue block. Core Foundation does not drain the main queue
///   re-entrantly; that is why `.terminateLater`'s nested run loop never got the quit preparation's
///   reply when the quit was started from a main-queue block (ofs-gck). Work that must finish during
///   the wait therefore never waits for the main queue.
@MainActor
public enum MainRunLoopWait {
    /// How long one run of the run loop may last. A completion that arrives from another thread
    /// sets a flag without waking the run loop, so this bounds how late such a flag is seen.
    public static let slice: Duration = .milliseconds(2)

    /// Runs the main run loop in the default mode until `isDone()` is true or `deadline` passes,
    /// whichever comes first. Returns whether `isDone()` was true at the end.
    ///
    /// The default mode, not a private one: a source scheduled only in the common modes, as
    /// WebKit's appear to be, would never run in a private mode that is not common.
    @discardableResult
    public static func run(until deadline: ContinuousClock.Instant, _ isDone: () -> Bool) -> Bool {
        while !isDone() {
            let remaining = deadline - .now
            guard remaining > .zero else { return isDone() }
            let seconds = min(remaining, slice).timeInterval
            if CFRunLoopRunInMode(.defaultMode, seconds, true) == .finished {
                // No source in the mode at all (never so in the app): wait instead of spinning.
                Thread.sleep(forTimeInterval: seconds)
            }
        }
        return true
    }

    /// Queues `body` to run on the main thread inside the run loop rather than on the main dispatch
    /// queue, so that a `run(until:_:)` in progress runs it even when the main queue cannot drain.
    nonisolated public static func perform(_ body: @escaping @Sendable @MainActor () -> Void) {
        let main = CFRunLoopGetMain()
        CFRunLoopPerformBlock(main, CFRunLoopMode.commonModes.rawValue) { MainActor.assumeIsolated { body() } }
        CFRunLoopWakeUp(main)
    }
}

private extension Duration {
    var timeInterval: Double {
        let (whole, attoseconds) = components
        return Double(whole) + Double(attoseconds) / 1e18
    }
}
