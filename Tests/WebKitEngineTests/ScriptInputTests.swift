import AppKit
import Foundation
import OffstageEngine
import SPIGuard
import Testing
import WebKit
@_spi(Check) @testable import WebKitEngine

/// The script input route (ofs-vhe.9) in hidden product tabs (`WebKitEngine`, windowless views from `WebViewFactory` with
/// beep and native popup suppression) on the loopback fixture `script-input.html`. The interaction SPI is reported
/// missing for each test's own engine (`InputRouter.withoutInteractionSPI`: the router's automatic mode, which then leaves
/// the SPI route out before anything is sent), never by swapping the process-wide registry.
/// Each test runs under the suite's `.registryIsolated` trait, because its reads join through the environment's registry,
/// which a stubbing test elsewhere would change (ofs-faf.34). The page records every event it sees, with whether it was trusted, so a
/// test sees the exact sequence. Each test ends by checking that no window or panel of this process appeared, that the
/// app never became active, that the page never beeped, that no menu or popover had to be stopped, and that the page asked
/// for no file chooser.
@MainActor
@Suite("Script input route", .serialized, .registryIsolated, .timeLimit(.hangBackstop))
struct ScriptInputTests {
    init() { _ = NSApplication.shared }

    // MARK: Rig

    @MainActor
    struct Rig {
        let engine: WebKitEngine
        let session: SessionID
        let tab: TabID
        let view: WKWebView
        let bridge: ReaderBridge
        let server: FixtureServer
        /// The second origin's server, for a page with a cross-origin frame.
        var secondServer: FixtureServer? = nil
        let menus = MenuWatch()
        let safetyNet = NativePopupSuppression.safetyNetCancellationCount
        let popovers = NativePopupSuppression.suppressedPopoverCount
        let suppressedMenus = NativePopupSuppression.suppressedMenuCount

        @discardableResult
        func read() async throws -> ReaderRead {
            _ = try await engine.read(tab, as: .snapshot, timeout: .seconds(20))
            return try #require(bridge.held)
        }

        /// The ref of the read's line named `name`.
        func ref(_ name: String, sourceLocation: SourceLocation = #_sourceLocation) throws -> String {
            let held = try #require(bridge.held, sourceLocation: sourceLocation)
            return try #require(held.lines.first { $0.name == name && $0.ref != nil }?.ref,
                                "no line \"\(name)\" with a ref in \(held.lines.compactMap { $0.ref == nil ? nil : "\($0.role) \($0.name)" })",
                                sourceLocation: sourceLocation)
        }

        @discardableResult
        func perform(_ action: PageAction, sensitivity: ActionSensitivity = .ordinary) async throws(EngineError) -> ActionOutcome {
            try await engine.perform(action, sensitivity: sensitivity, in: tab, timeout: .seconds(15))
        }

        func page(_ body: String, frame: WKFrameInfo? = nil) async throws -> Any? {
            try await view.callAsyncJavaScript(body, arguments: [:], in: frame, contentWorld: .page)
        }

        /// The held read's frame that holds the ref's element.
        func frame(holding ref: String, sourceLocation: SourceLocation = #_sourceLocation) throws -> ReaderReadFrame {
            let held = try #require(bridge.held, sourceLocation: sourceLocation)
            let line = try #require(held.lines.first { $0.ref == ref }, sourceLocation: sourceLocation)
            return try #require(held.frame(key: line.frameKey), sourceLocation: sourceLocation)
        }

        /// What `point-route-frames.html` recorded in `frame` (nil: the main frame): `id` or `id type`, with " untrusted"
        /// for an untrusted event.
        func frameHits(_ frame: WKFrameInfo?) async throws -> [String] {
            let text = try await page("return JSON.stringify(window.__fixtureHits || [])", frame: frame) as? String ?? "[]"
            let list = try JSONSerialization.jsonObject(with: Data(text.utf8)) as? [[String: Any]] ?? []
            return list.map { entry in
                let id = entry["id"] as? String ?? "?"
                let type = entry["type"] as? String ?? "click"
                return (type == "click" ? id : "\(id) \(type)") + (entry["trusted"] as? Bool == true ? "" : " untrusted")
            }
        }

        func json(_ body: String) async throws -> Any {
            let text = try await page("return JSON.stringify(\(body))") as? String ?? "null"
            return try JSONSerialization.jsonObject(with: Data(text.utf8), options: [.fragmentsAllowed])
        }

        /// The events the page saw, oldest first: `type@id`, with `!` for an untrusted one and `[inputType]` for input events.
        func events() async throws -> [String] {
            (try await json("window.__si.log") as? [[String: Any]] ?? []).map { entry in
                var text = "\(entry["type"] as? String ?? "?")@\(entry["id"] as? String ?? "?")"
                if let inputType = entry["inputType"] as? String { text += "[\(inputType)]" }
                if entry["trusted"] as? Bool != true { text += "!" }
                return text
            }
        }

        func values() async throws -> [String: Any] { try await json("window.__si.values()") as? [String: Any] ?? [:] }
        func state() async throws -> [String: Any] { try await json("window.__si.state") as? [String: Any] ?? [:] }
        func clear() async throws { _ = try await page("window.__si.reset(); return true") }

        /// The centre of the element with this id, in the web view's coordinates.
        func center(_ id: String) async throws -> ElementTarget {
            let value = try await view.callAsyncJavaScript(
                "const r = document.getElementById(id).getBoundingClientRect(); return [r.left + r.width / 2, r.top + r.height / 2]",
                arguments: ["id": id], in: nil, contentWorld: WebViewFactory.agentWorld) as? [Double] ?? [0, 0]
            return .point(x: value[0], y: value[1])
        }

        func blur() async throws {
            _ = try await page("document.activeElement && document.activeElement.blur(); return true")
        }

        func waitForURL(containing text: String, timeout: Duration = .seconds(5)) async -> Bool {
            let deadline = ContinuousClock.now + timeout
            while ContinuousClock.now < deadline {
                if view.url?.absoluteString.contains(text) == true { return true }
                try? await Task.sleep(for: .milliseconds(50))
            }
            return view.url?.absoluteString.contains(text) == true
        }

        func stop(sourceLocation: SourceLocation = #_sourceLocation) async {
            let fileChoosers = (view.uiDelegate as? TabUIDelegate)?.refusedFileChoosers
            for summary in (try? await engine.tabs(in: session)) ?? [] { try? await engine.closeTab(summary.tab) }
            server.stop()
            secondServer?.stop()
            #expect(ReaderPage.noWindowVisible, "a window of the test process was visible", sourceLocation: sourceLocation)
            #expect(!NSApp.windows.contains { $0 is NSPanel }, "a panel was created", sourceLocation: sourceLocation)
            #expect(NSApp.modalWindow == nil, sourceLocation: sourceLocation)
            #expect(!NSApp.isActive, sourceLocation: sourceLocation)
            #expect(BeepAttribution.suppressedBeepCount(for: view) == 0, "the page beeped", sourceLocation: sourceLocation)
            #expect(menus.trackingStarts == 0, "a menu began to track", sourceLocation: sourceLocation)
            #expect(NativePopupSuppression.safetyNetCancellationCount == safetyNet, sourceLocation: sourceLocation)
            #expect(NativePopupSuppression.suppressedPopoverCount == popovers, "a popover had to be swallowed", sourceLocation: sourceLocation)
            #expect(NativePopupSuppression.suppressedMenuCount == suppressedMenus, "a menu had to be swallowed", sourceLocation: sourceLocation)
            #expect(fileChoosers == 0, "the page asked for a file chooser", sourceLocation: sourceLocation)
        }
    }

    private func rig(routing: InputRouter = .withoutInteractionSPI, page: String = "script-input.html", pair: Bool = false) async throws -> Rig {
        AppKitPatches.suppressAlertBeeps()
        let server: FixtureServer
        var secondServer: FixtureServer?
        if pair {
            let (first, second) = try await FixtureServer.startPair()
            server = first
            secondServer = second
        } else {
            server = try await FixtureServer.start()
        }
        let engine = WebKitEngine()
        engine.inputRouter = routing
        // One pass of the actionability checks and no wait (ofs-vhe.13): the refusals here are asked once.
        engine.actionabilityCap = .zero
        let session = try await engine.createSession(SessionOptions(storage: .ephemeral))
        let tab = try await engine.openTab(in: session)
        let view = try engine.webView(of: tab)
        #expect(NativePopupSuppression.menuRoute != nil, "the product view has the popup suppression")
        view.configuration.userContentController.add(try await ReaderPage.fence())
        _ = try await engine.navigate(tab, to: .url(server.url(page)), timeout: .seconds(30))
        let rig = Rig(engine: engine, session: session, tab: tab, view: view, bridge: try engine.readerBridge(for: tab), server: server,
                      secondServer: secondServer)
        try await rig.read()
        return rig
    }

    /// Runs a test's body once the registry is checked to be the environment's (see the suite's notes).
    private func exclusive(_ body: () async throws -> Void) async throws {
        try await RegistrySwap.unstubbed(body)
    }

    private func failure(_ rig: Rig, _ action: PageAction, sensitivity: ActionSensitivity = .ordinary,
                         sourceLocation: SourceLocation = #_sourceLocation) async -> EngineError? {
        do {
            try await rig.perform(action, sensitivity: sensitivity)
            Issue.record("\(action) went through", sourceLocation: sourceLocation)
        } catch {
            return error
        }
        return nil
    }

    private static let untrustedClick = ["pointermove", "mousemove", "pointerdown", "mousedown", "pointerup", "mouseup", "click"]

    // MARK: Route selection

    @Test("the route: script when the engine's capability record lacks the interaction SPI, or when forced; SPI first otherwise",
          .runLimit(.minutes(1)))
    func routeSelection() async throws {
        let actions: [PageAction] = [.click(.ref("1")), .hover(.point(x: 1, y: 1)), .fill(.ref("1"), text: "x", replacing: true),
                                     .select(.ref("1"), value: "a"), .scroll(.ref("1"), direction: .down)]
        let without = InputRouter.withoutInteractionSPI
        let forced = InputRouter.scriptOnly
        let standard = InputRouter(isUsable: { _ in true })
        for action in actions {
            #expect(without.plan(for: action, textExtractionEnabled: true).routes == [.script], "\(action)")
            #expect(forced.plan(for: action, textExtractionEnabled: true).routes == [.script], "\(action)")
            #expect(standard.plan(for: action, textExtractionEnabled: true).routes == [.spi, .script], "\(action)")
            #expect(standard.plan(for: action, textExtractionEnabled: false).routes == [.script], "\(action): no text extraction, no SPI input")
        }
        // The script route presses no keys: without the key route no route can.
        let press = PageAction.press(keys: "a", target: nil)
        #expect(without.plan(for: press, textExtractionEnabled: true).routes == [])
        #expect(standard.plan(for: press, textExtractionEnabled: true).routes == [.spi])
        // Only the features an action's SPI path needs count.
        let noKeys = InputRouter(isUsable: { $0 != .interactionKeyPress })
        #expect(noKeys.plan(for: press, textExtractionEnabled: true).routes == [])
        #expect(noKeys.plan(for: .click(.ref("1")), textExtractionEnabled: true).routes == [.spi, .script])
        let noByNode = InputRouter(isUsable: { $0 != .interactionByNode })
        #expect(noByNode.plan(for: .click(.point(x: 1, y: 1)), textExtractionEnabled: true).routes == [.spi, .script])
        #expect(noByNode.plan(for: .click(.node("5")), textExtractionEnabled: true).routes == [], "the script route takes no node id")
        #expect(noByNode.plan(for: .fill(.ref("1"), text: "x", replacing: true), textExtractionEnabled: true).routes == [.script])
        #expect(ActionRoute.script.summary.contains("untrusted") && !ActionRoute.script.isTrusted && ActionRoute.spi.isTrusted)
        #expect(ScriptInputSource.text.contains("const VERSION = \(ScriptInputScript.version);"), "the dispatcher's version and Swift's agree")
        #expect(ReaderScriptSource.text.contains("const VERSION = \(ReaderScript.version);"))
    }

    @Test("with the interaction SPI available the route stays the SPI and the page sees a trusted click; forced, the script route",
          .runLimit(.minutes(1)))
    func spiRouteUnchanged() async throws {
        try await exclusive {
            let rig = try await rig(routing: .standard)
            #expect(try rig.engine.inputRoute(for: .click(.ref("1")), in: rig.tab) == (SPIRegistry.isUsable(.interactionClick) ? .spi : .script))
            try #require(SPIRegistry.isUsable(.interactionClick), "this Mac's capability record has the click route")
            try await rig.blur()
            try await rig.clear()
            let outcome = try await rig.perform(.click(.ref(try rig.ref("Press"))))
            #expect(outcome.route == .spi)
            #expect(outcome.summary?.contains("untrusted") != true)
            let seen = try await rig.events()
            #expect(seen.contains("click@button") && !seen.contains { $0.hasSuffix("!") }, "every event trusted: \(seen)")
            await rig.stop()

            let forced = try await self.rig(routing: .scriptOnly)
            try await forced.clear()
            let scripted = try await forced.perform(.click(.ref(try forced.ref("Press"))))
            #expect(scripted.route == .script)
            #expect(try await forced.events().contains("click@button!"))
            await forced.stop()
        }
    }

    // MARK: Clicks

    @Test("a click: the full pointer and mouse sequence, every event untrusted, at the element; the outcome says untrusted",
          .runLimit(.minutes(1)))
    func clickSequence() async throws {
        try await exclusive {
            let rig = try await rig()
            try await rig.blur()
            try await rig.clear()
            let outcome = try await rig.perform(.click(.ref(try rig.ref("Press"))))
            #expect(outcome.route == .script)
            #expect(outcome.summary?.contains("untrusted") == true, "\(outcome.summary ?? "nil")")
            #expect(outcome.summary == "Clicked the element (button) with untrusted script events (the page sees isTrusted false).")
            let seen = try await rig.events()
            // No pointer position yet: over on the button, enter from the root down (pointer and mouse interleaved, as a
            // trusted click makes them), then the press. Buttons take no focus from a press on macOS.
            #expect(seen == ["pointerover@button!", "mouseover@button!", "pointerenter@html!", "mouseenter@html!", "pointerenter@body!",
                             "mouseenter@body!", "pointerenter@div!", "mouseenter@div!", "pointerenter@button!", "mouseenter@button!"]
                        + Self.untrustedClick.map { "\($0)@button!" }, "\(seen)")
            #expect(try await rig.values()["active"] as? String == "body")

            // A second click elsewhere leaves the first element first, as a pointer would.
            try await rig.clear()
            try await rig.perform(.click(try await rig.center("focusTarget")))
            let next = try await rig.events()
            #expect(Array(next.prefix(4)) == ["pointerout@button!", "mouseout@button!", "pointerleave@button!", "mouseleave@button!"], "\(next)")
            #expect(next.contains("focusin@focusTarget"), "an element with a tabindex takes the focus, trusted: \(next)")
            #expect(next.last == "click@focusTarget!")
            #expect(try await rig.values()["active"] as? String == "focusTarget")

            // A text field takes the focus; a cancelled mousedown keeps it where it was.
            try await rig.perform(.click(.ref(try rig.ref("Text field"))))
            #expect(try await rig.values()["active"] as? String == "text")
            try await rig.clear()
            let kept = try await rig.perform(.click(.ref(try rig.ref("No focus"))))
            #expect(try await rig.values()["active"] as? String == "text", "the cancelled mousedown kept the focus")
            #expect(kept.summary?.contains("cancelled mousedown") == true, "\(kept.summary ?? "nil")")
            #expect(!(try await rig.events()).contains { $0.hasPrefix("focusout") })

            // A cancelled pointerdown stops mousedown, mouseup and the focus, as with a trusted click; the click still goes.
            try await rig.clear()
            let cancelled = try await rig.perform(.click(.ref(try rig.ref("Pointer cancelled field"))))
            let pressed = try await rig.events().filter { !$0.contains("over@") && !$0.contains("out@") && !$0.contains("enter@") && !$0.contains("leave@") }
            #expect(pressed == ["pointermove@pointerCancel!", "mousemove@pointerCancel!", "pointerdown@pointerCancel!", "pointerup@pointerCancel!",
                                "click@pointerCancel!"], "\(pressed)")
            #expect(try await rig.values()["active"] as? String == "text")
            #expect(cancelled.summary?.contains("cancelled pointerdown") == true, "\(cancelled.summary ?? "nil")")
            await rig.stop()
        }
    }

    @Test("a synthetic click activates: a link navigates, a checkbox and a radio toggle, labels reach their control, a summary opens",
          .runLimit(.minutes(1)))
    func activation() async throws {
        try await exclusive {
            let rig = try await rig()
            try await rig.clear()
            try await rig.perform(.click(.ref(try rig.ref("Accept terms"))))
            try await rig.perform(.click(.ref(try rig.ref("Radio B"))))
            try await rig.perform(.click(try await rig.center("forLabel")))
            try await rig.perform(.click(.ref(try rig.ref("More details"))))
            let values = try await rig.values()
            #expect(values["check"] as? Bool == true && values["radioB"] as? Bool == true && values["forTarget"] as? Bool == true
                    && values["details"] as? Bool == true, "\(values)")
            let seen = try await rig.events()
            // The click is the script's (untrusted); what WebKit fires in reaction is its own (trusted).
            for event in ["click@check!", "input@check", "change@check", "click@radioB!", "change@radioB", "click@forLabel!", "click@forTarget!",
                          "change@forTarget", "click@summary!", "toggle@details"] {
                #expect(seen.contains(event), "\(event) in \(seen)")
            }
            // The wrapping label's text toggles its checkbox back.
            let labelText = try await rig.view.callAsyncJavaScript(
                "const r = document.getElementById('checkLabel').getBoundingClientRect(); return [r.right - 12, r.top + r.height / 2]",
                arguments: [:], in: nil, contentWorld: WebViewFactory.agentWorld) as? [Double] ?? [0, 0]
            try await rig.perform(.click(.point(x: labelText[0], y: labelText[1])))
            #expect(try await rig.values()["check"] as? Bool == false)

            try await rig.clear()
            let outcome = try await rig.perform(.click(.ref(try rig.ref("Go to the target"))))
            #expect(outcome.route == .script)
            #expect(await rig.waitForURL(containing: "from=script-input-link"), "the link navigated: \(rig.view.url?.absoluteString ?? "nil")")
            await rig.stop()
        }
    }

    @Test("a synthetic click on a submit button submits its form", .runLimit(.minutes(1)))
    func submit() async throws {
        try await exclusive {
            let rig = try await rig()
            try await rig.perform(.fill(.ref(try rig.ref("Query")), text: "abc", replacing: true))
            try await rig.perform(.click(.ref(try rig.ref("Send"))))
            #expect(await rig.waitForURL(containing: "from=script-input-form&q=abc"), "\(rig.view.url?.absoluteString ?? "nil")")
            let submit = try await rig.page("return sessionStorage.getItem('script-input-submit')") as? String
            #expect(submit == #"{"trusted":true,"submitter":"submit"}"#, "WebKit's own submit event: \(submit ?? "nil")")
            await rig.stop()
        }
    }

    @Test("refused before anything is sent: a covered button, a disabled one, a select, a picker input and a picker's label",
          .runLimit(.minutes(1)))
    func refusals() async throws {
        try await exclusive {
            let rig = try await rig()
            let openPanel = Selector(("webView:runOpenPanelWithParameters:initiatedByFrame:completionHandler:"))
            #expect(rig.view.uiDelegate?.responds(to: openPanel) == true, "the product tab cancels file choosers itself")
            try await rig.clear()
            guard case .covered(let cover)? = await failure(rig, .click(.ref(try rig.ref("Under cover"))))?.refusal else {
                Issue.record("the covered button was not refused as covered"); return
            }
            #expect(cover.role == "dialog" && cover.name == "Cookie notice", "\(cover)")
            guard case .covered? = await failure(rig, .hover(.ref(try rig.ref("Under cover"))))?.refusal else {
                Issue.record("the hover was not refused"); return
            }
            #expect(await failure(rig, .click(.ref(try rig.ref("Disabled"))))?.refusal == .disabled)
            for (name, word) in [("Choice", "<select>"), ("Colour", "colour field"), ("Date", "date field"), ("Time", "time field"),
                                 ("File", "file input")] {
                guard case .capabilityUnavailable(let detail, let gap)? = await failure(rig, .click(.ref(try rig.ref(name)))) else {
                    Issue.record("\(name) was not refused as unavailable"); continue
                }
                #expect(detail.contains("script route") && detail.contains(word), "\(name): \(detail)")
                #expect(gap == .notOnRoute(.script), "the script route's own refusal, typed (ofs-vhe.10): \(gap)")
            }
            guard case .capabilityUnavailable(let label, .notOnRoute(.script))? = await failure(rig, .click(try await rig.center("colorLabel"))) else {
                Issue.record("the colour's label was not refused"); return
            }
            #expect(label.contains("colour field"), "\(label)")
            let seen = try await rig.events()
            #expect(seen == [], "nothing reached the page: \(seen)")
            let values = try await rig.values()
            #expect(values["color"] as? String == "#000000" && values["date"] as? String == "")
            await rig.stop()
        }
    }

    // MARK: Frames

    /// `point-route-frames.html` (the point route's frames, ofs-vhe.8): each frame's button records its clicks, with
    /// `isTrusted`, in its own `window.__fixtureHits`; the frame menus record any mousedown.
    @Test("in subframes: same-origin and cross-origin buttons clicked by ref and by point, a parent overlay refused, a far frame, a frame's select",
          .runLimit(.minutes(2)))
    func frames() async throws {
        try await exclusive {
            let rig = try await rig(page: "point-route-frames.html", pair: true)
            let inner = try rig.ref("Inner button")
            let innerFrame = try rig.frame(holding: inner)
            #expect(!innerFrame.isMainFrame)
            let outcome = try await rig.perform(.click(.ref(inner)))
            #expect(outcome.route == .script && outcome.summary?.contains("untrusted") == true, "\(outcome.summary ?? "nil")")
            #expect(try await rig.frameHits(innerFrame.info) == ["inner untrusted"])

            // Under the parent page's overlay: the frame's own hit test sees only its button, the parent's sees the cover.
            let shut = try rig.ref("Shut button")
            let shutFrame = try rig.frame(holding: shut)
            guard case .covered(let cover)? = await failure(rig, .click(.ref(shut)))?.refusal else {
                Issue.record("the button under the parent's overlay was not refused as covered"); return
            }
            #expect(cover.name == "Frame cover" && cover.inParentFrame, "\(cover)")
            #expect(try await rig.frameHits(shutFrame.info) == [], "the frame's button saw no click")
            #expect(try await rig.frameHits(nil) == [], "the overlay saw no click")

            // Cross-origin, by ref and then by point (the main frame's hit test, then the frame's, at the button's point).
            let cross = try rig.ref("Cross button")
            let crossFrame = try rig.frame(holding: cross)
            #expect(crossFrame.isCrossOrigin)
            try await rig.perform(.click(.ref(cross)))
            #expect(try await rig.frameHits(crossFrame.info) == ["crossInner untrusted"])
            let point = try await rig.bridge.pointTarget(cross).point
            let byPoint = try await rig.perform(.click(.point(x: point.x, y: point.y)))
            #expect(byPoint.route == .script)
            #expect(try await rig.frameHits(crossFrame.info) == ["crossInner untrusted", "crossInner untrusted"])

            // A cross-origin frame's select, chosen by ref: the value set, and no pointer event reached it.
            try await rig.perform(.select(.ref(try rig.ref("Cross menu")), value: "Bravo"))
            #expect(try await rig.page("return document.getElementById('crossMenu').value", frame: crossFrame.info) as? String == "Bravo")
            #expect(try await rig.frameHits(crossFrame.info) == ["crossInner untrusted", "crossInner untrusted"], "no mousedown on the menu")

            // A frame 2,600 px down: scrolled in by the point route, then clicked by script.
            let late = try rig.ref("Late button")
            let lateFrame = try rig.frame(holding: late)
            try await rig.perform(.click(.ref(late)))
            #expect(try await rig.frameHits(lateFrame.info) == ["lateInner untrusted"])
            await rig.stop()
        }
    }

    // MARK: The gesture and dialogs

    @Test("the click carries a user gesture: the page's handler opens a hidden popup tab with window.open", .runLimit(.minutes(1)))
    func gesture() async throws {
        try await exclusive {
            let rig = try await rig()
            try await rig.perform(.click(.ref(try rig.ref("Open popup"))))
            let deadline = ContinuousClock.now + .seconds(5)
            var popups: [String] = []
            while ContinuousClock.now < deadline, popups.isEmpty {
                try await Task.sleep(for: .milliseconds(100))
                popups = try await rig.state()["popups"] as? [String] ?? []
            }
            #expect(popups == ["window"], "window.open returned a window: \(popups)")
            let tabs = try await rig.engine.tabs(in: rig.session)
            #expect(tabs.count == 2)
            for tab in tabs where tab.tab != rig.tab {
                #expect(try rig.engine.webView(of: tab.tab).window == nil, "the popup has no window")
            }
            await rig.stop()
        }
    }

    @Test("a confirm the clicked page opens is held and reported in openedDialog, as on the SPI route", .runLimit(.minutes(1)))
    func confirmHeld() async throws {
        try await exclusive {
            let rig = try await rig()
            let outcome = try await rig.perform(.click(.ref(try rig.ref("Ask to confirm"))))
            let dialog = try #require(outcome.openedDialog, "the outcome names the held confirm")
            #expect(dialog.kind == .confirm && outcome.route == .script)
            #expect(try await rig.engine.openDialogs(in: rig.tab).map(\.id) == [dialog.id])
            _ = try await rig.engine.answerDialog(.accept(promptText: nil), in: rig.tab)
            let deadline = ContinuousClock.now + .seconds(5)
            var confirms: [Bool] = []
            while ContinuousClock.now < deadline, confirms.isEmpty {
                try await Task.sleep(for: .milliseconds(100))
                confirms = try await rig.state()["confirms"] as? [Bool] ?? []
            }
            #expect(confirms == [true])
            await rig.stop()
        }
    }

    // MARK: Hover

    @Test("a hover: over, enter and move only, untrusted, no click; CSS :hover does not follow", .runLimit(.minutes(1)))
    func hover() async throws {
        try await exclusive {
            let rig = try await rig()
            try await rig.clear()
            let outcome = try await rig.perform(.hover(try await rig.center("hover")))
            #expect(outcome.route == .script && outcome.summary?.contains(":hover") == true, "\(outcome.summary ?? "nil")")
            let seen = try await rig.events()
            #expect(seen.contains("mouseover@hover!") && seen.contains("mouseenter@hover!") && seen.last == "mousemove@hover!", "\(seen)")
            #expect(!seen.contains { $0.hasPrefix("click") || $0.hasPrefix("mousedown") || $0.hasPrefix("pointerdown") })
            #expect(try await rig.values()["hover"] as? Bool == false, "CSS :hover does not apply to synthetic events")
            try await rig.clear()
            try await rig.perform(.hover(.ref(try rig.ref("Press"))))
            let moved = try await rig.events()
            #expect(moved.first == "pointerout@hover!" && moved.contains("mouseover@button!"), "\(moved)")
            await rig.stop()
        }
    }

    // MARK: Fill

    @Test("fill: an input, a text area and an editing host take WebKit's editing command (trusted beforeinput and input, its own route label), verified",
          .runLimit(.minutes(1)))
    func fill() async throws {
        try await exclusive {
            let rig = try await rig()
            for (name, id, kind) in [("Text field", "text", TextEntryReport.FieldKind.input), ("Text area", "area", .textArea),
                                     ("Editable", "editable", .editable)] {
                try await rig.blur()
                try await rig.clear()
                let outcome = try await rig.perform(.fill(.ref(try rig.ref(name)), text: "hello", replacing: true))
                #expect(outcome.route == .scriptEditing && outcome.summary?.contains("editing command") == true, "\(name): \(outcome.summary ?? "nil")")
                #expect(outcome.textEntry == TextEntryReport(entry: .pasteStyle, verified: true, fieldKind: kind), "\(name)")
                // ofs-vhe.11: WebKit's editing command, run from the private world: trusted input events, no key, pointer or
                // change event (a change follows on blur, as for a person).
                let seen = try await rig.events()
                #expect(seen == ["focusin@\(id)", "beforeinput@\(id)[insertText]", "input@\(id)[insertText]"], "\(name): \(seen)")
                #expect(try await rig.values()[id] as? String == "hello")
            }
            // Appending, then replacing with nothing.
            try await rig.perform(.fill(.ref(try rig.ref("Text field")), text: " world", replacing: false))
            try await rig.perform(.fill(.ref(try rig.ref("Editable")), text: " world", replacing: false))
            var values = try await rig.values()
            #expect(values["text"] as? String == "hello world" && values["editable"] as? String == "hello world", "\(values)")
            let cleared = try await rig.perform(.fill(.ref(try rig.ref("Text area")), text: "", replacing: true))
            #expect(cleared.summary?.hasPrefix("Cleared") == true)
            values = try await rig.values()
            #expect(values["area"] as? String == "")

            // The React-style tracker counts the change: this world's setter is not the page's.
            try await rig.perform(.fill(.ref(try rig.ref("React field")), text: "tracked", replacing: true))
            let state = try await rig.state()
            #expect(state["reactChanges"] as? Int == 1 && state["reactSetterCalls"] as? Int == 0 && state["reactValue"] as? String == "tracked",
                    "\(state)")

            // maxlength, as a keyboard: the rest is left out, and the outcome's text entry report says so.
            let limited = try await rig.perform(.fill(.ref(try rig.ref("Limited field")), text: "abcdefgh", replacing: true))
            #expect(try await rig.values()["limited"] as? String == "abcde")
            #expect(limited.textEntry?.mismatch?.cause == .maxLength(kept: 5) && limited.textEntry?.noRetry == .notOnRoute,
                    "\(String(describing: limited.textEntry))")
            await rig.stop()
        }
    }

    @Test("fill at a ref inside an editor: its own contents change, and the editing host takes the focus and the events",
          .runLimit(.minutes(1)))
    func fillInsideEditor() async throws {
        try await exclusive {
            let rig = try await rig()
            try await rig.blur()
            try await rig.clear()
            let outcome = try await rig.perform(.fill(.ref(try rig.ref("Second paragraph")), text: "changed", replacing: true))
            #expect(outcome.route == .scriptEditing && outcome.textEntry?.verified == true, "\(outcome.summary ?? "nil")")
            let seen = try await rig.events()
            #expect(seen == ["focusin@rich", "beforeinput@rich[insertText]", "input@rich[insertText]"], "\(seen)")
            var values = try await rig.values()
            #expect(values["richSecond"] as? String == "changed" && values["richFirst"] as? String == "First line with Editor link", "\(values)")
            #expect(values["active"] as? String == "rich", "the editing host has the focus")
            // Appending goes after the paragraph's own text, not at the end of the editor.
            try await rig.perform(.fill(.ref(try rig.ref("Second paragraph")), text: " again", replacing: false))
            values = try await rig.values()
            #expect(values["richSecond"] as? String == "changed again" && values["richFirst"] as? String == "First line with Editor link", "\(values)")
            // A link inside the editor (WebKit lists it with a ref of its own): its text replaced, the host focused and
            // given the events, the link kept.
            try await rig.blur()
            try await rig.clear()
            try await rig.perform(.fill(.ref(try rig.ref("Editor link")), text: "renamed", replacing: true))
            #expect(try await rig.events() == ["focusin@rich", "beforeinput@rich[insertText]", "input@rich[insertText]"])
            values = try await rig.values()
            #expect(values["richFirst"] as? String == "First line with renamed" && values["active"] as? String == "rich", "\(values)")
            #expect(try await rig.page("return document.getElementById('richLink')?.textContent ?? null") as? String == "renamed")
            await rig.stop()
        }
    }

    @Test("fill refusals: read-only, disabled, an element that takes no text, a file input, a value the field cannot hold",
          .runLimit(.minutes(1)))
    func fillRefusals() async throws {
        try await exclusive {
            let rig = try await rig()
            try await rig.clear()
            let readOnly = try rig.ref("Read-only field")
            #expect(await failure(rig, .fill(.ref(readOnly), text: "x", replacing: true))?.refusal == .notEditable)
            let disabled = try rig.ref("Disabled field")
            #expect(await failure(rig, .fill(.ref(disabled), text: "x", replacing: true))?.refusal == .disabled)
            guard case .invalidRequest(let notText)? = await failure(rig, .fill(.ref(try rig.ref("Press")), text: "x", replacing: true)) else {
                Issue.record("a button was filled"); return
            }
            #expect(notText.contains("takes no text"), "\(notText)")
            guard case .invalidRequest(let file)? = await failure(rig, .fill(.ref(try rig.ref("File")), text: "x", replacing: true)) else {
                Issue.record("a file input was filled"); return
            }
            #expect(file.contains("file input"), "\(file)")
            guard case .invalidRequest(let date)? = await failure(rig, .fill(.ref(try rig.ref("Date")), text: "tomorrow", replacing: true)) else {
                Issue.record("a date field took text"); return
            }
            #expect(date.contains("2026-12-24"), "\(date)")
            #expect(try await rig.events() == [], "nothing reached the page")
            // A value in the field's own form is set whole, with no picker.
            try await rig.perform(.fill(.ref(try rig.ref("Date")), text: "2026-12-24", replacing: true))
            #expect(try await rig.values()["date"] as? String == "2026-12-24")
            // A point is not a fill target; a key press is not available on this route.
            guard case .invalidRequest? = await failure(rig, .fill(.point(x: 10, y: 10), text: "x", replacing: true)) else {
                Issue.record("a point was filled"); return
            }
            // The router rules both out before anything is sent: no route can take them here (ofs-vhe.10).
            guard case .capabilityUnavailable(let press, .noInputRoute)? = await failure(rig, .press(keys: "a", target: nil)) else {
                Issue.record("a key press went through, or failed otherwise"); return
            }
            #expect(press.contains("script route") && press.contains(SPIFeature.interactionKeyPress.rawValue), "\(press)")
            guard case .capabilityUnavailable(let node, .noInputRoute)? = await failure(rig, .click(.node("1"))) else {
                Issue.record("a node id was clicked, or failed otherwise"); return
            }
            #expect(node.contains("script route"), "\(node)")
            await rig.stop()
        }
    }

    @Test("a secret fill returns the fixed summary, types the secret, and no outcome or error carries it", .runLimit(.minutes(1)))
    func secretFill() async throws {
        try await exclusive {
            let rig = try await rig()
            let secret = "fx-Secret-7Qz\"\\path"
            let outcome = try await rig.perform(.fill(.ref(try rig.ref("Password")), text: secret, replacing: true), sensitivity: .carriesSecret)
            #expect(outcome.summary == ActionOutcome.filledSummary && outcome.route == .scriptEditing && outcome.textEntry?.verified == true)
            #expect(try await rig.values()["secretLength"] as? Int == secret.count)
            let log = try await rig.json("window.__si.log")
            let logText = String(describing: log)
            #expect(!logText.contains("fx-Secret"), "the page's log holds lengths only")
            // Failures are categories only.
            let readOnly = await failure(rig, .fill(.ref(try rig.ref("Read-only field")), text: secret, replacing: true), sensitivity: .carriesSecret)
            #expect(readOnly == .actionFailed(SecretActionFailure.notActionable.message))
            let tooLong = await failure(rig, .fill(.ref(try rig.ref("Limited field")), text: secret, replacing: true), sensitivity: .carriesSecret)
            #expect(tooLong == .actionFailed(SecretActionFailure.rejected.message), "a secret the maxlength would cut is refused, not typed short")
            #expect(try await rig.values()["limited"] as? String == "")
            for error in [readOnly, tooLong].compactMap({ $0 }) { #expect(!error.description.contains("fx-Secret")) }
            // The dispatcher's source never holds a fill's text: it arrives as an argument.
            #expect(!ScriptInputScript.expression("fill(ref, text, replacing, secret)").contains("fx-Secret"))
            await rig.stop()
        }
    }

    // MARK: Select and scroll

    @Test("select by value and by label: the option chosen, input and change untrusted, no pointer event, no menu", .runLimit(.minutes(1)))
    func select() async throws {
        try await exclusive {
            let rig = try await rig()
            let choice = try rig.ref("Choice")
            try await rig.clear()
            let byValue = try await rig.perform(.select(.ref(choice), value: "b"))
            #expect(byValue.route == .script && byValue.summary?.contains("untrusted") == true)
            var values = try await rig.values()
            #expect(values["select"] as? String == "b" && values["selectedIndex"] as? Int == 1)
            try await rig.perform(.select(.ref(choice), value: "Delta"))
            values = try await rig.values()
            #expect(values["select"] as? String == "d" && values["selectedIndex"] as? Int == 3)
            let seen = try await rig.events()
            #expect(seen == ["focusin@select", "input@select!", "change@select!", "input@select!", "change@select!"], "\(seen)")
            // The same answers as the SPI route (ofs-6kw): the option asked for, and the select's options.
            let options = [SelectOption(label: "Alpha", value: "a"), SelectOption(label: "Bravo", value: "b"),
                           SelectOption(label: "Charlie", value: "c", isDisabled: true), SelectOption(label: "Delta", value: "d", isSelected: true)]
            #expect(await failure(rig, .select(.ref(choice), value: "c"))
                == .optionMismatch(OptionMismatch(wanted: "c", reason: .disabled(.value), optionCount: 4, listed: options, pool: .all)))
            #expect(await failure(rig, .select(.ref(choice), value: "Zulu"))
                == .optionMismatch(OptionMismatch(wanted: "Zulu", reason: .noMatch, optionCount: 4, listed: options, pool: .all)))
            await rig.stop()
        }
    }

    @Test("scroll at a scrollable area's ref and at a point moves that area; nothing else is sent", .runLimit(.minutes(1)))
    func scroll() async throws {
        try await exclusive {
            let rig = try await rig()
            try await rig.clear()
            let outcome = try await rig.perform(.scroll(.ref(try rig.ref("Scroller")), direction: .down))
            #expect(outcome.route == .script)
            var values = try await rig.values()
            #expect((values["scrollerTop"] as? Int ?? 0) > 0 && values["scrollY"] as? Int == 0, "\(values)")
            try await rig.perform(.scroll(try await rig.center("plainDiv"), direction: .down))
            values = try await rig.values()
            #expect((values["scrollY"] as? Int ?? 0) > 0, "the page scrolled: \(values)")
            let seen = try await rig.events()
            #expect(seen.allSatisfy { $0.hasPrefix("scroll@") }, "only WebKit's own scroll events: \(seen)")
            await rig.stop()
        }
    }

    @Test("a far element is scrolled in by the point route, then clicked by script", .runLimit(.minutes(1)))
    func farElement() async throws {
        try await exclusive {
            let rig = try await rig()
            try await rig.clear()
            try await rig.perform(.click(.ref(try rig.ref("Far down"))))
            let seen = try await rig.events()
            #expect(seen.contains("click@far!"), "\(seen)")
            #expect((try await rig.values()["scrollY"] as? Int ?? 0) > 1000)
            await rig.stop()
        }
    }
}
