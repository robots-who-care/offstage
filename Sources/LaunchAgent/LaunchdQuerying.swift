import Foundation
import OffstageIdentity

/// Reads the agent job's state from launchd.
public protocol LaunchdQuerying: Sendable {
    /// The job's state, or nil when launchd has no such job (the agent is not registered).
    func jobState() throws(AgentRegistrationError) -> LaunchdJobState?
}

/// Runs `/bin/launchctl print gui/<uid>/<label>`.
public struct LaunchctlClient: LaunchdQuerying {
    /// `launchctl`'s exit status for a service it cannot find.
    private static let serviceNotFoundStatus: Int32 = 113

    private let label: String

    public init(label: String = OffstageIdentity.launchAgentLabel) {
        self.label = label
    }

    public func jobState() throws(AgentRegistrationError) -> LaunchdJobState? {
        let result = try run(["print", "gui/\(getuid())/\(label)"])
        if result.status == Self.serviceNotFoundStatus { return nil }
        guard result.status == 0 else {
            throw .launchctlFailed(message: "exit \(result.status): \(result.output.prefix(200))")
        }
        return LaunchdJobState(printOutput: result.output)
    }

    private func run(_ arguments: [String]) throws(AgentRegistrationError) -> (status: Int32, output: String) {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/launchctl")
        process.arguments = arguments
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = pipe
        do {
            try process.run()
        } catch {
            throw .launchctlFailed(message: error.localizedDescription)
        }
        // Read before waiting: a full pipe would block launchctl.
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return (process.terminationStatus, String(decoding: data, as: UTF8.self))
    }
}
