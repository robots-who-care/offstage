import AppKit
import Foundation
import MCP
import MCPTools
import OffstageEngine
import SPIGuard
import Testing
import WebKit
@_spi(Check) @testable import WebKitEngine

/// The click tool (ofs-vhe.18) over the real engine, in hidden product tabs (windowless views from `WebViewFactory`, with
/// beep and native popup suppression) fenced to loopback fixture servers: a click by ref, by role and name and by text
/// reaches the page as trusted input (pointerdown through click, `isTrusted` true) on the product's own input router; a
/// confirm the click raises, or a page timer raises during the settle, is answered under `acceptDialogs` and held without
/// it; and content a 300 ms timer adds after the click is there for a read right after the reply.
///
/// No test touches a `<select>`, a date, color or datalist control, or writes the clipboard. Every test ends with the
/// page-policy checks: no visible window, no panel or modal window, the app never active, no beep, and no timer lease left.
@MainActor
@Suite("The click tool in hidden tabs", .serialized, .registryIsolated, .timeLimit(.hangBackstop))
struct ClickToolPageTests {
    init() {
        _ = NSApplication.shared
        AppKitPatches.suppressAlertBeeps()
    }

    private struct Rig {
        let engine: WebKitEngine
        let session: SessionID
        let tab: TabID
        let view: WKWebView
        let servers: [FixtureServer]
        let tool: ClickTool
        let caller = CallerIdentity(claudeSessionID: "click-tool-page-tests", projectDirectory: nil, connectionID: 1)

        func click(_ arguments: [String: MCP.Value]) async throws -> ToolReply {
            try await tool.run(ToolCall(tool: .click, arguments: arguments, caller: caller))
        }

        func snapshot() async throws -> PageSnapshot {
            try #require(try await engine.read(tab, as: .snapshot, timeout: .seconds(20)).snapshot)
        }

        func ref(_ snapshot: PageSnapshot, _ role: String, _ name: String, sourceLocation: SourceLocation = #_sourceLocation) throws -> String {
            try #require(snapshot.lines.first { $0.role == role && $0.name == name }?.ref, "no \(role) \"\(name)\" with a ref",
                         sourceLocation: sourceLocation)
        }

        /// A page-world value as JSON, or nil when the page does not answer in time (as while a dialog holds it).
        func pageJSON(_ expression: String) async -> String? {
            let view = self.view
            return try? await awaitCallback("page value", timeout: .seconds(3)) { (done: @escaping @Sendable (String?) -> Void) in
                view.callAsyncJavaScript("return JSON.stringify(\(expression))", arguments: [:], in: nil, in: .page) { result in
                    done((try? result.get()) as? String)
                }
            }
        }

        /// The fixture's report (`common.js`): events by type with `count` and `isTrusted`, and the page's state.
        func report() async throws -> [String: Any] {
            let json = try #require(await pageJSON("__fixture.report()"), "the page did not answer")
            return try #require(try JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: Any])
        }

        func reset() async { _ = await pageJSON("(__fixture.reset(), true)") }
    }

    private func rig(page: String, pair: Bool = false) async throws -> Rig {
        let servers: [FixtureServer]
        if pair {
            let (first, second) = try await FixtureServer.startPair()
            servers = [first, second]
        } else {
            servers = [try await FixtureServer.start()]
        }
        let engine = WebKitEngine()
        let session = try await engine.createSession(SessionOptions(storage: .ephemeral))
        let tab = try await engine.openTab(in: session)
        let view = try engine.webView(of: tab)
        view.configuration.userContentController.add(try await ReaderPage.fence())
        _ = try await engine.navigate(tab, to: .url(servers[0].url(page)), timeout: .seconds(30))
        let tool = ClickTool(engine: engine, tabs: ClickTestTab(target: TabTarget(session: session, tab: tab)))
        return Rig(engine: engine, session: session, tab: tab, view: view, servers: servers, tool: tool)
    }

    private func finish(_ rig: Rig) async {
        try? await rig.engine.closeTab(rig.tab)
        for server in rig.servers { server.stop() }
        #expect(NSApp.windows.allSatisfy { !$0.isVisible }, "a window of the test process was visible")
        #expect(!NSApp.windows.contains { $0 is NSPanel }, "a panel was created")
        #expect(NSApp.modalWindow == nil, "a modal window was running")
        #expect(!NSApp.isActive)
        #expect(BeepAttribution.suppressedBeepCount(for: rig.view) == 0, "the page beeped")
        #expect(TimerThrottlingLeases.activeCount(for: rig.view.configuration.preferences) == 0, "a settle's timer lease outlived it")
    }

    private static let pointerSequence = ["pointerdown", "mousedown", "pointerup", "mouseup", "click"]

    // MARK: Trusted input

    @Test("a click by ref, by role and name and by text lands on its element as trusted input, pointerdown through click, by the SPI route; the reply says so and settles",
          .runLimit(.minutes(2)))
    func trustedClicks() async throws {
        let rig = try await rig(page: "targeting.html", pair: true)
        // The frames are script-inserted: wait until a read reaches them, as the targeting tests do.
        var snapshot = try await rig.snapshot()
        for _ in 0..<50 where !TargetingTests.targetingReady(snapshot) {
            try await Task.sleep(for: .milliseconds(100))
            snapshot = try await rig.snapshot()
        }
        let golf = try rig.ref(snapshot, "button", "Golf")
        let juliet = try rig.ref(snapshot, "button", "Juliet")
        let cases: [(arguments: [String: MCP.Value], id: String, resolved: String?)] = [
            (["ref": .string(golf)], "b7", nil),
            (["role": "button", "name": "Juliet", "exact": true], "b10", juliet),
            (["text": "Foxtrot"], "b6", try rig.ref(snapshot, "button", "Foxtrot")),
        ]
        for (arguments, id, resolved) in cases {
            await rig.reset()
            let reply = try await rig.click(arguments)
            #expect(!reply.isError, "\(arguments): \(reply)")
            #expect(reply.inputRoute == .spi && reply.failedInputRoutes.isEmpty, "\(arguments): the product router did not click by the SPI route")
            #expect(reply.details.last?.hasPrefix("settled in ") == true, "\(arguments): \(reply.details)")
            #expect(reply.pageChanged == false, "\(arguments): a click that only sets state changes no text")
            if let resolved {
                #expect(reply.outcome == "Clicked the element at ref \(resolved).")
                #expect(reply.details.first?.hasPrefix("target: ") == true && reply.details.first?.contains("resolved to ref \(resolved)") == true)
                #expect(reply.page?.body?.hasPrefix("clicked: button ") == true, "the element's name goes in the page block: \(String(describing: reply.page))")
            } else {
                #expect(reply.outcome == "Clicked the element at ref \(golf).")
            }
            let report = try await rig.report()
            let events = report["events"] as? [String: [String: Any]] ?? [:]
            for type in Self.pointerSequence {
                #expect(events[type]?["count"] as? Int == 1, "\(arguments): \(type) \(String(describing: events[type]))")
                #expect(events[type]?["isTrusted"] as? Bool == true, "\(arguments): \(type) was not trusted")
            }
            #expect(events["click"]?["target"] as? String == id)
            #expect((report["state"] as? [String: Any])?["clicked"] as? String == id)
        }
        await finish(rig)
    }

    @Test("a 300 ms timer the click starts adds content inside the settle: a read right after the reply sees it, with no wait call",
          .runLimit(.minutes(1)))
    func delayedContent() async throws {
        let rig = try await rig(page: "delayed.html?ms=300")
        let reply = try await rig.click(["role": "button", "name": "FxReveal"])
        #expect(!reply.isError && reply.details.last?.hasPrefix("settled in ") == true, "\(reply)")
        #expect(try await rig.snapshot().lines.contains { $0.name == "FxLate" && $0.ref != nil }, "the timer's content was not there")
        #expect(reply.pageChanged == true, "the click added text")
        await finish(rig)
    }

    // MARK: Dialogs

    @Test("acceptDialogs answers the confirm the click raises and the page goes on; without it the confirm is held and the page paused until it is answered",
          .runLimit(.minutes(1)))
    func confirmUnderAcceptDialogs() async throws {
        let rig = try await rig(page: "dialogs.html")

        let accepted = try await rig.click(["role": "button", "name": "FxConfirm", "acceptDialogs": true])
        #expect(!accepted.isError && !accepted.outcome.contains("paused"), "\(accepted)")
        #expect(accepted.details.last?.hasPrefix("settled in ") == true, "\(accepted.details)")
        #expect(accepted.notices.contains { $0.line.contains("the page asked a confirm and Offstage answered OK at once, as the action asked") },
                "\(accepted.notices)")
        #expect(try await rig.engine.openDialogs(in: rig.tab).isEmpty)
        #expect(await rig.pageJSON("__fixture.get('confirm_result')") == "true")

        let held = try await rig.click(["role": "button", "name": "FxConfirm"])
        #expect(!held.isError, "the click went through")
        let dialog = try #require(try await rig.engine.openDialogs(in: rig.tab).first)
        #expect(dialog.kind == .confirm && dialog.message == "fx-confirm")
        #expect(held.outcome.hasSuffix("The page then opened a confirm (dialog \(dialog.id)), which pauses it until it is answered."), "\(held.outcome)")
        #expect(held.pageChanged == nil && !held.details.contains { $0.hasPrefix("settled") })
        #expect(held.notices.contains { $0.line.hasPrefix("Dialog \(dialog.id): a confirm is open on this tab, and its page is paused") })
        _ = try await rig.engine.answerDialog(.dismiss, in: rig.tab)
        #expect(await rig.pageJSON("__fixture.get('confirm_result')") == "false")
        await finish(rig)
    }

    /// A confirm a page timer raises 200 ms after the click, while the tab settles: only a scope that holds the settle
    /// too covers it.
    @Test("a confirm a page timer raises during the settle: answered under acceptDialogs, whose scope holds the settle; held without it",
          .runLimit(.minutes(1)))
    func timerConfirmDuringSettle() async throws {
        FixtureServer.inlinePages.withLock {
            $0["click-late-confirm.html"] = """
                <!doctype html><html><head><meta charset="utf-8"><script src="/fixture-config.js"></script><script src="/common.js"></script>\
                <title>Fixture late confirm</title></head><body>\
                <button id="late" aria-label="FxLateConfirm" style="display:block;height:34px;min-width:200px">late confirm</button>\
                <script>late.onclick = () => setTimeout(() => __fixture.set('late_result', confirm('fx-late')), 200);</script>\
                </body></html>
                """
        }
        let rig = try await rig(page: "click-late-confirm.html")

        let accepted = try await rig.click(["role": "button", "name": "FxLateConfirm", "acceptDialogs": true])
        #expect(!accepted.isError && !accepted.outcome.contains("paused"), "\(accepted)")
        #expect(accepted.notices.contains { $0.line.contains("the page asked a confirm and Offstage answered OK at once, as the action asked") },
                "the settle ran outside the scope: \(accepted.notices.map(\.line))")
        #expect(try await rig.engine.openDialogs(in: rig.tab).isEmpty)
        #expect(await rig.pageJSON("__fixture.get('late_result')") == "true")

        let held = try await rig.click(["role": "button", "name": "FxLateConfirm"])
        #expect(!held.isError)
        let dialog = try #require(try await rig.engine.openDialogs(in: rig.tab).first, "the timer's confirm was not held: \(held)")
        #expect(held.outcome.hasSuffix("The page then opened a confirm (dialog \(dialog.id)), which pauses it until it is answered."), "\(held.outcome)")
        #expect(!held.details.contains { $0.hasPrefix("settled") || $0.hasPrefix("not settled") }, "\(held.details)")
        _ = try await rig.engine.answerDialog(.dismiss, in: rig.tab)
        #expect(await rig.pageJSON("__fixture.get('late_result')") == "false")
        await finish(rig)
    }
}

/// The tests' only tab, whatever the call names.
private struct ClickTestTab: TabResolving {
    let target: TabTarget
    func resolveTab(for caller: CallerIdentity, requested: String?) async throws(EngineError) -> TabTarget { target }
}
