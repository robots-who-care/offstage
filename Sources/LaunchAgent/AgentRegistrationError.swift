/// Why registering the launch agent, or checking that launchd can start it, failed.
public enum AgentRegistrationError: Error, Equatable, CustomStringConvertible {
    /// The executable is not inside an `.app` bundle, so there is no agent plist to register.
    case notInAppBundle(path: String)
    /// macOS wants the user to allow the agent in System Settings > General > Login Items.
    case approvalRequired
    /// `SMAppService` refused a register or unregister call.
    case serviceFailed(operation: String, message: String)
    /// `launchctl` could not be run or returned something other than a job description.
    case launchctlFailed(message: String)
    /// launchd would not start the app, even after every unregister and register cycle.
    case launchRefused(cycles: Int, detail: String)

    public var description: String {
        switch self {
        case .notInAppBundle(let path):
            "cannot register the launch agent: \(path) is not inside an .app bundle"
        case .approvalRequired:
            "the launch agent needs approval in System Settings > General > Login Items"
        case .serviceFailed(let operation, let message):
            "SMAppService \(operation) failed: \(message)"
        case .launchctlFailed(let message):
            "launchctl failed: \(message)"
        case .launchRefused(let cycles, let detail):
            "launchd would not start the app after \(cycles) register cycle(s): \(detail)"
        }
    }
}
