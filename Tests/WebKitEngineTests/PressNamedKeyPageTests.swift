import AppKit
import Foundation
import MCP
import MCPTools
import OffstageEngine
import SPIGuard
import Testing
import WebKit
@_spi(Check) @testable import WebKitEngine

/// Every named key of the press tool (`KeyPress.namedKeys`) over the real engine, on `press-named-keys.html` (ofs-pn5): a
/// focused text field holding `fx-abcdef` with the caret after its third character, on a page scrolled to 1200.
///
/// - Hidden tab, the SPI route (WebKit's key press): each key either reaches the field as one trusted keydown with its own
///   key and code and the Mac's default action (Backspace deletes one character, Space types one space, ArrowUp moves the
///   caret to a one-line field's start, ...), in the spelling `KeyPress.keyPressSpellings` gives it, or, for Home, End,
///   PageUp and PageDown, which WebKit's key press would type as their letters, is refused before anything is sent with
///   the tool's line (`PressTool.keyOnHiddenReply`, whose wording `PressToolTests` checks): no key event, no input, the value, caret and scroll unchanged. The
///   engine refuses them too, in any case, when called directly. This engine has going live on demand off (the engine's
///   default); with it on, as in the app, those four take the tab live first (ofs-cmq, `PressLiveOnDemandTests`).
/// - Live tab, automatic order: the SPI route rules those four out up front and the NSEvent route presses them, one
///   trusted keydown each that scrolls the page and leaves the caret; a session pinned to the SPI route gets the no-route
///   refusal naming the SPI route's reason, with nothing sent.
///
/// No test touches a `<select>`, a date, color or datalist control, or the clipboard. The hidden test ends with the
/// page-policy checks (no visible window, no panel or modal, the app never active, no beep); the live one also runs the
/// on-screen sentinel and checks that the parked host window never becomes key.
@MainActor
@Suite("Named keys in product tabs", .serialized, .registryIsolated, .timeLimit(.hangBackstop))
struct PressNamedKeyPageTests {
    init() {
        _ = NSApplication.shared
        AppKitPatches.suppressAlertBeeps()
    }

    /// What the page sees for a key the SPI route sends: the keydown's key and code, the input events, and the field's
    /// value and caret after, from `fx-abcdef` with the caret at 3 (measured on macOS 27.3; `KeyPress.keyPressSpellings`).
    struct Expected {
        let key: String
        let code: String
        let inputs: [String]
        let value: String
        let caret: Int
    }

    static let expected: [String: Expected] = [
        "Enter": Expected(key: "Enter", code: "Enter", inputs: [], value: "fx-abcdef", caret: 3),
        "Return": Expected(key: "Enter", code: "Enter", inputs: [], value: "fx-abcdef", caret: 3),
        "Tab": Expected(key: "Tab", code: "Tab", inputs: [], value: "fx-abcdef", caret: 3),
        "Escape": Expected(key: "Escape", code: "Escape", inputs: [], value: "fx-abcdef", caret: 3),
        "Backspace": Expected(key: "Backspace", code: "Backspace", inputs: ["deleteContentBackward"], value: "fxabcdef", caret: 2),
        "Delete": Expected(key: "Delete", code: "Delete", inputs: ["deleteContentForward"], value: "fx-bcdef", caret: 3),
        "Space": Expected(key: " ", code: "Space", inputs: ["insertText"], value: "fx- abcdef", caret: 4),
        "ArrowUp": Expected(key: "ArrowUp", code: "ArrowUp", inputs: [], value: "fx-abcdef", caret: 0),
        "ArrowDown": Expected(key: "ArrowDown", code: "ArrowDown", inputs: [], value: "fx-abcdef", caret: 9),
        "ArrowLeft": Expected(key: "ArrowLeft", code: "ArrowLeft", inputs: [], value: "fx-abcdef", caret: 2),
        "ArrowRight": Expected(key: "ArrowRight", code: "ArrowRight", inputs: [], value: "fx-abcdef", caret: 4),
    ]

    @MainActor
    private struct Rig {
        let engine: WebKitEngine
        let session: SessionID
        let tab: TabID
        let view: WKWebView
        let server: FixtureServer
        let press: PressTool
        let caller = CallerIdentity(claudeSessionID: "press-named-key-tests", projectDirectory: nil, connectionID: 1)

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
    }

    private func rig(hosting: HostingMode = .hidden) async throws -> Rig {
        let server = try await FixtureServer.start()
        let engine = WebKitEngine()
        let session = try await engine.createSession(SessionOptions(storage: .ephemeral))
        if hosting == .live { try await engine.setHostingMode(.live, for: session) }
        let tab = try await engine.openTab(in: session)
        let view = try engine.webView(of: tab)
        view.configuration.userContentController.add(try await ReaderPage.fence())
        _ = try await engine.navigate(tab, to: .url(server.url("press-named-keys.html")), timeout: .seconds(30))
        let tabs = NamedKeyTestTab(target: TabTarget(session: session, tab: tab))
        return Rig(engine: engine, session: session, tab: tab, view: view, server: server, press: PressTool(engine: engine, tabs: tabs))
    }

    private static func keydowns(_ state: [String: Any]) -> [[String: Any]] {
        (state["log"] as? [[String: Any]] ?? []).filter { $0["type"] as? String == "keydown" }
    }

    private static func inputs(_ state: [String: Any]) -> [String] {
        (state["log"] as? [[String: Any]] ?? []).filter { $0["type"] as? String == "input" }.compactMap { $0["inputType"] as? String }
    }

    /// Nothing reached the page: no key or input event, and the field and the scroll as `reset()` left them.
    private static func expectUntouched(_ state: [String: Any], _ label: String, sourceLocation: SourceLocation = #_sourceLocation) {
        #expect((state["log"] as? [Any])?.isEmpty == true, "\(label): the page saw \(state["log"] ?? "?")", sourceLocation: sourceLocation)
        #expect(state["value"] as? String == "fx-abcdef" && state["caret"] as? Int == 3 && state["scrollY"] as? Int == 1200,
                "\(label): \(state)", sourceLocation: sourceLocation)
    }

    // MARK: Hidden tab

    @Test("hidden tab: each named key reaches the field as itself by the SPI route, or is refused with nothing sent; no name is ever typed as letters",
          .runLimit(.minutes(3)))
    func hiddenTab() async throws {
        let rig = try await rig()
        #expect(KeyPress.liveOnlyKeys == ["Home", "End", "PageUp", "PageDown"])
        #expect(Set(Self.expected.keys) == Set(KeyPress.keyPressSpellings.keys), "every key the SPI route sends has an expectation")
        var table: [String] = []
        for name in KeyPress.namedKeys {
            try await rig.reset()
            let reply = try await rig.press(name)
            let state = try await rig.state()
            let downs = Self.keydowns(state)
            if let expected = Self.expected[name] {
                #expect(!reply.isError && reply.outcome == "Pressed \(name).", "\(name): \(reply)")
                #expect(reply.inputRoute == .spi && reply.failedInputRoutes.isEmpty, "\(name): \(reply)")
                #expect(downs.count == 1, "\(name): \(downs)")
                let down = try #require(downs.first, "\(name): no keydown")
                #expect(down["key"] as? String == expected.key && down["code"] as? String == expected.code, "\(name): \(down)")
                #expect(down["isTrusted"] as? Bool == true, "\(name): the keydown was not trusted")
                #expect(["meta", "ctrl", "alt", "shift"].allSatisfy { down[$0] as? Bool == false }, "\(name): \(down)")
                #expect(down["target"] as? String == "field", "\(name): \(down)")
                #expect(Self.inputs(state) == expected.inputs, "\(name): \(Self.inputs(state))")
                #expect(state["value"] as? String == expected.value && state["caret"] as? Int == expected.caret, "\(name): \(state)")
                #expect(state["scrollY"] as? Int == 1200, "\(name): the page scrolled: \(state)")
            } else {
                #expect(reply.isError && reply.outcome.hasPrefix("Nothing was sent: \(name) is a key this tab cannot press: a hidden tab takes "
                    + "keys through WebKit's key press, which has no \(name) key"), "\(name): \(reply)")
                #expect(reply.inputRoute == nil, "\(name): \(reply)")
                Self.expectUntouched(state, name)
            }
            #expect(state["focused"] as? String == "field", "\(name): the focus left the field")
            table.append("\(name): \(reply.isError ? "refused" : "pressed") keydowns \(downs.map { "\($0["key"] ?? "?")/\($0["code"] ?? "?")" }) "
                + "value \(state["value"] ?? "?") caret \(state["caret"] ?? "?") scrollY \(state["scrollY"] ?? "?")")
        }
        print("NAMED-KEY-RECORD hidden SPI route:\n" + table.joined(separator: "\n"))

        // The engine itself, below the tool: a live-only key in any case is ruled out of the SPI route up front, so with no
        // route left on a hidden tab it is the no-route error naming why, and nothing reaches the page.
        for keys in ["Home", "end", "PAGEUP", "PageDown"] {
            try await rig.reset()
            let name = try #require(KeyPress.namedKey(keys))
            do {
                let outcome = try await rig.engine.perform(.press(keys: keys, target: nil), in: rig.tab, timeout: .seconds(10))
                Issue.record("\(keys) went through: \(outcome)")
            } catch {
                guard case .capabilityUnavailable(let detail, .noInputRoute) = error else {
                    Issue.record("\(keys): \(error)")
                    continue
                }
                #expect(detail.contains("spi: " + Keystrokes.keyPressCannotSend(name)), "\(keys): \(detail)")
            }
            Self.expectUntouched(try await rig.state(), "engine \(keys)")
        }
        // A named key in another case is still that key, in its key press spelling: never its letters.
        for (keys, key, value) in [("space", " ", "fx- abcdef"), ("return", "Enter", "fx-abcdef"), ("BACKSPACE", "Backspace", "fxabcdef")] {
            try await rig.reset()
            let outcome = try await rig.engine.perform(.press(keys: keys, target: nil), in: rig.tab, timeout: .seconds(10))
            #expect(outcome.route == .spi, "\(keys): \(outcome)")
            let state = try await rig.state()
            #expect(Self.keydowns(state).map { $0["key"] as? String } == [key] && state["value"] as? String == value, "\(keys): \(state)")
        }
        #expect(try await rig.windowFocusEvents() == 0, "the page saw window focus or blur")
        try? await rig.engine.closeTab(rig.tab)
        rig.server.stop()
        #expect(NSApp.windows.allSatisfy { !$0.isVisible }, "a window of the test process was visible")
        #expect(!NSApp.windows.contains { $0 is NSPanel }, "a panel was created")
        #expect(NSApp.modalWindow == nil, "a modal window was running")
        #expect(!NSApp.isActive)
        #expect(BeepAttribution.suppressedBeepCount(for: rig.view) == 0, "the page beeped")
    }

    // MARK: Live tab

    @Test("live tab, automatic order: Home, End, PageUp and PageDown go by the NSEvent route, one trusted keydown each that scrolls the page; pinned to SPI they are its refusal",
          .runLimit(.minutes(2)), .runsAlone)
    func liveTab() async throws {
        try Task.checkCancellation()
        let sentinel = NativeSurfaceTests.ScreenSentinel(label: "named keys live")
        let menus = MenuWatch()
        let rig: Rig
        do {
            rig = try await self.rig(hosting: .live)
        } catch {
            sentinel.stop()
            throw error
        }
        defer {
            rig.view.window?.orderOut(nil)
            rig.server.stop()
            sentinel.stop()
        }
        try #require(NativePopupSuppression.menuRoute == .menuGate, "the menu gate must be in place before any key is sent")
        try #require(rig.view.window is NativePopupSuppression.HostWindow, "a live tab is in its host window")
        let scrolled: [String: (Int) -> Bool] = [
            "Home": { $0 < 100 }, "End": { $0 > 4000 }, "PageUp": { $0 < 1200 && $0 > 0 }, "PageDown": { $0 > 1200 && $0 < 4000 },
        ]
        for name in KeyPress.liveOnlyKeys {
            try await rig.reset()
            let reply = try await rig.press(name)
            #expect(!reply.isError && reply.outcome == "Pressed \(name).", "\(name): \(reply)")
            #expect(reply.inputRoute == .nsevent && reply.failedInputRoutes.isEmpty, "\(name): the SPI route was not ruled out up front: \(reply)")
            let state = try await rig.state()
            let downs = Self.keydowns(state)
            #expect(downs.count == 1 && downs.first?["key"] as? String == name && downs.first?["code"] as? String == name
                    && downs.first?["isTrusted"] as? Bool == true, "\(name): \(downs)")
            #expect(Self.inputs(state).isEmpty && state["value"] as? String == "fx-abcdef" && state["caret"] as? Int == 3, "\(name): \(state)")
            let scrollY = state["scrollY"] as? Int ?? -1
            #expect(scrolled[name]?(scrollY) == true, "\(name): scrollY \(scrollY)")
            print("NAMED-KEY-RECORD live \(name): route \(reply.inputRoute?.rawValue ?? "-") scrollY 1200 -> \(scrollY)")
        }
        // A key the SPI route sends still goes by it on a live tab.
        try await rig.reset()
        let space = try await rig.press("Space")
        let spaced = try await rig.state()
        #expect(space.inputRoute == .spi && spaced["value"] as? String == "fx- abcdef", "\(space), \(spaced)")

        // Pinned to the SPI route alone: its refusal, naming why, and nothing sent.
        _ = try await rig.engine.pinInputRoute(.spi, treatingAsMissing: [], for: rig.session)
        try await rig.reset()
        let pinned = try await rig.press("Home")
        #expect(pinned.isError && pinned.outcome.hasPrefix("Nothing was sent: no input route here can press keys"), "\(pinned)")
        #expect(pinned.details.first?.contains("spi: " + Keystrokes.keyPressCannotSend("Home")) == true, "\(pinned.details)")
        Self.expectUntouched(try await rig.state(), "pinned Home")

        #expect(NativeSurfaceTests.ScreenSentinel.ownWindowsOnScreen().isEmpty, "a window on screen")
        #expect(sentinel.samples > 0, "the sentinel never sampled")
        #expect(rig.view.window?.isKeyWindow != true && NSApp.keyWindow == nil, "the host window became key")
        #expect(!NSRunningApplication.current.isActive && !NSApp.isActive, "the test process became active")
        #expect(!NSApp.windows.contains { $0 is NSPanel } && NSApp.modalWindow == nil, "a panel or modal")
        #expect(menus.trackingStarts == 0, "a menu began to track")
        #expect(BeepAttribution.suppressedBeepCount(for: rig.view) == 0, "the page beeped")
        #expect(try await rig.windowFocusEvents() == 0, "the page saw window focus or blur")
        for summary in (try? await rig.engine.tabs(in: rig.session)) ?? [] { try? await rig.engine.closeTab(summary.tab) }
    }
}

private struct NamedKeyTestTab: TabResolving {
    let target: TabTarget
    func resolveTab(for caller: CallerIdentity, requested: String?) async throws(EngineError) -> TabTarget { target }
}
