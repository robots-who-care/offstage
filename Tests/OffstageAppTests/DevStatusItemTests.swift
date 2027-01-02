import Foundation
import HostShell
import RelayWire
import Testing

@testable import Offstage

/// `dev-status-item` (ofs-wfs), wired as `AppController` wires the host commands, over a shell that was never started:
/// no status item is made, so nothing reaches the menu bar and both readings say "there is no status item".
@Suite("Dev status item command")
struct DevStatusItemCommandTests {
    private static let noStatusItem = #""real_reasons":["there is no status item"],"real_shown":false,"shown":false"#

    @MainActor
    private static func commands(hooksAreEnabled: Bool) -> (AppHostCommands, HostShell) {
        let shell = HostShell(stateDirectory: StateDirectory(root: URL(fileURLWithPath: "/nonexistent-offstage-test")), version: "test")
        return (AppHostCommands(shell: shell, version: "test", hooksAreEnabled: { hooksAreEnabled }), shell)
    }

    /// The listener's queue asks off the main thread, and the command waits for the main actor, as in the app.
    private static func ask(_ target: AppHostCommands, _ command: String) async -> String? {
        await Task.detached { target.answer(command: command) }.value
    }

    @Test("hidden, auto and status answer the switch as JSON; hidden and auto say whether they changed it; status changes nothing")
    func answers() async {
        let (target, shell) = await Self.commands(hooksAreEnabled: true)
        #expect(await Self.ask(target, "dev-status-item=status") == #"{"mode":"auto","# + Self.noStatusItem + "}")
        #expect(await Self.ask(target, "dev-status-item=hidden") == #"{"changed":true,"mode":"hidden","# + Self.noStatusItem + "}")
        #expect(await shell.statusItemDevSwitchMode == .hidden)
        #expect(await Self.ask(target, "dev-status-item=hidden") == #"{"changed":false,"mode":"hidden","# + Self.noStatusItem + "}")
        #expect(await Self.ask(target, "dev-status-item=status") == #"{"mode":"hidden","# + Self.noStatusItem + "}")
        #expect(await Self.ask(target, "dev-status-item=auto") == #"{"changed":true,"mode":"auto","# + Self.noStatusItem + "}")
        #expect(await shell.statusItemDevSwitchMode == .auto)
    }

    @Test("anything but hidden, auto or status is refused and changes nothing")
    func unknownArgument() async {
        let (target, shell) = await Self.commands(hooksAreEnabled: true)
        for argument in ["", "Hidden", "shown", "on", "hidden:auto", "auto "] {
            #expect(await Self.ask(target, "dev-status-item=\(argument)") == #"{"error":"dev-status-item takes hidden, auto or status"}"#,
                    "\(argument)")
        }
        #expect(await shell.statusItemDevSwitchMode == .auto)
    }

    @Test("the hook fails closed when the build is not Apple Development signed, and changes nothing")
    func refused() async {
        let (target, shell) = await Self.commands(hooksAreEnabled: false)
        for argument in ["hidden", "auto", "status"] {
            #expect(await Self.ask(target, "dev-status-item=\(argument)") == #"{"error":"dev hooks are disabled in this build"}"#)
        }
        #expect(await shell.statusItemDevSwitchMode == .auto)
    }

    @Test("status carries the switch: the mode, what a reopen goes by, and the app's own reading")
    @MainActor
    func inStatus() throws {
        let shell = HostShell(stateDirectory: StateDirectory(root: URL(fileURLWithPath: "/nonexistent-offstage-test")), version: "test")
        #expect(AppStatusBuilder.statusItemStatus(of: shell)
            == StatusItemStatus(mode: "auto", shown: false, realShown: false, realReasons: ["there is no status item"]))
        shell.setStatusItemDevSwitch(.hidden)
        let status = AppStatusBuilder.statusItemStatus(of: shell)
        #expect(status.mode == "hidden" && !status.shown && status.changed == nil)
        let json = StatusJSON.string(from: status)
        #expect(json == #"{"mode":"hidden","real_reasons":["there is no status item"],"real_shown":false,"shown":false}"#)
        shell.setStatusItemDevSwitch(.auto)
        #expect(AppStatusBuilder.statusItemStatus(of: shell).mode == "auto")
        // The menu's flow (ofs-ly1) reads the same words as the swap's own.
        let swap = StatusMenuSwap(route: .reopened, origin: .submenu, next: .none, motion: .fade, waitingSessions: 0)
        #expect(AppStatusBuilder.swapStatus(swap)
            == MenuSwapStatus(route: "reopened", from: "submenu", next: "none", motion: "fade", waitingSessions: 0))
    }

    @Test("no product path sets the switch: the dev hook is its one caller, and only the shell makes one")
    func onlyTheDevHook() throws {
        let sources = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appending(path: "Sources")
        let root = try FileManager.default.contentsOfDirectory(at: sources, includingPropertiesForKeys: nil)
        let files = root.flatMap { folder -> [URL] in
            let enumerator = FileManager.default.enumerator(at: folder, includingPropertiesForKeys: nil)
            return (enumerator?.allObjects as? [URL] ?? []).filter { $0.pathExtension == "swift" }
        }
        #expect(files.count > 100, "found \(files.count) files")
        var setters: [String] = []
        var makers: [String] = []
        var modeChanges: [String] = []
        for file in files {
            let text = try String(contentsOf: file, encoding: .utf8)
            for line in text.split(separator: "\n") {
                let entry = "\(file.lastPathComponent): \(line.trimmingCharacters(in: .whitespaces))"
                if line.contains("setStatusItemDevSwitch(") { setters.append(entry) }
                if line.contains("StatusItemDevSwitch(") && !line.contains("setStatusItemDevSwitch(") { makers.append(entry) }
                if line.contains("statusItemDevSwitch.set(") || line.contains("forcedToHidden()") { modeChanges.append(entry) }
            }
        }
        // The shell's method and the host command's one call of it.
        #expect(setters.count == 2, "\(setters)")
        #expect(setters.contains { $0.hasPrefix("HostShell.swift:") && $0.contains("public func setStatusItemDevSwitch(") }, "\(setters)")
        #expect(setters.contains { $0.hasPrefix("AppHostCommands.swift:") && $0.contains("shell.setStatusItemDevSwitch(") }, "\(setters)")
        // The shell's own switch; the coordinator only receives it.
        #expect(makers.count == 1 && makers.first?.hasPrefix("HostShell.swift:") == true, "\(makers)")
        // The switch's mode changes in the shell's setter only, and only the switch marks a presence as forced.
        #expect(modeChanges.count == 3, "\(modeChanges)")
        #expect(modeChanges.contains { $0.hasPrefix("HostShell.swift:") && $0.contains("statusItemDevSwitch.set(mode") }, "\(modeChanges)")
        #expect(modeChanges.filter { $0.hasPrefix("StatusItemPresence.swift:") }.count == 2, "\(modeChanges)")
        // The host command that sets it is named for the dev hook.
        let hostCommands = try String(contentsOf: sources.appending(path: "Offstage/AppHostCommands.swift"), encoding: .utf8)
        #expect(hostCommands.contains(#"private static let statusItemPrefix = "dev-status-item=""#))
    }
}
