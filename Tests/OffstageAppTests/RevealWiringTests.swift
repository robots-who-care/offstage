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
import WebKitEngine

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
        /// The engine reports a wait for a running call before it answers (ofs-2wl), and `whileWaiting` runs then.
        var waitsForStep = false
        var whileWaiting: (@MainActor () -> Void)?
        /// The note timers asked for, run by the test.
        var timers: [(delay: Duration, body: @MainActor () -> Void)] = []
        /// What the session window asked of the app (ofs-0rs).
        var answers: [String] = []
        var turnedOff: [String] = []
        var tabsAskedFor: [SessionID] = []
    }

    private static let session = SessionID("engine-session-1")
    private static let tab = TabID("tab-1")

    private func controller(_ seen: Seen, reveals: SessionReveals, target: RevealTarget? = RevealTarget(engineSession: session, tab: tab))
        -> AppReveal {
        let seams = AppReveal.Seams(
            target: { id in seen.steps.append("target \(id)"); return target },
            reveal: { tab, onEnd, onWaiting throws(EngineError) in
                seen.steps.append("reveal \(tab.rawValue)")
                if seen.waitsForStep { onWaiting(); seen.whileWaiting?() }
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
            edit: { session, command in seen.edits.append("\(command.rawValue) \(session.rawValue)") },
            after: { delay, body in seen.timers.append((delay, body)) },
            answer: { id, choice in seen.answers.append("\(id) \(choice)") },
            turnOffReadOnly: { id in seen.turnedOff.append(id) },
            tabs: { session in
                seen.tabsAskedFor.append(session)
                return [RevealTab(id: "tab-1", title: "Pay", url: URL(string: "https://example.test/pay")),
                        RevealTab(id: "tab-2", title: nil, url: nil, openedBy: "tab-1")]
            })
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

    @Test("while the engine waits for a running call the row says so, and a reveal that cannot happen says why for 30 s (ofs-2wl)")
    func rowNotes() async throws {
        let seen = Seen(), reveals = SessionReveals()
        let reveal = controller(seen, reveals: reveals)
        // A wait that ends well: the note shows meanwhile and is gone once the window is up, leaving no entry behind.
        seen.waitsForStep = true
        var whileWaiting: [SessionRevealNote?] = []
        seen.whileWaiting = { whileWaiting.append(reveal.note(for: "claude-a")) }
        await reveal.show("claude-a")
        #expect(whileWaiting == [.waitingForStep])
        #expect(reveal.note(for: "claude-a") == nil && seen.timers.isEmpty, "no timer for a note that went on its own")
        #expect(reveal.notes.isEmpty, "a note that went leaves no entry")
        _ = reveal.hide("claude-a")
        // A wait that gives up at its deadline: nothing is shown, the row says why until the timer runs.
        seen.failure = WebKitEngine.callWaitRefusal(Self.tab, after: .seconds(15))
        seen.steps = []
        await reveal.show("claude-a")
        #expect(!seen.steps.contains("present claude-a") && !reveals.isRevealed("claude-a"))
        let failed = SessionRevealNote.couldNotShow(reason: "the agent's step is still running")
        #expect(reveal.note(for: "claude-a") == failed)
        #expect(failed.text == "Could not show: the agent's step is still running")
        #expect(seen.timers.map(\.delay) == [.seconds(30)])
        // A new attempt clears the note at once, and its entry with it.
        seen.failure = nil
        seen.waitsForStep = false
        await reveal.show("claude-a")
        #expect(reveal.note(for: "claude-a") == nil && reveal.notes.isEmpty)
        _ = reveal.hide("claude-a")
        // A failure after the wait ended (the tab closed meanwhile, so the page could not be brought live) is not the
        // agent's step: the plain reason. The first note's timer then does nothing to this newer note.
        let stale = seen.timers.removeFirst()
        seen.waitsForStep = true
        seen.failure = .invalidRequest("the page could not be brought live to show it: it is not in the session window")
        await reveal.show("claude-a")
        let plain = SessionRevealNote.couldNotShow(reason: "the page could not be shown")
        #expect(whileWaiting.last == .waitingForStep && reveal.note(for: "claude-a") == plain)
        seen.steps = []
        stale.body()
        #expect(reveal.note(for: "claude-a") == plain && seen.steps.isEmpty, "an old note's timer left the newer note alone")
        // A failure that was not a wait names no running step either, and its timer ends the note, refreshes the menu and
        // leaves no entry.
        seen.waitsForStep = false
        seen.failure = .invalidRequest("the session has no live page to show")
        await reveal.show("claude-a")
        #expect(reveal.note(for: "claude-a") == plain)
        seen.steps = []
        let latest = try #require(seen.timers.last)
        latest.body()
        #expect(reveal.note(for: "claude-a") == nil && seen.steps == ["refresh"] && reveal.notes.isEmpty)
    }

    @Test("the person's close takes the pages back, then, once the window says how it was closed, unmarks the session, so the agent's next action works")
    func personCloses() async throws {
        let seen = Seen(), reveals = SessionReveals(leaseWait: .zero)
        let reveal = controller(seen, reveals: reveals)
        await reveal.show("claude-a")
        seen.steps = []
        let request = try #require(seen.requests.first)
        let caller = CallerIdentity(claudeSessionID: "claude-a", projectDirectory: nil, connectionID: 1)
        request.onClose()
        #expect(seen.steps == ["conceal engine-session-1"] && !reveal.isShown("claude-a"))
        #expect(reveals.isRevealed("claude-a"), "marked until the window says how it was closed, so a handoff can end with that")
        let handedBack = try #require(request.handedBack)
        handedBack()
        #expect(seen.steps == ["conceal engine-session-1", "refresh"], "no second conceal and no close: the window took itself down")
        #expect(!reveals.isRevealed("claude-a") && !reveals.refuses(ToolCall(tool: .click, arguments: [:], caller: caller)))
        request.onClose()
        handedBack()
        #expect(seen.steps.count == 2, "a second close does nothing")
    }

    @Test("a close the window never says more about still ends on the main actor's next turn: the agent is never kept out")
    func closeWithoutResult() async throws {
        let seen = Seen(), reveals = SessionReveals()
        let reveal = controller(seen, reveals: reveals)
        await reveal.show("claude-a")
        let request = try #require(seen.requests.first)
        request.onClose()
        #expect(reveals.isRevealed("claude-a"))
        #expect(reveals.isRevealed("claude-a"), "still marked right after the close, within the same turn")
        await Task.yield()
        #expect(!reveals.isRevealed("claude-a") && seen.steps.last == "refresh", "unmarked after one main-actor turn")
        // The result arriving late finds nothing to do; a new reveal works.
        request.handedBack?()
        await reveal.show("claude-a")
        #expect(seen.requests.count == 2 && reveals.isRevealed("claude-a"))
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

    @Test("the session window's answers, Turn Off Read-Only and Tabs reach the app's seams for the shown session; without a handoff controller its handoff seams are empty (ofs-0rs)")
    func sessionWindowSeams() async throws {
        let seen = Seen(), reveals = SessionReveals()
        let reveal = controller(seen, reveals: reveals)
        await reveal.show("claude-a")
        let request = try #require(seen.requests.first)
        let answer = try #require(request.answer)
        answer(7, .allowOnce)
        answer(8, .deny)
        #expect(seen.answers == ["7 allowOnce", "8 deny"])
        let turnOff = try #require(request.turnOffReadOnly)
        turnOff()
        #expect(seen.turnedOff == ["claude-a"], "read-only is turned off for the Claude session shown")
        let listTabs = try #require(request.tabs)
        let tabs = listTabs()
        #expect(seen.tabsAskedFor == [Self.session], "the tabs of the engine session lent")
        #expect(tabs.map(\.id) == ["tab-1", "tab-2"] && tabs.last?.openedBy == "tab-1")
        #expect(request.handoff == nil && request.showTab == nil && request.couldNotDoIt == nil,
                "no handoff card, the tabs outside the window dimmed and no Couldn't Do It without the seams")
        #expect(request.heldFacts?() == nil && request.handedBack != nil && request.focusChanged != nil)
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
