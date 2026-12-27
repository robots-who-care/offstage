import Foundation
import Synchronization
import Testing

@testable import WebKitEngine

/// What `MainRunLoopWait` runs while it waits (ofs-285.11). The logout quit relies on the first
/// two tests: work delivered through the run loop finishes during the wait wherever the wait was
/// started, and the wait is bounded. The last two pin down why it never relies on the main queue.
@MainActor
@Suite("Main run loop wait", .serialized, .registryIsolated, .timeLimit(.hangBackstop))
struct MainRunLoopWaitTests {
    /// Main-thread state shared with the blocks under test.
    private final class Flag: @unchecked Sendable {
        var isSet = false
    }

    /// Resumes once with whichever comes first: the answer or the timeout.
    private final class Answer: Sendable {
        private let continuation = Mutex<CheckedContinuation<Bool?, Never>?>(nil)

        init(_ continuation: CheckedContinuation<Bool?, Never>, timeout: Duration) {
            self.continuation.withLock { $0 = continuation }
            DispatchQueue.global().asyncAfter(deadline: .now() + .milliseconds(Int(timeout / .milliseconds(1)))) { self.give(nil) }
        }

        func give(_ value: Bool?) {
            continuation.withLock { $0.take() }?.resume(returning: value)
        }
    }

    @Test("a block queued in the run loop runs during the wait, even when the wait runs inside a main-actor job")
    func runLoopBlockRuns() {
        let flag = Flag()
        MainRunLoopWait.perform { flag.isSet = true }
        let started = ContinuousClock.now
        #expect(MainRunLoopWait.run(until: started + .seconds(2)) { flag.isSet })
        #expect(ContinuousClock.now - started < .milliseconds(500))
    }

    @Test("the wait ends at its deadline when nothing finishes")
    func bounded() {
        let started = ContinuousClock.now
        #expect(!MainRunLoopWait.run(until: started + .milliseconds(50)) { false })
        let elapsed = ContinuousClock.now - started
        #expect(elapsed >= .milliseconds(50))
        #expect(elapsed < .milliseconds(500), "\(elapsed)")
    }

    @Test("started inside a main-queue block, the wait does not drain the main queue (why ofs-gck's terminateLater never got its reply)")
    func mainQueueBlockedInsideMainQueueBlock() async {
        let ran = await withCheckedContinuation { continuation in
            let answer = Answer(continuation, timeout: .seconds(5))
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    let flag = Flag()
                    DispatchQueue.main.async { MainActor.assumeIsolated { flag.isSet = true } }
                    answer.give(MainRunLoopWait.run(until: .now + .milliseconds(200)) { flag.isSet })
                }
            }
        }
        #expect(ran == false, "the main queue drained inside a main-queue block: \(String(describing: ran))")
    }

    @Test("started from a run-loop callout, as AppKit dispatches an Apple Event, the wait also drains the main queue")
    func mainQueueDrainsFromRunLoopCallout() async {
        let ran = await withCheckedContinuation { continuation in
            let answer = Answer(continuation, timeout: .seconds(5))
            MainRunLoopWait.perform {
                let flag = Flag()
                DispatchQueue.main.async { MainActor.assumeIsolated { flag.isSet = true } }
                answer.give(MainRunLoopWait.run(until: .now + .seconds(2)) { flag.isSet })
            }
        }
        #expect(ran == true, "nil: the run-loop block never ran; false: the main queue did not drain")
    }
}
