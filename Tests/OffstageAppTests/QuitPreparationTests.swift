import Foundation
import Testing

@testable import Offstage

/// The quit waits for the helpers' goodbye and the store flush side by side, then terminates
/// once (ofs-1t4.22, ofs-gck). `QuitPreparation` is that wait; no NSApp is involved here.
@MainActor
@Suite("Quit preparation")
struct QuitPreparationTests {
    /// Records each `onReady` call.
    private final class Calls {
        var unfinished: [[String]] = []
    }

    @Test("ready only after every step finished, exactly once, with nothing unfinished")
    func waitsForEveryStep() {
        let calls = Calls()
        let preparation = QuitPreparation(steps: ["goodbye", "stores"], deadline: .seconds(30)) { calls.unfinished.append($0) }
        preparation.finish("stores")
        #expect(calls.unfinished.isEmpty)
        #expect(!preparation.isReady)
        preparation.finish("goodbye")
        #expect(calls.unfinished == [[]])
        preparation.finish("goodbye")
        preparation.finish("stores")
        #expect(calls.unfinished == [[]])
        #expect(preparation.isReady)
    }

    @Test("an unknown step name changes nothing")
    func unknownStep() {
        let calls = Calls()
        let preparation = QuitPreparation(steps: ["goodbye"], deadline: .seconds(30)) { calls.unfinished.append($0) }
        preparation.finish("stores")
        #expect(calls.unfinished.isEmpty)
        preparation.finish("goodbye")
        #expect(calls.unfinished == [[]])
    }

    @Test("a step that never finishes cannot hold the quit past the deadline, and is named")
    func deadline() async {
        let calls = Calls()
        let started = ContinuousClock.now
        let preparation = QuitPreparation(steps: ["goodbye", "stores"], deadline: .milliseconds(100)) { calls.unfinished.append($0) }
        preparation.finish("goodbye")
        while calls.unfinished.isEmpty, ContinuousClock.now - started < .seconds(5) {
            try? await Task.sleep(for: .milliseconds(10))
        }
        #expect(calls.unfinished == [["stores"]])
        #expect(ContinuousClock.now - started < .seconds(2))
        preparation.finish("stores")
        #expect(calls.unfinished.count == 1)
    }

    @Test("finishing in time cancels the deadline: onReady runs once")
    func deadlineAfterReady() async throws {
        let calls = Calls()
        let preparation = QuitPreparation(steps: ["stores"], deadline: .milliseconds(50)) { calls.unfinished.append($0) }
        preparation.finish("stores")
        try await Task.sleep(for: .milliseconds(200))
        #expect(calls.unfinished == [[]])
    }

    @Test("no steps: ready at once")
    func noSteps() {
        let calls = Calls()
        _ = QuitPreparation(steps: [], deadline: .seconds(30)) { calls.unfinished.append($0) }
        #expect(calls.unfinished == [[]])
    }

    @Test("the store budget leaves room for the network process's own write, and the deadline for the budget")
    func budgets() {
        // The fallback without the flush waits for WebKit's own write, measured 1.97-2.09 s after a change.
        #expect(AppController.storeFlushBudget >= .milliseconds(2100))
        #expect(AppController.storeFlushBudget <= .seconds(3))
        #expect(AppController.quitPreparationDeadline > AppController.storeFlushBudget)
    }

    @Test("a logout's wait inside applicationShouldTerminate also outlasts WebKit's own write, and stays short (ofs-285.11)")
    func sessionEndBudget() {
        #expect(AppController.sessionEndBudget >= .milliseconds(2100))
        #expect(AppController.sessionEndBudget <= .seconds(3))
    }
}
