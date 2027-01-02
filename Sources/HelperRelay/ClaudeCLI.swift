import Foundation

/// The two changes registration makes to Claude Code's user-scope MCP servers, through the `claude` command
/// (`claude mcp add|remove --scope user`), and a read-only look at the entry they would change.
///
/// The look reads the user configuration file, never `claude mcp get`: in a folder Claude Code trusts, `get` checks an
/// existing entry by starting its server, and Offstage's server is the relay, which connects to the app at once and so
/// makes launchd start it. `get` also shows a local-scope or project-scope entry of the same name in place of the
/// user-scope one.
struct ClaudeCLI {
    /// What one run printed (standard output and error together) and its exit status.
    struct Output: Equatable {
        var status: Int32
        var text: String
    }

    /// A user-scope MCP server as the user configuration file holds it.
    struct ServerEntry: Equatable {
        /// `stdio` when the entry names no type.
        var type: String
        var command: String
        var arguments: [String]

        var isStdio: Bool { type.lowercased() == "stdio" }
    }

    enum Lookup: Equatable {
        case absent
        case present(ServerEntry)
    }

    let executable: URL
    /// The environment the command runs with: HOME and CLAUDE_CONFIG_DIR name the Claude Code configuration it edits.
    let environment: [String: String]
    /// The file that holds the user-scope servers (`mcpServers`): `$CLAUDE_CONFIG_DIR/.claude.json`, else `~/.claude.json`.
    let userConfigURL: URL

    /// The first `claude` that is executable in the PATH's folders.
    static func locate(path: String) -> URL? {
        for folder in path.split(separator: ":") {
            let candidate = URL(fileURLWithPath: String(folder)).appendingPathComponent("claude")
            if FileManager.default.isExecutableFile(atPath: candidate.path) { return candidate }
        }
        return nil
    }

    /// Runs the command in a new empty folder under the temporary directory, removed afterward. Claude Code has never
    /// trusted that folder, so nothing it runs starts a server, and the folder has no project or local entries.
    func run(_ arguments: [String]) -> Output {
        let folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("offstage-claude-\(UUID().uuidString)", isDirectory: true)
        do { try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false) } catch {
            return Output(status: 127, text: "cannot make an empty working folder for claude: \(error.localizedDescription)")
        }
        defer { try? FileManager.default.removeItem(at: folder) }
        let process = Process()
        process.executableURL = executable
        process.arguments = arguments
        var environment = environment
        environment["PWD"] = folder.path
        process.environment = environment
        process.currentDirectoryURL = folder
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = pipe
        process.standardInput = FileHandle.nullDevice
        do { try process.run() } catch {
            return Output(status: 127, text: "cannot run \(executable.path): \(error.localizedDescription)")
        }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return Output(status: process.terminationStatus, text: String(decoding: data, as: UTF8.self))
    }

    /// The user-scope entry `name`, read from the user configuration file: absent, present, or why it cannot be read.
    func lookup(name: String) -> Result<Lookup, SettingsFileError> {
        Self.lookup(name: name, in: userConfigURL)
    }

    static func lookup(name: String, in url: URL) -> Result<Lookup, SettingsFileError> {
        let refused = { (what: String) in
            Result<Lookup, SettingsFileError>.failure(SettingsFileError(description: "\(url.path): \(what); nothing was changed"))
        }
        guard FileManager.default.fileExists(atPath: url.path) else { return .success(.absent) }
        let data: Data
        do { data = try Data(contentsOf: url) } catch { return refused("cannot be read (\(error.localizedDescription))") }
        if data.allSatisfy({ [0x20, 0x09, 0x0A, 0x0D].contains($0) }) { return .success(.absent) }
        guard let object = try? JSONSerialization.jsonObject(with: data), let root = object as? [String: Any] else {
            return refused("is not a JSON object Offstage can read (if Claude Code was writing it, run this again)")
        }
        guard let servers = root["mcpServers"] else { return .success(.absent) }
        guard let serversObject = servers as? [String: Any] else { return refused("\"mcpServers\" is not an object") }
        guard let value = serversObject[name] else { return .success(.absent) }
        guard let entry = value as? [String: Any] else {
            return .success(.present(ServerEntry(type: "unreadable", command: "", arguments: [])))
        }
        return .success(.present(ServerEntry(
            type: entry["type"] as? String ?? "stdio",
            command: entry["command"] as? String ?? "",
            arguments: (entry["args"] as? [Any])?.map { $0 as? String ?? "\($0)" } ?? [])))
    }

    static func oneLine(_ text: String) -> String {
        text.split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) }.joined(separator: " ")
    }
}
