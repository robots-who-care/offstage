import Foundation
import HostShell
import MCP
import MCPTools
import RelayWire
import Synchronization
import Testing

@testable import Offstage

/// A private state folder for one test, under the temporary directory: never the person's own.
private func pauseScratchState() throws -> StateDirectory {
    let base = FileManager.default.temporaryDirectory.appending(path: "offstage-pause-wiring-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
    let state = StateDirectory(root: base.appending(path: "Offstage", directoryHint: .isDirectory))
    try state.prepare()
    return state
}

/// The app's log lines, kept in memory: (line, whether it was an error).
private final class LogLines: Sendable {
    private let lines = Mutex<[(String, Bool)]>([])
    var all: [String] { lines.withLock { $0.map(\.0) } }
    var errors: [String] { lines.withLock { $0.filter(\.1).map(\.0) } }
    var write: @Sendable (String, Bool) -> Void { { line, isError in self.lines.withLock { $0.append((line, isError)) } } }
}

private func call(_ tool: V1Tool, _ arguments: [String: MCP.Value] = [:]) -> ToolCall {
    ToolCall(tool: tool, arguments: arguments, caller: CallerIdentity(claudeSessionID: "claude-pause", projectDirectory: "/work", connectionID: 1))
}

/// The app's pause of every session (ofs-ml8.13): stored in settings.json, read at launch, logged once per change.
@Suite("App pause: stored, read at launch, logged")
struct AppPauseTests {
    @Test("the stored pause is read the first time anything asks, and a pause survives a relaunch: only a resume ends it")
    func persistsAcrossRelaunch() throws {
        let state = try pauseScratchState()
        let log = LogLines()
        let first = AppPause(settings: SettingsStore(stateDirectory: state), log: log.write)
        #expect(!FileManager.default.fileExists(atPath: state.root.appending(path: SettingsStore.fileName).path), "building it reads and writes nothing")
        #expect(!first.pause.isPaused)
        let answer = first.setPaused(true, from: .menu)
        #expect(answer == PauseStatus(paused: true, refusedCalls: 0, refusedSincePaused: 0, refusedByTool: [:], changed: true))
        #expect(log.all == ["pause: every session paused from the status menu"])
        let file = try #require(try JSONSerialization.jsonObject(with: Data(contentsOf: state.root.appending(path: SettingsStore.fileName))) as? [String: Any])
        #expect(file["allSessionsPaused"] as? Bool == true && file["version"] as? Int == 1)

        // A relaunch, as an agent that quit Offstage would cause: a new store and a new pause over the same folder.
        let relaunchLog = LogLines()
        let second = AppPause(settings: SettingsStore(stateDirectory: state), log: relaunchLog.write)
        #expect(relaunchLog.all.isEmpty, "nothing is read until something asks")
        #expect(second.pause.isPaused)
        #expect(second.status().paused)
        #expect(relaunchLog.all == ["pause: every session is still paused, as stored in settings.json; only Resume All Sessions ends it"])
        #expect(second.setPaused(false, from: .menu).changed == true)
        #expect(!AppPause(settings: SettingsStore(stateDirectory: state), log: LogLines().write).pause.isPaused)
    }

    @Test("asking for the state in force changes, stores and logs nothing; a resume logs the calls the pause refused")
    func changesAndCounts() throws {
        let state = try pauseScratchState()
        let log = LogLines()
        let pause = AppPause(settings: SettingsStore(stateDirectory: state), log: log.write)
        #expect(pause.setPaused(false, from: .menu).changed == false)
        #expect(log.all.isEmpty)
        #expect(!FileManager.default.fileExists(atPath: state.root.appending(path: SettingsStore.fileName).path))
        pause.setPaused(true, from: .devHook)
        #expect(pause.setPaused(true, from: .menu).changed == false)
        #expect(pause.pause.refuses(call(.click, ["role": "button", "name": "Save"])))
        #expect(pause.pause.refuses(call(.navigate, ["url": "http://127.0.0.1/"])))
        #expect(!pause.pause.refuses(call(.read)))
        #expect(pause.status() == PauseStatus(paused: true, refusedCalls: 2, refusedSincePaused: 2, refusedByTool: ["click": 1, "navigate": 1]))
        pause.setPaused(false, from: .menu)
        #expect(log.all == ["pause: every session paused from the dev hook",
                            "pause: every session resumed from the status menu; 2 call(s) refused while paused"])
        #expect(pause.status() == PauseStatus(paused: false, refusedCalls: 2, refusedSincePaused: 0, refusedByTool: ["click": 1, "navigate": 1]))
        #expect(!pause.pause.refuses(call(.click)))
        #expect(log.errors.isEmpty)
    }

    @Test("a settings.json that cannot be used starts every session paused (fail closed) and logs why; only a resume ends it, and it replaces the file")
    func unusableFileFailsClosed() throws {
        let damaged: [(contents: String, problem: String)] = [
            ("{not json", "settings.json is not a JSON object"),
            (#"["allSessionsPaused", false]"#, "settings.json is not a JSON object"),
            (#"{"version": 2, "allSessionsPaused": false}"#, #"settings.json's "version" is not 1"#),
        ]
        for (contents, problem) in damaged {
            let state = try pauseScratchState()
            try state.write(Data(contents.utf8), named: SettingsStore.fileName)
            let log = LogLines()
            let pause = AppPause(settings: SettingsStore(stateDirectory: state), log: log.write)
            #expect(log.all.isEmpty, "nothing is read until something asks")
            #expect(pause.pause.isPaused, "\(contents)")
            #expect(pause.pause.refuses(call(.click, ["role": "button", "name": "Save"])))
            #expect(!pause.pause.refuses(call(.read)))
            #expect(pause.status() == PauseStatus(paused: true, refusedCalls: 1, refusedSincePaused: 1, refusedByTool: ["click": 1]))
            #expect(log.errors == ["pause: every session is paused, since the stored pause cannot be read: \(problem); only Resume All Sessions ends it"],
                    "\(contents)")
            #expect(log.all.count == 1, "logged once, not at every read")

            // The file fixed by hand does not end the pause: it was read once, at launch.
            try state.write(Data(#"{"version": 1, "allSessionsPaused": false}"#.utf8), named: SettingsStore.fileName)
            #expect(pause.pause.isPaused)

            // Resume All Sessions ends it and stores the resume, so a relaunch starts unpaused.
            try state.write(Data(contents.utf8), named: SettingsStore.fileName)
            #expect(pause.setPaused(false, from: .menu).changed == true)
            #expect(!pause.pause.isPaused)
            let file = try #require(try JSONSerialization.jsonObject(with: Data(contentsOf: state.root.appending(path: SettingsStore.fileName))) as? [String: Any])
            #expect(file["allSessionsPaused"] as? Bool == false && file["version"] as? Int == 1)
            #expect(log.all.last == "pause: every session resumed from the status menu; 1 call(s) refused while paused")
            let relaunchLog = LogLines()
            #expect(!AppPause(settings: SettingsStore(stateDirectory: state), log: relaunchLog.write).pause.isPaused)
            #expect(relaunchLog.all.isEmpty)
        }
    }

    @Test("a settings.json the app cannot read at all starts every session paused; a missing one (a first run) does not")
    func unreadableFileFailsClosed() throws {
        let state = try pauseScratchState()
        let url = state.root.appending(path: SettingsStore.fileName)
        // A link whose target is gone is a problem, not a first run.
        try FileManager.default.createSymbolicLink(at: url, withDestinationURL: state.root.appending(path: "gone.json"))
        let log = LogLines()
        #expect(AppPause(settings: SettingsStore(stateDirectory: state), log: log.write).pause.isPaused)
        #expect(log.errors.count == 1)
        #expect(log.errors.first?.hasPrefix("pause: every session is paused, since the stored pause cannot be read: settings.json cannot be read (") == true)

        try FileManager.default.removeItem(at: url)
        let firstRunLog = LogLines()
        #expect(!AppPause(settings: SettingsStore(stateDirectory: state), log: firstRunLog.write).pause.isPaused)
        #expect(firstRunLog.all.isEmpty)
    }

    @Test("a pause that cannot be stored still applies until Offstage quits, and the log says so")
    func unstorable() {
        let log = LogLines()
        let pause = AppPause(settings: SettingsStore(stateDirectory: StateDirectory(root: URL(fileURLWithPath: "/nonexistent-offstage-pause-test"))),
                             log: log.write)
        #expect(pause.setPaused(true, from: .menu).paused)
        #expect(pause.pause.isPaused)
        #expect(log.errors.count == 1)
        #expect(log.errors.first?.hasPrefix("pause: could not store the pause in settings.json (") == true)
        #expect(log.errors.first?.hasSuffix("); it applies until Offstage quits") == true)
        #expect(log.all.last == "pause: every session paused from the status menu")
    }
}

/// `dev-pause` (ofs-ml8.13), wired as `AppController` wires it, over a scratch settings folder.
@MainActor
@Suite("Dev pause command")
struct DevPauseCommandTests {
    private static func commands(hooksAreEnabled: Bool, pause: AppPause?) -> AppHostCommands {
        AppHostCommands(
            shell: HostShell(stateDirectory: StateDirectory(root: URL(fileURLWithPath: "/nonexistent-offstage-test")), version: "test"),
            version: "test", hooksAreEnabled: { hooksAreEnabled }, pause: pause)
    }

    @Test("on, off and status answer the pause as JSON; on and off say whether they changed it, and store it")
    func answers() throws {
        let state = try pauseScratchState()
        let pause = AppPause(settings: SettingsStore(stateDirectory: state), log: LogLines().write)
        let target = Self.commands(hooksAreEnabled: true, pause: pause)
        #expect(target.answer(command: "dev-pause=status") == #"{"paused":false,"refused_by_tool":{},"refused_calls":0,"refused_since_paused":0}"#)
        #expect(target.answer(command: "dev-pause=on") == #"{"changed":true,"paused":true,"refused_by_tool":{},"refused_calls":0,"refused_since_paused":0}"#)
        #expect(pause.pause.isPaused)
        #expect(SettingsStore(stateDirectory: state).current.allSessionsPaused, "stored as the menu stores it")
        #expect(target.answer(command: "dev-pause=on") == #"{"changed":false,"paused":true,"refused_by_tool":{},"refused_calls":0,"refused_since_paused":0}"#)
        _ = pause.pause.refuses(call(.press, ["key": "Enter"]))
        #expect(target.answer(command: "dev-pause=status") == #"{"paused":true,"refused_by_tool":{"press":1},"refused_calls":1,"refused_since_paused":1}"#)
        #expect(target.answer(command: "dev-pause=off") == #"{"changed":true,"paused":false,"refused_by_tool":{"press":1},"refused_calls":1,"refused_since_paused":0}"#)
        #expect(!pause.pause.isPaused)
        #expect(!SettingsStore(stateDirectory: state).current.allSessionsPaused)
    }

    @Test("anything but on, off or status is refused and changes nothing")
    func unknownArgument() throws {
        let pause = AppPause(settings: SettingsStore(stateDirectory: try pauseScratchState()), log: LogLines().write)
        let target = Self.commands(hooksAreEnabled: true, pause: pause)
        for argument in ["", "ON", "resume", "on:off"] {
            #expect(target.answer(command: "dev-pause=\(argument)") == #"{"error":"dev-pause takes on, off or status"}"#, "\(argument)")
        }
        #expect(!pause.pause.isPaused)
    }

    @Test("the hook fails closed when the build is not Apple Development signed, and an app without a pause says so")
    func refused() throws {
        let pause = AppPause(settings: SettingsStore(stateDirectory: try pauseScratchState()), log: LogLines().write)
        let release = Self.commands(hooksAreEnabled: false, pause: pause)
        for argument in ["on", "off", "status"] {
            #expect(release.answer(command: "dev-pause=\(argument)") == #"{"error":"dev hooks are disabled in this build"}"#)
        }
        #expect(!pause.pause.isPaused)
        #expect(Self.commands(hooksAreEnabled: true, pause: nil).answer(command: "dev-pause=on") == #"{"error":"this app has no pause"}"#)
    }
}
