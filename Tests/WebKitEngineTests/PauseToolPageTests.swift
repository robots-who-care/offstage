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

/// The person's pause of every session (ofs-ml8.13) in a hidden product tab: the real session registry over the real
/// engine, every call through the router, the contract handler (with the pause) and the steps handler, on `steps.html`
/// from a loopback fixture server, whose button counts its clicks and whose field counts its input. While paused, click,
/// fill, press, navigate, evaluate, a dialog answer, tabs new and close, and steps are refused within 100 ms (less the
/// main actor's lag) and the page sees none of them; read, wait, tabs list and screenshot still answer; once resumed the
/// click lands.
///
/// No test touches a `<select>`, a date, color or datalist control, or writes the clipboard. Every test ends with the
/// page-policy checks: no visible window, no panel or modal window, the app never active, no beep, and no timer lease left.
@MainActor
@Suite("Pause all sessions in hidden tabs", .serialized, .registryIsolated, .timeLimit(.hangBackstop))
struct PauseToolPageTests {
    init() {
        _ = NSApplication.shared
        AppKitPatches.suppressAlertBeeps()
    }

    /// A screenshot's PNG kept in memory, so the read-only screenshot has somewhere to go.
    private final class KeptFiles: SpillStoring, @unchecked Sendable {
        private let lock = NSLock()
        private var files: [Data] = []
        var count: Int { lock.withLock { files.count } }

        func spill(_ text: String, session: String, label: String) throws -> SpillRecord {
            SpillRecord(path: "/spill/\(session)/\(label).txt", characters: text.unicodeScalars.count, bytes: text.utf8.count)
        }

        func saveFile(_ data: Data, session: String, label: String, fileExtension: String) throws -> SpillRecord {
            lock.withLock { files.append(data) }
            return SpillRecord(path: "/spill/\(session)/\(label).\(fileExtension)", characters: 0, bytes: data.count)
        }
    }

    @MainActor
    private struct Rig {
        let engine: WebKitEngine
        let registry: SessionRegistry
        let handler: StepsToolHandler
        let pause: SessionPause
        let identity: CallerIdentity
        let server: FixtureServer
        let files: KeptFiles

        func call(_ tool: V1Tool, _ arguments: [String: MCP.Value]) async throws -> (text: String, isError: Bool) {
            let result = try await handler.handle(ToolCall(tool: tool, arguments: arguments, caller: identity))
            let text = result.content.compactMap { if case .text(let text, _, _) = $0 { text } else { nil } }.joined(separator: "\n")
            return (text, result.isError)
        }

        func url(_ page: String) -> String { server.url(page).absoluteString }

        /// A blank tab, fenced to loopback, with `page` loaded by naming the tab.
        func openTab(_ page: String) async throws -> TabID {
            let (opened, failed) = try await call(.tabs, ["action": "new"])
            #expect(!failed, "\(opened)")
            let tab = TabID(String(opened.prefix { $0 != ":" }))
            try engine.webView(of: tab).configuration.userContentController.add(try await ReaderPage.fence())
            let (loaded, loadFailed) = try await call(.navigate, ["url": .string(url(page)), "tab": .string(tab.rawValue)])
            #expect(!loadFailed, "\(loaded)")
            return tab
        }

        /// A page-world value as JSON, read straight from the web view (not through a tool), or nil when the page does not
        /// answer in time.
        func pageJSON(_ expression: String, in tab: TabID) async -> String? {
            guard let view = try? engine.webView(of: tab) else { return nil }
            return try? await awaitCallback("page value", timeout: .seconds(3)) { (done: @escaping @Sendable (String?) -> Void) in
                view.callAsyncJavaScript("return JSON.stringify(\(expression))", arguments: [:], in: nil, in: .page) { result in
                    done((try? result.get()) as? String)
                }
            }
        }

        /// What the page has seen: its address, its counters and live values, and every input event the fixture logs.
        func pageState(in tab: TabID) async throws -> [String: Any] {
            let json = try #require(await pageJSON(
                "{ href: location.href, state: __fixture.report().state, events: Object.keys(__fixture.report().events).sort() }", in: tab),
                "the page did not answer")
            return try #require(try JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: Any])
        }
    }

    private func rig() async throws -> Rig {
        let server = try await FixtureServer.start()
        let engine = WebKitEngine()
        let registry = SessionRegistry(engine: engine)
        let id = "pause-page-tests-\(UUID().uuidString.prefix(8))"
        let attachment = registry.ledger.attach(HelperHello(
            claudeSessionID: id, claudeProjectDirectory: "/work/project", currentDirectory: "/work/project",
            parentProcessID: 4000, helperProcessID: 5000, isReconnect: false, profileFlag: nil, profileEnvironment: nil))
        let identity = CallerIdentity(claudeSessionID: id, projectDirectory: "/work/project", connectionID: attachment.connectionID)
        let files = KeptFiles()
        let pause = SessionPause()
        let handler = StepsToolHandler(around: ContractToolHandler(
            runner: ToolRouter.standard(engine: engine, tabs: registry),
            contract: ResponseContract(redaction: RedactionSet(), spillStore: files), gate: registry, pause: pause))
        return Rig(engine: engine, registry: registry, handler: handler, pause: pause, identity: identity, server: server, files: files)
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

    @Test("while paused every action is refused within 100 ms and the page sees nothing; reads still answer; resumed, the click lands")
    func refusedWhilePaused() async throws {
        let rig = try await rig()
        let page = "steps.html?ms=50"
        let tab = try await rig.openTab(page)
        _ = await rig.pageJSON("(__fixture.reset(), 1)", in: tab)
        let before = try await rig.pageState(in: tab)
        #expect((before["href"] as? String) == rig.url(page))
        #expect((before["events"] as? [String])?.isEmpty == true, "the fixture starts with no events: \(before)")
        let tabsBefore = try await rig.registry.listTabs(for: rig.identity).map(\.id)

        rig.pause.set(true)
        let named = ["tab": MCP.Value.string(tab.rawValue)]
        let actions: [(V1Tool, [String: MCP.Value])] = [
            (.click, ["role": "button", "name": "FxStepsAdd"].merging(named) { $1 }),
            (.fill, ["fields": [["role": "textbox", "name": "FxStepsNote", "value": "fx-paused"]]].merging(named) { $1 }),
            (.press, ["key": "Enter"].merging(named) { $1 }),
            (.navigate, ["url": .string(rig.url("nav-target.html"))].merging(named) { $1 }),
            (.navigate, ["action": "reload"].merging(named) { $1 }),
            (.evaluate, ["script": "document.getElementById('add').click(); return 1", "world": "page"].merging(named) { $1 }),
            (.dialog, ["action": "accept"].merging(named) { $1 }),
            (.tabs, ["action": "new", "url": .string(rig.url("nav-target.html"))]),
            (.tabs, ["action": "close", "tab": .string(tab.rawValue)]),
            (.steps, ["steps": [["tool": "click", "arguments": ["role": "button", "name": "FxStepsAdd"]]], "tab": .string(tab.rawValue)]),
        ]
        // The bound is on each call's time less the main actor's lag over it (`MainActorLag`): the handlers run off the main
        // actor, and this test resumes on it, behind whatever other suites' jobs hold it. Alone each refusal took under
        // 1 ms; with the other suites running the same refusals took 6 to 197 ms, and the lag left 12 to 15 ms of each
        // (the heartbeat's first interval and its allowance). The reply's text and the page's state below show that no call
        // reached a tool.
        var timings: [String: Double] = [:]
        for (tool, arguments) in actions {
            let lag = MainActorLag()
            let started = ContinuousClock.now
            let (text, isError) = try await rig.call(tool, arguments)
            let elapsed = ContinuousClock.now - started
            let mainActor = lag.stop()
            timings["\(tool.rawValue) \(arguments["action"]?.stringValue ?? "")"] = Double(elapsed / .microseconds(1)) / 1000
            #expect(isError && text == SessionPause.refusal, "\(tool.rawValue) \(arguments): \(text)")
            #expect(elapsed - mainActor.total < .milliseconds(100),
                    "\(tool.rawValue) took \(elapsed), with main-actor lag \(mainActor.total) (worst beat \(mainActor.worst))")
            // A loose absolute ceiling, so a hang that overlaps main-actor lag still fails.
            #expect(elapsed < .seconds(2), "\(tool.rawValue) took \(elapsed) in all")
        }
        // Give anything that slipped through time to land: the page's fetch takes 50 ms.
        try await Task.sleep(for: .milliseconds(300))
        let after = try await rig.pageState(in: tab)
        #expect((after["href"] as? String) == rig.url(page), "the page moved: \(after)")
        #expect((after["events"] as? [String])?.isEmpty == true, "the page saw input: \(after)")
        let state = try #require(after["state"] as? [String: Any])
        #expect(state["add_clicks"] == nil && state["note_inputs"] == nil, "the page counted an action: \(state)")
        #expect(state["clicks"] as? String == "fx-steps-clicks 0" && state["note"] as? String == "", "\(state)")
        #expect(try await rig.registry.listTabs(for: rig.identity).map(\.id) == tabsBefore, "a tab opened or closed")

        // Reads still answer, and change nothing.
        let (read, readFailed) = try await rig.call(.read, named)
        #expect(!readFailed && read.contains("fx-steps-clicks 0"), "\(read)")
        let (waited, waitFailed) = try await rig.call(.wait, ["text": "fx-steps-clicks 0"].merging(named) { $1 })
        #expect(!waitFailed, "\(waited)")
        let (listed, listFailed) = try await rig.call(.tabs, [:])
        #expect(!listFailed && listed.contains(tab.rawValue), "\(listed)")
        let (shot, shotFailed) = try await rig.call(.screenshot, named)
        #expect(!shotFailed && rig.files.count == 1, "\(shot)")
        let refusedByTool = rig.pause.snapshot.refusedByTool
        #expect(refusedByTool == ["click": 1, "fill": 1, "press": 1, "navigate": 2, "evaluate": 1, "dialog": 1, "tabs": 2, "steps": 1])

        rig.pause.set(false)
        let (clicked, clickFailed) = try await rig.call(.click, ["role": "button", "name": "FxStepsAdd"].merging(named) { $1 })
        #expect(!clickFailed, "\(clicked)")
        let resumed = try #require(try await rig.pageState(in: tab)["state"] as? [String: Any])
        #expect(resumed["add_clicks"] as? Int == 1 && resumed["clicks"] as? String == "fx-steps-clicks 1", "\(resumed)")
        print("pause page timings (ms): \(timings.sorted { $0.key < $1.key })")
        await finish(rig, tabs: [tab])
    }
}
