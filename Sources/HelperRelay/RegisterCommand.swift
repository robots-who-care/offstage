import Darwin
import Foundation
import RelayWire

/// Where Claude Code keeps its user configuration, and the environment its command runs in.
public struct ClaudeLocations: Equatable, Sendable {
    public var home: String
    /// `CLAUDE_CONFIG_DIR`, when set and not empty.
    public var configDirectory: String?
    public var path: String

    public init(home: String, configDirectory: String?, path: String) {
        self.home = home
        self.configDirectory = configDirectory.flatMap { $0.isEmpty ? nil : $0 }
        self.path = path
    }

    /// The locations of this process's environment.
    public static func current(environment: [String: String] = ProcessInfo.processInfo.environment) -> ClaudeLocations {
        ClaudeLocations(
            home: environment["HOME"].flatMap { $0.isEmpty ? nil : $0 } ?? NSHomeDirectory(),
            configDirectory: environment["CLAUDE_CONFIG_DIR"],
            path: environment["PATH"] ?? "/usr/bin:/bin")
    }

    /// The `settings.json` that holds the user's hooks.
    var settingsURL: URL {
        URL(fileURLWithPath: configDirectory ?? (home as NSString).appendingPathComponent(".claude"))
            .appendingPathComponent("settings.json")
    }

    /// The `.claude.json` that holds the user-scope MCP servers: in the configuration folder when one is named, else in
    /// the home folder.
    var userConfigURL: URL {
        URL(fileURLWithPath: configDirectory ?? home).appendingPathComponent(".claude.json")
    }

    /// The environment for the `claude` command: this process's, with HOME and CLAUDE_CONFIG_DIR as named here.
    func commandEnvironment(base: [String: String] = ProcessInfo.processInfo.environment) -> [String: String] {
        var environment = base
        environment["HOME"] = home
        environment["PATH"] = path
        if let configDirectory { environment["CLAUDE_CONFIG_DIR"] = configDirectory } else { environment.removeValue(forKey: "CLAUDE_CONFIG_DIR") }
        return environment
    }
}

/// `offstage-mcp register [--profile <name>] [--replace] [--path <helper>]` and `offstage-mcp unregister [--path <helper>]`.
///
/// Homebrew cannot write to `~/.claude`, so the helper registers itself: the user-scope MCP server `offstage` through
/// `claude mcp add --scope user offstage -- <path> [--profile <name>]`, and the `SessionStart` hook (`SessionHook`) into
/// the user's `settings.json`, the one thing the CLI cannot do. The helper's path is the stable one,
/// `/opt/homebrew/bin/offstage-mcp`, never a path inside a Homebrew Cellar, which changes at every upgrade, and its file
/// is always named `offstage-mcp`, the name a hook is recognized by.
///
/// Nothing is changed unless everything can be: both the settings file and the existing server entry are checked first.
/// The entry is read from the user configuration file (`ClaudeCLI.lookup`), so nothing starts the relay, which would
/// start the app.
/// A second run changes nothing. An existing entry or hook that differs is reported, and only `--replace` replaces it.
/// `unregister` removes exactly the server entry and the hook stanza at that path, and nothing else.
public enum RegisterCommand {
    public static let stablePath = "/opt/homebrew/bin/offstage-mcp"
    public static let serverName = "offstage"

    public struct Options: Equatable, Sendable {
        public var profile: String?
        public var replace = false
        public var helperPath = RegisterCommand.stablePath
        /// Set by `parseUnregister`.
        var isUnregister = false
    }

    /// The arguments after `register`, or nil when one is not recognized.
    public static func parseRegister(_ arguments: [String]) -> Options? {
        var options = Options()
        var rest = arguments[...]
        while let argument = rest.popFirst() {
            switch argument {
            case "--replace": options.replace = true
            case "--profile":
                guard let value = rest.popFirst(), options.profile == nil else { return nil }
                options.profile = value
            case "--path":
                guard let value = rest.popFirst() else { return nil }
                options.helperPath = value
            case _ where argument.hasPrefix("--profile="):
                guard options.profile == nil else { return nil }
                options.profile = String(argument.dropFirst("--profile=".count))
            case _ where argument.hasPrefix("--path="):
                options.helperPath = String(argument.dropFirst("--path=".count))
            default: return nil
            }
        }
        return options
    }

    /// The arguments after `unregister`, or nil when one is not recognized.
    public static func parseUnregister(_ arguments: [String]) -> Options? {
        var options = Options()
        options.isUnregister = true
        var rest = arguments[...]
        while let argument = rest.popFirst() {
            switch argument {
            case "--path":
                guard let value = rest.popFirst() else { return nil }
                options.helperPath = value
            case _ where argument.hasPrefix("--path="):
                options.helperPath = String(argument.dropFirst("--path=".count))
            default: return nil
            }
        }
        return options
    }

    /// The path refused as a place to register, with the reason, or nil when it is acceptable.
    static func pathProblem(_ path: String) -> String? {
        guard path.hasPrefix("/") else { return "\(path) is not an absolute path" }
        if path.split(separator: "/").contains("Cellar") {
            return "\(path) is inside a Homebrew Cellar, which changes at every upgrade; register the stable path \(stablePath) instead"
        }
        guard (path as NSString).lastPathComponent == "offstage-mcp" else {
            return "\(path) is not a file named offstage-mcp, the name by which register and unregister find their SessionStart hook"
        }
        return nil
    }

    // MARK: - Running

    /// True in a test process, which must never reach the person's real Claude Code configuration.
    static var runsUnderTests: Bool {
        let environment = ProcessInfo.processInfo.environment
        let process = ProcessInfo.processInfo.processName
        return environment["XCTestConfigurationFilePath"] != nil || environment["XCTestBundlePath"] != nil
            || environment["SWIFT_TESTING_ENABLED"] != nil || process == "xctest" || process.hasPrefix("swiftpm-testing-helper")
            || CommandLine.arguments[0].contains(".xctest")
    }

    /// The person's real home folder, from the account database and not the environment.
    static var realHome: String {
        getpwuid(getuid()).map { String(cString: $0.pointee.pw_dir) } ?? NSHomeDirectory()
    }

    /// Why a run must not go ahead, when a test process points at the real home (or the real Claude folder).
    static func realHomeProblem(_ locations: ClaudeLocations, underTests: Bool = runsUnderTests, realHome: String = realHome) -> String? {
        guard underTests else { return nil }
        let real = URL(fileURLWithPath: realHome).resolvingSymlinksInPath().path
        let home = URL(fileURLWithPath: locations.home).resolvingSymlinksInPath().path
        let config = locations.configDirectory.map { URL(fileURLWithPath: $0).resolvingSymlinksInPath().path }
        let insideReal = { (path: String) in path == real || path.hasPrefix(real + "/") }
        // A scratch folder under the real home would be fine for the filesystem, but the claude command's own files
        // (the home's .claude.json) are found from HOME, so only a HOME of a different folder is safe.
        if home == real { return "a test must not register against the real home folder" }
        if let config, config == real + "/.claude" || (insideReal(config) && !insideReal(home)) {
            return "a test must not register against the real Claude configuration folder"
        }
        return nil
    }

    /// Runs `register` or `unregister`. Returns the exit status: 0 done (or nothing to do), 1 refused or failed, 64 usage.
    public static func run(
        _ options: Options, locations: ClaudeLocations = .current(),
        out: (String) -> Void = { print($0) }, err: (String) -> Void = { FileHandle.standardError.write(Data(($0 + "\n").utf8)) }
    ) -> Int32 {
        run(options, locations: locations, guardedHome: realHome, out: out, err: err)
    }

    /// `run` with the home folder a test process must not reach named, so tests can check the refusal without the real one.
    static func run(
        _ options: Options, locations: ClaudeLocations, guardedHome: String, out: (String) -> Void, err: (String) -> Void
    ) -> Int32 {
        if let problem = realHomeProblem(locations, realHome: guardedHome) {
            err("offstage-mcp: refused: \(problem)")
            return 1
        }
        if let problem = pathProblem(options.helperPath) {
            err("offstage-mcp: refused: \(problem)")
            return 1
        }
        if let profile = options.profile, ProfileName(profile) == nil {
            err("offstage-mcp: --profile \(ProfileName.quoted(profile)) is not a valid profile name (\(ProfileName.rule))")
            return 1
        }
        let settings: ClaudeSettingsFile
        do { settings = try ClaudeSettingsFile.load(at: locations.settingsURL) } catch {
            err("offstage-mcp: refused: \(error)")
            return 1
        }
        guard let claudeURL = ClaudeCLI.locate(path: locations.path) else {
            err("offstage-mcp: refused: the claude command is not on PATH, so Offstage cannot edit Claude Code's MCP servers. "
                + (options.isUnregister ? "Run: claude mcp remove --scope user \(serverName)" : "Run: claude mcp add --scope user \(serverName) -- \(wantedWords(options).joined(separator: " "))")
                + " and then run this again.")
            return 1
        }
        out("configuration: hooks in \(locations.settingsURL.path), MCP servers in \(locations.userConfigURL.path)"
            + (locations.configDirectory == nil ? " (set CLAUDE_CONFIG_DIR for another Claude Code configuration)" : " (from CLAUDE_CONFIG_DIR)"))
        let claude = ClaudeCLI(executable: claudeURL, environment: locations.commandEnvironment(), userConfigURL: locations.userConfigURL)
        return options.isUnregister
            ? unregister(options, claude: claude, settings: settings, out: out, err: err)
            : register(options, claude: claude, settings: settings, out: out, err: err)
    }

    private static func describe(_ entry: ClaudeCLI.ServerEntry) -> String {
        entry.isStdio ? ([entry.command] + entry.arguments).joined(separator: " ") : "a server of type \(entry.type)"
    }

    private static func describe(_ hook: ClaudeSettingsFile.Found) -> String {
        "`\(hook.command)` (matcher \(hook.matcher ?? "none"), timeout \(hook.timeout.map(String.init) ?? "none"))"
    }

    private static func wantedWords(_ options: Options) -> [String] {
        [options.helperPath] + (options.profile.map { ["--profile", $0] } ?? [])
    }

    private static func register(
        _ options: Options, claude: ClaudeCLI, settings original: ClaudeSettingsFile, out: (String) -> Void, err: (String) -> Void
    ) -> Int32 {
        var settings = original
        let wanted = wantedWords(options)
        let hookCommand = SessionHook.command(helperPath: options.helperPath)

        // Plan: look at both, change nothing yet.
        enum ServerPlan { case unchanged, add, replace(ClaudeCLI.ServerEntry) }
        let serverPlan: ServerPlan
        switch claude.lookup(name: serverName) {
        case .failure(let failure):
            err("offstage-mcp: refused: \(failure)")
            return 1
        case .success(.absent):
            serverPlan = .add
        case .success(.present(let entry)):
            if entry.isStdio, entry.command == options.helperPath, entry.arguments == Array(wanted.dropFirst()) {
                serverPlan = .unchanged
            } else {
                serverPlan = .replace(entry)
            }
        }

        let found: [ClaudeSettingsFile.Found]
        do { found = try settings.offstageHooks() } catch {
            err("offstage-mcp: refused: \(error)")
            return 1
        }
        let hookCurrent = found.count == 1 && found[0].isCurrent(helperPath: options.helperPath)
        let hookDiffers = !found.isEmpty && !hookCurrent

        if !options.replace {
            var conflicts: [String] = []
            if case .replace(let entry) = serverPlan {
                conflicts.append("the MCP server \(serverName) already exists and differs: it runs `\(describe(entry))`, not `\(wanted.joined(separator: " "))`")
            }
            if hookDiffers {
                conflicts.append("the settings file already has an Offstage SessionStart hook that differs: "
                    + found.map(describe).joined(separator: ", ")
                    + ", not `\(hookCommand)` (matcher \(SessionHook.matcher), timeout \(SessionHook.timeout))")
            }
            if !conflicts.isEmpty {
                for conflict in conflicts { err("offstage-mcp: \(conflict)") }
                err("offstage-mcp: nothing was changed; run `offstage-mcp register --replace` to replace what differs")
                return 1
            }
        }

        if !FileManager.default.isExecutableFile(atPath: options.helperPath) {
            out("warning: there is no executable at \(options.helperPath) yet; the entry will not start until there is")
        }

        // Apply.
        switch serverPlan {
        case .unchanged:
            out("unchanged: MCP server \(serverName) (user scope) already runs \(wanted.joined(separator: " "))")
        case .add, .replace:
            if case .replace(let entry) = serverPlan {
                let removed = claude.run(["mcp", "remove", "--scope", "user", serverName])
                guard removed.status == 0 else {
                    err("offstage-mcp: could not remove the existing entry: \(ClaudeCLI.oneLine(removed.text)); nothing else was changed")
                    return 1
                }
                out("removed: MCP server \(serverName) (user scope), which ran `\(describe(entry))`")
            }
            let added = claude.run(["mcp", "add", "--scope", "user", serverName, "--"] + wanted)
            guard added.status == 0 else {
                let disagreement = added.text.contains("already exists")
                    ? " (Offstage found no such entry in \(claude.userConfigURL.path); the claude command may use another configuration)" : ""
                err("offstage-mcp: claude mcp add failed: \(ClaudeCLI.oneLine(added.text))\(disagreement)")
                return 1
            }
            out("added: MCP server \(serverName) (user scope): \(wanted.joined(separator: " "))")
        }

        if hookCurrent {
            out("unchanged: SessionStart hook in \(settings.url.path) already runs `\(hookCommand)`")
        } else {
            do {
                if hookDiffers {
                    try settings.removeHooks(found)
                    out("removed: \(found.count) Offstage SessionStart hook(s) that differed from \(settings.url.path): "
                        + found.map(describe).joined(separator: ", "))
                }
                try settings.addHook(helperPath: options.helperPath)
                try settings.write()
                out("added: SessionStart hook in \(settings.url.path) (matcher \(SessionHook.matcher)): \(hookCommand)")
            } catch {
                err("offstage-mcp: \(error)")
                return 1
            }
        }
        return 0
    }

    private static func unregister(
        _ options: Options, claude: ClaudeCLI, settings original: ClaudeSettingsFile, out: (String) -> Void, err: (String) -> Void
    ) -> Int32 {
        var settings = original
        let hookCommand = SessionHook.command(helperPath: options.helperPath)
        let found: [ClaudeSettingsFile.Found]
        do { found = try settings.offstageHooks() } catch {
            err("offstage-mcp: refused: \(error)")
            return 1
        }
        let ours = found.filter { $0.command == hookCommand }

        var removeServer = false
        switch claude.lookup(name: serverName) {
        case .failure(let failure):
            err("offstage-mcp: refused: \(failure)")
            return 1
        case .success(.absent):
            out("unchanged: no user-scope MCP server \(serverName)")
        case .success(.present(let entry)):
            if entry.isStdio, entry.command == options.helperPath {
                removeServer = true
            } else {
                out("left alone: MCP server \(serverName) (user scope) runs `\(describe(entry))`, not \(options.helperPath)")
            }
        }

        if removeServer {
            let removed = claude.run(["mcp", "remove", "--scope", "user", serverName])
            guard removed.status == 0 else {
                err("offstage-mcp: claude mcp remove failed: \(ClaudeCLI.oneLine(removed.text))")
                return 1
            }
            out("removed: MCP server \(serverName) (user scope)")
        }

        if ours.isEmpty {
            out("unchanged: no SessionStart hook for `\(hookCommand)` in \(settings.url.path)")
        } else {
            do {
                try settings.removeHooks(ours)
                try settings.write()
                out("removed: SessionStart hook `\(hookCommand)` from \(settings.url.path)")
            } catch {
                err("offstage-mcp: \(error)")
                return 1
            }
        }
        let others = found.filter { $0.command != hookCommand }
        for other in others { out("left alone: a SessionStart hook `\(other.command)`, which another path's register added") }
        return 0
    }

    /// `offstage-mcp hook-stanza [<helper path>]`: prints the hook stanza as JSON and installs nothing.
    public static func printStanza(_ arguments: [String], out: (String) -> Void = { print($0) }) -> Int32 {
        guard arguments.count <= 1 else { return 64 }
        out(SessionHook.stanzaJSON(helperPath: arguments.first ?? stablePath))
        return 0
    }
}
