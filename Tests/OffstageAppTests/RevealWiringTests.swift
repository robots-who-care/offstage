import AppKit
import Foundation
import HostShell
import MCP
import MCPHost
import MCPTools
import OffstageEngine
import RelayWire
import SPIGuard
import Testing

@testable import Offstage

/// The app's reveal controller (ofs-ml8.3) with stand-ins for the engine, the registry and the shell: nothing is shown, no
/// page exists. It checks the order of what a reveal does (mark, lend, show; take back, unmark), that a refused reveal leaves
/// nothing marked, that the engine's end closes the window, that a reveal works while every session is paused, and that only
/// the menu's row reaches it.
@MainActor
@Suite("Reveal wiring (ofs-ml8.3)", .serialized)
struct RevealWiringTests {
    /// Everything the controller asked of its seams, in order.
    @MainActor
    final class Seen {
        var steps: [String] = []
        var requests: [RevealRequest] = []
        var onEnd: (@MainActor () -> Void)?
        var failure: EngineError?
        var openWindows: Set<String> = []
        var edits: [String] = []
        var revealedWhenLent: Bool?
        /// The engine ends the reveal before it returns (the tab closed at that moment).
        var endsBeforeReturning = false
    }

    private static let session = SessionID("engine-session-1")
    private static let tab = TabID("tab-1")

    private func controller(_ seen: Seen, reveals: SessionReveals, target: RevealTarget? = RevealTarget(engineSession: session, tab: tab))
        -> AppReveal {
        let seams = AppReveal.Seams(
            target: { id in seen.steps.append("target \(id)"); return target },
            reveal: { tab, onEnd throws(EngineError) in
                seen.steps.append("reveal \(tab.rawValue)")
                seen.revealedWhenLent = reveals.isRevealed("claude-a")
                if let failure = seen.failure { throw failure }
                seen.onEnd = onEnd
                if seen.endsBeforeReturning { onEnd() }
                return AppReveal.RevealedPages(session: Self.session, tab: tab, content: NSView(), contentSize: CGSize(width: 800, height: 600),
                                               address: { URL(string: "https://example.test/") })
            },
            conceal: { session in seen.steps.append("conceal \(session.rawValue)") },
            title: { id in "Title of \(id)" },
            present: { request in
                seen.steps.append("present \(request.claudeSessionID)")
                seen.requests.append(request)
                seen.openWindows.insert(request.claudeSessionID)
            },
            bringForward: { id in
                seen.steps.append("forward \(id)")
                return seen.openWindows.contains(id)
            },
            close: { id in
                seen.steps.append("close \(id)")
                seen.openWindows.remove(id)
            },
            refresh: { seen.steps.append("refresh") },
            edit: { session, command in seen.edits.append("\(command.rawValue) \(session.rawValue)") })
        return AppReveal(reveals: reveals, seams: seams, log: { _, _ in })
    }

    @Test("show marks the session before the engine lends its pages, then shows them titled after the session; choosing it again brings it forward")
    func show() async throws {
        let seen = Seen(), reveals = SessionReveals()
        let reveal = controller(seen, reveals: reveals)
        await reveal.show("claude-a")
        #expect(seen.revealedWhenLent == true, "agent actions were refused before any page moved")
        #expect(seen.steps == ["target claude-a", "refresh", "reveal tab-1", "present claude-a", "refresh"])
        let request = try #require(seen.requests.first)
        #expect(request.title == "Title of claude-a" && request.contentSize == CGSize(width: 800, height: 600))
        #expect(request.address() == URL(string: "https://example.test/"))
        #expect(reveals.isRevealed("claude-a") && reveal.isShown("claude-a"))
        seen.steps = []
        await reveal.show("claude-a")
        #expect(seen.steps == ["forward claude-a"], "an open window is brought forward, not revealed again")
    }

    @Test("the person's close takes the pages back, then unmarks the session, so the agent's next action works")
    func personCloses() async throws {
        let seen = Seen(), reveals = SessionReveals()
        let reveal = controller(seen, reveals: reveals)
        await reveal.show("claude-a")
        seen.steps = []
        let request = try #require(seen.requests.first)
        request.onClose()
        #expect(seen.steps == ["conceal engine-session-1", "refresh"])
        #expect(!reveals.isRevealed("claude-a") && !reveal.isShown("claude-a"))
        let caller = CallerIdentity(claudeSessionID: "claude-a", projectDirectory: nil, connectionID: 1)
        #expect(!reveals.refuses(ToolCall(tool: .click, arguments: [:], caller: caller)))
        request.onClose()
        #expect(seen.steps.count == 2, "a second close does nothing")
    }

    @Test("an Edit key the window answered goes to the engine for the shown session, and to nothing once the window closed (ofs-ml8.14)")
    func editKeys() async throws {
        let seen = Seen(), reveals = SessionReveals()
        let reveal = controller(seen, reveals: reveals)
        await reveal.show("claude-a")
        let request = try #require(seen.requests.first)
        let edit = try #require(request.performEdit)
        for command in PersonEditingCommand.allCases { edit(command) }
        #expect(seen.edits == PersonEditingCommand.allCases.map { "\($0.rawValue) engine-session-1" })
        request.onClose()
        edit(.paste)
        #expect(seen.edits.count == PersonEditingCommand.allCases.count, "an edit after the close reached the engine")
    }

    @Test("only the reveal window's edit reaches the engine's revealed edit: one caller, the app's seam")
    func onlyTheWindowEdits() throws {
        let sources = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appending(path: "Sources")
        var callers: [String] = []
        let modules = ["Offstage", "MCPHost", "MCPTools", "MCPHostService", "HostShell", "OffstageEngine", "RelayWire"]
        for module in modules {
            let enumerator = FileManager.default.enumerator(at: sources.appending(path: module), includingPropertiesForKeys: nil)
            for file in (enumerator?.allObjects as? [URL] ?? []) where file.pathExtension == "swift" {
                let text = try String(contentsOf: file, encoding: .utf8)
                for line in text.split(separator: "\n") where line.contains("performRevealedEdit(") || line.contains("lendPersonClipboard(") {
                    callers.append("\(file.lastPathComponent): \(line.trimmingCharacters(in: .whitespaces))")
                }
            }
        }
        #expect(callers.count == 1 && callers.first?.hasPrefix("RevealWiring.swift:") == true, "\(callers)")
    }

    @Test("hide from code takes the pages back and closes the window; the engine's end closes it and unmarks without taking anything back")
    func hideAndEnd() async throws {
        let seen = Seen(), reveals = SessionReveals()
        let reveal = controller(seen, reveals: reveals)
        await reveal.show("claude-a")
        seen.steps = []
        #expect(reveal.hide("claude-a") && !reveal.hide("claude-a"))
        #expect(seen.steps == ["conceal engine-session-1", "refresh", "close claude-a"])
        #expect(!reveals.isRevealed("claude-a"))

        await reveal.show("claude-a")
        seen.steps = []
        let end = try #require(seen.onEnd)
        end()
        #expect(seen.steps == ["close claude-a", "refresh"], "no conceal: the page is gone")
        #expect(!reveals.isRevealed("claude-a") && !reveal.isShown("claude-a"))
        end()
        #expect(seen.steps.count == 2, "a second end does nothing")
    }

    @Test("an engine end that comes before the reveal returns shows nothing and unmarks the session; the next choice reveals again")
    func endedBeforeShown() async throws {
        let seen = Seen(), reveals = SessionReveals()
        seen.endsBeforeReturning = true
        let reveal = controller(seen, reveals: reveals)
        await reveal.show("claude-a")
        #expect(seen.requests.isEmpty && seen.openWindows.isEmpty, "no window around a page that is gone")
        #expect(!reveals.isRevealed("claude-a") && !reveal.isShown("claude-a"), "the agent's actions work again")
        #expect(seen.steps == ["target claude-a", "refresh", "reveal tab-1", "refresh"])

        seen.endsBeforeReturning = false
        seen.steps = []
        await reveal.show("claude-a")
        #expect(seen.requests.count == 1 && reveals.isRevealed("claude-a") && reveal.isShown("claude-a"))
        let end = try #require(seen.onEnd)
        end()
        #expect(!reveals.isRevealed("claude-a") && seen.openWindows.isEmpty, "a later end still closes the window it showed")
    }

    @Test("a refused reveal unmarks the session and shows nothing; a session with no page is not marked at all")
    func refusals() async {
        let seen = Seen(), reveals = SessionReveals()
        seen.failure = .invalidRequest("tab tab-1 still has a call running")
        let reveal = controller(seen, reveals: reveals)
        await reveal.show("claude-a")
        #expect(seen.requests.isEmpty && !reveals.isRevealed("claude-a") && !reveal.isShown("claude-a"))
        #expect(seen.steps == ["target claude-a", "refresh", "reveal tab-1", "refresh"])

        let empty = Seen()
        let noPage = controller(empty, reveals: reveals, target: nil)
        await noPage.show("claude-a")
        #expect(empty.steps == ["target claude-a"] && reveals.snapshot.revealed.isEmpty)
    }

    @Test("a reveal works while every session is paused: pausing stops the agents, not the person")
    func whilePaused() async {
        let seen = Seen(), reveals = SessionReveals()
        let pause = SessionPause()
        pause.set(true)
        let reveal = controller(seen, reveals: reveals)
        await reveal.show("claude-a")
        #expect(seen.requests.count == 1 && reveals.isRevealed("claude-a") && pause.isPaused)
    }

    @Test("only the person reveals: the menu's row and its offstage://reveal link; the host commands and their dev hooks name no reveal")
    func onlyTheMenu() throws {
        let sources = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appending(path: "Sources")
        // Every call of the reveal in the app's modules, outside its own definitions: the app controller's menu handler, its
        // offstage://reveal link (ofs-ml8.28, which does what choosing the row does) and the controller's own engine call,
        // nothing else. (The probe, a separate dev tool, has its own sitting reveal.)
        var callers: [String] = []
        let modules = ["Offstage", "MCPHost", "MCPTools", "MCPHostService", "HostShell", "WebKitEngine", "OffstageEngine", "RelayWire"]
        let files = modules.flatMap { module -> [URL] in
            let folder = sources.appending(path: module)
            let enumerator = FileManager.default.enumerator(at: folder, includingPropertiesForKeys: nil)
            return (enumerator?.allObjects as? [URL] ?? []).filter { $0.pathExtension == "swift" }
        }
        #expect(files.count > 100, "found \(files.count) files")
        for file in files {
            let text = try String(contentsOf: file, encoding: .utf8)
            for line in text.split(separator: "\n") where line.contains(".show(") && line.contains("reveal") {
                callers.append("\(file.lastPathComponent): \(line.trimmingCharacters(in: .whitespaces))")
            }
            for line in text.split(separator: "\n") where line.contains("engine.reveal(") {
                callers.append("\(file.lastPathComponent): \(line.trimmingCharacters(in: .whitespaces))")
            }
        }
        #expect(callers.count == 3, "\(callers)")
        #expect(callers.contains { $0.hasPrefix("AppController.swift:") && $0.contains("setRevealHandler") }, "\(callers)")
        #expect(callers.contains { $0.hasPrefix("AppController.swift:") && $0.contains("reveal: {") && $0.contains("reveal?.show(") },
                "\(callers)")
        #expect(callers.contains { $0.hasPrefix("RevealWiring.swift:") && $0.contains("engine.reveal(") }, "\(callers)")
        // No host command reveals a session: no command's name mentions it, and the file calls none of the ways in (the
        // engine's reveal and conceal, the coordinator's window, the app's reveal controller, the revealed edit). Reading
        // the reveal counts for `app-status` (ofs-925) is allowed.
        let hostCommands = try String(contentsOf: sources.appending(path: "Offstage/AppHostCommands.swift"), encoding: .utf8)
        let commandNames = hostCommands.split(separator: "\n").filter { $0.contains("case ") && $0.contains("\"") }
        #expect(commandNames.count > 10, "found \(commandNames.count) command lines")
        #expect(!commandNames.contains { $0.lowercased().contains("reveal") }, "no host command is named for a reveal")
        for entry in ["reveal(", "conceal(", "showReveal", "AppReveal", "performRevealedEdit", "setRevealHandler", "setRevealed"] {
            #expect(!hostCommands.contains(entry), "AppHostCommands calls \(entry)")
        }
    }
}

/// The reveals in `app-status` (ofs-925): counts from the app's `SessionReveals` and the clipboard gate's loans, never a
/// session id.
@Suite("Reveal status")
struct RevealStatusTests {
    @Test("status counts the sessions shown and the calls their reveal refused, by tool, and carries the gate's paste counts")
    func counts() {
        let reveals = SessionReveals()
        #expect(AppHostCommands.revealStatus(of: reveals).shown == 0)
        reveals.set(true, claudeSession: "claude-a")
        reveals.set(true, claudeSession: "claude-b")
        let caller = CallerIdentity(claudeSessionID: "claude-a", projectDirectory: "/work", connectionID: 1)
        #expect(reveals.refuses(ToolCall(tool: .click, arguments: ["ref": "e1"], caller: caller)))
        #expect(!reveals.refuses(ToolCall(tool: .read, arguments: [:], caller: caller)), "a read is not refused or counted")
        reveals.set(false, claudeSession: "claude-b")
        let status = AppHostCommands.revealStatus(of: reveals)
        #expect(status.shown == 1)
        #expect(status.refusedCalls == 1)
        #expect(status.refusedByTool == ["click": 1])
        #expect(status.personPastes == PasteboardGate.loansMade)
        #expect(status.refusedPasteCommands == PasteboardGate.refusedPasteCommandCount)
        #expect(status.cutShortPastes == PasteboardGate.abandonedLoanCount)
        #expect(!StatusJSON.string(from: status).contains("claude-"), "no session id")
    }
}
