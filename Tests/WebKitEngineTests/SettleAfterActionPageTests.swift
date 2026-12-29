import AppKit
import Foundation
import MCP
import MCPTools
import OffstageEngine
import SPIGuard
import Testing
import WebKit
@_spi(Check) @testable import WebKitEngine

/// Settle after an action (ofs-vhe.15) on the real engine, in hidden tabs on loopback fixture servers only: the navigate
/// tool settles after its load, so a read right after it sees data the page fetched after its load event, with no wait
/// call; a page that never goes quiet returns at the 10 s cap with the not-settled line; a page that polls returns at the
/// cap saying so, and the next action settles without the request count (ofs-5uz.29); and the decided 500 ms window
/// sees content a page timer adds within it (300 ms) but not after it (1.5 s), after navigate and after a click-like
/// action. The 1.5 s case is the known limit (docs/architecture.md, "Settle after action"), recorded here, not hidden.
///
/// Every test ends with the page-policy checks: no visible window, no panel or modal window, the app never active, no
/// beep, and no timer lease left on the tab.
@MainActor
@Suite("Settle after action in hidden tabs", .serialized, .registryIsolated, .timeLimit(.hangBackstop))
struct SettleAfterActionPageTests {
    init() {
        _ = NSApplication.shared
        AppKitPatches.suppressAlertBeeps()
    }

    private struct Rig {
        let engine: WebKitEngine
        let session: SessionID
        let tab: TabID
        let view: WKWebView
        let server: FixtureServer
        let tool: NavigateTool
        let caller = CallerIdentity(claudeSessionID: "settle-after-action-tests", projectDirectory: nil, connectionID: 1)

        func navigate(_ page: String) async throws -> ToolReply {
            try await tool.run(ToolCall(tool: .navigate, arguments: ["url": .string(server.url(page).absoluteString)], caller: caller))
        }

        /// The page's text, read at once: no wait call, as an agent's next read.
        func text() async throws -> String {
            try await engine.read(tab, as: .text, timeout: .seconds(10)).body
        }
    }

    private func rig() async throws -> Rig {
        let engine = WebKitEngine()
        let server = try await FixtureServer.start()
        let session = try await engine.createSession(SessionOptions(storage: .ephemeral))
        let tab = try await engine.openTab(in: session)
        let tool = NavigateTool(engine: engine, tabs: SettleTestTab(target: TabTarget(session: session, tab: tab)))
        return Rig(engine: engine, session: session, tab: tab, view: try engine.webView(of: tab), server: server, tool: tool)
    }

    private func finish(_ rig: Rig) async {
        try? await rig.engine.closeTab(rig.tab)
        rig.server.stop()
        #expect(NSApp.windows.allSatisfy { !$0.isVisible }, "a window of the test process was visible")
        #expect(!NSApp.windows.contains { $0 is NSPanel }, "a panel was created")
        #expect(NSApp.modalWindow == nil, "a modal window was running")
        #expect(!NSApp.isActive)
        #expect(BeepAttribution.suppressedBeepCount(for: rig.view) == 0, "the page beeped")
        #expect(TimerThrottlingLeases.activeCount(for: rig.view.configuration.preferences) == 0, "a settle's timer lease outlived it")
    }

    private func inline(_ name: String, _ html: String) {
        FixtureServer.inlinePages.withLock { $0[name] = html }
    }

    private static let capLine = "not settled after 10 s: the page's content kept changing. The action itself went through; read the page, or wait for what you expect."
    private static let pollingLine = "not settled after 10 s: the page kept sending requests (it polls), so later actions on this page settle without the "
        + "request count. The action itself went through; read the page, or wait for what you expect."

    // MARK: Navigate

    @Test("navigate to a page that fetches its data after its load event: a read right after the reply sees the data, with no wait call",
          .runLimit(.minutes(1)))
    func fetchAfterLoad() async throws {
        let rig = try await rig()
        // Without the settle, for the record: the engine's navigate alone returns at the load event, before the fetch.
        _ = try await rig.engine.navigate(rig.tab, to: .url(rig.server.url("settle-late-data.html?ms=700")), timeout: .seconds(15))
        let unsettled = try await rig.text()
        print("SETTLE-AFTER-ACTION fetchAfterLoad: a read right after the engine's navigate alone \(unsettled.contains("fx-late-data arrived") ? "saw" : "did not see") the data")

        let reply = try await rig.navigate("settle-late-data.html?ms=700&again=1")
        let replied = ContinuousClock.now
        let text = try await rig.text()
        #expect(!reply.isError && reply.outcome == "Opened the page." && reply.pageChanged == true, "\(reply)")
        #expect(reply.details.last?.hasPrefix("settled in ") == true, "\(reply.details)")
        #expect(text.contains("fx-late-data arrived (late-data)"), "the read right after navigate missed the data: \(text)")
        let fetch = rig.server.served.last { $0.target.contains("tag=late-data") }
        let answered = try #require(fetch?.answered, "the page's fetch was never answered")
        #expect(answered < replied, "navigate replied before the page's data arrived")
        await finish(rig)
    }

    @Test("navigate to a page that never goes quiet: the reply is a success at the 10 s cap, with the not-settled line naming the DOM",
          .runLimit(.minutes(1)))
    func neverQuiet() async throws {
        let rig = try await rig()
        let started = ContinuousClock.now
        let reply = try await rig.navigate("settle-never-quiet.html")
        let elapsed = ContinuousClock.now - started
        #expect(!reply.isError && reply.outcome == "Opened the page.", "\(reply)")
        #expect(reply.details == [Self.capLine])
        #expect(reply.page?.title == "Fixture never quiet")
        #expect(elapsed >= .seconds(10) && elapsed < .seconds(15), "took \(elapsed)")
        await finish(rig)
    }

    /// The decided 10 s cap through the navigate tool (ofs-5uz.29); `SettlePollingPageTests` covers reloads, other tabs and
    /// slow requests with a shorter cap.
    @Test("navigate to a page that polls every 200 ms: a success at the 10 s cap whose line says the page polls; a click-like action's settle then runs on load and DOM quiet, in under 1.5 s, and its line says the request count was set aside",
          .runLimit(.minutes(1)))
    func pollingPage() async throws {
        let rig = try await rig()
        let started = ContinuousClock.now
        let reply = try await rig.navigate("settle-polling.html")
        let elapsed = ContinuousClock.now - started
        #expect(!reply.isError && reply.outcome == "Opened the page.", "\(reply)")
        #expect(reply.details == [Self.pollingLine])
        #expect(reply.page?.title == "Fixture polling")
        #expect(elapsed >= .seconds(10) && elapsed < .seconds(15), "took \(elapsed)")

        _ = try await rig.engine.evaluate("document.getElementById('mark').click(); return true", arguments: [:], in: rig.tab, timeout: .seconds(5))
        let result = await SettleAfterAction.wait(in: rig.tab, using: rig.engine)
        let outcome = try result.get()
        #expect(outcome.isSettled && outcome.polling == .setAside && outcome.elapsed < .milliseconds(1_500), "\(outcome)")
        let line = SettleAfterAction.line(for: result)
        #expect(line.hasPrefix("settled in ") && line.hasSuffix(", on the page's load and DOM quiet alone: the request count was set aside because this page polls"),
                "\(line)")
        #expect(try await rig.text().contains("fx-poll-marked"), "the click's change was not there for the read right after the settle")
        print("SETTLE-AFTER-ACTION pollingPage: navigate took \(elapsed); the click's settle: \(line)")
        await finish(rig)
    }

    /// The page's timer starts at its load event, before navigate's settle begins. Up to three tries for the 1.5 s case:
    /// another suite can hold the main actor past the page's 1.5 s, and then the read sees the content like any later
    /// read would. One try that settled in time shows the limit.
    @Test("navigate: content a page timer adds 300 ms after load is read right after the reply; at 1.5 s the settle has ended first (the known limit)",
          .runLimit(.minutes(2)))
    func timerAfterNavigate() async throws {
        let rig = try await rig()
        inline("settle-timer.html", """
            <!doctype html><title>timer</title><body><p>fx-timer-page</p><div id="slot"></div><script>
            const ms = Number(new URLSearchParams(location.search).get('ms'));
            addEventListener('load', () => setTimeout(() => { slot.textContent = 'fx-timer-content'; }, ms));
            </script></body>
            """)
        let inside = try await rig.navigate("settle-timer.html?ms=300")
        #expect(inside.details.last?.hasPrefix("settled in ") == true, "\(inside.details)")
        #expect(try await rig.text().contains("fx-timer-content"), "the 300 ms timer's content was missed")

        var tries: [(line: String, seen: Bool, took: Duration)] = []
        for attempt in 0..<3 {
            let started = ContinuousClock.now
            let reply = try await rig.navigate("settle-timer.html?ms=1500&try=\(attempt)")
            let took = ContinuousClock.now - started
            tries.append((reply.details.last ?? "", try await rig.text().contains("fx-timer-content"), took))
            if took < .milliseconds(1200) { break }
            print("SETTLE-AFTER-ACTION timerAfterNavigate: try \(attempt + 1) of 3 took \(took), past the page's 1.2 s; loading again")
        }
        let inTime = tries.first { $0.took < .milliseconds(1200) }
        #expect(inTime?.line.hasPrefix("settled in ") == true, "\(tries)")
        #expect(inTime?.seen == false, "the 1.5 s timer's content was already there: \(tries)")
        print("SETTLE-AFTER-ACTION timerAfterNavigate: 1.5 s timer, known limit: \(tries.map { "\($0.line), content seen: \($0.seen)" })")
        await finish(rig)
    }

    // MARK: A click-like action (the click tool, ofs-vhe.18, runs the same step: ClickToolPageTests)

    /// `delayed.html` inserts `#late` from a page timer the click starts, with no request and no DOM change before it.
    /// The coordinator's revised acceptance (2026-12-28): a 300 ms timer is seen by a read right after the action with no
    /// wait call; at 1.5 s the settle ends first and only a condition wait finds it.
    @Test("a click then the shared settle on delayed.html: the 300 ms timer's content is there at once; the 1.5 s one is not (the known limit)",
          .runLimit(.minutes(2)))
    func clickThenSettle() async throws {
        let rig = try await rig()
        func late() async throws -> Bool {
            try await rig.engine.evaluate("return !!document.getElementById('late')", arguments: [:], in: rig.tab, timeout: .seconds(5)) == .bool(true)
        }
        func clickAndSettle() async throws -> SettleOutcome {
            _ = try await rig.engine.evaluate("document.getElementById('reveal').click(); return true", arguments: [:], in: rig.tab, timeout: .seconds(5))
            return try await SettleAfterAction.wait(in: rig.tab, using: rig.engine).get()
        }

        _ = try await rig.navigate("delayed.html?ms=300")
        let inside = try await clickAndSettle()
        #expect(inside.isSettled, "\(inside)")
        #expect(try await late(), "the 300 ms timer's content was missed")

        var tries: [(outcome: SettleOutcome, seen: Bool)] = []
        for attempt in 0..<3 {
            _ = try await rig.navigate("delayed.html?try=\(attempt)")
            let outcome = try await clickAndSettle()
            tries.append((outcome, try await late()))
            if outcome.elapsed < .milliseconds(1200) { break }
            print("SETTLE-AFTER-ACTION clickThenSettle: try \(attempt + 1) of 3 took \(outcome.elapsed), past the page's 1.2 s; loading again")
        }
        let inTime = tries.first { $0.outcome.elapsed < .milliseconds(1200) }
        #expect(inTime?.outcome.isSettled == true, "\(tries.map(\.outcome))")
        #expect(inTime?.seen == false, "the 1.5 s timer's content was already there")
        print("SETTLE-AFTER-ACTION clickThenSettle: 1.5 s timer, known limit: settled in \(inTime.map { "\($0.outcome.elapsed)" } ?? "-"), content seen: \(inTime?.seen ?? true)")
        await finish(rig)
    }
}

/// The tests' only tab, whatever the call names; these calls name no session.
private struct SettleTestTab: TabResolving, SessionNaming {
    let target: TabTarget
    func resolveTab(for caller: CallerIdentity, requested: String?) async throws(EngineError) -> TabTarget { target }
    func nameSession(_ name: SessionName, for caller: CallerIdentity) async throws(EngineError) -> SessionNameChange {
        throw .invalidRequest("these tests name no session")
    }
    func sessionName(for caller: CallerIdentity) async throws(EngineError) -> String? { nil }
}
