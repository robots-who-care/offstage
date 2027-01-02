import Foundation
import RelayWire
import Testing

@testable import HelperRelay

/// A scratch home, a Claude configuration folder and a stand-in `claude` on a scratch PATH, all under /private/tmp.
/// Nothing here reaches the real home: `RegisterCommand.run` refuses a test process pointed at it (tested below).
///
/// The stand-in keeps its user-scope entries where the real command does, in `mcpServers` of the configuration's
/// `.claude.json` (through plutil, which keeps a file JSON unless it reads as another format, as a bare `{}` does), and
/// logs each call with its working folder. It handles
/// plain words only, and refuses `mcp get`, which registration must never run.
final class RegisterScratch: @unchecked Sendable {
    let root: URL
    let home: URL
    let config: URL
    let bin: URL
    var settings: URL { config.appendingPathComponent("settings.json") }
    /// The stand-in's and the helper's user-scope server file (the configuration folder is always named here).
    var userConfig: URL { config.appendingPathComponent(".claude.json") }
    var calls: URL { home.appendingPathComponent("standin-calls.log") }
    /// When this file exists, the stand-in's `add` says the entry already exists, as the real one does for an entry
    /// the helper did not see.
    var addSaysExists: URL { home.appendingPathComponent("standin-add-exists") }

    struct Call {
        var arguments: String
        var home: String
        var configDirectory: String
        var workingFolder: String
        var realWorkingFolder: String
        var entriesInWorkingFolder: Int
        var verb: String { arguments.split(separator: " ").dropFirst().first.map(String.init) ?? "" }
    }

    init(withClaude: Bool = true) throws {
        root = URL(fileURLWithPath: "/private/tmp/offstage-register-tests-\(UUID().uuidString)")
        home = root.appendingPathComponent("home")
        config = root.appendingPathComponent("claude-config")
        bin = root.appendingPathComponent("bin")
        for folder in [home, config, bin] { try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true) }
        if withClaude {
            let script = #"""
            #!/bin/zsh
            print -r -- "$*|HOME=$HOME|CLAUDE_CONFIG_DIR=$CLAUDE_CONFIG_DIR|PWD=$PWD|REAL=$(pwd -P)|ENTRIES=$(ls -A | wc -l | tr -d ' ')" >> $HOME/standin-calls.log
            cfg=${CLAUDE_CONFIG_DIR:-$HOME}/.claude.json
            [[ $1 == mcp ]] || exit 2
            case $2 in
              add)
                [[ $3 == --scope && $4 == user && $5 == offstage && $6 == -- ]] || exit 2
                shift 6
                [[ -f $HOME/standin-add-exists ]] && { print "MCP server offstage already exists in user config"; exit 1 }
                [[ -s $cfg ]] || print '{"mcpServers":{}}' > $cfg
                plutil -type mcpServers $cfg >/dev/null 2>&1 || plutil -insert mcpServers -json '{}' $cfg >/dev/null || exit 3
                plutil -type mcpServers.offstage $cfg >/dev/null 2>&1 && { print "MCP server offstage already exists in user config"; exit 1 }
                command=$1; shift
                words=(); for word in "$@"; do words+=("\"$word\""); done
                plutil -insert mcpServers.offstage -json "{\"type\":\"stdio\",\"command\":\"$command\",\"args\":[${(j:,:)words}],\"env\":{}}" $cfg >/dev/null || exit 3
                print "Added stdio MCP server offstage with command: $command $* to user config" ;;
              remove)
                [[ $3 == --scope && $4 == user && $5 == offstage ]] || exit 2
                [[ -f $cfg ]] && plutil -type mcpServers.offstage $cfg >/dev/null 2>&1 || { print 'No MCP server named "offstage" in user scope'; exit 1 }
                plutil -remove mcpServers.offstage $cfg >/dev/null || exit 3
                print "Removed MCP server offstage from user config" ;;
              *) print "the stand-in does not run mcp $2"; exit 2 ;;
            esac
            """#
            let url = bin.appendingPathComponent("claude")
            try script.write(to: url, atomically: true, encoding: .utf8)
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path)
        }
    }

    deinit { try? FileManager.default.removeItem(at: root) }

    var locations: ClaudeLocations {
        ClaudeLocations(home: home.path, configDirectory: config.path, path: bin.path + ":/usr/bin:/bin")
    }

    func writeSettings(_ json: String) throws { try json.write(to: settings, atomically: true, encoding: .utf8) }
    func settingsObject() throws -> NSDictionary {
        try JSONSerialization.jsonObject(with: Data(contentsOf: settings)) as! NSDictionary
    }

    func userConfigObject(at url: URL? = nil) -> [String: Any]? {
        (try? Data(contentsOf: url ?? userConfig)).flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }
    }

    /// Writes a user-scope entry (any JSON object) into `.claude.json`, keeping the file's other keys.
    func setServer(_ entry: [String: Any]) throws {
        var root = userConfigObject() ?? [:]
        var servers = root["mcpServers"] as? [String: Any] ?? [:]
        servers["offstage"] = entry
        root["mcpServers"] = servers
        try JSONSerialization.data(withJSONObject: root).write(to: userConfig)
    }

    func setServer(command: String, arguments: [String]) throws {
        try setServer(["type": "stdio", "command": command, "args": arguments, "env": [String: String]()])
    }

    /// The user-scope entry's command and arguments, or nil when there is none.
    func server(at url: URL? = nil) -> [String]? {
        guard let entry = (userConfigObject(at: url)?["mcpServers"] as? [String: Any])?["offstage"] as? [String: Any] else { return nil }
        return [entry["command"] as? String ?? ""] + (entry["args"] as? [String] ?? [])
    }

    var callLog: [Call] {
        ((try? String(contentsOf: calls, encoding: .utf8)) ?? "").split(separator: "\n").map { line in
            let fields = line.components(separatedBy: "|")
            func value(_ key: String) -> String {
                fields.first { $0.hasPrefix(key + "=") }.map { String($0.dropFirst(key.count + 1)) } ?? ""
            }
            return Call(
                arguments: fields.first ?? "", home: value("HOME"), configDirectory: value("CLAUDE_CONFIG_DIR"),
                workingFolder: value("PWD"), realWorkingFolder: value("REAL"), entriesInWorkingFolder: Int(value("ENTRIES")) ?? -1)
        }
    }
    func callCount(_ verb: String) -> Int { callLog.filter { $0.verb == verb }.count }

    /// Every call ran in its own empty folder under the temporary directory, outside the home folder, since removed.
    func checkWorkingFolders(sourceLocation: SourceLocation = #_sourceLocation) {
        // realpath, not resolvingSymlinksInPath, which drops a leading /private that pwd -P keeps.
        func realPath(_ path: String) -> String {
            guard let resolved = realpath(path, nil) else { return path }
            defer { free(resolved) }
            return String(cString: resolved)
        }
        let temporary = realPath(NSTemporaryDirectory())
        let realHome = realPath(home.path)
        let log = callLog
        #expect(!log.isEmpty, sourceLocation: sourceLocation)
        for call in log {
            #expect(call.realWorkingFolder.hasPrefix(temporary + "/offstage-claude-"), "\(call.realWorkingFolder)", sourceLocation: sourceLocation)
            #expect(call.realWorkingFolder != realHome && !call.realWorkingFolder.hasPrefix(realHome + "/"), sourceLocation: sourceLocation)
            #expect(call.workingFolder.hasSuffix(URL(fileURLWithPath: call.realWorkingFolder).lastPathComponent), "PWD names it too", sourceLocation: sourceLocation)
            #expect(call.entriesInWorkingFolder == 0, sourceLocation: sourceLocation)
            #expect(!FileManager.default.fileExists(atPath: call.realWorkingFolder), "removed after the run", sourceLocation: sourceLocation)
        }
        #expect(Set(log.map(\.realWorkingFolder)).count == log.count, "a new folder for every run", sourceLocation: sourceLocation)
        #expect(callCount("get") == 0, "claude mcp get never runs: it can start the server", sourceLocation: sourceLocation)
    }
}

private final class Lines: @unchecked Sendable {
    var out: [String] = []
    var err: [String] = []
}

private let stable = RegisterCommand.stablePath

private func runRegister(_ scratch: RegisterScratch, _ arguments: [String] = []) -> (Int32, Lines) {
    let lines = Lines()
    let options = RegisterCommand.parseRegister(arguments)!
    let status = RegisterCommand.run(options, locations: scratch.locations, out: { lines.out.append($0) }, err: { lines.err.append($0) })
    return (status, lines)
}

private func runUnregister(_ scratch: RegisterScratch, _ arguments: [String] = []) -> (Int32, Lines) {
    let lines = Lines()
    let options = RegisterCommand.parseUnregister(arguments)!
    let status = RegisterCommand.run(options, locations: scratch.locations, out: { lines.out.append($0) }, err: { lines.err.append($0) })
    return (status, lines)
}

@Suite("offstage-mcp register and unregister (ofs-7cz.6)")
struct RegisterCommandTests {
    @Test("a fresh register adds the user-scope entry and the SessionStart hook, and says what it did")
    func freshRegister() throws {
        let scratch = try RegisterScratch()
        let (status, lines) = runRegister(scratch)
        #expect(status == 0, "\(lines.err)")
        #expect(scratch.server() == [stable])
        #expect(try scratch.settingsObject() == SessionHook.stanza(helperPath: stable) as NSDictionary)
        #expect(lines.out.first == "configuration: hooks in \(scratch.settings.path), MCP servers in \(scratch.userConfig.path) (from CLAUDE_CONFIG_DIR)",
                "the configuration it targets comes first")
        #expect(lines.out.contains { $0.hasPrefix("added: MCP server offstage (user scope)") })
        #expect(lines.out.contains { $0.hasPrefix("added: SessionStart hook in ") })
        #expect(scratch.callLog.allSatisfy { $0.home == scratch.home.path && $0.configDirectory == scratch.config.path },
                "the claude command sees the scratch home and configuration folder")
        scratch.checkWorkingFolders()
    }

    @Test("--profile goes into the entry's arguments; an invalid name is refused before anything changes")
    func profile() throws {
        let scratch = try RegisterScratch()
        #expect(runRegister(scratch, ["--profile", "work"]).0 == 0)
        #expect(scratch.server() == [stable, "--profile", "work"])
        #expect(runRegister(scratch, ["--profile", "work"]).0 == 0 && scratch.callCount("add") == 1, "the same profile again is unchanged")
        let other = try RegisterScratch()
        let (status, lines) = runRegister(other, ["--profile=bad name"])
        #expect(status == 1 && lines.err.first?.contains("not a valid profile name") == true)
        #expect(other.callLog.isEmpty && !FileManager.default.fileExists(atPath: other.settings.path))
    }

    @Test("a second register changes nothing and starts nothing: the entry is read from the file, never through claude mcp get")
    func idempotent() throws {
        let scratch = try RegisterScratch()
        #expect(runRegister(scratch).0 == 0)
        let before = try Data(contentsOf: scratch.settings)
        let (status, lines) = runRegister(scratch)
        #expect(status == 0)
        #expect(try Data(contentsOf: scratch.settings) == before)
        #expect(scratch.callCount("add") == 1 && scratch.callCount("remove") == 0)
        #expect(lines.out.filter { $0.hasPrefix("unchanged:") }.count == 2)
        #expect(runUnregister(scratch).0 == 0)
        scratch.checkWorkingFolders()
    }

    @Test("an existing entry that differs is reported and kept; --replace replaces it")
    func differingEntry() throws {
        let scratch = try RegisterScratch()
        try scratch.setServer(command: "/somewhere/else/offstage-mcp", arguments: ["--profile", "old"])
        let (status, lines) = runRegister(scratch)
        #expect(status == 1)
        #expect(lines.err.contains { $0.contains("already exists and differs") && $0.contains("/somewhere/else/offstage-mcp --profile old") })
        #expect(scratch.server() == ["/somewhere/else/offstage-mcp", "--profile", "old"])
        #expect(!FileManager.default.fileExists(atPath: scratch.settings.path), "nothing was changed, the hook included")
        #expect(scratch.callLog.isEmpty)

        let (replaced, replacedLines) = runRegister(scratch, ["--replace"])
        #expect(replaced == 0, "\(replacedLines.err)")
        #expect(scratch.server() == [stable])
        #expect(try scratch.settingsObject() == SessionHook.stanza(helperPath: stable) as NSDictionary)
        #expect(replacedLines.out.contains { $0.hasPrefix("removed: MCP server offstage") })
        scratch.checkWorkingFolders()
    }

    @Test("an entry of another type, or one that is not an object, is described and differs")
    func otherEntryShapes() throws {
        let scratch = try RegisterScratch()
        try scratch.setServer(["type": "http", "url": "http://127.0.0.1:9/mcp"])
        let (status, lines) = runRegister(scratch)
        #expect(status == 1 && lines.err.contains { $0.contains("a server of type http") })
        #expect(ClaudeCLI.lookup(name: "offstage", in: scratch.userConfig) == .success(.present(.init(type: "http", command: "", arguments: []))))
        try #"{"mcpServers":{"offstage":"odd"}}"#.write(to: scratch.userConfig, atomically: true, encoding: .utf8)
        #expect(runRegister(scratch).0 == 1)
        #expect(runRegister(scratch, ["--replace"]).0 == 0 && scratch.server() == [stable])
        try #"{"mcpServers":{"offstage":{"command":"\#(stable)"}}}"#.write(to: scratch.userConfig, atomically: true, encoding: .utf8)
        #expect(ClaudeCLI.lookup(name: "offstage", in: scratch.userConfig) == .success(.present(.init(type: "stdio", command: stable, arguments: []))),
                "an entry with no type is a stdio one")
    }

    @Test("an entry of the same name in another scope neither hides the user entry nor gets touched")
    func otherScopes() throws {
        let scratch = try RegisterScratch()
        let local: [String: Any] = ["type": "stdio", "command": "/elsewhere/offstage-mcp", "args": [String](), "env": [String: String]()]
        let original: [String: Any] = ["projects": [scratch.home.path: ["mcpServers": ["offstage": local]]], "numStartups": 3]
        try JSONSerialization.data(withJSONObject: original).write(to: scratch.userConfig)
        let (status, lines) = runRegister(scratch)
        #expect(status == 0, "\(lines.err)")
        #expect(scratch.server() == [stable])
        let (again, againLines) = runRegister(scratch)
        #expect(again == 0 && againLines.out.filter { $0.hasPrefix("unchanged:") }.count == 2, "a second register is still idempotent")
        let (removed, removedLines) = runUnregister(scratch)
        #expect(removed == 0 && removedLines.out.contains { $0.hasPrefix("removed: MCP server offstage") }, "the user entry goes")
        #expect(scratch.server() == nil)
        let after = try #require(scratch.userConfigObject())
        #expect(after["numStartups"] as? Int == 3)
        #expect((((after["projects"] as? [String: Any])?[scratch.home.path] as? [String: Any])?["mcpServers"] as? [String: Any])?["offstage"] as? NSDictionary
                == local as NSDictionary, "the local entry stays as it was")
        scratch.checkWorkingFolders()
    }

    @Test("a user configuration file that does not parse, or has mcpServers of the wrong shape, is refused and nothing changes")
    func unreadableUserConfig() throws {
        for content in ["{ not json", "[1]", #"{"mcpServers":[]}"#] {
            let scratch = try RegisterScratch()
            try content.write(to: scratch.userConfig, atomically: true, encoding: .utf8)
            for run in [runRegister, runUnregister] {
                let (status, lines) = run(scratch, [])
                #expect(status == 1, "\(content)")
                #expect(lines.err.first?.contains("nothing was changed") == true && lines.err.first?.contains(".claude.json") == true, "\(content)")
            }
            #expect(scratch.callLog.isEmpty && !FileManager.default.fileExists(atPath: scratch.settings.path))
            #expect(try String(contentsOf: scratch.userConfig, encoding: .utf8) == content)
        }
        let empty = try RegisterScratch()
        try "\n".write(to: empty.userConfig, atomically: true, encoding: .utf8)
        #expect(ClaudeCLI.lookup(name: "offstage", in: empty.userConfig) == .success(.absent))
    }

    @Test("when claude says the entry exists that the file did not show, register says the two may disagree")
    func addDisagrees() throws {
        let scratch = try RegisterScratch()
        try Data().write(to: scratch.addSaysExists)
        let (status, lines) = runRegister(scratch)
        #expect(status == 1)
        #expect(lines.err.contains { $0.contains("already exists in user config") && $0.contains("may use another configuration") })
        #expect(!FileManager.default.fileExists(atPath: scratch.settings.path), "the hook is not added after a failed add")
    }

    @Test("a hook that differs is reported and kept; --replace swaps it without touching other hooks")
    func differingHook() throws {
        let scratch = try RegisterScratch()
        let old = SessionHook.command(helperPath: "/opt/homebrew/Cellar/offstage/1.0/bin/offstage-mcp")
        let mine = #"{"hooks":{"SessionStart":[{"matcher":"x","hooks":[{"type":"command","command":"echo hi"},{"type":"command","command":"\#(old)"}]}]}}"#
        try scratch.writeSettings(mine)
        let (status, lines) = runRegister(scratch)
        #expect(status == 1 && lines.err.contains { $0.contains("hook that differs") })
        #expect(scratch.server() == nil)
        #expect(try scratch.settingsObject() == JSONSerialization.jsonObject(with: Data(mine.utf8)) as! NSDictionary)

        #expect(runRegister(scratch, ["--replace"]).0 == 0)
        let groups = try #require(((scratch.settingsObject()["hooks"] as? NSDictionary)?["SessionStart"]) as? [NSDictionary])
        #expect(groups.count == 2)
        #expect(groups[0]["hooks"] as? [NSDictionary] == [["type": "command", "command": "echo hi"]], "the other hook stays, the old Offstage one goes")
        #expect(groups[1] == SessionHook.group(helperPath: stable) as NSDictionary)
    }

    @Test("a hook with the right command but another matcher or timeout differs, and --replace corrects it")
    func hookMatcherAndTimeout() throws {
        let command = SessionHook.command(helperPath: stable)
        for hooks in [
            #"[{"matcher":"startup|clear","hooks":[{"type":"command","command":"\#(command)","timeout":5}]}]"#,
            #"[{"matcher":"startup|resume|clear|fork","hooks":[{"type":"command","command":"\#(command)"}]}]"#,
            #"[{"matcher":"startup|resume|clear|fork","hooks":[{"type":"command","command":"\#(command)","timeout":60}]}]"#,
        ] {
            let scratch = try RegisterScratch()
            try scratch.writeSettings(#"{"hooks":{"SessionStart":\#(hooks)}}"#)
            let (status, lines) = runRegister(scratch)
            #expect(status == 1 && lines.err.contains { $0.contains("hook that differs") && $0.contains("matcher") && $0.contains("timeout") }, "\(hooks)")
            let (replaced, replacedLines) = runRegister(scratch, ["--replace"])
            #expect(replaced == 0 && replacedLines.out.contains { $0.hasPrefix("removed: 1 Offstage SessionStart hook(s) that differed") }, "\(hooks)")
            #expect(try scratch.settingsObject() == SessionHook.stanza(helperPath: stable) as NSDictionary, "\(hooks)")
            #expect(runRegister(scratch).1.out.filter { $0.hasPrefix("unchanged:") }.count == 2, "\(hooks)")
        }
    }

    @Test("a path inside a Homebrew Cellar, or to a file not named offstage-mcp, is refused, and nothing runs")
    func pathsRefused() throws {
        let scratch = try RegisterScratch()
        let cellar = "/opt/homebrew/Cellar/offstage/1.0/bin/offstage-mcp"
        let (status, lines) = runRegister(scratch, ["--path", cellar])
        #expect(status == 1)
        #expect(lines.err.first?.contains("inside a Homebrew Cellar") == true && lines.err.first?.contains(stable) == true)
        #expect(runUnregister(scratch, ["--path", cellar]).0 == 1)
        let renamed = "/opt/homebrew/bin/offstage-mcp-dev"
        let (renamedStatus, renamedLines) = runRegister(scratch, ["--path", renamed])
        #expect(renamedStatus == 1 && renamedLines.err.first?.contains("not a file named offstage-mcp") == true)
        #expect(runUnregister(scratch, ["--path=\(renamed)"]).0 == 1)
        #expect(scratch.callLog.isEmpty && !FileManager.default.fileExists(atPath: scratch.settings.path))
        #expect(RegisterCommand.pathProblem("relative/offstage-mcp") != nil)
        #expect(RegisterCommand.pathProblem(stable) == nil)
        #expect(RegisterCommand.pathProblem("/private/tmp/a b/offstage-mcp") == nil)
    }

    @Test("unregister removes the entry and the hook stanza and leaves every other key and hook as it was")
    func unregisterRemovesOnlyItsOwn() throws {
        let scratch = try RegisterScratch()
        let original = """
        {"model":"opus","permissions":{"allow":["Bash(ls)"]},"hooks":{
          "PreToolUse":[{"matcher":"Bash","hooks":[{"type":"command","command":"echo pre"}]}],
          "SessionStart":[{"matcher":"startup","hooks":[{"type":"command","command":"echo other"}]}]}}
        """
        try scratch.writeSettings(original)
        #expect(runRegister(scratch).0 == 0)
        #expect(scratch.server() == [stable])
        let (status, lines) = runUnregister(scratch)
        #expect(status == 0, "\(lines.err)")
        #expect(scratch.server() == nil)
        #expect(try scratch.settingsObject() == JSONSerialization.jsonObject(with: Data(original.utf8)) as! NSDictionary)
        #expect(lines.out.contains { $0.hasPrefix("removed: MCP server offstage") } && lines.out.contains { $0.hasPrefix("removed: SessionStart hook") })

        let (again, againLines) = runUnregister(scratch)
        #expect(again == 0 && againLines.out.dropFirst().allSatisfy { $0.hasPrefix("unchanged:") })
        #expect(againLines.out.first?.hasPrefix("configuration: ") == true)
        scratch.checkWorkingFolders()
    }

    @Test("unregister drops the hooks key it created and keeps an entry that is not its own")
    func unregisterTidyAndCareful() throws {
        let scratch = try RegisterScratch()
        #expect(runRegister(scratch).0 == 0)
        #expect(runUnregister(scratch).0 == 0)
        #expect(try scratch.settingsObject() == NSDictionary(), "the file is what it was before register: an empty object")

        try scratch.setServer(command: "/somewhere/else/offstage-mcp", arguments: [])
        let (status, lines) = runUnregister(scratch)
        #expect(status == 0 && scratch.server() == ["/somewhere/else/offstage-mcp"])
        #expect(lines.out.contains { $0.hasPrefix("left alone: MCP server offstage (user scope) runs `/somewhere/else/offstage-mcp`") })
    }

    @Test("a settings file that does not parse, or has hooks of the wrong shape, is refused untouched and nothing else changes")
    func malformedSettings() throws {
        for content in ["{ not json", "[1,2]", #"{"hooks":[]}"#, #"{"hooks":{"SessionStart":{"a":1}}}"#, #"{"hooks":{"SessionStart":[3]}}"#] {
            let scratch = try RegisterScratch()
            try scratch.writeSettings(content)
            for run in [runRegister, runUnregister] {
                let (status, lines) = run(scratch, [])
                #expect(status == 1, "\(content)")
                #expect(lines.err.first?.contains("nothing was changed") == true, "\(content)")
            }
            #expect(try String(contentsOf: scratch.settings, encoding: .utf8) == content)
            #expect(scratch.server() == nil && scratch.callLog.isEmpty)
        }
    }

    @Test("without a claude command on PATH register refuses and prints the command to run")
    func noClaude() throws {
        let scratch = try RegisterScratch(withClaude: false)
        let lines = Lines()
        var locations = scratch.locations
        locations.path = scratch.bin.path
        let status = RegisterCommand.run(RegisterCommand.parseRegister([])!, locations: locations, out: { lines.out.append($0) }, err: { lines.err.append($0) })
        #expect(status == 1 && lines.err.first?.contains("claude mcp add --scope user offstage -- \(stable)") == true)
        #expect(!FileManager.default.fileExists(atPath: scratch.settings.path))
    }

    @Test("a test process pointed at the real home folder or the real Claude folder is refused before anything runs")
    func realHomeGuard() throws {
        try #require(RegisterCommand.runsUnderTests, "the guard recognizes this process as a test")
        let real = RegisterCommand.realHome
        let scratch = try RegisterScratch()
        // The real home is only ever given to realHomeProblem, never to run.
        let viaHome = try #require(RegisterCommand.realHomeProblem(ClaudeLocations(home: real, configDirectory: nil, path: "")))
        #expect(viaHome.contains("real home folder"))
        let viaConfig = RegisterCommand.realHomeProblem(ClaudeLocations(home: scratch.home.path, configDirectory: real + "/.claude", path: ""))
        #expect(viaConfig?.contains("real Claude configuration") == true)
        #expect(RegisterCommand.realHomeProblem(scratch.locations) == nil)
        #expect(RegisterCommand.realHomeProblem(ClaudeLocations(home: real, configDirectory: nil, path: ""), underTests: false) == nil)

        // run checks it first: with the scratch home standing in for the real one, nothing runs and nothing is written.
        let lines = Lines()
        let status = RegisterCommand.run(
            RegisterCommand.parseRegister([])!, locations: scratch.locations, guardedHome: scratch.home.path,
            out: { lines.out.append($0) }, err: { lines.err.append($0) })
        #expect(status == 1 && lines.err.first?.contains("real home folder") == true && lines.out.isEmpty)
        #expect(scratch.callLog.isEmpty && !FileManager.default.fileExists(atPath: scratch.settings.path))
    }

    @Test("without CLAUDE_CONFIG_DIR the hook goes to ~/.claude/settings.json and the entry to ~/.claude.json")
    func defaultSettingsLocation() throws {
        let scratch = try RegisterScratch()
        let locations = ClaudeLocations(home: scratch.home.path, configDirectory: "", path: scratch.locations.path)
        #expect(locations.settingsURL.path == scratch.home.path + "/.claude/settings.json")
        #expect(locations.userConfigURL.path == scratch.home.path + "/.claude.json")
        let lines = Lines()
        let status = RegisterCommand.run(RegisterCommand.parseRegister([])!, locations: locations, out: { lines.out.append($0) }, err: { _ in })
        #expect(status == 0 && FileManager.default.fileExists(atPath: locations.settingsURL.path))
        #expect(scratch.server(at: locations.userConfigURL) == [stable] && scratch.server() == nil)
        #expect(scratch.callLog.allSatisfy { $0.configDirectory.isEmpty })
        #expect(lines.out.first?.hasSuffix("(set CLAUDE_CONFIG_DIR for another Claude Code configuration)") == true)
        #expect(runRegister(scratch).0 == 0, "the configuration folder's own file is separate")
        #expect(RegisterCommand.run(RegisterCommand.parseRegister([])!, locations: locations, out: { _ in }, err: { _ in }) == 0)
        #expect(scratch.callCount("add") == 2)
    }

    @Test("a settings file that is a symbolic link is written through, and the link stays")
    func symbolicLink() throws {
        let scratch = try RegisterScratch()
        let target = scratch.root.appendingPathComponent("dotfiles-settings.json")
        try #"{"model":"x"}"#.write(to: target, atomically: true, encoding: .utf8)
        try FileManager.default.createSymbolicLink(at: scratch.settings, withDestinationURL: target)
        #expect(runRegister(scratch).0 == 0)
        #expect((try? FileManager.default.destinationOfSymbolicLink(atPath: scratch.settings.path)) == target.path)
        #expect(try scratch.settingsObject()["model"] as? String == "x")
        #expect(try scratch.settingsObject()["hooks"] != nil)
    }

    @Test("the arguments parse; anything else is not the command")
    func parsing() {
        #expect(RegisterCommand.parseRegister([])?.profile == nil)
        #expect(RegisterCommand.parseRegister(["--profile", "a", "--replace"]) == .init(profile: "a", replace: true))
        #expect(RegisterCommand.parseRegister(["--profile"]) == nil)
        #expect(RegisterCommand.parseRegister(["--profile", "a", "--profile=b"]) == nil)
        #expect(RegisterCommand.parseRegister(["--bogus"]) == nil)
        #expect(RegisterCommand.parseUnregister(["--path", "/x/offstage-mcp"])?.helperPath == "/x/offstage-mcp")
        #expect(RegisterCommand.parseUnregister(["--replace"]) == nil)
    }
}

/// A hook payload read at once, for `SessionEventCommand.run`.
private func payload(source: String) -> (DispatchTime) -> Data? {
    { _ in Data(#"{"session_id":"hook-session","source":"\#(source)","cwd":"/private/tmp/project"}"#.utf8) }
}

/// What a `SessionEventCommand.run` did: how often it asked for the app, and the event it sent.
private final class HookRun: @unchecked Sendable {
    var checks = 0
    var sent: SessionStartEvent?
    var status: Int32 = -1

    init(source: String?, appAppearsOnCheck: Int?) {
        status = SessionEventCommand.run(
            appIsRunning: {
                checks += 1
                return appAppearsOnCheck.map { checks >= $0 } ?? false
            },
            readPayload: source.map { payload(source: $0) } ?? { _ in nil },
            send: { event, _, _ in
                sent = event
                return .failure(LinkFailure(reason: "a stand-in send"))
            })
    }
}

@Suite("the SessionStart hook definition and its app check (ofs-7cz.6, ofs-faf.25)")
struct SessionHookDefinitionTests {
    @Test("the command quotes what needs it and reads back to the helper's path")
    func commandRoundTrip() {
        #expect(SessionHook.command(helperPath: stable) == "\(stable) session-event")
        let spaced = "/private/tmp/a b/it's/offstage-mcp"
        #expect(SessionHook.helperPath(ofCommand: SessionHook.command(helperPath: spaced)) == spaced)
        #expect(SessionHook.helperPath(ofCommand: "echo session-event") == nil)
        #expect(SessionHook.helperPath(ofCommand: "/bin/other session-event") == nil)
    }

    @Test("the stanza is the matcher group the print script has always shown")
    func stanza() throws {
        let json = try #require(JSONSerialization.jsonObject(with: Data(SessionHook.stanzaJSON(helperPath: stable).utf8)) as? NSDictionary)
        let expected: NSDictionary = ["hooks": ["SessionStart": [[
            "matcher": "startup|resume|clear|fork",
            "hooks": [["type": "command", "command": "\(stable) session-event", "timeout": 5]],
        ]]]]
        #expect(json == expected)
    }

    @Test("the app check matches the app's executable in any bundle location and nothing else")
    func appCheck() {
        #expect(AppRunningCheck.isRunning(among: ["/x/Offstage.app/Contents/MacOS/Offstage"]))
        #expect(AppRunningCheck.isRunning(among: ["/opt/homebrew/opt/offstage/Offstage.app/Contents/MacOS/Offstage"]))
        #expect(!AppRunningCheck.isRunning(among: ["/x/Offstage.app/Contents/MacOS/offstage-mcp", "/usr/bin/true", "/x/NotOffstage.app/Contents/MacOS/Offstage2"]))
        #expect(!AppRunningCheck.isRunning(among: []))
        #expect(!AppRunningCheck.processPaths().isEmpty, "the process table is readable")
    }

    @Test("a clear hook with the app not running looks once and never connects, so a quit app stays quit")
    func clearWithoutApp() {
        let run = HookRun(source: "clear", appAppearsOnCheck: nil)
        #expect(run.status == 0 && run.sent == nil && run.checks == 1)
    }

    @Test("a startup, resume or fork hook waits for an app launchd is starting, then sends")
    func coldStartIsWaitedFor() {
        for source in ["startup", "resume", "fork"] {
            let run = HookRun(source: source, appAppearsOnCheck: 3)
            #expect(run.status == 0 && run.checks == 3, "\(source)")
            #expect(run.sent?.sessionID == "hook-session" && run.sent?.source == source, "\(source)")
        }
    }

    @Test("a startup hook gives up before its budget ends when the app never starts, keeping the answer's reserve")
    func coldStartGivesUp() {
        let started = DispatchTime.now()
        let run = HookRun(source: "startup", appAppearsOnCheck: nil)
        let seconds = Double(DispatchTime.now().uptimeNanoseconds - started.uptimeNanoseconds) / 1e9
        #expect(run.status == 0 && run.sent == nil)
        #expect(run.checks > 5, "it looked again every 50 ms")
        #expect(seconds >= 0.5 && seconds < 0.9, "\(seconds) s: it stops about 0.3 s before the 0.9 s budget ends")
    }

    @Test("a running app gets the event at once; a payload with no session id is dropped before the app is asked")
    func runningAppAndBadPayload() {
        let running = HookRun(source: "clear", appAppearsOnCheck: 1)
        #expect(running.status == 0 && running.checks == 1 && running.sent?.source == "clear")
        let unreadable = HookRun(source: nil, appAppearsOnCheck: 1)
        #expect(unreadable.status == 0 && unreadable.checks == 0 && unreadable.sent == nil)
    }
}
