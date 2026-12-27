/// What `Offstage --shell-report` prints after running the shell for a while: the facts the
/// acceptance checks read.
public struct ShellReport: Sendable, Codable {
    public struct StateFacts: Sendable, Codable {
        public let path: String
        /// Modes the launch repaired.
        public let repaired: [StateDirectory.Repair]
        public let skipped: [String]
        /// Why the folder could not be prepared, if it could not.
        public let problem: String?
    }

    /// "accessory" for the real app: no Dock icon, no menu bar of its own.
    public let activationPolicy: String
    public let counters: CounterSnapshot
    public let stateDirectory: StateFacts
    public let statusItem: StatusItemController.Facts?

    private enum CodingKeys: String, CodingKey {
        case activationPolicy = "activation_policy"
        case counters
        case stateDirectory = "state_directory"
        case statusItem = "status_item"
    }
}
