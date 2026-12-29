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

    /// What the Settings window holds (ofs-ml8.19).
    public struct SettingsFacts: Sendable, Codable {
        public let detachedKeepSeconds: Int
        /// Why `settings.json` could not be used, if it could not.
        public let problem: String?
        /// The rows of the Advanced pane (until ofs-ml8.19 the status menu's Capabilities submenu).
        public let capabilityTitles: [String]

        private enum CodingKeys: String, CodingKey {
            case detachedKeepSeconds = "detached_keep_seconds"
            case problem
            case capabilityTitles = "capability_titles"
        }
    }

    /// "accessory" for the real app: no Dock icon, no menu bar of its own.
    public let activationPolicy: String
    public let counters: CounterSnapshot
    public let stateDirectory: StateFacts
    public let statusItem: StatusItemController.Facts?
    public let settings: SettingsFacts

    private enum CodingKeys: String, CodingKey {
        case activationPolicy = "activation_policy"
        case counters
        case stateDirectory = "state_directory"
        case statusItem = "status_item"
        case settings
    }
}
