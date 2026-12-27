import Testing
@testable import LaunchAgent

@Suite("launchctl print parsing")
struct LaunchdJobStateTests {
    @Test("a running job reports its pid and program")
    func running() {
        let output = printOutput([
            "state = running", "program identifier = Contents/MacOS/Offstage (mode: 2)",
            "runs = 11", "pid = 71814", "last exit code = 0",
        ])
        let job = LaunchdJobState(printOutput: output)
        #expect(job.isRunning)
        #expect(job.processIdentifier == 71814)
        #expect(job.programIdentifier == "Contents/MacOS/Offstage")
        #expect(job.lastExitCode == 0)
        #expect(!job.isLaunchRefused)
    }

    @Test("nested blocks do not overwrite the job's own state")
    func nestedBlocksAreIgnored() {
        let job = LaunchdJobState(printOutput: printOutput(["state = not running"], nested: ["state = active", "pid = 1"]))
        #expect(job.state == "not running")
        #expect(job.processIdentifier == nil)
    }

    @Test("an idle job that exited cleanly is not refused")
    func idle() {
        #expect(!LaunchdJobState.idle.isRunning)
        #expect(!LaunchdJobState.idle.isLaunchRefused)
    }

    @Test("spike 5a's EX_CONFIG exit marks the launch refused")
    func exitCodeSeventyEight() {
        let job = LaunchdJobState(printOutput: printOutput(["state = spawn scheduled", "last exit code = 78: EX_CONFIG"]))
        #expect(job.lastExitCode == 78)
        #expect(job.isLaunchRefused)
    }

    @Test("launchd's own wording marks the launch refused even without an exit code")
    func lwcrWording() {
        // Taken from a real refused job on macOS 27.0.1: no exit code, `last exit reason` instead.
        let job = LaunchdJobState(printOutput: printOutput([
            "state = spawn scheduled", "last exit reason = OS_REASON_CODESIGNING", "job state = spawn failed",
            "properties = partial import | resolve program | needs LWCR update | has LWCR",
        ]))
        #expect(job.lastExitCode == nil)
        #expect(job.launchFailureEvidence != nil)
        #expect(job.isLaunchRefused)
    }

    @Test("a running job is never refused, whatever its history says")
    func runningOverridesHistory() {
        let job = LaunchdJobState(printOutput: printOutput(["state = running", "pid = 9", "last exit code = 78: EX_CONFIG"]))
        #expect(!job.isLaunchRefused)
    }
}
