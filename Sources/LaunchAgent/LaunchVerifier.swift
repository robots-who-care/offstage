import Foundation

/// Connects to the app's Mach service, as the relay helper does, and watches launchd start the app.
public struct LaunchVerifier: Sendable {
    /// How long to wait for the app to appear. A healthy launch takes about 0.1 s (the acceptance bar is 2 s);
    /// the rest covers launchd's 10 s throttle after an app that ran for less than 10 s ("spawn scheduled").
    public static let defaultTimeout: TimeInterval = 15
    public static let defaultPollInterval: TimeInterval = 0.05

    private let launchd: any LaunchdQuerying
    private let waker: any LaunchWaking
    private let timing: Timing
    private let timeout: TimeInterval
    private let pollInterval: TimeInterval

    public init(
        launchd: any LaunchdQuerying = LaunchctlClient(),
        waker: any LaunchWaking = MachServiceWaker(),
        timing: Timing = .real,
        timeout: TimeInterval = LaunchVerifier.defaultTimeout,
        pollInterval: TimeInterval = LaunchVerifier.defaultPollInterval
    ) {
        self.launchd = launchd
        self.waker = waker
        self.timing = timing
        self.timeout = timeout
        self.pollInterval = pollInterval
    }

    /// Returns at once when the job is already running; otherwise sends the wake-up message and
    /// polls launchd until the job runs, launchd refuses it, or the timeout passes.
    public func verify() throws(AgentRegistrationError) -> LaunchVerification {
        if let running = try launchd.jobState(), running.isRunning {
            return LaunchVerification(outcome: .alreadyRunning, processIdentifier: running.processIdentifier)
        }
        let started = timing.now()
        let connection = waker.wake()
        defer { withExtendedLifetime(connection) {} }
        while true {
            let elapsed = Int(timing.now().timeIntervalSince(started) * 1000)
            if let job = try launchd.jobState() {
                if job.isRunning {
                    return LaunchVerification(outcome: .started, elapsedMilliseconds: elapsed, processIdentifier: job.processIdentifier)
                }
                if job.isLaunchRefused {
                    let detail = job.launchFailureEvidence ?? "last exit code \(job.lastExitCode.map(String.init) ?? "?")"
                    return LaunchVerification(outcome: .refused, elapsedMilliseconds: elapsed, detail: detail)
                }
            }
            if timing.now().timeIntervalSince(started) >= timeout {
                return LaunchVerification(outcome: .timedOut, elapsedMilliseconds: elapsed, detail: "no process after \(timeout) s")
            }
            timing.pause(pollInterval)
        }
    }
}
