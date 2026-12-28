import Foundation
import LaunchAgent

/// The launch-agent operations the app runs from the command line, before any UI exists.
enum AgentCommand: Equatable {
    /// Register the agent, make launchd start the app, and repair the registration if it will not.
    case register
    case unregister
    /// Print the registration status and launchd's view of the job.
    case status
    /// Act as a client: connect to the Mach service and time how long launchd takes to start the app.
    case checkLaunch
}

/// Runs an `AgentCommand` and returns the process exit status.
struct AgentCommandRunner {
    private struct StatusReport: Encodable {
        let registration: AgentServiceStatus
        let job: LaunchdJobState?
    }

    /// Exit status for a failed command.
    static let failureStatus: Int32 = 1

    func run(_ command: AgentCommand) -> Int32 {
        do {
            switch command {
            case .register: try printJSON(AgentRegistrar.forRunningApp(retryNotice: Self.printRetryNotice).ensureRegistered(verifyLaunch: true))
            case .unregister: try unregister()
            case .status: try printStatus()
            case .checkLaunch: return try checkLaunch()
            }
            return 0
        } catch {
            FileHandle.standardError.write(Data("Offstage: \(error)\n".utf8))
            return Self.failureStatus
        }
    }

    /// Tells the person why `--register` is pausing (stderr, so the JSON on stdout stays clean).
    @Sendable static func printRetryNotice(cycle: Int, maximum: Int, wait: TimeInterval, reason: String) {
        let line = "Offstage: launchd refused this build's launch (\(reason)). It updates its launch constraint after a refusal, "
            + "so registering again in \(Int(wait)) s (try \(cycle) of \(maximum)).\n"
        FileHandle.standardError.write(Data(line.utf8))
    }

    /// Prints the verification and fails unless the app started or was already running.
    private func checkLaunch() throws -> Int32 {
        let verification = try LaunchVerifier().verify()
        try printJSON(verification)
        return verification.isHealthy ? 0 : Self.failureStatus
    }

    private func unregister() throws {
        let registrar = try AgentRegistrar.forRunningApp()
        try registrar.unregister()
        try printJSON(StatusReport(registration: registrar.status, job: LaunchctlClient().jobState()))
    }

    private func printStatus() throws {
        let registrar = try AgentRegistrar.forRunningApp()
        try printJSON(StatusReport(registration: registrar.status, job: LaunchctlClient().jobState()))
    }

    private func printJSON(_ value: some Encodable) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        FileHandle.standardOutput.write(try encoder.encode(value) + Data("\n".utf8))
    }
}
