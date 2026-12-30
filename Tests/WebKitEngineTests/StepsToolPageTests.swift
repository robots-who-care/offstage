import AppKit
import Foundation
import MCP
import MCPTools
import OffstageEngine
import RelayWire
import SPIGuard
import Testing
import WebKit
@testable import MCPHost
@_spi(Check) @testable import WebKitEngine

/// The steps tool (ofs-5uz.10) end to end in hidden product tabs: the real session registry over the real engine, every
/// step through the router, the contract handler and the steps handler, on `steps.html` from a loopback fixture server,
/// whose every effect arrives after a request, so a read sees it only when the action before it settled. Navigate, click,
/// fill and read run in order with one combined reply; a step that fails stops the call and the page sees nothing after
/// it; the rule that a call must name its tab applies inside steps; the evaluate switch refuses an evaluate step exactly
/// as it refuses evaluate alone; a fill step's secret is kept out of every step's reply; a reply over the inline limit
/// goes to a file.
///
/// No test touches a `<select>`, a date, color or datalist control, or writes the clipboard. Every test ends with the
/// page-policy checks: no visible window, no panel or modal window, the app never active, no beep, and no timer lease left.
@MainActor
@Suite("The steps tool in hidden tabs", .serialized, .registryIsolated, .timeLimit(.hangBackstop))
struct StepsToolPageTests {
    init() {
        _ = NSApplication.shared
        AppKitPatches.suppressAlertBeeps()
        FixtureServer.inlinePages.withLock { $0["steps-long.html"] = Self.longPage }
    }

    /// An obviously fake secret.
    private static let secret = "fx-Steps-Secret-77"

    /// About 5,000 characters of text: one read of it fits the inline limit, two do not.
    private static let longPage = "<!doctype html><html><head><meta charset=\"utf-8\"><title>Fixture steps long</title></head><body>"
        + (1...110).map { "<p>fx-long-line \($0) with a few more words to fill the page</p>" }.joined() + "</body></html>"

    /// Switches evaluate off for every profile.
    private struct EvaluateOff: ProfilePolicyProviding {
        func policy(for profile: ResolvedProfile) -> ProfilePolicy {
            ProfilePolicy(allowsEvaluate: false, settingsPlace: "Offstage Settings, Profiles, \(profile.name)")
        }
    }

    @MainActor
    private struct Rig {
        let engine: WebKitEngine
        let registry: SessionRegistry
        let handler: StepsToolHandler
        let identity: CallerIdentity
        let server: FixtureServer
        let spills: MemorySpill

        /// The call as the agent receives it: the contract's text.
        func call(_ tool: V1Tool, _ arguments: [String: MCP.Value]) async throws -> (text: String, isError: Bool) {
            let result = try await handler.handle(ToolCall(tool: tool, arguments: arguments, caller: identity))
            let text = result.content.compactMap { if case .text(let text, _, _) = $0 { text } else { nil } }.joined(separator: "\n")
            return (text, result.isError)
        }

        func steps(_ steps: [MCP.Value], tab: TabID? = nil) async throws -> (text: String, isError: Bool) {
            var arguments: [String: MCP.Value] = ["steps": .array(steps)]
            if let tab { arguments["tab"] = .string(tab.rawValue) }
            return try await call(.steps, arguments)
        }

        /// Opens a blank tab with tabs new, whose reply leads with its id, and fences it to loopback.
        func openBlankTab() async throws -> TabID {
            let (opened, failed) = try await call(.tabs, ["action": "new"])
            #expect(!failed, "\(opened)")
            let tab = TabID(String(opened.prefix { $0 != ":" }))
            try engine.webView(of: tab).configuration.userContentController.add(try await ReaderPage.fence())
            return tab
        }

        /// A blank tab, fenced, with `page` loaded by naming the tab.
        func openTab(_ page: String) async throws -> TabID {
            let tab = try await openBlankTab()
            let (loaded, failed) = try await call(.navigate, ["url": .string(url(page)), "tab": .string(tab.rawValue)])
            #expect(!failed, "\(loaded)")
            return tab
        }

        func url(_ page: String) -> String { server.url(page).absoluteString }

        /// A page-world value as JSON, or nil when the page does not answer in time.
        func pageJSON(_ expression: String, in tab: TabID) async -> String? {
            guard let view = try? engine.webView(of: tab) else { return nil }
            return try? await awaitCallback("page value", timeout: .seconds(3)) { (done: @escaping @Sendable (String?) -> Void) in
                view.callAsyncJavaScript("return JSON.stringify(\(expression))", arguments: [:], in: nil, in: .page) { result in
                    done((try? result.get()) as? String)
                }
            }
        }

        /// The fixture's state (`__fixture.report().state`): the counters and steps.html's live values.
        func state(in tab: TabID) async throws -> [String: Any] {
            let json = try #require(await pageJSON("__fixture.report().state", in: tab), "the page did not answer")
            return try #require(try JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: Any])
        }
    }

    private func rig(policies: any ProfilePolicyProviding = StandardProfilePolicies()) async throws -> Rig {
        let server = try await FixtureServer.start()
        let engine = WebKitEngine()
        let registry = SessionRegistry(engine: engine, policies: policies)
        let id = "steps-page-tests-\(UUID().uuidString.prefix(8))"
        let attachment = registry.ledger.attach(HelperHello(
            claudeSessionID: id, claudeProjectDirectory: "/work/project", currentDirectory: "/work/project",
            parentProcessID: 4000, helperProcessID: 5000, isReconnect: false, profileFlag: nil, profileEnvironment: nil))
        let identity = CallerIdentity(claudeSessionID: id, projectDirectory: "/work/project", connectionID: attachment.connectionID)
        let spills = MemorySpill()
        let handler = StepsToolHandler(around: ContractToolHandler(
            runner: ToolRouter.standard(engine: engine, tabs: registry),
            contract: ResponseContract(redaction: RedactionSet(), spillStore: spills), gate: registry))
        return Rig(engine: engine, registry: registry, handler: handler, identity: identity, server: server, spills: spills)
    }

    private func finish(_ rig: Rig, tabs: [TabID]) async {
        let views = tabs.compactMap { try? rig.engine.webView(of: $0) }
        if let id = rig.identity.claudeSessionID { await rig.registry.end(claudeSessionID: id) }
        rig.server.stop()
        #expect(NSApp.windows.allSatisfy { !$0.isVisible }, "a window of the test process was visible")
        #expect(!NSApp.windows.contains { $0 is NSPanel }, "a panel was created")
        #expect(NSApp.modalWindow == nil, "a modal window was running")
        #expect(!NSApp.isActive)
        for view in views {
            #expect(BeepAttribution.suppressedBeepCount(for: view) == 0, "a page beeped")
            #expect(TimerThrottlingLeases.activeCount(for: view.configuration.preferences) == 0, "a settle's timer lease outlived it")
        }
    }

    private static func step(_ tool: String, _ arguments: [String: MCP.Value]? = nil) -> MCP.Value {
        var object: [String: MCP.Value] = ["tool": .string(tool)]
        if let arguments { object["arguments"] = .object(arguments) }
        return .object(object)
    }

    private static func click(_ name: String) -> MCP.Value { step("click", ["role": "button", "name": .string(name)]) }

    private static func fillNote(_ value: String, secret: Bool = false) -> MCP.Value {
        var field: [String: MCP.Value] = ["role": "textbox", "name": "FxStepsNote", "value": .string(value)]
        if secret { field["secret"] = true }
        return step("fill", ["fields": [.object(field)]])
    }

    /// Each step's text, by its header, from a combined reply; and the header lines in order.
    private static func sections(_ text: String) -> (headers: [String], bodies: [String: [String]]) {
        var headers: [String] = []
        var bodies: [String: [String]] = [:]
        for line in text.components(separatedBy: "\n").dropFirst() {
            if line.firstMatch(of: #/^step \d+ of \d+: /#) != nil {
                headers.append(line)
            } else if let header = headers.last, !line.hasPrefix("not run: ") {
                bodies[header, default: []].append(line)
            }
        }
        return (headers, bodies)
    }

    /// True when every header line sits outside the untrusted blocks and every block that opens closes.
    private static func headersOutsideBlocks(_ text: String) -> Bool {
        var inside = false
        for line in text.components(separatedBy: "\n") {
            if line == "<untrusted-page-content>" { if inside { return false }; inside = true }
            else if line == "</untrusted-page-content>" { if !inside { return false }; inside = false }
            else if inside, line.firstMatch(of: #/^step \d+ of \d+: /#) != nil { return false }
        }
        return !inside
    }

    @Test("navigate, click, fill and read run in order, each settled before the next: one reply, a header per step, and the read sees the click's and the fill's late effects",
          .runLimit(.minutes(2)))
    func navigateClickFillRead() async throws {
        let rig = try await rig()
        let tab = try await rig.openBlankTab()
        let (text, isError) = try await rig.steps([
            Self.step("navigate", ["url": .string(rig.url("steps.html"))]),
            Self.click("FxStepsAdd"),
            Self.fillNote("fx-steps-typed"),
            Self.step("read"),
        ])
        #expect(!isError, "\(text)")
        #expect(text.hasPrefix("Ran all 4 steps in order.\n"), "\(text)")
        let (headers, bodies) = Self.sections(text)
        #expect(headers == ["step 1 of 4: navigate", "step 2 of 4: click", "step 3 of 4: fill", "step 4 of 4: read"])
        #expect(bodies["step 1 of 4: navigate"]?.first == "Opened the page.", "\(text)")
        #expect(bodies["step 2 of 4: click"]?.first?.hasPrefix("Clicked") == true, "\(text)")
        #expect(bodies["step 3 of 4: fill"]?.first?.hasPrefix("Filled") == true, "\(text)")
        #expect(bodies["step 4 of 4: read"]?.first == "Read the page as text.", "\(text)")
        // Settled: the click's and the fill's effects each came 400 ms after their action, behind a request.
        let read = bodies["step 4 of 4: read"] ?? []
        #expect(read.contains("fx-steps-clicks 1") && read.contains("fx-steps-note fx-steps-typed"), "\(read)")
        #expect(read.contains("fx-steps-log: add, note"), "the page saw the click, then the fill: \(read)")
        #expect(read.contains("title: Fixture steps"))
        #expect(Self.headersOutsideBlocks(text), "a header is inside a block, or a block is broken: \(text)")
        #expect(text.components(separatedBy: "<untrusted-page-content>").count - 1 == 4, "each step keeps its own block")
        let state = try await rig.state(in: tab)
        #expect(state["add_clicks"] as? Int == 1 && state["note"] as? String == "fx-steps-typed", "\(state)")
        #expect(state["log"] as? [String] == ["add", "note"], "\(state)")
        await finish(rig, tabs: [tab])
    }

    @Test("a step that fails stops the call: the reply names it and lists the steps not run, and the page sees no later action",
          .runLimit(.minutes(2)))
    func stopsAtFirstFailure() async throws {
        let rig = try await rig()
        let tab = try await rig.openBlankTab()
        let (text, isError) = try await rig.steps([
            Self.step("navigate", ["url": .string(rig.url("steps.html"))]),
            Self.click("FxStepsMissing"),
            Self.click("FxStepsNever"),
            Self.fillNote("fx-steps-never-typed"),
        ])
        #expect(isError)
        let lines = text.components(separatedBy: "\n")
        #expect(lines.first == "Step 2 of 4 (click) failed, so steps 3 and 4 were not run.", "\(text)")
        let (headers, bodies) = Self.sections(text)
        #expect(headers == ["step 1 of 4: navigate", "step 2 of 4: click (failed)"])
        #expect(bodies["step 2 of 4: click (failed)"]?.first?.hasPrefix("No element matches role button named \"FxStepsMissing\"") == true, "\(text)")
        #expect(lines.last == "not run: step 3 (click), step 4 (fill)")
        let state = try await rig.state(in: tab)
        #expect(state["never_clicks"] == nil && state["note_inputs"] == nil, "the page saw a step after the failure: \(state)")
        #expect(state["note"] as? String == "" && state["never"] as? String == "fx-steps-never untouched", "\(state)")
        #expect((state["log"] as? [String])?.isEmpty == true, "\(state)")
        await finish(rig, tabs: [tab])
    }

    @Test("with two agent tabs, a step that names no tab is refused and no page sees the call; the call's tab sends every step there, and a step's own tab wins",
          .runLimit(.minutes(2)))
    func requireTab() async throws {
        let rig = try await rig()
        let a = try await rig.openTab("steps.html?tab=a")
        let b = try await rig.openTab("steps.html?tab=b")
        let (refused, isError) = try await rig.steps([Self.click("FxStepsAdd"), Self.step("read")])
        #expect(isError)
        let lines = refused.components(separatedBy: "\n")
        #expect(lines.first == "Step 1 of 2 (click) failed, so step 2 was not run.", "\(refused)")
        #expect(lines.dropFirst(2).first == "Nothing was sent: 2 tabs that agents opened are open in this session, so a call must name its tab.")
        #expect(lines.last == "not run: step 2 (read)")
        let (stateA, stateB) = (try await rig.state(in: a), try await rig.state(in: b))
        #expect(stateA["add_clicks"] == nil && stateB["add_clicks"] == nil, "a page saw the refused click")

        let (named, failed) = try await rig.steps([Self.click("FxStepsAdd"), Self.step("read"), Self.step("read", ["tab": .string(b.rawValue)])], tab: a)
        #expect(!failed, "\(named)")
        let (_, bodies) = Self.sections(named)
        #expect(bodies["step 2 of 3: read"]?.contains("url: \(rig.url("steps.html?tab=a"))") == true, "\(named)")
        #expect(bodies["step 2 of 3: read"]?.contains("fx-steps-clicks 1") == true, "the read on A sees A's settled click")
        #expect(bodies["step 3 of 3: read"]?.contains("url: \(rig.url("steps.html?tab=b"))") == true, "the step's own tab won: \(named)")
        #expect(bodies["step 3 of 3: read"]?.contains("fx-steps-clicks 0") == true)
        let (afterA, afterB) = (try await rig.state(in: a), try await rig.state(in: b))
        #expect(afterA["add_clicks"] as? Int == 1 && afterB["add_clicks"] == nil, "the click went to the call's tab only")
        await finish(rig, tabs: [a, b])
    }

    @Test("with the profile's evaluate switch off, an evaluate step is refused in the same words as evaluate alone, and the steps after it do not run",
          .runLimit(.minutes(2)))
    func evaluateSwitchedOff() async throws {
        let rig = try await rig(policies: EvaluateOff())
        let tab = try await rig.openBlankTab()
        let (text, isError) = try await rig.steps([
            Self.step("navigate", ["url": .string(rig.url("steps.html"))]),
            Self.step("evaluate", ["script": "document.getElementById('never').click(); return 1", "world": "page"]),
            Self.click("FxStepsNever"),
        ])
        #expect(isError)
        #expect(text.hasPrefix("Step 2 of 3 (evaluate) failed, so step 3 was not run.\n"), "\(text)")
        let (alone, aloneFailed) = try await rig.call(.evaluate, ["script": "return 1"])
        #expect(aloneFailed && alone.hasPrefix("evaluate is switched off for profile"), "\(alone)")
        #expect(Self.sections(text).bodies["step 2 of 3: evaluate (failed)"] == alone.components(separatedBy: "\n"),
                "the step's reply is evaluate's reply alone: \(text)")
        let state = try await rig.state(in: tab)
        #expect(state["never_clicks"] == nil, "the script or the later click reached the page: \(state)")
        await finish(rig, tabs: [tab])
    }

    @Test("a fill step's secret is kept out of every step's reply: a read after it, of a page that echoes it, is refused by the fill lock until the field is cleared",
          .runLimit(.minutes(2)))
    func secretRedacted() async throws {
        let rig = try await rig()
        let tab = try await rig.openBlankTab()
        let (text, isError) = try await rig.steps([
            Self.step("navigate", ["url": .string(rig.url("steps.html"))]),
            Self.fillNote(Self.secret, secret: true),
            Self.step("read"),
        ])
        // The page copies the note into visible text, so the read after the secret fill is refused (ofs-57v.7): the field is
        // in no form, so nothing but clearing it or leaving the page lifts the lock.
        #expect(isError, "\(text)")
        #expect(text.hasPrefix("Step 3 of 3 (read) failed."), "\(text)")
        let read = Self.sections(text).bodies["step 3 of 3: read (failed)"] ?? []
        #expect(read.first?.hasPrefix("fill-locked: a secret filled on tab \(tab) has not been submitted yet") == true, "\(read)")
        let leaked = text.contains(Self.secret) || text.contains("Steps-Secret")
        #expect(!leaked, "the secret is in the combined reply (\(text.count) characters)")
        // Not vacuous: the page holds the secret and shows it.
        let state = try await rig.state(in: tab)
        let shown = state["note"] as? String == Self.secret && state["echo"] as? String == "fx-steps-note \(Self.secret)"
        #expect(shown, "the page does not hold and show the secret")
        // Cleared, the field holds nothing and the page's copy follows it: the lock lifts and the read runs.
        let (after, afterIsError) = try await rig.steps([Self.fillNote(""), Self.step("read")], tab: tab)
        #expect(!afterIsError, "\(after)")
        let afterRead = Self.sections(after).bodies["step 2 of 2: read"] ?? []
        #expect(afterRead.contains { $0.hasPrefix("fx-steps-note") }, "\(afterRead)")
        let leakedAfter = after.contains(Self.secret)
        #expect(!leakedAfter, "the secret is in the later reply (\(after.count) characters)")
        let spilled = rig.spills.texts.contains { $0.contains(Self.secret) }
        #expect(!spilled, "a spill file holds the secret")
        await finish(rig, tabs: [tab])
    }

    @Test("over the inline limit, the whole reply goes to a steps file and the inline reply keeps each step's header and own lines",
          .runLimit(.minutes(2)))
    func longReadSpills() async throws {
        let rig = try await rig()
        let tab = try await rig.openBlankTab()
        let (text, isError) = try await rig.steps([
            Self.step("navigate", ["url": .string(rig.url("steps-long.html"))]),
            Self.step("read"),
            Self.step("read"),
        ])
        #expect(!isError, "\(text.prefix(600))")
        #expect(text.unicodeScalars.count <= ResponseContract.defaultSpillLimit, "\(text.unicodeScalars.count) characters inline")
        let lines = text.components(separatedBy: "\n")
        #expect(lines.dropFirst().first?.hasPrefix("spilled: the combined reply is over 8000 characters") == true, "\(text)")
        #expect(lines.contains("file: /spill/\(rig.identity.claudeSessionID ?? "")/steps-1.txt"), "\(text)")
        #expect(Self.sections(text).headers == ["step 1 of 3: navigate", "step 2 of 3: read", "step 3 of 3: read"])
        #expect(!text.contains("<untrusted-page-content>") && !text.contains("fx-long-line"), "page text inline: \(text)")
        let file = try #require(rig.spills.texts.last)
        #expect(file.hasPrefix("Ran all 3 steps in order.\nstep 1 of 3: navigate\n"))
        #expect(file.contains("fx-long-line 110 with a few more words") && file.components(separatedBy: "<untrusted-page-content>").count - 1 == 3)
        await finish(rig, tabs: [tab])
    }
}
