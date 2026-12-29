import Foundation
import MCP
import OffstageEngine
import RelayWire
import Synchronization
import Testing
@testable import MCPHost
@testable import MCPTools

/// The steps tool (ofs-5uz.10) through the real registry, router, contract handler and steps handler over a scripted
/// engine: the plan checks that refuse a call before any step runs (nesting and too many steps among them), the order,
/// the stop at the first failure with nothing after it sent, the call's tab, the call's limit, the combined spill, and
/// the counting through the connection's server. `Tests/WebKitEngineTests/StepsToolPageTests.swift` runs the same tool
/// over hidden tabs.
@Suite("steps tool")
struct StepsToolTests {
    private static let origin = "http://127.0.0.1:18461"
    private let first = PageEngine.Page(url: URL(string: "\(Self.origin)/steps.html?tab=a")!, title: "Fixture steps A", text: "fx-steps-a")
    private let second = PageEngine.Page(url: URL(string: "\(Self.origin)/steps.html?tab=b")!, title: "Fixture steps B", text: "fx-steps-b")

    /// Spilled texts, kept in memory with their labels.
    final class KeptSpills: SpillStoring, Sendable {
        private let saved = Mutex<[(label: String, text: String)]>([])
        var spills: [(label: String, text: String)] { saved.withLock { $0 } }

        func spill(_ text: String, session: String, label: String) throws -> SpillRecord {
            let count = saved.withLock { saved in
                saved.append((label, text))
                return saved.count
            }
            return SpillRecord(path: "/spill/\(session)/\(label)-\(count).txt", characters: text.unicodeScalars.count, bytes: text.utf8.count)
        }
    }

    private struct Rig {
        let engine = PageEngine()
        let registry: SessionRegistry
        let caller: CallerIdentity
        let spills = KeptSpills()
        let handler: StepsToolHandler

        init(callLimit: Duration = StepsToolHandler.callLimit) {
            let ledger = AttachmentLedger()
            registry = SessionRegistry(engine: engine, ledger: ledger)
            let attachment = ledger.attach(.fake(session: "claude-steps", reconnect: false))
            caller = CallerIdentity(claudeSessionID: "claude-steps", projectDirectory: "/work", connectionID: attachment.connectionID)
            let contract = ResponseContract(redaction: RedactionSet(), spillStore: spills)
            handler = StepsToolHandler(around: ContractToolHandler(runner: ToolRouter.standard(engine: engine, tabs: registry),
                                                                   contract: contract, gate: registry),
                                       callLimit: callLimit)
        }

        /// The call as the agent receives it.
        func call(_ tool: V1Tool, _ arguments: [String: Value]) async throws -> (text: String, isError: Bool) {
            let result = try await handler.handle(ToolCall(tool: tool, arguments: arguments, caller: caller))
            let text = result.content.compactMap { if case .text(let text, _, _) = $0 { text } else { nil } }.joined(separator: "\n")
            return (text, result.isError)
        }

        func steps(_ steps: [Value], tab: String? = nil) async throws -> (text: String, isError: Bool) {
            var arguments: [String: Value] = ["steps": .array(steps)]
            if let tab { arguments["tab"] = .string(tab) }
            return try await call(.steps, arguments)
        }

        /// Opens a tab on `page` with tabs new; its id leads the reply.
        func openTab(on page: PageEngine.Page) async throws -> TabID {
            await engine.serve(page)
            let (text, isError) = try await call(.tabs, ["action": "new", "url": .string(page.url.absoluteString)])
            #expect(!isError, "\(text)")
            return TabID(String(text.prefix { $0 != ":" }))
        }

        /// What the engine has been asked to do to pages so far.
        func pageCalls() async -> [Int] {
            [await engine.performs.count, await engine.reads.count, await engine.settles.count, await engine.noticeTakes,
             await engine.evaluations.count, await engine.conditionWaits.count, await engine.tabsOpened]
        }
    }

    private static func step(_ tool: String, _ arguments: [String: Value]? = nil) -> Value {
        var object: [String: Value] = ["tool": .string(tool)]
        if let arguments { object["arguments"] = .object(arguments) }
        return .object(object)
    }

    private static let clicked = PageEngine.ScriptedAction(result: .success(ActionOutcome(summary: "clicked", route: .spi)))

    /// The header lines (`step N of M: tool`) of a combined reply, in order.
    private static func headers(_ text: String) -> [String] {
        text.split(separator: "\n", omittingEmptySubsequences: false).map(String.init).filter { $0.firstMatch(of: #/^step \d+ of \d+: /#) != nil }
    }

    // MARK: The plan

    @Test("a plan that nests steps, has too many or none, names a tool a step cannot call, or is malformed is refused whole: no step runs, nothing reaches a page")
    func planRefusals() async throws {
        let rig = Rig()
        let read = Self.step("read")
        let cases: [([String: Value], String)] = [
            (["steps": [read, Self.step("steps", ["steps": [read]])]],
             "invalid request: step 2 is steps, and steps do not nest: put its steps in this list; no step ran. Change the request and try again."),
            (["steps": .array(Array(repeating: read, count: 21))],
             "invalid request: steps takes at most 20 steps, not 21: split them over several calls; no step ran. Change the request and try again."),
            (["steps": []], "invalid request: steps must be a list of 1 to 20 steps, each an object of tool and arguments; no step ran. Change the request and try again."),
            ([:], "invalid request: steps must be a list of 1 to 20 steps, each an object of tool and arguments; no step ran. Change the request and try again."),
            (["steps": [Self.step("dialog", ["action": "accept"])]],
             "invalid request: step 1's tool must be one of navigate, read, click, fill, press, wait, evaluate, tabs or screenshot, not \"dialog\"; no step ran. Change the request and try again."),
            (["steps": [read, .object(["tool": "read", "url": "x"])]],
             "invalid request: step 2 has no argument url: a step takes tool, and the tool's own arguments inside arguments; no step ran. Change the request and try again."),
            (["steps": [.object(["tool": "read", "arguments": "text"])]],
             "invalid request: step 1's arguments must be an object of the read tool's arguments; no step ran. Change the request and try again."),
            (["steps": [.object(["arguments": [:]])]],
             "invalid request: step 1 needs a tool: navigate, read, click, fill, press, wait, evaluate, tabs or screenshot; no step ran. Change the request and try again."),
            (["steps": ["read"]], "invalid request: step 1 must be an object of tool and arguments; no step ran. Change the request and try again."),
            (["steps": [read], "timeoutMs": 5], "invalid request: steps takes steps and tab, not timeoutMs; no step ran. Change the request and try again."),
            (["steps": [read], "tab": 3], "invalid request: tab must be a string: the tab for each step that names none; no step ran. Change the request and try again."),
        ]
        for (arguments, expected) in cases {
            let (text, isError) = try await rig.call(.steps, arguments)
            #expect(isError && text == expected, "\(arguments): \(text)")
        }
        #expect(await rig.pageCalls() == [0, 0, 0, 0, 0, 0, 0], "a refused plan reached the engine")
    }

    @Test("20 steps is the most: a plan of exactly 20 runs them all")
    func twentySteps() async throws {
        let rig = Rig()
        await rig.engine.serve(first)
        let steps = [Self.step("navigate", ["url": .string(first.url.absoluteString)])] + Array(repeating: Self.step("read"), count: 19)
        let (text, isError) = try await rig.steps(steps)
        #expect(!isError && text.hasPrefix("Ran all 20 steps in order.\n"), "\(text.prefix(300))")
        #expect(Self.headers(text).count == 20 && Self.headers(text).last == "step 20 of 20: read")
        #expect(await rig.engine.reads.count >= 19)
    }

    @Test("the call's tab goes to each step that names none, a step's own tab wins, and a tabs step keeps its own meaning")
    func callTab() throws {
        let plan = try StepsPlan.parse([
            "tab": "tab-a",
            "steps": [Self.step("click", ["ref": "3"]), Self.step("read", ["tab": "tab-b"]), Self.step("tabs", ["action": "list"]),
                      Self.step("wait", ["timeMs": 10, "tab": .null])],
        ])
        #expect(plan.steps.map(\.tool) == [.click, .read, .tabs, .wait])
        #expect(plan.steps[0].arguments == ["ref": "3", "tab": "tab-a"])
        #expect(plan.steps[1].arguments == ["tab": "tab-b"])
        #expect(plan.steps[2].arguments == ["action": "list"])
        #expect(plan.steps[3].arguments == ["timeMs": 10, "tab": "tab-a"])
        #expect(try StepsPlan.parse(["steps": [Self.step("read")]]).steps[0].arguments.isEmpty)
    }

    @Test("a fill step's secret fields, by any flag but false, are the plan's secrets")
    func planSecrets() throws {
        let plan = try StepsPlan.parse(["steps": [
            Self.step("fill", ["fields": [["ref": "1", "value": "fx-plain"], ["ref": "2", "value": "fx-s1", "secret": true],
                                          ["ref": "3", "value": "fx-s2", "secret": "yes"], ["ref": "4", "value": "fx-p2", "secret": false]]]),
            Self.step("evaluate", ["script": "return 1", "arguments": ["secret": "fx-not"]]),
        ]])
        #expect(plan.secrets == ["fx-s1", "fx-s2"])
    }

    @Test("the steps' redaction set redacts the call's secrets and everything its base holds, now and later, longest first across both")
    func extendedRedaction() {
        let base = RedactionSet()
        base.register("fx-base")
        let set = RedactionSet(adding: ["fx-base-and-more", "fx-call"], to: base)
        #expect(!set.isEmpty)
        #expect(set.redact("fx-call fx-base fx-base-and-more") == "[redacted] [redacted] [redacted]")
        base.register("fx-later")
        #expect(set.redact("fx-later") == "[redacted]")
        #expect(base.redact("fx-call") == "fx-call", "the base gains nothing from the extension")
        #expect(RedactionSet(adding: [], to: RedactionSet()).isEmpty)
    }

    @Test("each step's bound is its tool's own timeouts, with the arguments that change them")
    func bounds() throws {
        func bound(_ tool: String, _ arguments: [String: Value] = [:]) throws -> Duration {
            StepBound.of(try #require(try StepsPlan.parse(["steps": [Self.step(tool, arguments)]]).steps.first))
        }
        #expect(try bound("navigate") == NavigateTool.defaultCallBound)
        #expect(try bound("navigate", ["timeoutMs": 500_000]) == NavigateTool.maximumTimeout + SettleAfterAction.longestWait)
        #expect(try bound("click") == .seconds(31))
        #expect(try bound("fill", ["fields": [["ref": "1", "value": "a"], ["ref": "2", "value": "b"]]]) == .seconds(30 + 10 + 10 + 11))
        #expect(try bound("wait", ["timeMs": 250]) == .milliseconds(250))
        #expect(try bound("wait", ["text": "x", "timeoutMs": 90_000]) == WaitTool.maximumTimeout)
        #expect(try bound("evaluate", ["script": "return 1"]) == EvaluateTool.timeout)
        #expect(try bound("read") == ReadTool.defaultTimeout)
    }

    // MARK: Running

    @Test("steps run in order through the tools, each reply under its header, and the call succeeds")
    func inOrder() async throws {
        let rig = Rig()
        await rig.engine.serve(first)
        await rig.engine.script([Self.clicked])
        let (text, isError) = try await rig.steps([
            Self.step("navigate", ["url": .string(first.url.absoluteString)]),
            Self.step("click", ["role": "button", "name": "FxStepsAdd"]),
            Self.step("read"),
        ])
        #expect(!isError, "\(text)")
        let lines = text.components(separatedBy: "\n")
        #expect(lines[0] == "Ran all 3 steps in order.")
        #expect(lines[1] == "step 1 of 3: navigate" && lines[2].hasPrefix("Opened "), "\(text)")
        #expect(Self.headers(text) == ["step 1 of 3: navigate", "step 2 of 3: click", "step 3 of 3: read"])
        let clickHeader = try #require(lines.firstIndex(of: "step 2 of 3: click"))
        #expect(lines[clickHeader + 1].hasPrefix("Clicked"), "\(text)")
        let readHeader = try #require(lines.firstIndex(of: "step 3 of 3: read"))
        #expect(lines[readHeader + 1].hasPrefix("Read the page"), "\(text)")
        #expect(text.components(separatedBy: "<untrusted-page-content>").count - 1 == 3, "each step keeps its own block: \(text)")
        #expect(text.components(separatedBy: "</untrusted-page-content>").count - 1 == 3)
        #expect(!text.contains("not run:"))
        #expect(await rig.engine.performs.count == 1)
    }

    @Test("a step whose tool fails stops the call: the reply names it, carries its reply and lists the steps not run, which nothing sent")
    func stopsAtFailure() async throws {
        let rig = Rig()
        await rig.engine.serve(first)
        // No scripted action: the click fails as the engine's input does when no route can deliver it.
        let (text, isError) = try await rig.steps([
            Self.step("navigate", ["url": .string(first.url.absoluteString)]),
            Self.step("click", ["role": "button", "name": "FxStepsMissing"]),
            Self.step("press", ["key": "Enter"]),
            Self.step("evaluate", ["script": "return 1"]),
        ])
        #expect(isError)
        let lines = text.components(separatedBy: "\n")
        #expect(lines[0] == "Step 2 of 4 (click) failed, so steps 3 and 4 were not run.", "\(text)")
        #expect(Self.headers(text) == ["step 1 of 4: navigate", "step 2 of 4: click (failed)"])
        #expect(lines.last == "not run: step 3 (press), step 4 (evaluate)")
        let header = try #require(lines.firstIndex(of: "step 2 of 4: click (failed)"))
        #expect(lines[header + 1].contains("no input"), "the click's own reply follows its header: \(text)")
        #expect(await rig.engine.performs.count == 1, "only the click reached the engine, not the press")
        #expect(await rig.engine.evaluations.isEmpty)
    }

    @Test("an evaluate step passes repeatable through to the engine, and its reply says when the script ran again (ofs-5uz.4)")
    func evaluateRepeatable() async throws {
        let rig = Rig()
        await rig.engine.serve(first)
        await rig.engine.answerEvaluate(with: .success(.string("fx-second")), ranAgain: true)
        let (text, isError) = try await rig.steps([
            Self.step("navigate", ["url": .string(first.url.absoluteString)]),
            Self.step("evaluate", ["script": "return 1", "repeatable": true]),
            Self.step("evaluate", ["script": "return 2"]),
        ])
        #expect(!isError, "\(text)")
        #expect(await rig.engine.evaluations.map(\.repeatable) == [true, false])
        #expect(text.components(separatedBy: EvaluateTool.ranAgainLine).count - 1 == 1, "only the repeatable step ran again: \(text)")
        let lines = text.components(separatedBy: "\n")
        let header = try #require(lines.firstIndex(of: "step 2 of 3: evaluate"), "\(text)")
        #expect(lines[header + 2] == EvaluateTool.ranAgainLine, "\(text)")
    }

    @Test("a step's own argument error is the step's failure, in its tool's words, and the steps after it do not run")
    func argumentErrorStops() async throws {
        let rig = Rig()
        await rig.engine.serve(first)
        let (text, isError) = try await rig.steps([
            Self.step("navigate", ["url": .string(first.url.absoluteString)]),
            Self.step("click"),
            Self.step("read"),
        ])
        #expect(isError)
        let lines = text.components(separatedBy: "\n")
        #expect(lines[0] == "Step 2 of 3 (click) failed, so step 3 was not run.")
        let header = try #require(lines.firstIndex(of: "step 2 of 3: click (failed)"))
        let (alone, _) = try await rig.call(.click, [:])
        #expect(lines[header + 1] == alone, "the step's reply is the tool's reply alone")
        #expect(lines.last == "not run: step 3 (read)")
        #expect(await rig.engine.performs.isEmpty)
    }

    @Test("the last step failing: every step before it ran, and nothing is listed as not run")
    func lastStepFails() async throws {
        let rig = Rig()
        await rig.engine.serve(first)
        let (text, isError) = try await rig.steps([Self.step("navigate", ["url": .string(first.url.absoluteString)]), Self.step("click", ["ref": "9"])])
        #expect(isError && text.hasPrefix("Step 2 of 2 (click) failed.\n"), "\(text)")
        #expect(!text.contains("not run:"))
    }

    @Test("with several agent tabs, a step that names no tab is refused as a call alone is, and the call's tab lets every step name it")
    func requireTabInSteps() async throws {
        let rig = Rig()
        let a = try await rig.openTab(on: first)
        let b = try await rig.openTab(on: second)
        let before = await rig.pageCalls()
        let (refused, isError) = try await rig.steps([Self.step("read"), Self.step("click", ["role": "button", "name": "FxStepsAdd"])])
        #expect(isError)
        let lines = refused.components(separatedBy: "\n")
        #expect(lines[0] == "Step 1 of 2 (read) failed, so step 2 was not run.")
        #expect(lines[2] == "Nothing was sent: 2 tabs that agents opened are open in this session, so a call must name its tab.")
        #expect(lines.last == "not run: step 2 (click)")
        #expect(await rig.pageCalls() == before, "nothing reached a page")

        await rig.engine.script([Self.clicked])
        let (named, namedFailed) = try await rig.steps(
            [Self.step("click", ["role": "button", "name": "FxStepsAdd"]), Self.step("read", ["tab": .string(b.rawValue)])], tab: a.rawValue)
        #expect(!namedFailed, "\(named)")
        #expect(await rig.engine.performs.map(\.tab) == [a], "the click went to the call's tab")
        #expect(named.contains("url: \(second.url.absoluteString)"), "the read's own tab won: \(named)")
    }

    @Test("a step past the call's limit is not started: the reply says which and why, and the call is an error")
    func callLimit() async throws {
        let rig = Rig(callLimit: .seconds(1))
        await rig.engine.serve(first)
        let (text, isError) = try await rig.steps([Self.step("wait", ["timeMs": 10]), Self.step("navigate", ["url": .string(first.url.absoluteString)])])
        #expect(isError)
        let lines = text.components(separatedBy: "\n")
        #expect(lines[0].hasPrefix("Stopped before step 2 of 2 (navigate): its bound of 41 s would take this call past its limit of 1 s ("), "\(text)")
        #expect(lines[0].hasSuffix(" have gone), so step 2 was not run. Run the rest in another call."), "\(text)")
        #expect(Self.headers(text) == ["step 1 of 2: wait"])
        #expect(lines.last == "not run: step 2 (navigate)")
        let (opened, reads) = (await rig.engine.tabsOpened, await rig.engine.reads)
        #expect(opened == 1 && reads.isEmpty, "the navigate never ran")
    }

    @Test("a session the gate refuses runs no step; its words are the reply")
    func gateRefusal() async throws {
        let ledger = AttachmentLedger()
        let engine = PageEngine()
        let registry = SessionRegistry(engine: engine, ledger: ledger)
        let attachment = ledger.attach(.fake(session: "claude-steps-refused", reconnect: false, profile: "no good"))
        let caller = CallerIdentity(claudeSessionID: "claude-steps-refused", projectDirectory: "/work", connectionID: attachment.connectionID)
        let handler = StepsToolHandler(around: ContractToolHandler(runner: ToolRouter.standard(engine: engine, tabs: registry),
                                                                   contract: ResponseContract(redaction: RedactionSet()), gate: registry))
        let alone = try await ContractToolHandler(runner: ToolRouter.standard(engine: engine, tabs: registry),
                                                  contract: ResponseContract(redaction: RedactionSet()), gate: registry)
            .handle(ToolCall(tool: .read, arguments: [:], caller: caller))
        try #require(alone.isError, "the profile was not refused, so this test proves nothing")
        let result = try await handler.handle(ToolCall(tool: .steps, arguments: ["steps": [Self.step("read")]], caller: caller))
        #expect(result.isError && result.content == alone.content)
        #expect(await engine.tabsOpened == 0)
    }

    // MARK: The combined reply's size

    @Test("over the inline limit, the whole reply goes to a steps file; inline, each header keeps its step's own lines and no page text")
    func combinedSpill() async throws {
        let rig = Rig()
        let long = PageEngine.Page(url: URL(string: "\(Self.origin)/long.html")!, title: "Fixture long",
                                   text: (1...130).map { "fx-line \($0) of the long fixture page" }.joined(separator: "\n"))
        await rig.engine.serve(long)
        // Each read is under the inline limit on its own; the two together are over it.
        let (text, isError) = try await rig.steps([Self.step("navigate", ["url": .string(long.url.absoluteString)]), Self.step("read"),
                                                   Self.step("read")])
        #expect(!isError)
        #expect(text.unicodeScalars.count <= ResponseContract.defaultSpillLimit, "\(text.unicodeScalars.count) characters inline")
        let lines = text.components(separatedBy: "\n")
        #expect(lines[0] == "Ran all 3 steps in order.")
        #expect(lines[1] == "spilled: the combined reply is over 8000 characters, so all of it is in the file; below, each step keeps "
            + "Offstage's own lines, or only its outcome line where they do not fit")
        #expect(lines[2].hasPrefix("file: /spill/claude-steps/steps-") && lines[3].hasPrefix("size: "), "\(text)")
        #expect(Self.headers(text) == ["step 1 of 3: navigate", "step 2 of 3: read", "step 3 of 3: read"])
        #expect(!text.contains("<untrusted-page-content>") && !text.contains("fx-line"), "page text is only in the file: \(text)")
        let file = try #require(rig.spills.spills.last { $0.label == "steps" }?.text)
        #expect(file.hasPrefix("Ran all 3 steps in order.\nstep 1 of 3: navigate\n"))
        #expect(file.contains("fx-line 130 of the long fixture page"))
        #expect(!rig.spills.spills.contains { $0.label == "read" }, "no read spilled on its own")
        #expect(file.components(separatedBy: "<untrusted-page-content>").count - 1 == 3)
    }

    @Test("the inline forms shrink to fit: own lines, then the failed step's own lines and the others' outcomes, then outcomes cut short")
    func inlineForms() throws {
        let contract = ResponseContract(redaction: RedactionSet(), spillStore: KeptSpills())
        let caller = CallerIdentity(claudeSessionID: "s", projectDirectory: nil, connectionID: 1)
        let reply = { (text: String, isError: Bool) in CallTool.Result(content: [.text(text)], isError: isError) }
        let read = reply("Read the page as text.\ndetail \(String(repeating: "d", count: 3_000))\n<untrusted-page-content>\n"
            + String(repeating: "p", count: 3_000) + "\n</untrusted-page-content>", false)
        func inline(failedText: String) -> [String] {
            var report = StepsReport(planned: [.read, .read, .click, .read])
            report.ran = [.init(tool: .read, result: read), .init(tool: .read, result: read), .init(tool: .click, result: reply(failedText, true))]
            report.stop = .failed(at: 2)
            let text = report.result(contract: contract, caller: caller).content.compactMap { if case .text(let text, _, _) = $0 { text } else { nil } }[0]
            #expect(text.unicodeScalars.count <= 8_000, "\(text.unicodeScalars.count) characters inline")
            let lines = text.components(separatedBy: "\n")
            #expect(lines[0] == "Step 3 of 4 (click) failed, so step 4 was not run.")
            #expect(lines.contains("step 3 of 4: click (failed)") && lines.last == "not run: step 4 (read)")
            #expect(lines.filter { $0 == "Read the page as text." }.count == 2, "the reads keep their outcome lines")
            #expect(!text.contains("detail d") && !text.contains("ppp"), "the reads' other lines went")
            return lines
        }
        // The failed step's own lines fit beside the others' outcomes: all of them are kept.
        let failedFits = "click failed " + String(repeating: "c", count: 3_000)
        let kept = inline(failedText: failedFits + "\nfx-click-detail")
        #expect(kept.contains(failedFits) && kept.contains("fx-click-detail"))
        // They do not: every step keeps its outcome line, cut short.
        let cut = inline(failedText: "click failed " + String(repeating: "c", count: 9_000) + "\nfx-click-detail")
        #expect(cut.contains { $0.hasPrefix("click failed c") && $0.hasSuffix("…") && $0.count == StepsReport.outcomeLength + 1 })
        #expect(!cut.contains("fx-click-detail"))
    }

    @Test("a fill step's short secret (1, 12, 600) is redacted from every step's page text and quoted spans; refs, field numbers, step headers and settle lines stay",
          arguments: ["1", "12", "600"])
    func shortSecret(_ secret: String) async throws {
        let rig = Rig()
        let echoing = PageEngine.Page(url: URL(string: "\(Self.origin)/steps.html?pin=\(secret)")!, title: "Fixture steps \(secret)",
                                      text: "fx-steps-a pin \(secret)")
        await rig.engine.serve(echoing)
        let code = TargetCandidate(ref: "12", role: "textbox", name: "Code \(secret)", frame: nil, isInView: true)
        let entry = TextEntryReport(entry: .pasteStyle, verified: true, fieldKind: .input)
        let resolved = ActionOutcome(summary: "filled", route: .spi,
                                     resolvedTarget: ResolvedTarget(locator: .role("textbox", name: "Code \(secret)", exact: false), element: code),
                                     textEntry: entry)
        await rig.engine.script([
            PageEngine.ScriptedAction(result: .success(resolved)),
            PageEngine.ScriptedAction(result: .success(ActionOutcome(summary: ActionOutcome.filledSummary, route: .spi, textEntry: entry))),
        ])
        let (text, isError) = try await rig.steps([
            Self.step("navigate", ["url": .string(echoing.url.absoluteString)]),
            Self.step("fill", ["fields": [["role": "textbox", "name": .string("Code \(secret)"), "value": "fx-user"],
                                          ["ref": "13", "value": .string(secret), "secret": true]]]),
            Self.step("read"),
        ])
        #expect(!isError, "\(text)")
        #expect(Self.headers(text) == ["step 1 of 3: navigate", "step 2 of 3: fill", "step 3 of 3: read"])
        let lines = text.components(separatedBy: "\n")
        for line in ["Filled 2 fields.", "field 1: filled the field at ref 12", "field 2: filled the field at ref 13", "settled in 600 ms",
                     "field 1 target: role textbox named \"Code [redacted]\" resolved to ref 12 in a new read of the page, now the read refs resolve against"] {
            #expect(lines.contains(line), "\(line) is not in the reply: \(text)")
        }
        // Every line in a page block: the secret is in none of them, though the page shows it in its address, title and text.
        var inBlock = false
        var blockLines: [String] = []
        for line in lines {
            if line == "<untrusted-page-content>" { inBlock = true } else if line == "</untrusted-page-content>" { inBlock = false } else if inBlock { blockLines.append(line) }
        }
        #expect(blockLines.contains { $0.contains("fx-steps-a pin [redacted]") }, "\(blockLines)")
        #expect(!blockLines.contains { $0.contains(secret) }, "the secret is in a page block: \(blockLines)")
    }

    // MARK: Cancels and thrown errors

    /// How a held click ends once its task is cancelled.
    enum CancelEnd: CaseIterable, Sendable {
        /// It replies as if nothing happened.
        case replies
        /// It replies with an error.
        case errorReply
        /// It throws the `CancellationError`.
        case throwsError
    }

    /// Holds each click until its task is cancelled, then ends it as `end` says; every other tool replies at once.
    private struct HeldClickRunner: ToolRunning {
        let started: AsyncStream<Void>.Continuation
        let end: CancelEnd

        func run(_ call: ToolCall) async throws -> ToolReply {
            guard call.tool == .click else { return .note("ran \(call.tool.rawValue)") }
            started.yield()
            do {
                try await Task.sleep(for: .seconds(60))
                return .note("fx-click was never cancelled")
            } catch {
                switch end {
                case .replies: return .note("fx-click ran to its end")
                case .errorReply: return .failure("fx-click cut short")
                case .throwsError: throw error
                }
            }
        }
    }

    @Test("a cancel while a step runs is the call's cancel, not the step's failure; a step that finishes anyway is followed by none",
          arguments: CancelEnd.allCases)
    func cancelDuringStep(_ end: CancelEnd) async throws {
        let (started, signal) = AsyncStream<Void>.makeStream()
        let handler = StepsToolHandler(around: ContractToolHandler(runner: HeldClickRunner(started: signal, end: end),
                                                                   contract: ResponseContract(redaction: RedactionSet())))
        let caller = CallerIdentity(claudeSessionID: "s", projectDirectory: nil, connectionID: 1)
        let call = ToolCall(tool: .steps, arguments: ["steps": [Self.step("read"), Self.step("click", ["ref": "1"]), Self.step("read")]],
                            caller: caller)
        let task = Task { try await handler.handle(call) }
        for await _ in started { break }
        task.cancel()
        let result = try await task.value
        let text = result.content.compactMap { if case .text(let text, _, _) = $0 { text } else { nil } }.joined(separator: "\n")
        let lines = text.components(separatedBy: "\n")
        #expect(result.isError, "\(text)")
        #expect(lines.last == "not run: step 3 (read)", "\(text)")
        switch end {
        case .replies:
            #expect(lines[0] == "The call was cancelled before step 3 of 3, so step 3 was not run.", "\(text)")
            #expect(Self.headers(text) == ["step 1 of 3: read", "step 2 of 3: click"])
        case .errorReply, .throwsError:
            #expect(lines[0] == "The call was cancelled during step 2 of 3 (click), so step 3 was not run.", "\(text)")
            #expect(Self.headers(text) == ["step 1 of 3: read", "step 2 of 3: click (cancelled)"])
            let said = end == .errorReply ? "fx-click cut short" : "The click step was cancelled before it replied."
            #expect(lines.contains(said), "\(text)")
        }
    }

    /// Throws an error whose description carries page text from every click; every other tool replies at once.
    private struct ThrowingClickRunner: ToolRunning {
        func run(_ call: ToolCall) async throws -> ToolReply {
            guard call.tool == .click else { return .note("ran \(call.tool.rawValue)") }
            throw NSError(domain: "FxStepsDomain", code: 7, userInfo: [
                NSLocalizedDescriptionKey: "fx-page-text http://127.0.0.1:18461/fx-page-address",
                NSURLErrorFailingURLErrorKey: URL(string: "http://127.0.0.1:18461/fx-page-address")!,
            ])
        }
    }

    @Test("a step that throws an error its handler does not map fails by the error's domain and code only, never its description")
    func thrownErrorNamedOnly() async throws {
        let handler = StepsToolHandler(around: ContractToolHandler(runner: ThrowingClickRunner(), contract: ResponseContract(redaction: RedactionSet())))
        let caller = CallerIdentity(claudeSessionID: "s", projectDirectory: nil, connectionID: 1)
        let result = try await handler.handle(ToolCall(tool: .steps, arguments: ["steps": [Self.step("read"), Self.step("click", ["ref": "1"]),
                                                                                         Self.step("read")]], caller: caller))
        let text = result.content.compactMap { if case .text(let text, _, _) = $0 { text } else { nil } }.joined(separator: "\n")
        let lines = text.components(separatedBy: "\n")
        #expect(result.isError)
        #expect(lines[0] == "Step 2 of 3 (click) failed, so step 3 was not run.", "\(text)")
        #expect(lines.contains("The click step ended with an error its tool did not report (FxStepsDomain 7)."), "\(text)")
        #expect(!text.contains("fx-page"), "\(text)")
        struct FxSwiftError: Error {}
        #expect(StepsToolHandler.unreported(FxSwiftError(), by: .read).hasPrefix("The read step ended with an error its tool did not report (MCPHostTests."),
                "a Swift error's domain is its type's name")
    }

    // MARK: Counting

    /// Answers each call with its tool's name; a click is a failure.
    private struct NamedRunner: ToolRunning {
        func run(_ call: ToolCall) async throws -> ToolReply {
            call.tool == .click ? .failure("fx-click failed") : .note("ran \(call.tool.rawValue)")
        }
    }

    @Test("status counts each step that ran under its tool's name, a fixed wait as wait_fixed, and the steps call as steps; steps not run are not counted")
    func counting() async throws {
        let handler = StepsToolHandler(around: ContractToolHandler(runner: NamedRunner(), contract: ResponseContract(redaction: RedactionSet())))
        let fixture = HostFixture(handler: handler)
        let helper = fixture.connectHelper()
        _ = await helper.sayHello(.fake(session: "claude-steps-count"))
        _ = try await helper.request(id: 0, method: "initialize",
                                     params: #"{"protocolVersion":"2025-11-25","capabilities":{},"clientInfo":{"name":"fake-claude","version":"1"}}"#)
        helper.send(#"{"jsonrpc":"2.0","method":"notifications/initialized"}"#)
        let response = try await helper.request(id: 1, method: "tools/call", params: #"{"name":"steps","arguments":{"steps":["#
            + #"{"tool":"navigate","arguments":{"url":"http://127.0.0.1:18461/a"}},{"tool":"wait","arguments":{"timeMs":10}},"#
            + #"{"tool":"read"},{"tool":"click","arguments":{"ref":"1"}},{"tool":"fill","arguments":{"fields":[{"ref":"2","value":"x"}]}}]}}"#)
        let result = try #require(response.object["result"] as? [String: Any])
        #expect(result["isError"] as? Bool == true)
        let record = try #require(fixture.ledger.snapshot().sessions.first { $0.claudeSessionID == "claude-steps-count" })
        #expect(record.calls == ["steps": 1, "navigate": 1, "wait_fixed": 1, "read": 1, "click": 1])
        #expect(record.callsInSteps == ["navigate": 1, "wait_fixed": 1, "read": 1, "click": 1])
        let report = await StatusReporter(ledger: fixture.ledger, registry: nil, commands: nil).report(includeWindows: false)
        let session = try #require(report.sessions.first { $0.claudeSessionId == "claude-steps-count" })
        #expect(session.toolCallsTotal == 5 && session.toolCallsInSteps == ["navigate": 1, "wait_fixed": 1, "read": 1, "click": 1])
        let encoded = String(decoding: try JSONEncoder().encode(session), as: UTF8.self)
        #expect(encoded.contains("\"tool_calls_in_steps\""))
    }
}
