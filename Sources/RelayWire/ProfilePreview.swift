import Foundation

/// The state of the app's profile map, `profiles.json` in its state folder, as `status --json` (`profile_map`) and
/// `offstage-mcp profile` report it (ofs-5mq.1).
public struct ProfileMapStatus: Codable, Equatable, Sendable {
    /// `absent` (no file: no map), `loaded` (read; some entries may still be ignored, see `problems`) or `malformed`
    /// (the file as a whole cannot be used, so sessions that would reach the map are refused).
    public var state: String
    /// Usable entries.
    public var entries: Int
    /// What is wrong with the file or with single entries, one line each, quoting keys as the file spells them.
    public var problems: [String]

    public static let absent = "absent"
    public static let loaded = "loaded"
    public static let malformed = "malformed"

    public init(state: String, entries: Int, problems: [String]) {
        self.state = state
        self.entries = entries
        self.problems = problems
    }
}

/// The app's answer to `offstage-mcp profile`: which profile a helper started with this hello would get, and from
/// which precedence step, without attaching anything.
public struct ProfilePreview: Codable, Equatable, Sendable {
    /// The command, followed by the hello as JSON: `profile-preview={...}`.
    public static let commandPrefix = "profile-preview="

    /// The profile's name; nil when Offstage would refuse the session (`problem`).
    public var profile: String?
    /// `flag`, `env`, `map` or `folder`: the step that chose the profile, or the step whose value was refused.
    public var source: String
    /// Why the session would be refused, in Offstage's words; nil when a profile was chosen.
    public var problem: String?
    /// The last component of the folder the folder and map steps looked at (never the whole path).
    public var folder: String?
    public var map: ProfileMapStatus

    public init(profile: String?, source: String, problem: String?, folder: String?, map: ProfileMapStatus) {
        self.profile = profile
        self.source = source
        self.problem = problem
        self.folder = folder
        self.map = map
    }

    private enum CodingKeys: String, CodingKey {
        case profile, source, problem, folder, map
    }
}
