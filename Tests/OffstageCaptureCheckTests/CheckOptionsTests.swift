import Foundation
import Synchronization
import Testing

@testable import offstage_capture_check

@Suite("Capture check options, preflight and timeouts")
struct CheckOptionsTests {
    @Test("defaults, every option, and usage errors")
    func parsing() throws {
        let defaults = try CheckOptions.parse([])
        #expect(defaults == CheckOptions())
        #expect(!defaults.requestAccess && !defaults.accessoryPolicy && defaults.timeoutSeconds == 10 && defaults.extraProcessIDs.isEmpty)

        let all = try CheckOptions.parse(["--request", "--pid", "12", "--pid", "13", "--timeout", "2.5", "--accessory"])
        #expect(all.requestAccess)
        #expect(all.extraProcessIDs == [12, 13])
        #expect(all.timeoutSeconds == 2.5)
        #expect(all.accessoryPolicy)

        for bad in [["--pid"], ["--pid", "x"], ["--pid", "0"], ["--timeout"], ["--timeout", "0"], ["--timeout", "500"], ["--save"], ["extra"]] {
            #expect(throws: CheckOptions.UsageError.self, "\(bad)") { try CheckOptions.parse(bad) }
        }
    }

    @Test("not running ends the run before the access grant is read; no access never prompts without --request")
    func preflightOrder() {
        var asked = 0
        #expect(Preflight.decide(processIDs: [], requestAccess: true, hasAccess: { asked += 1; return true }) == .notRunning)
        #expect(asked == 0)
        #expect(Preflight.decide(processIDs: [7], requestAccess: false, hasAccess: { asked += 1; return true }) == .proceed)
        #expect(asked == 1)
        #expect(Preflight.decide(processIDs: [7], requestAccess: false, hasAccess: { false }) == .accessMissing)
        #expect(Preflight.decide(processIDs: [7], requestAccess: true, hasAccess: { false }) == .requestAccess)
    }

    @Test("a call that answers returns its value or error")
    func answered() async {
        let value: Timed<Int> = await awaitCompletion(timeout: 5) { done in done(.success(42)) }
        guard case .value(42) = value else { Issue.record("expected 42, got \(value)"); return }
        struct Refused: Error {}
        let failure: Timed<Int> = await awaitCompletion(timeout: 5) { done in
            DispatchQueue.global().async { done(.failure(Refused())) }
        }
        guard case .failure(let error) = failure else { Issue.record("expected a failure, got \(failure)"); return }
        #expect(error is Refused)
    }

    @Test("a call that never answers times out, and a late answer is dropped")
    func timesOut() async throws {
        let late = Mutex<(@Sendable (Result<Int, any Error>) -> Void)?>(nil)
        let started = ContinuousClock.now
        let result: Timed<Int> = await awaitCompletion(timeout: 0.1) { done in late.withLock { $0 = done } }
        guard case .timedOut = result else { Issue.record("expected a timeout, got \(result)"); return }
        #expect(ContinuousClock.now - started < .seconds(5))
        let answer = try #require(late.withLock { $0 })
        answer(.success(1))  // must not resume the continuation twice
    }
}
