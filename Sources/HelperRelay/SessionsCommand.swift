import Foundation
import RelayWire

/// `offstage-mcp sessions [--json]` (ofs-ml8.28): the sessions Offstage's menu lists, for a Shortcut's Run Shell Script
/// action and other scripts, which `status --json` serves poorly (one large object of counters, processes and footprints
/// to dig the sessions out of).
///
/// - Without `--json`: one line per session, in the menu's order, four fields separated by tabs: the Claude session id,
///   the session's name (empty while it has none), its browser profile (empty when Offstage refused to choose one) and
///   its state (`attached` while a Claude Code session is connected, else `detached`). No sessions prints nothing.
/// - With `--json`: the same as an array of objects with the keys `id`, `name`, `profile` and `state`, `null` for a
///   missing name or profile.
///
/// It reads only: the app's status report, the same as `status` asks for. Like every command it starts the app through
/// launchd when it is not running. Exit 0, or 1 with the reason on stderr.
public enum SessionsCommand {
    /// What the command line asked for.
    public struct Options: Equatable, Sendable {
        public var wantsJSON = false
    }

    /// One session as the command prints it.
    public struct Entry: Encodable, Equatable, Sendable {
        public var id: String
        public var name: String?
        public var profile: String?
        public var state: String

        public init(_ session: SessionStatus) {
            id = session.claudeSessionId
            name = session.sessionName
            profile = session.profile
            state = session.state
        }

        public func encode(to encoder: any Encoder) throws {
            var container = encoder.container(keyedBy: CodingKeys.self)
            try container.encode(id, forKey: .id)
            try container.encode(name, forKey: .name)
            try container.encode(profile, forKey: .profile)
            try container.encode(state, forKey: .state)
        }

        private enum CodingKeys: String, CodingKey {
            case id, name, profile, state
        }
    }

    /// Reads the arguments after `sessions`. Nil when one is not recognized.
    public static func parse(_ arguments: [String]) -> Options? {
        switch arguments {
        case []: Options()
        case ["--json"]: Options(wantsJSON: true)
        default: nil
        }
    }

    /// The command's output for a status report, without the final newline: lines, or the JSON array.
    public static func render(_ report: StatusReport, json: Bool) -> String {
        let entries = report.sessions.map(Entry.init)
        guard !json else { return StatusJSON.string(from: entries) }
        return entries.map { [$0.id, $0.name ?? "", $0.profile ?? "", $0.state].joined(separator: "\t") }
            .joined(separator: "\n")
    }

    /// Asks the app for its status report and prints the sessions. Returns the exit code.
    public static func run(_ options: Options) -> Int32 {
        switch AppStatusQuery.fetch(command: StatusReportCommand.plain) {
        case .failure(let failure):
            return fail(failure.reason)
        case .success(let json):
            guard let report = try? StatusJSON.decode(StatusReport.self, from: json) else {
                return fail("the app answered with something that is not a status report: \(json.prefix(300))")
            }
            let text = render(report, json: options.wantsJSON)
            if !text.isEmpty { FileHandle.standardOutput.write(Data((text + "\n").utf8)) }
            return 0
        }
    }

    private static func fail(_ reason: String) -> Int32 {
        FileHandle.standardError.write(Data("offstage-mcp: \(reason)\n".utf8))
        return 1
    }
}
