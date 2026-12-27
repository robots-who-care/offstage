import Foundation
import Testing

@testable import HostShell

@Suite("Launch clock")
struct LaunchClockTests {
    @Test("the kernel's process start time is in the past and no older than the machine's uptime")
    func processStartIsWithinLifetime() throws {
        // A process cannot predate the boot that runs it, so the system uptime bounds its age.
        // The start time is clamped at zero, so a start time in the future shows up as exactly 0.
        let elapsedMilliseconds = try #require(LaunchClock.millisecondsSinceProcessStart())
        #expect(elapsedMilliseconds > 0, "the process start must be before now")
        #expect(elapsedMilliseconds <= ProcessInfo.processInfo.systemUptime * 1000,
                "the process cannot be older than the system's uptime")
    }

    @Test("the measured launch interval is non-negative, finite, and fixed once the listener is up")
    func launchIntervalIsSane() throws {
        LaunchClock.begin()
        LaunchClock.markListening()
        let launchMilliseconds = try #require(LaunchClock.launchMilliseconds)
        #expect(launchMilliseconds >= 0)
        #expect(launchMilliseconds.isFinite)

        // A later listener restart must not rewrite the recorded launch time.
        LaunchClock.markListening()
        #expect(LaunchClock.launchMilliseconds == launchMilliseconds)
    }
}
