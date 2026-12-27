import Testing
@testable import LaunchAgent

@Suite("Launch verification")
struct LaunchVerifierTests {
    private func verifier(_ states: [LaunchdJobState?], clock: FakeClock = FakeClock(), waker: FakeWaker = FakeWaker()) -> LaunchVerifier {
        LaunchVerifier(launchd: FakeLaunchd(states), waker: waker, timing: clock.timing, timeout: 1, pollInterval: 0.25)
    }

    @Test("a running app is reported without sending a wake-up")
    func alreadyRunning() throws {
        let waker = FakeWaker()
        let result = try verifier([.running], waker: waker).verify()
        #expect(result.outcome == .alreadyRunning)
        #expect(result.processIdentifier == 4242)
        #expect(waker.wakeCount == 0)
    }

    @Test("a wake-up that starts the app reports how long it took")
    func started() throws {
        let waker = FakeWaker()
        // The first state answers the "already running?" check; the app appears on the third poll.
        let result = try verifier([.idle, .idle, .idle, .running], waker: waker).verify()
        #expect(result.outcome == .started)
        #expect(result.elapsedMilliseconds == 500)
        #expect(waker.wakeCount == 1)
    }

    @Test("launchd refusing the spawn ends the wait at once")
    func refused() throws {
        let result = try verifier([.idle, .refused]).verify()
        #expect(result.outcome == .refused)
        #expect(result.detail == "needs LWCR update")
        #expect(!result.isHealthy)
    }

    @Test("an app that never appears times out after the limit")
    func timedOut() throws {
        let clock = FakeClock()
        let result = try verifier([.idle], clock: clock).verify()
        #expect(result.outcome == .timedOut)
        #expect(result.elapsedMilliseconds == 1000)
        #expect(!result.isHealthy)
    }

    @Test("a job launchd does not know yet is waited for, not an error")
    func missingJob() throws {
        let result = try verifier([nil, nil, .running]).verify()
        #expect(result.outcome == .started)
    }
}
