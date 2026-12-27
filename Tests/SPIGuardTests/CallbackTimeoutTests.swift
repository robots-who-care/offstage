import Dispatch
import Foundation
import SPIGuard
import Testing

/// `awaitCallback`, the guard on every WebKit completion handler (ofs-5uz.23): the first of the callback and the timeout
/// wins, and while the main thread is blocked a completion queued there before the deadline is not overtaken.
@MainActor
@Suite("Callback timeout", .serialized, .registryIsolated, .timeLimit(.hangBackstop))
struct CallbackTimeoutTests {
    @Test("a callback before the timeout returns its value; with none the call times out, and a late callback is ignored")
    func firstWins() async throws {
        let value: Int = try await awaitCallback("fast", timeout: .seconds(10)) { done in
            DispatchQueue.global().asyncAfter(deadline: .now() + .milliseconds(20)) { done(7) }
        }
        #expect(value == 7)
        await #expect(throws: SPIError.timedOut(operation: "slow", seconds: 0.1)) {
            let _: Int = try await awaitCallback("slow", timeout: .milliseconds(100)) { done in
                DispatchQueue.global().asyncAfter(deadline: .now() + .milliseconds(300)) { done(1) }
            }
        }
        // The late callback above lands here, after the timeout: a second resume of the continuation would trap.
        try await Task.sleep(for: .milliseconds(400))
    }

    /// WebKit's completions come on the main thread, and so does the timeout (see `awaitCallback`): while the main thread
    /// is blocked past the deadline, a completion that reached the main queue before the deadline still wins, so a reply
    /// that came in time is not reported as a timeout. ofs-5uz.23 measured a detached timeout that decided at the
    /// deadline instead: a cookie flush that had finished behind a 4.4 s main-thread stall was reported as not completed.
    /// Here the main thread is blocked from just after the call starts until 400 ms; the callback reaches the main queue
    /// at 50 ms and the 100 ms timeout after it. The caller resumes only when the main thread is free.
    @Test("a completion queued on the main thread before the deadline wins while the main thread is blocked past it")
    func queuedCompletionIsNotOvertaken() async {
        let started = ContinuousClock.now
        var outcome = "no outcome"
        do {
            let value: Int = try await awaitCallback("blocked", timeout: .milliseconds(100)) { done in
                DispatchQueue.main.async { Thread.sleep(forTimeInterval: 0.4) }
                DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(50)) { done(7) }
            }
            outcome = "value \(value)"
        } catch {
            outcome = "\(error)"
        }
        let elapsed = started.duration(to: .now)
        #expect(outcome == "value 7", "a completion that reached the main queue before the deadline lost: \(outcome)")
        #expect(elapsed >= .milliseconds(350), "the caller resumed before the main thread was free: \(elapsed)")
    }
}
