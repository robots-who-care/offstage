import AppKit
import Foundation
import MCP
import MCPTools
import OffstageEngine
import SPIGuard
import Testing
import WebKit
@_spi(Check) @testable import WebKitEngine

/// Home, End, PageUp and PageDown on a hidden tab, by going live on demand (ofs-cmq; docs/architecture.md, "The press
/// tool" and "Going live on demand"), over the real engine with `goesLiveOnDemand` on (the app's setting), on
/// `press-named-keys.html`: a focused text field holding `fx-abcdef` with the caret after its third character, 1,500 px
/// down a page scrolled to 1200.
///
/// WebKit's key press, a hidden tab's only key route, has no spelling for these four keys (ofs-pn5), so a press of one,
/// alone or with modifiers, makes the tab live in place first (the same view, nothing loaded again: the fixture server
/// serves the page once) and the key then goes by the NSEvent route as one trusted keydown and keyup that scrolls the page
/// and leaves the field. The reply says the tab went live and why, and `automaticSwitches` lists the one switch with the
/// cause. A tab already live takes the key with no switch. A session pinned to the NSEvent route goes live too; one pinned
/// to the SPI route keeps its refusal, the tab hidden and nothing sent.
///
/// Safety: every test orders the session window in (alpha 0, parked off every display, never key) and runs alone; a
/// sentinel samples this process's on-screen windows every 10 ms, and each step checks that no window is on screen, visible
/// or key, the process never became active, no menu began to track and no beep was left unsuppressed. No test touches a
/// `<select>`, a date, color or datalist control, or the clipboard.
@MainActor
@Suite("Home, End, PageUp and PageDown going live on demand", .serialized, .registryIsolated, .timeLimit(.hangBackstop))
struct PressLiveOnDemandTests {
    init() {
        _ = NSApplication.shared
        AppKitPatches.suppressAlertBeeps()
    }

    static let page = "press-named-keys.html"

    @MainActor
    private struct Rig {
        let engine: WebKitEngine
        let session: SessionID
        let tab: TabID
        let view: WKWebView
        let server: FixtureServer
        let press: PressTool
        let caller = CallerIdentity(claudeSessionID: "press-live-on-demand-tests", projectDirectory: nil, connectionID: 1)

        func press(_ key: String) async throws -> ToolReply {
            try await press.run(ToolCall(tool: .press, arguments: ["key": .string(key)], caller: caller))
        }

        func page(_ body: String) async throws -> Any? {
            try await view.callAsyncJavaScript(body, arguments: [:], in: nil, contentWorld: .page)
        }

        /// The fixture's live state: `log`, `value`, `caret`, `caretEnd`, `scrollY`, `focused`.
        func state() async throws -> [String: Any] {
            let text = try await page("return JSON.stringify(__fixture.report().state)") as? String ?? "{}"
            return try JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any] ?? [:]
        }

        func reset() async throws {
            _ = try await page("__fixture.reset(); return true")
        }

        /// The window focus and blur events the page saw (`common.js`).
        func windowFocusEvents() async throws -> Int {
            let text = try await page("return JSON.stringify(__fixture.report().events)") as? String ?? "{}"
            let events = try JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: [String: Any]] ?? [:]
            return ["window-focus", "window-blur"].reduce(0) { $0 + (events[$1]?["count"] as? Int ?? 0) }
        }

        /// How often the fixture server served the page.
        var pageLoads: Int { server.served.filter { $0.path == "/" + PressLiveOnDemandTests.page }.count }

        func hosting() async throws -> HostingMode {
            try await engine.hostingMode(ofTab: tab)
        }

        func switches() throws -> [HostingSwitchReport] {
            try engine.session(session).automaticSwitches
        }

        func close() async {
            for summary in (try? await engine.tabs(in: session)) ?? [] { try? await engine.closeTab(summary.tab) }
            server.stop()
        }
    }

    /// A new engine with going live on demand on, one session and one tab on the fixture page, hosted `hosting` (hidden
    /// unless a session-level switch made it live before the tab opened); `route` pins the session's input route.
    private func rig(hosting: HostingMode = .hidden, route: ActionRoute? = nil) async throws -> Rig {
        try Task.checkCancellation()
        let server = try await FixtureServer.start()
        let engine = WebKitEngine()
        engine.goesLiveOnDemand = true
        let session = try await engine.createSession(SessionOptions(storage: .ephemeral))
        if hosting == .live { try await engine.setHostingMode(.live, for: session) }
        if let route { _ = try await engine.pinInputRoute(route, treatingAsMissing: [], for: session) }
        let tab = try await engine.openTab(in: session)
        let view = try engine.webView(of: tab)
        view.configuration.userContentController.add(try await ReaderPage.fence())
        try #require(NativePopupSuppression.menuRoute == .menuGate, "the menu gate must be in place before the page loads")
        _ = try await engine.navigate(tab, to: .url(server.url(Self.page)), timeout: .seconds(30))
        let tabs = LiveKeyTestTab(target: TabTarget(session: session, tab: tab))
        return Rig(engine: engine, session: session, tab: tab, view: view, server: server, press: PressTool(engine: engine, tabs: tabs))
    }

    private static func events(_ state: [String: Any], _ type: String) -> [[String: Any]] {
        (state["log"] as? [[String: Any]] ?? []).filter { $0["type"] as? String == type }
    }

    private static func inputs(_ state: [String: Any]) -> [String] {
        events(state, "input").compactMap { $0["inputType"] as? String }
    }

    /// How each key moves the page from 1200 (measured on the NSEvent route, ofs-pn5).
    static let scrolled: [String: (Int) -> Bool] = [
        "Home": { $0 < 100 }, "End": { $0 > 4000 }, "PageUp": { $0 < 1200 && $0 > 0 }, "PageDown": { $0 > 1200 && $0 < 4000 },
    ]

    /// The page saw `key` once, as one trusted keydown and keyup with its own key and code and exactly `modifiers` down, at
    /// the field, and nothing was typed: the value and the caret as `reset()` left them. Returns the scroll position after.
    @discardableResult
    private static func expectOneKey(_ state: [String: Any], _ key: String, modifiers: Set<String> = [], _ label: String,
                                     sourceLocation: SourceLocation = #_sourceLocation) -> Int {
        for type in ["keydown", "keyup"] {
            let seen = events(state, type).filter { $0["key"] as? String == key }
            #expect(seen.count == 1, "\(label): \(type)s \(seen)", sourceLocation: sourceLocation)
            guard let event = seen.first else { continue }
            #expect(event["code"] as? String == key && event["isTrusted"] as? Bool == true, "\(label): \(event)", sourceLocation: sourceLocation)
            #expect(["meta", "ctrl", "alt", "shift"].allSatisfy { (event[$0] as? Bool == true) == modifiers.contains($0) },
                    "\(label): modifiers \(event)", sourceLocation: sourceLocation)
            #expect(event["target"] as? String == "field", "\(label): \(event)", sourceLocation: sourceLocation)
        }
        // The NSEvent route sends a chord as one key event carrying its modifier flags, with no event for the modifier itself.
        #expect(events(state, "keydown").count == 1, "\(label): \(events(state, "keydown"))", sourceLocation: sourceLocation)
        #expect(inputs(state).isEmpty && state["value"] as? String == "fx-abcdef", "\(label): \(state)", sourceLocation: sourceLocation)
        #expect(state["focused"] as? String == "field", "\(label): the focus left the field: \(state)", sourceLocation: sourceLocation)
        return state["scrollY"] as? Int ?? -1
    }

    /// Nothing of the person's was touched: no window of this process on screen or visible but a transparent host window,
    /// none key, the process never active, no panel or modal, no menu tracking.
    private static func expectUnseen(_ step: String, menus: MenuWatch, sourceLocation: SourceLocation = #_sourceLocation) {
        #expect(NativeSurfaceTests.ScreenSentinel.ownWindowsOnScreen().isEmpty, "\(step): a window on screen", sourceLocation: sourceLocation)
        let visible = NSApp.windows.filter { $0.isVisible && !($0 is NativePopupSuppression.HostWindow && $0.alphaValue == 0) }
        #expect(visible.isEmpty, "\(step): visible \(visible)", sourceLocation: sourceLocation)
        #expect(NSApp.windows.allSatisfy { !$0.isKeyWindow } && NSApp.keyWindow == nil, "\(step): a window became key", sourceLocation: sourceLocation)
        #expect(!NSRunningApplication.current.isActive && !NSApp.isActive, "\(step): the test process became active", sourceLocation: sourceLocation)
        #expect(!NSApp.windows.contains { $0 is NSPanel } && NSApp.modalWindow == nil, "\(step): a panel or modal", sourceLocation: sourceLocation)
        #expect(menus.trackingStarts == 0, "\(step): a menu began to track", sourceLocation: sourceLocation)
    }

    /// The went-live line of the reply's notices for `key`, pressed on the tab the reply is about.
    private static func wentLiveLine(_ key: String) -> String {
        "This tab went live: it was hidden, and \(key) is a key hidden pages cannot receive (WebKit's key press, a hidden tab's "
            + "only key route, has no Home, End, PageUp or PageDown), so Offstage made it live in place (the same page, nothing "
            + "loaded again; its window stays off every display and is never shown) to press it by NSEvent. It stays live while "
            + "its pages are on this host, and goes back to hidden when it loads a page on another."
    }

    // MARK: Hidden tab

    @Test("hidden tab: Home, End, PageUp and PageDown each take the tab live in place (same view, the page served once) and reach the page once as a trusted key that scrolls it",
          .runLimit(.minutes(4)), .runsAlone)
    func eachKeyGoesLive() async throws {
        let sentinel = NativeSurfaceTests.ScreenSentinel(label: "press live on demand")
        defer { sentinel.stop() }
        let menus = MenuWatch()
        var record: [String] = []
        for name in KeyPress.liveOnlyKeys {
            let rig = try await rig()
            try await rig.reset()
            let view = rig.view
            #expect(try await rig.hosting() == .hidden && rig.view.window == nil, "\(name): the tab did not start hidden")
            let started = ContinuousClock.now
            let reply = try await rig.press(name)
            let took = ContinuousClock.now - started
            #expect(!reply.isError && reply.outcome == "Pressed \(name).", "\(name): \(reply)")
            #expect(reply.inputRoute == .nsevent && reply.failedInputRoutes.isEmpty, "\(name): \(reply)")
            #expect(reply.notices.map(\.line) == [Self.wentLiveLine(name)], "\(name): \(reply.notices)")
            let state = try await rig.state()
            let scrollY = Self.expectOneKey(state, name, name)
            #expect(Self.scrolled[name]?(scrollY) == true, "\(name): scrollY 1200 -> \(scrollY)")
            #expect(state["caret"] as? Int == 3, "\(name): the caret moved: \(state)")
            // In place: the same view in the session window, the page never loaded again, marked live on demand for the key.
            #expect(try rig.engine.webView(of: rig.tab) === view, "\(name): the view was replaced")
            #expect(view.window is NativePopupSuppression.HostWindow, "\(name): the view is not in the session window")
            #expect(rig.pageLoads == 1, "\(name): the server served the page \(rig.pageLoads) times")
            #expect(try await rig.hosting() == .live)
            #expect(try rig.engine.tab(rig.tab).liveOnDemand?.cause == .key(name))
            let switches = try rig.switches()
            #expect(switches.count == 1 && switches.first?.method == .inPlace && switches.first?.from == .hidden && switches.first?.to == .live,
                    "\(name): \(switches)")
            #expect(switches.first?.reason?.hasPrefix("live on demand (press): \(name) is a key hidden pages cannot receive: WebKit's key "
                + "press, a hidden tab's only key route, has no Home, End, PageUp or PageDown, so it goes by NSEvent on a live tab") == true,
                "\(name): \(String(describing: switches.first?.reason))")
            #expect(try await rig.windowFocusEvents() == 0, "\(name): the page saw window focus or blur")
            #expect(BeepAttribution.suppressedBeepCount(for: view) == 0, "\(name): the page beeped")
            Self.expectUnseen(name, menus: menus)
            record.append("\(name): took \(took), switch \(Int(switches.first?.elapsedMilliseconds ?? -1)) ms, scrollY 1200 -> \(scrollY)")
            await rig.close()
        }
        print("PRESS-LIVE-ON-DEMAND-RECORD\n" + record.joined(separator: "\n"))
        #expect(sentinel.samples > 0, "the sentinel never sampled")
        #expect(!NSApp.windows.contains { $0 is NativePopupSuppression.HostWindow && $0.isVisible }, "a host window is left")
    }

    @Test("hidden tab: a chord of one of the four goes live as the key does and reaches the page with its modifier; the engine called directly goes live too; a second key takes the live tab directly",
          .runLimit(.minutes(3)), .runsAlone)
    func modifiersAndTheEngine() async throws {
        let sentinel = NativeSurfaceTests.ScreenSentinel(label: "press live on demand chords")
        defer { sentinel.stop() }
        let menus = MenuWatch()
        var record: [String] = []
        for (keys, key, modifiers) in [("Shift+End", "End", Set(["shift"])), ("alt+pagedown", "PageDown", Set(["alt"]))] {
            let rig = try await rig()
            try await rig.reset()
            let view = rig.view
            let reply = try await rig.press(keys)
            let spelled = try #require(KeyPress.parse(keys)).keys
            #expect(!reply.isError && reply.outcome == "Pressed \(spelled)." && reply.inputRoute == .nsevent, "\(keys): \(reply)")
            #expect(reply.notices.map(\.line) == [Self.wentLiveLine(spelled)], "\(keys): \(reply.notices)")
            let state = try await rig.state()
            let scrollY = Self.expectOneKey(state, key, modifiers: modifiers, keys)
            // The Mac's key bindings give these chords to the field, not the page's scroll (measured on macOS 27.3): Shift+End
            // extends the selection to the field's end, and Option+PageDown leaves the caret and the page where they were.
            let (caretEnd, pageY) = keys == "Shift+End" ? (9, 1200) : (3, 1200)
            #expect(state["caret"] as? Int == 3 && state["caretEnd"] as? Int == caretEnd && scrollY == pageY, "\(keys): \(state)")
            #expect(try rig.engine.webView(of: rig.tab) === view && rig.pageLoads == 1, "\(keys): not in place")
            let switches = try rig.switches()
            #expect(switches.count == 1 && switches.first?.reason?.hasPrefix("live on demand (press): \(spelled) is a key hidden pages cannot receive") == true,
                    "\(keys): \(switches)")
            Self.expectUnseen(keys, menus: menus)
            record.append("\(keys): scrollY 1200 -> \(scrollY), caret \(state["caret"] ?? "?")-\(state["caretEnd"] ?? "?")")
            await rig.close()
        }

        // The engine called directly, with no tool before it: the press goes live first, and the session's notices say so.
        let rig = try await rig()
        try await rig.reset()
        let view = rig.view
        let outcome = try await rig.engine.perform(.press(keys: "pagedown", target: nil), in: rig.tab, timeout: .seconds(10))
        #expect(outcome.route == .nsevent && outcome.failedRoutes.isEmpty, "\(outcome)")
        let state = try await rig.state()
        #expect(Self.scrolled["PageDown"]?(Self.expectOneKey(state, "PageDown", "engine PageDown")) == true, "\(state)")
        let notices = try await rig.engine.takePageNotices(in: rig.session).events.compactMap { if case .wentLive(let live) = $0 { live } else { nil } }
        #expect(notices.map(\.cause) == [.key("PageDown")] && notices.map(\.trigger) == [.press] && notices.first?.tab == rig.tab, "\(notices)")
        #expect(try rig.engine.webView(of: rig.tab) === view && rig.pageLoads == 1)
        // A second key on the tab, now live, goes straight by NSEvent: no second switch, no notice.
        try await rig.reset()
        let home = try await rig.press("Home")
        #expect(!home.isError && home.inputRoute == .nsevent && home.notices.isEmpty, "\(home)")
        #expect(Self.scrolled["Home"]?(Self.expectOneKey(try await rig.state(), "Home", "Home after")) == true)
        let switches = try rig.switches()
        #expect(switches.count == 1, "\(switches)")
        #expect(try await rig.windowFocusEvents() == 0, "the page saw window focus or blur")
        #expect(BeepAttribution.suppressedBeepCount(for: view) == 0, "the page beeped")
        Self.expectUnseen("engine", menus: menus)
        await rig.close()
        print("PRESS-LIVE-ON-DEMAND-RECORD modifiers\n" + record.joined(separator: "\n"))
        #expect(sentinel.samples > 0, "the sentinel never sampled")
    }

    // MARK: Live tab, and pinned routes

    @Test("a tab already live takes Home directly, with no switch and no notice; pinned to the NSEvent route a hidden tab goes live; pinned to the SPI route it stays hidden with the refusal and nothing sent",
          .runLimit(.minutes(3)), .runsAlone)
    func liveTabAndPins() async throws {
        let sentinel = NativeSurfaceTests.ScreenSentinel(label: "press live on demand pins")
        defer { sentinel.stop() }
        let menus = MenuWatch()

        let live = try await rig(hosting: .live)
        try await live.reset()
        #expect(live.view.window is NativePopupSuppression.HostWindow, "a live tab is in its host window")
        let home = try await live.press("Home")
        #expect(!home.isError && home.outcome == "Pressed Home." && home.inputRoute == .nsevent && home.notices.isEmpty, "\(home)")
        #expect(Self.scrolled["Home"]?(Self.expectOneKey(try await live.state(), "Home", "live Home")) == true)
        let liveSwitches = try live.switches()
        #expect(liveSwitches.isEmpty && live.pageLoads == 1, "\(liveSwitches)")
        #expect(try live.engine.tab(live.tab).liveOnDemand == nil, "a tab made live otherwise is not live on demand")
        Self.expectUnseen("live", menus: menus)
        await live.close()

        let nsevent = try await rig(route: .nsevent)
        try await nsevent.reset()
        let end = try await nsevent.press("End")
        #expect(!end.isError && end.inputRoute == .nsevent && end.notices.map(\.line) == [Self.wentLiveLine("End")], "\(end)")
        #expect(Self.scrolled["End"]?(Self.expectOneKey(try await nsevent.state(), "End", "pinned NSEvent End")) == true)
        #expect(try nsevent.switches().count == 1 && nsevent.pageLoads == 1)
        Self.expectUnseen("pinned NSEvent", menus: menus)
        await nsevent.close()

        let spi = try await rig(route: .spi)
        try await spi.reset()
        let refused = try await spi.press("PageUp")
        #expect(refused.isError && refused.outcome.hasPrefix("Nothing was sent: PageUp is a key this tab cannot press: a hidden tab takes keys "
            + "through WebKit's key press, which has no PageUp key, and Offstage could not make the tab live to press it by NSEvent "
            + "(this session's input is pinned to the SPI route, whose key press has no such key)."), "\(refused)")
        let untouched = try await spi.state()
        #expect((untouched["log"] as? [Any])?.isEmpty == true && untouched["scrollY"] as? Int == 1200, "\(untouched)")
        #expect(try await spi.hosting() == .hidden && spi.view.window == nil && (try spi.switches()).isEmpty)
        // The engine called directly: the no-route error, ending with why the tab was not made live.
        do {
            let outcome = try await spi.engine.perform(.press(keys: "PageUp", target: nil), in: spi.tab, timeout: .seconds(10))
            Issue.record("the pinned press went through: \(outcome)")
        } catch {
            guard case .capabilityUnavailable(let detail, .noInputRoute) = error else { throw error }
            #expect(detail.hasSuffix("; Offstage did not make the tab live for it: this session's input is pinned to the SPI route, "
                + "whose key press has no such key"), "\(detail)")
        }
        #expect((try await spi.state()["log"] as? [Any])?.isEmpty == true)
        Self.expectUnseen("pinned SPI", menus: menus)
        await spi.close()
        #expect(sentinel.samples > 0, "the sentinel never sampled")
        #expect(!NSApp.windows.contains { $0 is NativePopupSuppression.HostWindow && $0.isVisible }, "a host window is left")
    }

    // MARK: Branches that leave the tab hidden

    @Test("hidden tab: a session window shown to the person keeps it hidden, with the reveal reason and nothing sent", .runLimit(.minutes(2)), .runsAlone)
    func staysHiddenWhileRevealed() async throws {
        let sentinel = NativeSurfaceTests.ScreenSentinel(label: "press live on demand staysHiddenWhileRevealed")
        defer { sentinel.stop() }
        let menus = MenuWatch()

        // Another session's window is shown to the person: a stand-in object marks a reveal, no window is needed.
        let revealedRig = try await rig()
        try await revealedRig.reset()
        let stand = NSObject()
        InjectionScope.setRevealed(true, for: stand)
        defer { InjectionScope.setRevealed(false, for: stand) }
        let revealed = try await revealedRig.press("End")
        InjectionScope.setRevealed(false, for: stand)
        #expect(revealed.isError && revealed.outcome.hasPrefix("Nothing was sent: End is a key this tab cannot press:"), "\(revealed)")
        #expect(revealed.outcome.contains("revealed to the person"), "\(revealed)")
        #expect((try await revealedRig.state()["log"] as? [Any])?.isEmpty == true)
        #expect(try await revealedRig.hosting() == .hidden && revealedRig.view.window == nil && (try revealedRig.switches()).isEmpty)
        Self.expectUnseen("revealed", menus: menus)
        await revealedRig.close()

        #expect(sentinel.samples > 0, "the sentinel never sampled")
    }

    @Test("hidden tab: a call running in another live page of the session refuses the switch, and nothing is sent", .runLimit(.minutes(2)), .runsAlone)
    func staysHiddenWhileSwitchRefused() async throws {
        let sentinel = NativeSurfaceTests.ScreenSentinel(label: "press live on demand staysHiddenWhileSwitchRefused")
        defer { sentinel.stop() }
        let menus = MenuWatch()

        // A call running in another live page of the session refuses the switch.
        let busy = try await rig()
        try await busy.reset()
        let other = try await busy.engine.openTab(in: busy.session)
        _ = try await busy.engine.navigate(other, to: .url(busy.server.url(Self.page)), timeout: .seconds(30))
        _ = try await busy.engine.switchHosting(.live, ofTab: other)
        let engine = busy.engine
        let running = Task { @MainActor in
            try await engine.evaluate("await new Promise(done => setTimeout(done, 5000)); return 1", arguments: [:], world: .page,
                                      in: other, timeout: .seconds(10))
        }
        try await Task.sleep(for: .milliseconds(300))
        let refused = try await busy.press("End")
        #expect(refused.isError && refused.outcome.contains("the switch was refused ("), "\(refused)")
        #expect(try await busy.hosting() == .hidden && busy.view.window == nil)
        #expect(try busy.switches().filter { $0.reason?.hasPrefix("live on demand (press)") == true }.isEmpty)
        _ = try? await running.value
        #expect((try await busy.state()["log"] as? [Any])?.isEmpty == true)
        Self.expectUnseen("busy", menus: menus)
        await busy.close()

        #expect(sentinel.samples > 0, "the sentinel never sampled")
    }

    @Test("hidden tab: a held dialog throws blockedByDialog and nothing is sent", .runLimit(.minutes(2)), .runsAlone)
    func staysHiddenWithHeldDialog() async throws {
        let sentinel = NativeSurfaceTests.ScreenSentinel(label: "press live on demand staysHiddenWithHeldDialog")
        defer { sentinel.stop() }
        let menus = MenuWatch()

        // A held dialog throws blockedByDialog and sends nothing.
        let held = try await rig()
        try await held.reset()
        // Not awaited: the page is paused by the confirm, so the script call returns only once it is answered.
        let raising = Task { @MainActor in (try? await held.page("window.__held = confirm('fx-held'); return true")) != nil }
        for _ in 0..<50 where try await held.engine.openDialogs(in: held.tab).isEmpty { try await Task.sleep(for: .milliseconds(100)) }
        let dialog = try #require(try await held.engine.openDialogs(in: held.tab).first)
        do {
            let why = try await held.engine.goLive(forKey: try #require(KeyPress.parse("End")), in: held.tab)
            Issue.record("the switch went ahead with a dialog held: \(String(describing: why))")
        } catch {
            guard let engineError = error as? EngineError, case .blockedByDialog = engineError else { throw error }
        }
        let reply = try await held.press("End")
        #expect(reply.isError, "\(reply)")
        #expect(try await held.hosting() == .hidden && held.view.window == nil && (try held.switches()).isEmpty)
        _ = try await held.engine.answerDialog(.dismiss, in: held.tab)
        #expect(dialog.kind == .confirm)
        _ = await raising.value
        #expect((try await held.state()["log"] as? [Any])?.isEmpty == true)
        Self.expectUnseen("held dialog", menus: menus)
        await held.close()
        #expect(sentinel.samples > 0, "the sentinel never sampled")
    }
}

private struct LiveKeyTestTab: TabResolving {
    let target: TabTarget
    func resolveTab(for caller: CallerIdentity, requested: String?) async throws(EngineError) -> TabTarget { target }
}
