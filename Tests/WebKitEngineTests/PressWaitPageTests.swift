import AppKit
import Foundation
import MCP
import MCPTools
import OffstageEngine
import SPIGuard
import Testing
import WebKit
@_spi(Check) @testable import WebKitEngine

/// The press and wait tools (ofs-vhe.20) over the real engine, in hidden product tabs (windowless views from
/// `WebViewFactory`, with beep and native popup suppression) fenced to loopback fixture servers.
///
/// - press: the named keys reach the focused field of `press-keys.html` as one trusted keydown each, with the right key and
///   code and no modifier, on the SPI route, with no window focus or blur; a chord on the hidden tab is refused with
///   nothing sent; keys the page leaves unhandled (on the page itself, no field focused) make no beep. Every named key,
///   with its effect on the field, and Home, End, PageUp and PageDown on a live tab are `PressNamedKeyPageTests` (ofs-pn5).
/// - wait: each condition on `wait-conditions.html`, the change made by a page timer about a second after the wait starts:
///   text that appears, text that disappears, the address by `pushState` and by a navigation (with the text watch re-armed
///   on the new document), text in a frame, a timeout, a fixed time, a dialog and a closed tab that end it early, and a
///   canceled task that ends it and leaves no observer armed in the page.
///
/// No test touches a `<select>`, a date, color or datalist control, or writes the clipboard. Every test ends with the
/// page-policy checks: no visible window, no panel or modal window, the app never active, no beep, and no timer lease left.
@MainActor
@Suite("The press and wait tools in hidden tabs", .serialized, .registryIsolated, .timeLimit(.hangBackstop))
struct PressWaitPageTests {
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
        let press: PressTool
        let wait: WaitTool
        let caller = CallerIdentity(claudeSessionID: "press-wait-page-tests", projectDirectory: nil, connectionID: 1)

        func press(_ key: String) async throws -> ToolReply {
            try await press.run(ToolCall(tool: .press, arguments: ["key": .string(key)], caller: caller))
        }

        func wait(_ arguments: [String: MCP.Value]) async throws -> ToolReply {
            try await wait.run(ToolCall(tool: .wait, arguments: arguments, caller: caller))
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

        /// The fixture's state (`common.js` report's `state`), with the page's live values.
        func state() async throws -> [String: Any] {
            let json = try #require(await pageJSON("__fixture.report()"), "the page did not answer")
            let report = try #require(try JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: Any])
            return report["state"] as? [String: Any] ?? [:]
        }

        /// The window focus and blur events the page saw (`common.js`).
        func windowFocusEvents() async throws -> Int {
            let json = try #require(await pageJSON("__fixture.report().events"), "the page did not answer")
            let events = try #require(try JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: [String: Any]])
            return ["window-focus", "window-blur"].reduce(0) { $0 + (events[$1]?["count"] as? Int ?? 0) }
        }

        func reset() async { _ = await pageJSON("(__fixture.reset(), true)") }

        /// How many condition-wait slices are armed in the main frame's agent world (the observers a wait left behind).
        @MainActor
        func armedSlices() async -> Int? {
            let view = self.view
            let script = "const waits = globalThis.\(ConditionWait.registryName); return waits ? waits.size : 0;"
            let world = WebViewFactory.agentWorld
            return try? await awaitCallback("armed slices", timeout: .seconds(3)) { (done: @escaping @Sendable (Int?) -> Void) in
                view.callAsyncJavaScript(script, arguments: [:], in: nil, in: world) { result in
                    done(((try? result.get()) as? NSNumber)?.intValue)
                }
            }
        }
    }

    private func rig(page: String) async throws -> Rig {
        let server = try await FixtureServer.start()
        let engine = WebKitEngine()
        let session = try await engine.createSession(SessionOptions(storage: .ephemeral))
        let tab = try await engine.openTab(in: session)
        let view = try engine.webView(of: tab)
        view.configuration.userContentController.add(try await ReaderPage.fence())
        _ = try await engine.navigate(tab, to: .url(server.url(page)), timeout: .seconds(30))
        let tabs = PressWaitTestTab(target: TabTarget(session: session, tab: tab))
        return Rig(engine: engine, session: session, tab: tab, view: view, server: server,
                   press: PressTool(engine: engine, tabs: tabs), wait: WaitTool(engine: engine, tabs: tabs))
    }

    private func finish(_ rig: Rig) async {
        try? await rig.engine.closeTab(rig.tab)
        rig.server.stop()
        #expect(NSApp.windows.allSatisfy { !$0.isVisible }, "a window of the test process was visible")
        #expect(!NSApp.windows.contains { $0 is NSPanel }, "a panel was created")
        #expect(NSApp.modalWindow == nil, "a modal window was running")
        #expect(!NSApp.isActive)
        #expect(BeepAttribution.suppressedBeepCount(for: rig.view) == 0, "the page beeped")
        #expect(TimerThrottlingLeases.activeCount(for: rig.view.configuration.preferences) == 0, "a wait's or settle's timer lease outlived it")
    }

    // MARK: press

    @Test("the named keys reach the focused field as one trusted keydown each, with the key and code and no modifier, by the SPI route; no window focus or blur",
          .runLimit(.minutes(2)))
    func namedKeys() async throws {
        let rig = try await rig(page: "press-keys.html")
        for key in ["Enter", "Escape", "Tab", "ArrowUp", "ArrowDown", "ArrowLeft", "ArrowRight"] {
            await rig.reset()
            let reply = try await rig.press(key)
            #expect(!reply.isError, "\(key): \(reply)")
            #expect(reply.outcome == "Pressed \(key).", "\(key)")
            #expect(reply.inputRoute == .spi && reply.failedInputRoutes.isEmpty, "\(key): \(reply)")
            #expect(reply.details.last?.hasPrefix("settled in ") == true, "\(key): \(reply.details)")
            #expect(reply.page?.body == "focus: textbox \"Press field\" (input)", "\(key): \(String(describing: reply.page))")
            let state = try await rig.state()
            let keys = state["keys"] as? [[String: Any]] ?? []
            let downs = keys.filter { $0["type"] as? String == "keydown" }
            #expect(downs.count == 1, "\(key): \(keys)")
            let down = try #require(downs.first, "\(key): no keydown")
            #expect(down["key"] as? String == key && down["code"] as? String == key, "\(key): \(down)")
            #expect(down["isTrusted"] as? Bool == true, "\(key): the keydown was not trusted")
            #expect(["meta", "ctrl", "alt", "shift"].allSatisfy { down[$0] as? Bool == false }, "\(key): \(down)")
            #expect(down["target"] as? String == "field", "\(key): \(down)")
            #expect(state["focused"] as? String == "field", "\(key): the focus left the field")
            print("PRESS-RECORD \(key): caret \(state["caret"] ?? "?") of \(state["length"] ?? "?")")
        }
        #expect(try await rig.windowFocusEvents() == 0, "the page saw window focus or blur")
        await finish(rig)
    }

    @Test("a chord on the hidden tab is refused with nothing sent; keys the page leaves unhandled, with no field focused, make no beep",
          .runLimit(.minutes(2)))
    func chordRefusedAndUnhandledKeysSilent() async throws {
        let rig = try await rig(page: "press-keys.html")
        await rig.reset()
        let chord = try await rig.press("Meta+ArrowRight")
        #expect(chord.isError && chord.outcome.hasPrefix("Nothing was sent: Meta+ArrowRight is a chord, and this tab cannot take one: a hidden tab takes keys through"))
        #expect(chord.inputRoute == nil)
        #expect((try await rig.state()["keys"] as? [Any])?.isEmpty == true, "the chord reached the page")
        #expect(try await rig.engine.hostingMode(ofTab: rig.tab) == .hidden, "the tool switched hosting")

        // No field focused: the keys reach the page itself, which handles none of them.
        _ = await rig.pageJSON("(document.getElementById('field').blur(), true)")
        for key in ["Escape", "Enter", "ArrowDown", "k"] {
            let reply = try await rig.press(key)
            #expect(!reply.isError, "\(key): \(reply)")
            #expect(reply.page?.body == "focus: the page itself (no element has the focus)", "\(key): \(String(describing: reply.page))")
            #expect(BeepAttribution.suppressedBeepCount(for: rig.view) == 0, "\(key): the unhandled key reached the beep path")
        }
        let keys = try await rig.state()["keys"] as? [[String: Any]] ?? []
        #expect(keys.filter { $0["type"] as? String == "keydown" }.count == 4, "\(keys)")
        #expect(try await rig.windowFocusEvents() == 0)
        await finish(rig)
    }

    // MARK: wait

    @Test("text that appears and text that disappears, each by a page timer after the wait began: met, case-insensitively, after the change",
          .runLimit(.minutes(2)))
    func textAppearsAndDisappears() async throws {
        let rig = try await rig(page: "wait-conditions.html?ms=900")
        _ = await rig.pageJSON("(__wait.show(), true)")
        let shown = try await rig.wait(["text": "FX-WAIT-appeared", "timeoutMs": 6_000])
        #expect(!shown.isError, "\(shown)")
        #expect(shown.outcome.hasPrefix("condition met after ") && shown.outcome.hasSuffix(": the text is on the page"), "\(shown.outcome)")
        #expect(shown.inputRoute == nil && shown.pageChanged == nil && shown.details.isEmpty, "a wait is not an action: \(shown)")
        #expect(shown.page?.title == "Fixture wait conditions")
        #expect((try await rig.state())["shown_after_ms"] != nil, "met before the page changed")

        _ = await rig.pageJSON("(__wait.hide(), true)")
        let began = ContinuousClock.now
        let gone = try await rig.wait(["textGone": "fx-wait-going", "text": "fx-wait-appeared", "timeoutMs": 6_000])
        let took = ContinuousClock.now - began
        #expect(!gone.isError && gone.outcome.hasSuffix(": the text is on the page and the textGone text is not on the page"), "\(gone)")
        #expect(took >= .milliseconds(700) && took < .seconds(4), "met after \(took)")
        print("WAIT-RECORD textGone met after \(took)")
        await finish(rig)
    }

    @Test("the address by pushState, then by a navigation together with text gone: met once the new document holds, the text watch re-armed on it",
          .runLimit(.minutes(2)))
    func urlByPushStateAndNavigation() async throws {
        let rig = try await rig(page: "wait-conditions.html?ms=900")
        _ = await rig.pageJSON("(__wait.push(), true)")
        let pushed = try await rig.wait(["urlMatches": "*/wait-conditions.html?step=pushed", "timeoutMs": 6_000])
        #expect(!pushed.isError && pushed.outcome.hasSuffix(": the URL matches urlMatches"), "\(pushed)")
        #expect(rig.view.url?.query == "step=pushed")

        _ = await rig.pageJSON("(__wait.go(), true)")
        let began = ContinuousClock.now
        let went = try await rig.wait(["urlMatches": "/nav-target\\.html\\?from=wait$/", "textGone": "fx-wait-going", "timeoutMs": 8_000])
        let took = ContinuousClock.now - began
        #expect(!went.isError, "\(went)")
        #expect(went.outcome.hasSuffix(": the textGone text is not on the page and the URL matches urlMatches"), "\(went.outcome)")
        // Met at the new document's commit or soon after: its title may not have arrived yet.
        #expect(went.page?.url?.hasSuffix("/nav-target.html?from=wait") == true && rig.view.url?.path == "/nav-target.html", "\(String(describing: went.page))")
        print("WAIT-RECORD navigation reply page: \(String(describing: went.page))")
        #expect(took >= .milliseconds(700), "met before the navigation: \(took)")
        print("WAIT-RECORD navigation met after \(took)")
        await finish(rig)
    }

    @Test("text a timer writes into a frame: the frames the reader reaches are read too, and the reply says which", .runLimit(.minutes(2)))
    func textInAFrame() async throws {
        let rig = try await rig(page: "wait-conditions.html?frame=1&ms=900")
        _ = await rig.pageJSON("(__wait.frameShow(), true)")
        let reply = try await rig.wait(["text": "fx-wait-frame-later", "timeoutMs": 6_000])
        #expect(!reply.isError, "\(reply)")
        #expect(reply.details == ["text read in the main frame and 1 frame"], "\(reply.details)")
        await finish(rig)
    }

    @Test("a text that never appears: not met at the timeout, in about the time asked; a fixed time waits that long and says so", .runLimit(.minutes(2)))
    func timeoutAndFixedTime() async throws {
        let rig = try await rig(page: "wait-conditions.html")
        var began = ContinuousClock.now
        let never = try await rig.wait(["text": "fx-never-there", "timeoutMs": 1_000])
        var took = ContinuousClock.now - began
        #expect(never.isError && never.outcome.hasPrefix("condition not met after 1"), "\(never.outcome)")
        #expect(never.outcome.hasSuffix(": the text is not on the page"), "\(never.outcome)")
        #expect(took >= .milliseconds(1_000) && took < .milliseconds(2_500), "not met after \(took)")
        #expect(never.page?.url?.hasSuffix("/wait-conditions.html") == true)

        began = ContinuousClock.now
        let fixed = try await rig.wait(["timeMs": 500])
        took = ContinuousClock.now - began
        #expect(!fixed.isError && fixed.outcome.hasPrefix("waited "), "\(fixed.outcome)")
        #expect(took >= .milliseconds(500) && took < .milliseconds(1_500), "waited \(took)")
        print("WAIT-RECORD timeout \(never.outcome); fixed \(fixed.outcome) in \(took)")
        #expect(await rig.armedSlices() == 0, "a slice outlived its wait")
        await finish(rig)
    }

    @Test("a confirm the page raises during the wait ends it early, not met, naming the dialog; the lease is given back at once", .runLimit(.minutes(2)))
    func dialogEndsTheWait() async throws {
        let rig = try await rig(page: "wait-conditions.html")
        _ = await rig.pageJSON("(setTimeout(() => confirm('fx-wait-confirm'), 400), true)")
        let began = ContinuousClock.now
        let reply = try await rig.wait(["text": "fx-never-there", "timeoutMs": 8_000])
        let took = ContinuousClock.now - began
        let dialog = try #require(try await rig.engine.openDialogs(in: rig.tab).first, "no dialog held")
        #expect(reply.isError && reply.outcome.hasSuffix(": dialog \(dialog.id) paused the page during the wait (see its line below)"), "\(reply.outcome)")
        #expect(reply.notices.first?.line.hasPrefix("Dialog \(dialog.id): a confirm is open on this tab") == true, "\(reply.notices)")
        #expect(took < .seconds(4), "the wait ran on after the dialog: \(took)")
        #expect(TimerThrottlingLeases.activeCount(for: rig.view.configuration.preferences) == 0, "the lease outlived the dialog's end of the wait")
        _ = try await rig.engine.answerDialog(.dismiss, in: rig.tab)
        // The cut-off slice ends itself at its own timeout once the page resumes.
        var armed = await rig.armedSlices()
        for _ in 0..<20 where armed != 0 {
            try await Task.sleep(for: .milliseconds(100))
            armed = await rig.armedSlices()
        }
        #expect(armed == 0, "a slice outlived its wait by more than 2 s after the page resumed")
        await finish(rig)
    }

    /// The order a loaded main actor can give (ofs-w0s): the page's dialog reaches the call's watcher, which ends the wait,
    /// before the task that runs the wait has begun. Made here directly, so it does not depend on the load.
    @Test("a wait a dialog ended before it began takes no timer lease and arms nothing", .runLimit(.minutes(1)))
    func endedBeforeItBegan() async throws {
        let rig = try await rig(page: "wait-conditions.html")
        let wait = ConditionWait(tab: try rig.engine.tab(rig.tab), condition: PageCondition(text: "fx-never-there"), timeout: .seconds(5))
        wait.end(abortingSlices: false)
        let running = Task { @MainActor in await wait.run() }
        running.cancel()
        let outcome = await running.value
        #expect(outcome.end == .canceled, "\(outcome)")
        #expect(TimerThrottlingLeases.activeCount(for: rig.view.configuration.preferences) == 0, "the ended wait took a lease")
        #expect(await rig.armedSlices() == 0, "the ended wait armed a slice")
        await finish(rig)
    }

    @Test("a canceled wait (an MCP cancellation) ends at once and releases its observers; a closed tab ends a wait as not met", .runLimit(.minutes(2)))
    func cancellationAndClosedTab() async throws {
        let rig = try await rig(page: "wait-conditions.html")
        let engine = rig.engine, tab = rig.tab
        let waiting = Task { @MainActor in
            try await engine.waitForCondition(PageCondition(text: "fx-never-there"), in: tab, timeout: .seconds(20))
        }
        try await Task.sleep(for: .milliseconds(1_300))
        #expect(await rig.armedSlices() == 1, "the wait had no slice armed")
        let canceled = ContinuousClock.now
        waiting.cancel()
        let outcome = try await waiting.value
        let took = ContinuousClock.now - canceled
        #expect(outcome.end == .canceled, "\(outcome)")
        #expect(took < .seconds(1), "the canceled wait ran on for \(took)")
        #expect(TimerThrottlingLeases.activeCount(for: rig.view.configuration.preferences) == 0, "the lease outlived the canceled wait")
        var armed = await rig.armedSlices()
        for _ in 0..<10 where armed != 0 {
            try await Task.sleep(for: .milliseconds(100))
            armed = await rig.armedSlices()
        }
        #expect(armed == 0, "the abort left a slice armed")

        // A tab that closes during the wait.
        let closing = Task { @MainActor in
            try await engine.waitForCondition(PageCondition(text: "fx-never-there"), in: tab, timeout: .seconds(20))
        }
        try await Task.sleep(for: .milliseconds(500))
        let closed = ContinuousClock.now
        try await engine.closeTab(tab)
        let ended = try await closing.value
        #expect(ended.end == .tabClosed && ended.url == nil, "\(ended)")
        #expect(ContinuousClock.now - closed < .seconds(2))
        await finish(rig)
    }
}

private struct PressWaitTestTab: TabResolving {
    let target: TabTarget
    func resolveTab(for caller: CallerIdentity, requested: String?) async throws(EngineError) -> TabTarget { target }
}
