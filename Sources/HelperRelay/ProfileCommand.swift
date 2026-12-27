import Foundation
import RelayWire

/// The relay's own arguments (ofs-5mq.1): none, or `--profile <name>` (also `--profile=<name>`), as Claude Code passes
/// them from `claude mcp add offstage -- /path/to/offstage-mcp --profile work`.
public enum RelayArguments {
    /// What the arguments asked for. `profile` is the value as given (an empty one counts as unset in the app).
    public struct Parsed: Equatable, Sendable {
        public var profile: String?
    }

    /// The parsed arguments, or nil when they are not the relay's (another command, a missing value, a repeat).
    public static func parse(_ arguments: [String]) -> Parsed? {
        switch arguments.count {
        case 0:
            return Parsed(profile: nil)
        case 1 where arguments[0].hasPrefix("--profile="):
            return Parsed(profile: String(arguments[0].dropFirst("--profile=".count)))
        case 2 where arguments[0] == "--profile":
            return Parsed(profile: arguments[1])
        default:
            return nil
        }
    }

    /// One stderr line per profile value the app will refuse. The app alone chooses the profile and refuses the
    /// session's calls with the full reason; this only makes the mistake visible in Claude Code's MCP log.
    public static func warnings(profileFlag: String?, environment: [String: String]) -> [String] {
        var lines: [String] = []
        if let flag = profileFlag, !flag.isEmpty, ProfileName(flag) == nil {
            lines.append("offstage-mcp: --profile \(ProfileName.quoted(flag)) is not a valid profile name (\(ProfileName.rule)); "
                + "Offstage will refuse this session's tool calls until it is fixed")
        }
        let variable = HelperHello.profileEnvironmentVariable
        if let value = environment[variable], !value.isEmpty, ProfileName(value) == nil,
           profileFlag?.isEmpty ?? true {
            lines.append("offstage-mcp: \(variable) \(ProfileName.quoted(value)) is not a valid profile name (\(ProfileName.rule)); "
                + "Offstage will refuse this session's tool calls until it is fixed")
        }
        return lines
    }
}

/// `offstage-mcp profile [--profile <name>] [--json]`: asks the app which profile a relay started here (this
/// environment, this folder, these arguments) would get, and from which step. Read-only: it attaches nothing and never
/// edits the profile map.
public enum ProfileCommand {
    public struct Options: Equatable, Sendable {
        public var profileFlag: String?
        public var wantsJSON = false
    }

    /// Reads the arguments after `profile`. Nil when one is not recognized.
    public static func parse(_ arguments: [String]) -> Options? {
        var options = Options()
        var rest = arguments[...]
        while let argument = rest.popFirst() {
            switch argument {
            case "--json": options.wantsJSON = true
            case "--profile":
                guard options.profileFlag == nil, let value = rest.popFirst() else { return nil }
                options.profileFlag = value
            case _ where argument.hasPrefix("--profile="):
                guard options.profileFlag == nil else { return nil }
                options.profileFlag = String(argument.dropFirst("--profile=".count))
            default:
                return nil
            }
        }
        return options
    }

    /// Asks the app and prints the answer. Exit code: 0 when a profile would be chosen, 1 when the session would be
    /// refused or the app did not answer (the reason on stderr).
    public static func run(_ options: Options) -> Int32 {
        let hello = HelperHello.forCurrentProcess(profileFlag: options.profileFlag)
        switch AppStatusQuery.fetch(command: ProfilePreview.commandPrefix + WireMessage.encode(hello)) {
        case .failure(let failure):
            return fail(failure.reason)
        case .success(let json):
            guard let preview = try? StatusJSON.decode(ProfilePreview.self, from: json) else {
                return fail("the app answered with something that is not a profile preview: \(json.prefix(300))")
            }
            let text = options.wantsJSON ? StatusJSON.string(from: preview) : render(preview)
            FileHandle.standardOutput.write(Data((text + "\n").utf8))
            return preview.problem == nil ? 0 : 1
        }
    }

    /// The human form.
    public static func render(_ preview: ProfilePreview) -> String {
        var lines: [String] = []
        if let profile = preview.profile {
            lines.append("profile: \(profile)")
            lines.append("from: " + words(for: preview.source, folder: preview.folder))
        } else {
            lines.append("profile: none; Offstage would refuse this session's tool calls")
            lines.append("refused at: " + words(for: preview.source, folder: preview.folder))
            if let problem = preview.problem { lines.append("problem: \(problem)") }
        }
        let map = preview.map
        lines.append("profile map: \(map.state)" + (map.state == ProfileMapStatus.loaded ? ", \(map.entries) usable entries" : ""))
        lines += map.problems.map { "  map problem: \($0)" }
        return lines.joined(separator: "\n")
    }

    private static func words(for source: String, folder: String?) -> String {
        switch source {
        case "flag": "the --profile argument"
        case "env": "the OFFSTAGE_PROFILE environment variable"
        case "map": "the profile map entry covering the project folder" + (folder.map { " (\($0))" } ?? "")
        default: "the project folder's own profile" + (folder.map { " (\($0))" } ?? "")
        }
    }

    private static func fail(_ reason: String) -> Int32 {
        FileHandle.standardError.write(Data("offstage-mcp: \(reason)\n".utf8))
        return 1
    }
}
