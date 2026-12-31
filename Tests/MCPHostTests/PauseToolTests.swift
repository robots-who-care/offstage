import Foundation
import MCP
import OffstageEngine
import RelayWire
import Synchronization
import Testing
@testable import MCPHost
@testable import MCPTools

/// The person's pause of every session (ofs-ml8.13) through the real registry, router, contract handler and steps handler
/// over a scripted engine: every tool of the surface is classified as an action or a read, every action is refused at
/// once with nothing reaching a page, reads still run, a steps call is refused whole or stops at a step boundary, a call
/// already running finishes, and the refusals are counted. `Tests/WebKitEngineTests/PauseToolPageTests.swift` checks a
/// real page in a hidden tab.
@Suite("Pause all sessions: the tools")
struct PauseToolTests {
    private static let origin = "http://127.0.0.1:18461"
    private let pageA = PageEngine.Page(url: URL(string: "\(Self.origin)/targeting.html")!, title: "Fixture targeting", text: "fx-targeting")
    private let pageB = PageEngine.Page(url: URL(string: "\(Self.origin)/nav-target.html")!, title: "Fixture target", text: "fx-target")

    /// Every tool's class while paused. Adding a tool to `V1Tool` without a line here fails `everyToolIsClassified`, and
    /// `PauseClass.of` does not build without a case for it.
    static let expectedClasses: [V1Tool: PauseClass] = [
        .navigate: .action, .read: .read, .click: .action, .dialog: .action, .upload: .action, .fill: .action, .press: .action,
        .wait: .read, .evaluate: .action, .fetch: .action, .requests: .read, .steps: .action, .tabs: .read, .screenshot: .read, .console: .read,
        .pdf: .read, .signIn: .action,
        .fillTotp: .action, .requestHuman: .action, .close: .action,
    ]

    /// One call of each tool, with arguments a real call would carry; tabs once per action.
    private static func calls(tab: TabID, other: URL) -> [(V1Tool, [String: Value])] {
        [
            (.navigate, ["url": .string(other.absoluteString)]),
            (.navigate, ["action": "reload"]),
            (.read, [:]),
            (.read, ["mode": "snapshot"]),
            (.click, ["role": "button", "name": "Save"]),
            (.dialog, ["action": "accept"]),
            (.upload, ["paths": ["/private/tmp/offstage-upload-fixture.txt"]]),
            (.fill, ["fields": [["role": "textbox", "name": "Work email", "value": "fx@example.test"]]]),
            (.press, ["key": "Enter"]),
            (.wait, ["timeMs": 1]),
            (.evaluate, ["script": "return 1"]),
            (.fetch, ["url": .string(other.absoluteString)]),
            (.requests, [:]),
            (.requests, ["mark": true]),
            (.requests, ["detail": 1]),
            (.steps, ["steps": [["tool": "read"]]]),
            (.tabs, [:]),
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

    /// Runs one step's tool, then turns the pause on as it returns, as if the person chose Pause Agents while the
    /// call ran.
    private struct PausingRunner: ToolRunning {
        let inner: any ToolRunning
        let pause: SessionPause
        let during: V1Tool

        func run(_ call: ToolCall) async throws -> ToolReply {
            let reply = try await inner.run(call)
            if call.tool == during { pause.set(true) }
            return reply
        }
    }

    private struct Rig {
        let engine = PageEngine()
        let registry: SessionRegistry
        let caller: CallerIdentity
        let pause = SessionPause()
        let handler: StepsToolHandler

        init(pausingDuring tool: V1Tool? = nil) {
            let ledger = AttachmentLedger()
            registry = SessionRegistry(engine: engine, ledger: ledger)
            let attachment = ledger.attach(.fake(session: "claude-pause", reconnect: false))
            caller = CallerIdentity(claudeSessionID: "claude-pause", projectDirectory: "/work", connectionID: attachment.connectionID)
            let router = ToolRouter.standard(engine: engine, tabs: registry)
            let pause = pause
            var runner: any ToolRunning = router
            if let tool { runner = PausingRunner(inner: router, pause: pause, during: tool) }
            handler = StepsToolHandler(around: ContractToolHandler(
                runner: runner, contract: ResponseContract(redaction: RedactionSet()), gate: registry, pause: pause))
        }

        func call(_ tool: V1Tool, _ arguments: [String: Value]) async throws -> (text: String, isError: Bool) {
            let result = try await handler.handle(ToolCall(tool: tool, arguments: arguments, caller: caller))
            let text = result.content.compactMap { if case .text(let text, _, _) = $0 { text } else { nil } }.joined(separator: "\n")
            return (text, result.isError)
        }

        func openTab(on page: PageEngine.Page) async throws -> TabID {
            await engine.serve(page)
            let (text, isError) = try await call(.tabs, ["action": "new", "url": .string(page.url.absoluteString)])
            #expect(!isError, "\(text)")
            return TabID(String(text.prefix { $0 != ":" }))
        }

        /// Everything the engine has been asked to do to pages, or to open, so far.
        func pageCalls() async -> [Int] {
            [await engine.performs.count, await engine.reads.count, await engine.settles.count, await engine.noticeTakes,
             await engine.evaluations.count, await engine.conditionWaits.count, await engine.tabsOpened,
             await engine.screenshots.count, await engine.answerCount, await engine.loadWatches]
        }

        /// The session's tabs and the page each shows.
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

    // MARK: The classification

    @Test("every tool of the surface is classified as an action or a read, and the table is the one documented")
    func everyToolIsClassified() {
        #expect(Set(Self.expectedClasses.keys) == Set(V1Tool.allCases), "a tool is missing from the pause table")
        for tool in V1Tool.allCases {
            #expect(PauseClass.of(tool, arguments: [:]) == Self.expectedClasses[tool], "\(tool.rawValue)")
        }
        #expect(PauseClass.allCases == [.action, .read])
    }

    @Test("tabs is a read for list (the default) and select, and an action for new, close, an unknown action and a malformed one")
    func tabsByAction() {
        let reads: [Value?] = [nil, .null, "list", "select"]
        for action in reads {
            #expect(PauseClass.of(.tabs, arguments: action.map { ["action": $0] } ?? [:]) == .read, "\(String(describing: action))")
        }
        for action: Value in ["new", "close", "List", "open", 3, ["list"]] {
            #expect(PauseClass.of(.tabs, arguments: ["action": action]) == .action, "\(action)")
        }
    }

    // MARK: The pause store

    @Test("the stored pause is read once, the first time anything asks; set says whether it changed; refusals are counted by tool")
    func store() {
        let reads = Mutex(0)
        let pause = SessionPause(initiallyPaused: {
            reads.withLock { $0 += 1 }
            return true
        })
        #expect(reads.withLock { $0 } == 0, "building it reads nothing")
        #expect(pause.isPaused)
        #expect(pause.isPaused && pause.snapshot.isPaused)
        #expect(reads.withLock { $0 } == 1)
        let caller = CallerIdentity(claudeSessionID: "s", projectDirectory: nil, connectionID: 1)
        #expect(pause.refuses(ToolCall(tool: .click, arguments: [:], caller: caller)))
        #expect(pause.refuses(ToolCall(tool: .click, arguments: [:], caller: caller)))
        #expect(!pause.refuses(ToolCall(tool: .read, arguments: [:], caller: caller)))
        #expect(pause.refuses(ToolCall(tool: .tabs, arguments: ["action": "new"], caller: caller)))
        #expect(pause.snapshot == SessionPause.Snapshot(isPaused: true, refusedCalls: 3, refusedSincePaused: 3, refusedByTool: ["click": 2, "tabs": 1]))
        let (before, changed) = pause.set(false)
        #expect(changed && before.refusedSincePaused == 3)
        #expect(!pause.set(false).changed)
        #expect(!pause.refuses(ToolCall(tool: .click, arguments: [:], caller: caller)))
        #expect(pause.snapshot == SessionPause.Snapshot(isPaused: false, refusedCalls: 3, refusedSincePaused: 0, refusedByTool: ["click": 2, "tabs": 1]))
        #expect(pause.set(true).changed)
        #expect(pause.snapshot.refusedSincePaused == 0, "a new pause counts its own refusals")
        #expect(!SessionPause().isPaused, "off by default")
        #expect(reads.withLock { $0 } == 1)
    }

    @Test("the refusal begins with its kind, says nothing was done, and tells the agent not to retry until the person resumes")
    func refusalText() {
        #expect(SessionPause.refusal == "paused: the person paused agents from Offstage's menu bar icon. Nothing was done. "
            + "Wait for them to choose Resume Agents, or ask them; retrying gets the same answer until then.")
    }

    // MARK: Every tool while paused

    @Test("while paused every action of every tool is refused at once with nothing reaching a page, reads still run, and resuming lets the click through")
    func everyToolWhilePaused() async throws {
        let rig = Rig()
        await rig.engine.serve(pageB)
        let tab = try await rig.openTab(on: pageA)
        let tabsBefore = try await rig.tabs()
        rig.pause.set(true)
        var refused: [String: Int] = [:]
        for (tool, arguments) in Self.calls(tab: tab, other: pageB.url) {
            let expected = PauseClass.of(tool, arguments: arguments)
            let before = await rig.pageCalls()
            let started = ContinuousClock.now
            let (text, isError) = try await rig.call(tool, arguments)
            let elapsed = ContinuousClock.now - started
            let label = "\(tool.rawValue) \(arguments)"
            switch expected {
            case .action:
                #expect(isError, "\(label): \(text)")
                #expect(text == SessionPause.refusal, "\(label): \(text)")
                #expect(await rig.pageCalls() == before, "\(label) reached the engine")
                #expect(elapsed < .milliseconds(100), "\(label) took \(elapsed)")
                refused[tool.rawValue, default: 0] += 1
            case .read:
                #expect(!text.hasPrefix("paused:"), "\(label) was refused: \(text)")
            }
        }
        #expect(try await rig.tabs() == tabsBefore, "no tab opened, closed or moved")
        let performs = await rig.engine.performs.count, evaluations = await rig.engine.evaluations.count
        let answers = await rig.engine.answerCount
        #expect(performs == 0 && evaluations == 0 && answers == 0)
        #expect(rig.pause.snapshot.refusedByTool == refused)
        #expect(Set(refused.keys) == Set(Self.expectedClasses.filter { $0.value == .action }.map(\.key.rawValue)).union(["tabs", "requests"]))

        rig.pause.set(false)
        await rig.engine.script([Self.clicked])
        let (text, isError) = try await rig.call(.click, ["role": "button", "name": "Save", "tab": .string(tab.rawValue)])
        #expect(!isError, "\(text)")
        #expect(await rig.engine.performs.count == 1, "the click went through once resumed")
    }

    @Test("a session's first call while paused opens no browser: navigate is refused before the registry creates one")
    func noBrowserWhilePaused() async throws {
        let rig = Rig()
        await rig.engine.serve(pageA)
        rig.pause.set(true)
        let (text, isError) = try await rig.call(.navigate, ["url": .string(pageA.url.absoluteString)])
        #expect(isError && text == SessionPause.refusal)
        #expect(await rig.engine.tabsOpened == 0)
        #expect(try await rig.tabs().isEmpty)
    }

    @Test("a call that is already running when the pause begins finishes as it would have; the next action is refused")
    func runningCallFinishes() async throws {
        let rig = Rig(pausingDuring: .click)
        let tab = try await rig.openTab(on: pageA)
        await rig.engine.script([Self.clicked, Self.clicked])
        let (text, isError) = try await rig.call(.click, ["role": "button", "name": "Save", "tab": .string(tab.rawValue)])
        #expect(!isError && !text.hasPrefix("paused:"), "\(text)")
        #expect(rig.pause.isPaused)
        let (second, refused) = try await rig.call(.click, ["role": "button", "name": "Save", "tab": .string(tab.rawValue)])
        #expect(refused && second == SessionPause.refusal)
        #expect(await rig.engine.performs.count == 1)
    }

    // MARK: Steps

    @Test("a steps call is refused whole while paused, before its plan is read, even one of reads only")
    func stepsRefusedAtStart() async throws {
        let rig = Rig()
        _ = try await rig.openTab(on: pageA)
        rig.pause.set(true)
        let before = await rig.pageCalls()
        for steps: Value in [[Self.step("read")], [Self.step("click", ["role": "button", "name": "Save"])], "not a list"] {
            let (text, isError) = try await rig.call(.steps, ["steps": steps])
            #expect(isError && text == SessionPause.refusal, "\(text)")
            #expect(!text.contains("step 1 of"))
        }
        #expect(await rig.pageCalls() == before)
        #expect(rig.pause.snapshot.refusedByTool == ["steps": 3])
    }

    @Test("a pause that begins during a step lets that step finish, then stops the call before the next step, reporting the steps done")
    func stepsStopAtBoundary() async throws {
        let rig = Rig(pausingDuring: .click)
        let tab = try await rig.openTab(on: pageA)
        await rig.engine.script([Self.clicked, Self.clicked])
        let click = Self.step("click", ["role": "button", "name": "Save"])
        let (text, isError) = try await rig.call(.steps, ["steps": [click, Self.step("read"), click], "tab": .string(tab.rawValue)])
        let lines = text.components(separatedBy: "\n")
        #expect(isError)
        #expect(lines.first == "paused: the person paused agents from Offstage's menu bar icon while this call ran, so it stopped "
            + "before step 2 of 3 (read) and steps 2 and 3 were not run. Step 1 ran and is reported below. Wait for them to choose "
            + "Resume Agents, or ask them; retrying gets the same answer until then.", "\(text)")
        #expect(lines.filter { $0.firstMatch(of: #/^step \d+ of \d+: /#) != nil } == ["step 1 of 3: click"], "only step 1 ran, and not as a failure")
        #expect(lines.last == "not run: step 2 (read), step 3 (click)")
        #expect(await rig.engine.performs.count == 1, "the second click never reached the page")
        #expect(rig.pause.snapshot.refusedByTool == ["steps": 1])
    }

    @Test("a pause that begins before the first step stops the call with no step run")
    func stepsStopBeforeFirst() {
        var report = StepsReport(planned: [.click, .read])
        report.stop = .paused(before: 0)
        #expect(report.isError)
        #expect(report.outcome == "paused: the person paused agents from Offstage's menu bar icon while this call ran, so it "
            + "stopped before step 1 of 2 (click) and steps 1 and 2 were not run. No step ran. Wait for them to choose Resume "
            + "Agents, or ask them; retrying gets the same answer until then.")
        #expect(report.notRunLine == "not run: step 1 (click), step 2 (read)")
        var later = StepsReport(planned: [.click, .read, .fill, .press])
        later.stop = .paused(before: 3)
        #expect(later.outcome.contains("stopped before step 4 of 4 (press) and step 4 was not run. Steps 1 to 3 ran and are reported below."))
    }
}
