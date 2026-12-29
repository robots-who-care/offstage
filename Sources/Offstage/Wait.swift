import Foundation

/// The one place the app waits for a fixed time. Everything else waits on a condition: a
/// delegate callback, a KVO change or a stream (`rg 'Task\.sleep|usleep\(|sleep\(|asyncAfter\(|Thread\.sleep'
/// Sources/Offstage --glob '!**/Wait*.swift'` prints nothing). Nothing here waits on a page: pages
/// settle on their signals (ofs-vhe.15). What is here is report sampling and the quit's backstops.
enum Wait {
    /// Lets the app run for `duration`, for reports that sample what the app does meanwhile.
    static func observing(for duration: Duration) async {
        try? await Task.sleep(for: duration)
    }

    /// Returns after `duration`, or at once when the task is cancelled: a deadline for steps whose
    /// completion may never come (the quit's preparation). Callers check `Task.isCancelled` after it.
    static func deadline(_ duration: Duration) async {
        try? await Task.sleep(for: duration)
    }

    /// Runs `body` on a global queue after `delay`: a backstop a busy main thread cannot hold back
    /// (the SIGTERM handler's).
    static func afterOnGlobalQueue(_ delay: Duration, execute body: @escaping @Sendable () -> Void) {
        let nanoseconds = Int(delay / .nanoseconds(1))
        DispatchQueue.global(qos: .userInteractive).asyncAfter(deadline: .now() + .nanoseconds(nanoseconds), execute: body)
    }

    /// Runs `body` on the main queue after `delay`, so a reply already handed to the connection goes
    /// out before what follows (the dev quit hooks: an immediate quit beat its reply).
    static func onMainQueue(after delay: Duration, execute body: @escaping @MainActor @Sendable () -> Void) {
        let nanoseconds = Int(delay / .nanoseconds(1))
        DispatchQueue.main.asyncAfter(deadline: .now() + .nanoseconds(nanoseconds)) { MainActor.assumeIsolated(body) }
    }
}
