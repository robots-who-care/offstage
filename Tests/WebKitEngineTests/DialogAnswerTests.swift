import AppKit
import Foundation
import MCP
import MCPTools
import OffstageEngine
import SPIGuard
import Testing
import WebKit
@_spi(Check) @testable import WebKitEngine

/// The dialog tool (ofs-vhe.27) over the real engine, in real hidden tabs on `dialog-tool.html`: the answer and the settle
/// after it (ofs-vhe.15) run inside `watchingNextLoad`, so the page sees the answer, a load the answer starts is followed
/// and reported (also when the page fetches first), a load that fails is reported, a second dialog or a closed tab ends
/// the wait at once, and an answer that starts nothing returns once the page settles.
///
/// Each page opens its dialog from its load handler, so the navigate that loads it fails at once with
/// `blockedByDialog`, as the agent sees it. Every test ends with the page-policy checks: no visible
/// window, no panel or modal window, the app never active, no beep, and no timer lease left on the tab.
@MainActor
@Suite("Dialog answers in hidden tabs", .serialized, .registryIsolated, .timeLimit(.hangBackstop))
struct DialogAnswerTests {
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
        let tool: DialogTool
        let caller = CallerIdentity(claudeSessionID: "dialog-answer-tests", projectDirectory: nil, connectionID: 1)

        func answer(_ arguments: [String: MCP.Value]) async throws -> ToolReply {
            try await tool.run(ToolCall(tool: .dialog, arguments: arguments, caller: caller))
        }
    }

    private func rig() async throws -> Rig {
        let engine = WebKitEngine()
        let server = try await FixtureServer.start()
        let session = try await engine.createSession(SessionOptions(storage: .ephemeral))
        let tab = try await engine.openTab(in: session)
        let tool = DialogTool(engine: engine, tabs: DialogTestTab(target: TabTarget(session: session, tab: tab)))
        return Rig(engine: engine, session: session, tab: tab, view: try engine.webView(of: tab), server: server, tool: tool)
    }

    private func finish(_ rig: Rig) {
        rig.server.stop()
        #expect(NSApp.windows.allSatisfy { !$0.isVisible }, "a window of the test process was visible")
        #expect(!NSApp.windows.contains { $0 is NSPanel }, "a panel was created")
        #expect(NSApp.modalWindow == nil, "a modal window was running")
        #expect(!NSApp.isActive)
        #expect(BeepAttribution.suppressedBeepCount(for: rig.view) == 0, "the page beeped")
        #expect(TimerThrottlingLeases.activeCount(for: rig.view.configuration.preferences) == 0, "a settle's timer lease outlived it")
    }

    /// Loads `dialog-tool.html?<query>` and returns the dialog its load handler holds.
    private func open(_ query: String, in rig: Rig) async throws -> PageDialog {
        do {
            _ = try await rig.engine.navigate(rig.tab, to: .url(rig.server.url("dialog-tool.html?\(query)")), timeout: .seconds(20))
        } catch .blockedByDialog(let dialog) {
            return dialog
        }
        throw EngineError.invalidRequest("the page loaded without holding a dialog")
    }

    /// A page-world value as JSON, or nil when it is undefined or the page does not answer in time.
    private func pageJSON(_ view: WKWebView, _ expression: String) async -> String? {
        try? await awaitCallback("page value", timeout: .seconds(2)) { (done: @escaping @Sendable (String?) -> Void) in
            view.callAsyncJavaScript("return JSON.stringify(\(expression))", arguments: [:], in: nil, in: .page) { result in
                done((try? result.get()) as? String)
            }
        }
    }

    /// The fixture state `key` as JSON, read once: the settle has run, so the page has acted on the answer.
    private func state(_ view: WKWebView, _ key: String) async -> String? {
        await pageJSON(view, "__fixture.get('\(key)')")
    }

    private func settleLine(_ reply: ToolReply) -> String? { reply.details.last }

    @Test("accept and dismiss a held confirm: the page sees true, then false, before the reply; no load, so the call returns once the page settles",
          .runLimit(.minutes(1)))
    func confirm() async throws {
        let rig = try await rig()
        defer { finish(rig) }

        let held = try await open("ask=confirm", in: rig)
        #expect(held.kind == .confirm && held.message == "fx-confirm" && held.tab == rig.tab)
        let started = ContinuousClock.now
        let accepted = try await rig.answer(["action": "accept"])
        let elapsed = ContinuousClock.now - started
        #expect(!accepted.isError)
        #expect(accepted.outcome == "Answered the confirm. The answer started no new page load; read the page to see what changed.")
        #expect(settleLine(accepted)?.hasPrefix("settled in ") == true, "\(accepted.details)")
        #expect(elapsed >= .milliseconds(500) && elapsed < .seconds(8), "waited \(elapsed)")
        // The page was paused in its own load handler: the settle waited for that load to finish.
        #expect(!rig.view.isLoading)
        #expect(await state(rig.view, "confirm_result") == "true", "the reply came before the page acted on the answer")
        #expect(try await rig.engine.read(rig.tab, as: .text, timeout: .seconds(10)).body.contains("confirm returned true"))

        let again = try await open("ask=confirm&message=fx-again", in: rig)
        let dismissed = try await rig.answer(["action": "dismiss"])
        #expect(dismissed.outcome.hasSuffix("The answer started no new page load; read the page to see what changed."))
        #expect(again.message == "fx-again")
        #expect(await state(rig.view, "confirm_result") == "false")
        #expect(try await rig.engine.openDialogs(in: rig.tab).isEmpty)
    }

    @Test("a prompt gets the typed text, its default when none is given, null on dismiss", .runLimit(.minutes(1)))
    func prompt() async throws {
        let rig = try await rig()
        defer { finish(rig) }

        let held = try await open("ask=prompt&default=fx-default", in: rig)
        #expect(held.kind == .prompt && held.message == "fx-prompt" && held.defaultText == "fx-default")
        _ = try await rig.answer(["action": "accept", "prompt_text": "fx-typed"])
        #expect(await state(rig.view, "prompt_result") == "\"fx-typed\"")
        #expect(try await rig.engine.read(rig.tab, as: .text, timeout: .seconds(10)).body.contains("prompt returned \"fx-typed\""))

        _ = try await open("ask=prompt&default=fx-default", in: rig)
        _ = try await rig.answer(["action": "accept"])
        #expect(await state(rig.view, "prompt_result") == "\"fx-default\"")

        _ = try await open("ask=prompt", in: rig)
        _ = try await rig.answer(["action": "accept"])
        #expect(await state(rig.view, "prompt_result") == "\"\"", "no default: OK sends an empty string")

        _ = try await open("ask=prompt&default=fx-default", in: rig)
        _ = try await rig.answer(["action": "dismiss"])
        #expect(await state(rig.view, "prompt_result") == "null")
    }

    @Test("an answer that submits a form: the load it starts is followed to its end and reported with its URL and title, then the page settles",
          .runLimit(.minutes(1)))
    func submitLoads() async throws {
        let rig = try await rig()
        defer { finish(rig) }

        _ = try await open("ask=submit", in: rig)
        let reply = try await rig.answer(["action": "accept"])
        #expect(reply.outcome == "Answered the confirm. The page then loaded a new page.", "\(reply)")
        #expect(reply.pageChanged == true && settleLine(reply)?.hasPrefix("settled in ") == true, "\(reply.details)")
        #expect(reply.page == PageContent(url: rig.server.url("nav-target.html?from=dialog").absoluteString, title: "Fixture nav target"))
        #expect(try await rig.engine.tabs(in: rig.session).first?.url == rig.server.url("nav-target.html?from=dialog"))

        _ = try await open("ask=submit", in: rig)
        let canceled = try await rig.answer(["action": "dismiss"])
        #expect(canceled.outcome == "Answered the confirm. The answer started no new page load; read the page to see what changed.", "Cancel submits nothing")
        #expect(await state(rig.view, "confirm_result") == "false")
    }

    /// The interim wait this replaced gave a load 500 ms to begin, so a page that fetched first read as "no load"
    /// (ofs-vhe.27's open item): the fetch now holds the settle, and the load it leads to is followed.
    @Test("an answer after which the page fetches for 800 ms, then submits: the load is still followed and reported", .runLimit(.minutes(1)))
    func fetchThenSubmit() async throws {
        let rig = try await rig()
        defer { finish(rig) }

        _ = try await open("ask=fetchsubmit&wait=800", in: rig)
        let reply = try await rig.answer(["action": "accept"])
        #expect(reply.outcome == "Answered the confirm. The page then loaded a new page.", "\(reply)")
        #expect(reply.page?.url == rig.server.url("nav-target.html?from=dialog").absoluteString)
        #expect(settleLine(reply)?.hasPrefix("settled in ") == true, "\(reply.details)")
        let fetched = rig.server.served.first { $0.target.contains("tag=before-submit") }
        #expect(fetched?.answered != nil, "the page's fetch was answered before the submit")
    }

    @Test("an answer whose load fails reports the failure; the answer stands and the reply is not an error", .runLimit(.minutes(1)))
    func submitFails() async throws {
        let rig = try await rig()
        defer { finish(rig) }

        _ = try await open("ask=submit&to=/no-such-page.html", in: rig)
        let reply = try await rig.answer(["action": "accept"])
        #expect(!reply.isError)
        #expect(reply.outcome.hasPrefix("Answered the confirm. The page then tried to load a new page, which failed; the error is in the page block."),
                "\(reply.outcome)")
        #expect(reply.page?.body?.hasPrefix("load error: ") == true && reply.page?.body?.contains("404") == true, "\(String(describing: reply.page))")
        #expect(try await rig.engine.openDialogs(in: rig.tab).isEmpty)
    }

    /// Closing a tab detaches its navigation delegate, so WebKit's report of the canceled load never arrives: the close
    /// ends the settle (`SettleSignals.close`) and the load watch (`NavigationTracker.endForClosedTab`) at once.
    @Test("a tab closed while the answer's load runs ends the wait at once; the reply says the tab closed", .runLimit(.minutes(1)))
    func tabClosedDuringLoad() async throws {
        let rig = try await rig()
        defer { finish(rig) }

        _ = try await open("ask=submit&to=/delay/8000", in: rig)
        let tool = rig.tool, caller = rig.caller
        let answering = Task { @MainActor in try await tool.run(ToolCall(tool: .dialog, arguments: ["action": "accept"], caller: caller)) }
        // The form's load is under way once the web view names the slow address (the server holds it 8 s).
        let deadline = ContinuousClock.now + .seconds(5)
        while rig.view.url?.path != "/delay/8000", ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(20)) }
        #expect(rig.view.url?.path == "/delay/8000", "the answer started no load")
        try await Task.sleep(for: .milliseconds(100))
        let closed = ContinuousClock.now
        try await rig.engine.closeTab(rig.tab)
        let reply = try await answering.value
        #expect(ContinuousClock.now - closed < .seconds(2), "the wait outlived its tab by \(ContinuousClock.now - closed)")
        #expect(reply.outcome == "Answered the confirm. The tab then closed." && reply.pageChanged == true && reply.page == nil, "\(reply)")
        #expect(try await rig.engine.tabs(in: rig.session).isEmpty)
    }

    @Test("a second dialog the page opens after the answer ends the wait at once and is reported held", .runLimit(.minutes(1)))
    func secondDialog() async throws {
        let rig = try await rig()
        defer { finish(rig) }

        let first = try await open("ask=twice", in: rig)
        let started = ContinuousClock.now
        let reply = try await rig.answer(["action": "accept"])
        #expect(ContinuousClock.now - started < .seconds(2), "the wait did not end when the second dialog opened")
        #expect(first.message == "fx-first")
        let second = try #require(try await rig.engine.openDialogs(in: rig.tab).first)
        #expect(second.kind == .prompt && second.message == "fx-second" && second.tab == rig.tab && second.id > first.id)
        #expect(reply.outcome == "Answered the confirm. The page then opened another dialog (dialog \(second.id)), which pauses it until it is answered.")
        #expect(reply.details.isEmpty, "the outcome line already says why the wait ended")
        #expect(reply.notices.contains { $0.line.hasPrefix("Dialog \(second.id): a prompt is open on this tab") })

        let answered = try await rig.answer(["action": "accept", "prompt_text": "fx-name"])
        #expect(settleLine(answered)?.hasPrefix("settled in ") == true, "\(answered.details)")
        #expect(await state(rig.view, "twice_result") == "[true,\"fx-name\"]")
    }

    @Test("nothing held: the error says so, and the page is untouched", .runLimit(.minutes(1)))
    func nothingHeld() async throws {
        let rig = try await rig()
        defer { finish(rig) }

        _ = try await rig.engine.navigate(rig.tab, to: .url(rig.server.url("dialog-tool.html")), timeout: .seconds(20))
        let reply = try await rig.answer(["action": "accept"])
        #expect(reply.isError && reply.outcome.hasPrefix("No confirm or prompt is open on this tab, so there is nothing to answer."), "\(reply)")
        #expect(try await rig.engine.read(rig.tab, as: .text, timeout: .seconds(10)).body.contains("no answer yet"))
    }

    // MARK: The load watch itself

    @Test("watchingNextLoad: a load begun inside the body and not yet committed is pending; none begun is none; one before the watch is not counted",
          .runLimit(.minutes(1)))
    func loadWatch() async throws {
        let rig = try await rig()
        defer { finish(rig) }
        _ = try await rig.engine.navigate(rig.tab, to: .url(rig.server.url("nav-target.html")), timeout: .seconds(20))

        let quiet = try await rig.engine.watchingNextLoad(in: rig.tab) { () async throws(EngineError) in 1 }
        #expect(quiet.load == .none)

        let engine = rig.engine, tab = rig.tab
        let slow = try await engine.watchingNextLoad(in: tab) { @MainActor () async throws(EngineError) -> Bool in
            _ = try await engine.evaluate("location.href = '/delay/3000'; return true", arguments: [:], in: tab, timeout: .seconds(5))
            let view = try engine.webView(of: tab)
            let deadline = ContinuousClock.now + .seconds(5)
            while !view.isLoading, ContinuousClock.now < deadline { try? await Task.sleep(for: .milliseconds(20)) }
            return view.isLoading
        }
        #expect(slow.value, "the load never began")
        #expect(slow.load == .pending, "\(slow.load)")

        // The same load, already under way when the next watch starts, is not that watch's.
        let later = try await engine.watchingNextLoad(in: tab) { () async throws(EngineError) in 2 }
        #expect(later.load == .none, "\(later.load)")
        try await rig.engine.closeTab(rig.tab)
    }
}

/// The tests' only tab, whatever the call names.
private struct DialogTestTab: TabResolving {
    let target: TabTarget
    func resolveTab(for caller: CallerIdentity, requested: String?) async throws(EngineError) -> TabTarget { target }
}
