import Foundation
import MCP
import OffstageEngine
import RelayWire
import Testing
@testable import MCPHost
@testable import MCPTools

/// A session the person has open in a reveal window (ofs-ml8.3), through the real registry, router, contract handler and
/// steps handler over a scripted engine: its agent's actions are refused with "human active" and nothing reaching a page (at
/// once here: the rig's human lease has no wait; `HumanLeaseTests` covers the wait), reads still run, other sessions are not touched, a steps call is refused whole or at its next action step, and
/// after the hide everything works again on the same tab.
@Suite("Reveal: the tools")
struct RevealToolTests {
    private static let origin = "http://127.0.0.1:18461"
    private let pageA = PageEngine.Page(url: URL(string: "\(Self.origin)/targeting.html")!, title: "Fixture targeting", text: "fx-targeting")
    private let pageB = PageEngine.Page(url: URL(string: "\(Self.origin)/nav-target.html")!, title: "Fixture target", text: "fx-target")

    /// One call of each tool, with arguments a real call would carry; tabs once per action.
    private static func calls(tab: TabID, other: URL) -> [(V1Tool, [String: Value])] {
        [
            (.navigate, ["url": .string(other.absoluteString)]),
            (.read, [:]),
            (.click, ["role": "button", "name": "Save"]),
            (.dialog, ["action": "accept"]),
            (.fill, ["fields": [["role": "textbox", "name": "Work email", "value": "fx@example.test"]]]),
            (.press, ["key": "Enter"]),
            (.wait, ["timeMs": 1]),
            (.evaluate, ["script": "return 1"]),
            (.fetch, ["url": .string(other.absoluteString)]),
            (.steps, ["steps": [["tool": "read"]]]),
            (.tabs, ["action": "list"]),
            (.tabs, ["action": "select", "tab": .string(tab.rawValue)]),
            (.tabs, ["action": "new", "url": .string(other.absoluteString)]),
            (.tabs, ["action": "close", "tab": .string(tab.rawValue)]),
            (.screenshot, [:]),
            (.signIn, [:]),
            (.fillTotp, [:]),
            (.requestHuman, ["reason": "a captcha"]),
            (.close, [:]),
        ]
    }

    /// Marks the session revealed as a step returns, as if the person chose its row while the call ran.
    private struct RevealingRunner: ToolRunning {
        let inner: any ToolRunning
        let reveals: SessionReveals
        let session: String
        let during: V1Tool

        func run(_ call: ToolCall) async throws -> ToolReply {
            let reply = try await inner.run(call)
            if call.tool == during { reveals.set(true, claudeSession: session) }
            return reply
        }
    }

    /// The registry's gate, which holds the next call it admits once armed until the test releases it, as a gate still
    /// deciding would.
    private actor ParkingGate: SessionCallGate {
        let inner: any SessionCallGate
        private var armed = false
        private var parked: CheckedContinuation<Void, Never>?
        private var arrival: CheckedContinuation<Void, Never>?

        init(inner: any SessionCallGate) { self.inner = inner }

        func arm() { armed = true }

        func admit(_ caller: CallerIdentity) async throws {
            if armed {
                armed = false
                await withCheckedContinuation { continuation in
                    parked = continuation
                    arrival?.resume()
                    arrival = nil
                }
            }
            try await inner.admit(caller)
        }

        func takeNotices(for caller: CallerIdentity) async -> [String] { await inner.takeNotices(for: caller) }

        /// Returns once a call is held.
        func waitUntilParked() async {
            guard parked == nil else { return }
            await withCheckedContinuation { arrival = $0 }
        }

        func release() {
            parked?.resume()
            parked = nil
        }
    }

    private struct Rig {
        let engine = PageEngine()
        let registry: SessionRegistry
        let caller: CallerIdentity
        let other: CallerIdentity
        let reveals = SessionReveals(leaseWait: .zero)
        let pause = SessionPause()
        let gate: ParkingGate
        let handler: StepsToolHandler

        init(revealingDuring tool: V1Tool? = nil) {
            let ledger = AttachmentLedger()
            registry = SessionRegistry(engine: engine, ledger: ledger)
            let attachment = ledger.attach(.fake(session: "claude-shown", reconnect: false))
            caller = CallerIdentity(claudeSessionID: "claude-shown", projectDirectory: "/work", connectionID: attachment.connectionID)
            let second = ledger.attach(.fake(session: "claude-other", reconnect: false))
            other = CallerIdentity(claudeSessionID: "claude-other", projectDirectory: "/work", connectionID: second.connectionID)
            let router = ToolRouter.standard(engine: engine, tabs: registry)
            var runner: any ToolRunning = router
            if let tool { runner = RevealingRunner(inner: router, reveals: reveals, session: "claude-shown", during: tool) }
            gate = ParkingGate(inner: registry)
            handler = StepsToolHandler(around: ContractToolHandler(
                runner: runner, contract: ResponseContract(redaction: RedactionSet()), gate: gate, pause: pause, reveals: reveals))
        }

        func call(_ tool: V1Tool, _ arguments: [String: Value], as who: CallerIdentity? = nil) async throws -> (text: String, isError: Bool) {
            let result = try await handler.handle(ToolCall(tool: tool, arguments: arguments, caller: who ?? caller))
            let text = result.content.compactMap { if case .text(let text, _, _) = $0 { text } else { nil } }.joined(separator: "\n")
            return (text, result.isError)
        }

        func openTab(on page: PageEngine.Page, as who: CallerIdentity? = nil) async throws -> TabID {
            await engine.serve(page)
            let (text, isError) = try await call(.tabs, ["action": "new", "url": .string(page.url.absoluteString)], as: who)
            #expect(!isError, "\(text)")
            return TabID(String(text.prefix { $0 != ":" }))
        }

        func pageCalls() async -> [Int] {
            [await engine.performs.count, await engine.reads.count, await engine.settles.count, await engine.noticeTakes,
             await engine.evaluations.count, await engine.conditionWaits.count, await engine.tabsOpened,
             await engine.screenshots.count, await engine.answerCount, await engine.loadWatches]
        }

        func tabs() async throws -> [String] {
            try await registry.listTabs(for: caller).map { "\($0.id) \($0.url ?? "-")" }
        }
    }

    private static func step(_ tool: String, _ arguments: [String: Value]? = nil) -> Value {
        var object: [String: Value] = ["tool": .string(tool)]
        if let arguments { object["arguments"] = .object(arguments) }
        return .object(object)
    }

    private static let clicked = PageEngine.ScriptedAction(result: .success(ActionOutcome(summary: "clicked", route: .spi)))

    @Test("the refusal begins with its kind, says nothing was done, that reading works, and not to retry until the window closes")
    func refusalText() {
        #expect(SessionReveals.refusal == "human active: the person is using this session in a window they opened from Offstage's "
            + "menu bar icon. Nothing was done. Reading the page still works. Wait for them to close the window, or ask them; "
            + "retrying an action gets the same answer until then.")
    }

    @Test("the store marks sessions, counts refusals by tool, never refuses a call without a session, and reads are never refused")
    func store() {
        let reveals = SessionReveals()
        let shown = CallerIdentity(claudeSessionID: "a", projectDirectory: nil, connectionID: 1)
        let anonymous = CallerIdentity(claudeSessionID: nil, projectDirectory: nil, connectionID: 2)
        #expect(!reveals.isRevealed("a"))
        #expect(reveals.set(true, claudeSession: "a") && !reveals.set(true, claudeSession: "a"))
        #expect(reveals.refuses(ToolCall(tool: .click, arguments: [:], caller: shown)))
        #expect(!reveals.refuses(ToolCall(tool: .read, arguments: [:], caller: shown)))
        #expect(!reveals.refuses(ToolCall(tool: .click, arguments: [:], caller: anonymous)))
        #expect(reveals.snapshot == SessionReveals.Snapshot(revealed: ["a"], refusedCalls: 1, refusedByTool: ["click": 1]))
        #expect(reveals.set(false, claudeSession: "a") && !reveals.set(false, claudeSession: "a"))
        #expect(!reveals.refuses(ToolCall(tool: .click, arguments: [:], caller: shown)))
    }

    @Test("while revealed every action is refused at once with nothing reaching a page, reads run, and after the hide the click lands on the same tab")
    func everyToolWhileRevealed() async throws {
        let rig = Rig()
        await rig.engine.serve(pageB)
        let tab = try await rig.openTab(on: pageA)
        let tabsBefore = try await rig.tabs()
        rig.reveals.set(true, claudeSession: "claude-shown")
        var refused: [String: Int] = [:]
        for (tool, arguments) in Self.calls(tab: tab, other: pageB.url) {
            let before = await rig.pageCalls()
            let started = ContinuousClock.now
            let (text, isError) = try await rig.call(tool, arguments)
            let elapsed = ContinuousClock.now - started
            let label = "\(tool.rawValue) \(arguments)"
            switch PauseClass.of(tool, arguments: arguments) {
            case .action:
                #expect(isError && text == SessionReveals.refusal, "\(label): \(text)")
                #expect(await rig.pageCalls() == before, "\(label) reached the engine")
                #expect(elapsed < .milliseconds(100), "\(label) took \(elapsed)")
                refused[tool.rawValue, default: 0] += 1
            case .read:
                #expect(!text.hasPrefix("human active:"), "\(label) was refused: \(text)")
            }
        }
        #expect(try await rig.tabs() == tabsBefore, "no tab opened, closed or moved")
        #expect(await rig.engine.performs.count == 0 && rig.reveals.snapshot.refusedByTool == refused)
        #expect(rig.pause.snapshot.refusedCalls == 0, "the pause did not refuse them")

        // The person closes the window.
        rig.reveals.set(false, claudeSession: "claude-shown")
        await rig.engine.script([Self.clicked])
        let (text, isError) = try await rig.call(.click, ["role": "button", "name": "Save", "tab": .string(tab.rawValue)])
        #expect(!isError, "\(text)")
        #expect(await rig.engine.performs.count == 1, "the click went through on the same tab once hidden")
    }

    @Test("a call the gate holds while the person opens the window is refused when the gate lets it go, with nothing reaching the page; after the hide it lands")
    func parkedInTheGate() async throws {
        let rig = Rig()
        let tab = try await rig.openTab(on: pageA)
        await rig.engine.script([Self.clicked])
        await rig.gate.arm()
        let click = Task { try await rig.call(.click, ["role": "button", "name": "Save", "tab": .string(tab.rawValue)]) }
        await rig.gate.waitUntilParked()
        rig.reveals.set(true, claudeSession: "claude-shown")
        await rig.gate.release()
        let (text, isError) = try await click.value
        #expect(isError && text == SessionReveals.refusal, "\(text)")
        #expect(await rig.engine.performs.count == 0, "the click never reached the page")
        #expect(rig.reveals.snapshot.refusedByTool == ["click": 1], "refused and counted once")

        rig.reveals.set(false, claudeSession: "claude-shown")
        let (after, failed) = try await rig.call(.click, ["role": "button", "name": "Save", "tab": .string(tab.rawValue)])
        #expect(!failed, "\(after)")
        #expect(await rig.engine.performs.count == 1)
    }

    @Test("the engine's refusal for a revealed session reads as the handler's")
    func engineRefusalText() {
        #expect(EngineToolCall.message(for: .humanActive) == SessionReveals.refusal)
        #expect(SecretActionFailure.reduced(.humanActive) == .humanActive, "a secret fill keeps the words: they carry no text")
    }

    @Test("another session's agent is not touched while one session is revealed")
    func otherSessionsWork() async throws {
        let rig = Rig()
        let otherTab = try await rig.openTab(on: pageA, as: rig.other)
        rig.reveals.set(true, claudeSession: "claude-shown")
        await rig.engine.script([Self.clicked])
        let (text, isError) = try await rig.call(.click, ["role": "button", "name": "Save", "tab": .string(otherTab.rawValue)], as: rig.other)
        #expect(!isError, "\(text)")
        #expect(await rig.engine.performs.count == 1)
    }

    @Test("ten reveal and hide cycles: refused while shown, working after each hide, on the same tab")
    func cycles() async throws {
        let rig = Rig()
        let tab = try await rig.openTab(on: pageA)
        for cycle in 1...10 {
            rig.reveals.set(true, claudeSession: "claude-shown")
            let (refusedText, refused) = try await rig.call(.click, ["role": "button", "name": "Save", "tab": .string(tab.rawValue)])
            #expect(refused && refusedText == SessionReveals.refusal, "cycle \(cycle)")
            #expect(try await rig.call(.read, ["tab": .string(tab.rawValue)]).isError == false, "cycle \(cycle): a read works")
            rig.reveals.set(false, claudeSession: "claude-shown")
            await rig.engine.script([Self.clicked])
            let (text, isError) = try await rig.call(.click, ["role": "button", "name": "Save", "tab": .string(tab.rawValue)])
            #expect(!isError, "cycle \(cycle): \(text)")
        }
        #expect(await rig.engine.performs.count == 10)
        #expect(rig.reveals.snapshot.refusedByTool == ["click": 10])
    }

    @Test("a steps call is refused whole while revealed; one running when the reveal begins stops at its next action step")
    func steps() async throws {
        let rig = Rig(revealingDuring: .click)
        let tab = try await rig.openTab(on: pageA)
        await rig.engine.script([Self.clicked, Self.clicked])
        let click = Self.step("click", ["role": "button", "name": "Save"])
        let (text, isError) = try await rig.call(.steps, ["steps": [click, Self.step("read"), click], "tab": .string(tab.rawValue)])
        #expect(isError, "\(text)")
        #expect(text.contains(SessionReveals.refusal), "the third step met the refusal: \(text)")
        #expect(await rig.engine.performs.count == 1, "the second click never reached the page")
        #expect(rig.reveals.isRevealed("claude-shown"))
        let before = await rig.pageCalls()
        let (whole, refused) = try await rig.call(.steps, ["steps": [Self.step("read")]])
        #expect(refused && whole == SessionReveals.refusal, "\(whole)")
        #expect(await rig.pageCalls() == before)
    }

    @Test("no tool reveals a session: the surface has no reveal tool, and tool calls never mark one")
    func noToolReveals() async throws {
        #expect(!V1Tool.allCases.map(\.rawValue).contains { $0.lowercased().contains("reveal") })
        let rig = Rig()
        await rig.engine.serve(pageB)
        let tab = try await rig.openTab(on: pageA)
        for (tool, arguments) in Self.calls(tab: tab, other: pageB.url) where tool != .close {
            _ = try await rig.call(tool, arguments)
        }
        #expect(rig.reveals.snapshot.revealed.isEmpty, "only the person's choice in the menu marks a session")
    }
}
