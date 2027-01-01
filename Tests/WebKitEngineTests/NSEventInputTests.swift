import AppKit
import Foundation
import OffstageEngine
import SPIGuard
import Synchronization
import Testing
import WebKit
@_spi(Check) @testable import WebKitEngine

/// The NSEvent input route (ofs-5uz.3) in live-hosted product tabs (`WebKitEngine`, web views from `WebViewFactory` in
/// `TabHost`'s parked host window, with beep and native popup suppression) on the loopback fixture `script-input.html`.
/// Each engine pins its route to nsevent (`pinInputRoute`) and treats the interaction SPI as missing (`treatAsMissing`), so
/// nothing reaches the page by the SPI route, and the process-wide registry is never touched.
///
/// Safety: NSEvents go only to the tab's own host window (`-[NSWindow sendEvent:]`); a sentinel samples this process's
/// on-screen windows every 10 ms for the whole test and exits the process at the first sighting; the app must never become
/// active (`NSRunningApplication.current.isActive`, `NSApp.isActive`, no `didBecomeActiveNotification`), the host window
/// must never become key, no menu may track, no panel or modal may appear and the page must not beep. Every test runs alone
/// (`.runsAlone`): the live host window is ordered in (transparent, far off every display), which other suites' "no window
/// visible" checks would see. Never here: a click or key on a `<select>`, date, color or file control (the route refuses
/// select clicks itself and that refusal is tested; nothing else is clicked), getUserMedia, geolocation, WebAuthn,
/// notifications, fullscreen or the clipboard.
@MainActor
@Suite("NSEvent input route", .serialized, .registryIsolated, .timeLimit(.hangBackstop))
struct NSEventInputTests {
    init() {
        _ = NSApplication.shared
        AppKitPatches.suppressAlertBeeps()
    }

    /// Counts the app's activations for as long as it lives.
    final class ActivationWatch: Sendable {
        private final class Tally: Sendable {
            let value = Mutex(0)
        }

        private let tally = Tally()
        nonisolated(unsafe) private let observer: NSObjectProtocol

        init() {
            let tally = tally
            observer = NotificationCenter.default.addObserver(forName: NSApplication.didBecomeActiveNotification, object: nil,
                                                              queue: nil) { _ in tally.value.withLock { $0 += 1 } }
        }

        var activations: Int { tally.value.withLock { $0 } }
        deinit { NotificationCenter.default.removeObserver(observer) }
    }

    // MARK: Rig

    /// Takes a rig's live host window off the window list if the test ended without `Rig.stop()` (a failed `#require`, a
    /// throw, or the run limit canceling the test): a live host window is ordered in, so it would fail every other
    /// suite's "no window visible" check once this test lets go of the registry lock.
    @MainActor
    final class Guardian {
        weak var view: WKWebView?
        var stopped = false

        init(view: WKWebView?) {
            self.view = view
        }

        isolated deinit {
            guard !stopped, let window = view?.window else { return }
            window.orderOut(nil)
        }
    }

    @MainActor
    struct Rig {
        let engine: WebKitEngine
        let session: SessionID
        let tab: TabID
        let view: WKWebView
        let bridge: ReaderBridge
        let server: FixtureServer
        let sentinel: NativeSurfaceTests.ScreenSentinel
        let activation = ActivationWatch()
        let menus = MenuWatch()
        let safetyNet = NativePopupSuppression.safetyNetCancellationCount
        let suppressedMenus = NativePopupSuppression.suppressedMenuCount
        let guardian: Guardian

        @discardableResult
        func read() async throws -> ReaderRead {
            _ = try await engine.read(tab, as: .snapshot, timeout: .seconds(20))
            return try #require(bridge.held)
        }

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

        func failure(_ action: PageAction, sourceLocation: SourceLocation = #_sourceLocation) async -> EngineError? {
            do {
                try await perform(action)
                Issue.record("\(action) went through", sourceLocation: sourceLocation)
            } catch {
                return error
            }
            return nil
        }

        func page(_ body: String) async throws -> Any? {
            try await view.callAsyncJavaScript(body, arguments: [:], in: nil, contentWorld: .page)
        }

        func json(_ body: String) async throws -> Any {
            let text = try await page("return JSON.stringify(\(body))") as? String ?? "null"
            return try JSONSerialization.jsonObject(with: Data(text.utf8), options: [.fragmentsAllowed])
        }

        /// The events the page saw, oldest first: `type@id`, `!` for an untrusted one, `[inputType]` for input events.
        func events() async throws -> [String] {
            try await log().map { entry in
                var text = "\(entry["type"] as? String ?? "?")@\(entry["id"] as? String ?? "?")"
                if let inputType = entry["inputType"] as? String { text += "[\(inputType)]" }
                if entry["trusted"] as? Bool != true { text += "!" }
                return text
            }
        }

        func log() async throws -> [[String: Any]] { try await json("window.__si.log") as? [[String: Any]] ?? [] }
        func values() async throws -> [String: Any] { try await json("window.__si.values()") as? [String: Any] ?? [:] }
        func clear() async throws { _ = try await page("window.__si.reset(); return true") }

        /// The center of the element with this id, in the web view's coordinates.
        func center(_ id: String) async throws -> CGPoint {
            let value = try await view.callAsyncJavaScript(
                "const r = document.getElementById(id).getBoundingClientRect(); return [r.left + r.width / 2, r.top + r.height / 2]",
                arguments: ["id": id], in: nil, contentWorld: WebViewFactory.agentWorld) as? [Double] ?? [0, 0]
            return CGPoint(x: value[0], y: value[1])
        }

        /// Nothing reached the person: checked after each step and at the end. `beeps` is how many swallowed beeps the
        /// view should be credited with by then (`metaChords` expects its unbound chords' beeps swallowed and counted).
        func checkUnseen(_ step: String, beeps: Int = 0, sourceLocation: SourceLocation = #_sourceLocation) {
            #expect(NativeSurfaceTests.ScreenSentinel.ownWindowsOnScreen().isEmpty, "\(step): a window on screen", sourceLocation: sourceLocation)
            let visible = NSApp.windows.filter { $0.isVisible && !($0 is NativePopupSuppression.HostWindow && $0.alphaValue == 0) }
            #expect(visible.isEmpty, "\(step): visible \(visible)", sourceLocation: sourceLocation)
            #expect(!NSRunningApplication.current.isActive && !NSApp.isActive, "\(step): the test process became active",
                    sourceLocation: sourceLocation)
            #expect(activation.activations == 0, "\(step): didBecomeActive was posted", sourceLocation: sourceLocation)
            #expect(view.window?.isKeyWindow != true, "\(step): the host window became key", sourceLocation: sourceLocation)
            #expect(NSApp.keyWindow == nil || NSApp.keyWindow !== view.window, "\(step): the key window is the host window",
                    sourceLocation: sourceLocation)
            #expect(!NSApp.windows.contains { $0 is NSPanel }, "\(step): a panel was made", sourceLocation: sourceLocation)
            #expect(NSApp.modalWindow == nil, "\(step): a modal session", sourceLocation: sourceLocation)
            #expect(menus.trackingStarts == 0, "\(step): a menu began to track", sourceLocation: sourceLocation)
            #expect(NativePopupSuppression.safetyNetCancellationCount == safetyNet, "\(step): the menu safety net fired",
                    sourceLocation: sourceLocation)
            #expect(NativePopupSuppression.suppressedMenuCount == suppressedMenus, "\(step): a menu had to be swallowed",
                    sourceLocation: sourceLocation)
            #expect(BeepAttribution.suppressedBeepCount(for: view) == beeps, "\(step): the page's swallowed beeps", sourceLocation: sourceLocation)
        }

        func stop(beeps: Int = 0, sourceLocation: SourceLocation = #_sourceLocation) async {
            guardian.stopped = true
            checkUnseen("end", beeps: beeps, sourceLocation: sourceLocation)
            #expect(!InjectionScope.isInjecting, "an injection span was left open", sourceLocation: sourceLocation)
            for summary in (try? await engine.tabs(in: session)) ?? [] { try? await engine.closeTab(summary.tab) }
            server.stop()
            #expect(sentinel.samples > 0, "the sentinel never sampled", sourceLocation: sourceLocation)
            sentinel.stop()
        }
    }

    /// The interaction SPI's own symbol, treated as missing for one engine.
    static let interactionSymbols = ["_performInteraction:"]

    /// A rig on `script-input.html`: live hosting unless `hosting` says otherwise, the route pinned to nsevent unless
    /// `pinned` is nil (automatic), and the interaction SPI treated as missing for the engine.
    ///
    /// A test canceled before it starts (the hang backstop ran out while it waited for the registry lock) makes nothing; one
    /// whose setup fails takes its tab down before the error goes on.
    private func rig(_ label: String, hosting: HostingMode = .live, pinned: ActionRoute? = .nsevent) async throws -> Rig {
        try Task.checkCancellation()
        let sentinel = NativeSurfaceTests.ScreenSentinel(label: label)
        let server = try await FixtureServer.start()
        let engine = WebKitEngine()
        if let pinned { engine.pinInputRoute(pinned) }
        engine.treatAsMissing(SPIDisableList(entries: Self.interactionSymbols))
        engine.actionabilityCap = .zero
        let session = try await engine.createSession(SessionOptions(storage: .ephemeral))
        var guardian: Guardian?
        do {
            if hosting == .live { try await engine.setHostingMode(.live, for: session) }
            let tab = try await engine.openTab(in: session)
            let view = try engine.webView(of: tab)
            guardian = Guardian(view: view)
            try #require(NativePopupSuppression.menuRoute == .menuGate, "the menu gate must be in place before the page loads")
            view.configuration.userContentController.add(try await ReaderPage.fence())
            _ = try await engine.navigate(tab, to: .url(server.url("script-input.html")), timeout: .seconds(30))
            if hosting == .live {
                try #require(view.window is NativePopupSuppression.HostWindow, "a live tab is in its host window")
            } else {
                try #require(view.window == nil, "a hidden tab has no window")
            }
            let rig = Rig(engine: engine, session: session, tab: tab, view: view, bridge: try engine.readerBridge(for: tab),
                          server: server, sentinel: sentinel, guardian: guardian!)
            try await rig.read()
            return rig
        } catch {
            guardian?.stopped = true
            for summary in (try? await engine.tabs(in: session)) ?? [] { try? await engine.closeTab(summary.tab) }
            guardian?.view?.window?.orderOut(nil)
            server.stop()
            sentinel.stop()
            throw error
        }
    }

    // MARK: The web view and the router

    @Test("a click lands with WebKit's own first-mouse answer (no): the borderless host window can never become key, and no subclass or override is needed",
          .runLimit(.minutes(1)), .runsAlone)
    func clickNeedsNoFirstMouse() async throws {
        let rig = try await rig("first-mouse")
        let window = try #require(rig.view.window)
        #expect(!window.canBecomeKey && !window.canBecomeMain, "the host window can become neither key nor main")
        try await rig.clear()
        let point = try await rig.center("button")
        let location = rig.view.convert(rig.view.isFlipped ? point : NSPoint(x: point.x, y: rig.view.bounds.height - point.y), to: nil)
        let events = try [NSEvent.EventType.leftMouseDown, .leftMouseUp].map { type in
            try #require(NSEvent.mouseEvent(with: type, location: location, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                                            windowNumber: window.windowNumber, context: nil, eventNumber: 7, clickCount: 1,
                                            pressure: type == .leftMouseDown ? 1 : 0))
        }
        #expect(!rig.view.acceptsFirstMouse(for: events[0]), "WebKit's own answer for a click with no text selected is no")
        try InjectionScope.injecting {
            window.makeFirstResponder(rig.view)
            window.sendEvent(events[0])
        }
        try await Task.sleep(for: .milliseconds(30))
        try InjectionScope.injecting { window.sendEvent(events[1]) }
        try await Task.sleep(for: .milliseconds(300))
        let seen = try await rig.events()
        #expect(seen.contains("mousedown@button") && seen.contains("click@button") && !seen.contains { $0.hasSuffix("!") }, "\(seen)")
        #expect(!window.isKeyWindow && window.firstResponder === rig.view, "first responder without becoming key")
        rig.checkUnseen("first mouse")
        await rig.stop()
    }

    @Test("the automatic order is SPI, NSEvent, script on a live tab; a hidden tab rules NSEvent out before anything is sent",
          .runLimit(.minutes(1)), .runsAlone)
    func order() async throws {
        let rig = try await rig("order")
        let window = try #require(rig.view.window)
        let all = InputRouter(isUsable: { _ in true })
        let click = PageAction.click(.ref("1"))
        #expect(all.plan(for: click, textExtractionEnabled: true, hostWindow: window).routes == [.spi, .nsevent, .script])
        let hidden = all.plan(for: click, textExtractionEnabled: true, hostWindow: nil)
        #expect(hidden.routes == [.spi, .script])
        #expect(hidden.ruledOut.first { $0.route == .nsevent }?.reason == NSEventInput.windowlessDetail)
        let without = InputRouter.withoutInteractionSPI
        #expect(without.plan(for: click, textExtractionEnabled: true, hostWindow: window).routes == [.nsevent, .script])
        // What the route never takes, from the action alone.
        let ruled: [(PageAction, String)] = [
            (.hover(.ref("1")), NSEventInput.hoverDetail), (.select(.ref("1"), value: "a"), NSEventInput.selectDetail),
            (.fill(.ref("1"), text: "x", replacing: true, entry: .pasteStyle), NSEventInput.pasteDetail),
            (.fill(.ref("1"), text: "é", replacing: true), NSEventInput.untypeableDetail),
            (.click(.node("5")), NSEventInput.nodeDetail("5")),
        ]
        for (action, reason) in ruled {
            let plan = InputRouter.nseventOnly.plan(for: action, textExtractionEnabled: true, hostWindow: window)
            #expect(plan.routes.isEmpty && plan.ruledOut.first?.reason == reason, "\(action)")
        }
        // A chord: the SPI route rules it out (no modifier keys), the NSEvent route takes it.
        let chord = PageAction.press(keys: "Meta+A", target: nil)
        #expect(all.plan(for: chord, textExtractionEnabled: true, hostWindow: window).routes == [.nsevent])
        #expect(all.plan(for: chord, textExtractionEnabled: true, hostWindow: nil).ruledOut.map(\.route) == [.spi, .nsevent, .script])
        // Home, End, PageUp and PageDown (ofs-pn5): the SPI route rules them out too (WebKit's key press would type their
        // letters), the NSEvent route takes them; the keys WebKit's key press sends stay on the SPI route.
        for keys in ["Home", "end", "PageUp", "PAGEDOWN"] {
            let press = PageAction.press(keys: keys, target: nil)
            let live = all.plan(for: press, textExtractionEnabled: true, hostWindow: window)
            #expect(live.routes == [.nsevent], "\(keys)")
            let name = KeyPress.namedKey(keys)!
            #expect(live.ruledOut.first { $0.route == .spi }?.reason == Keystrokes.keyPressCannotSend(name), "\(keys)")
            #expect(all.plan(for: press, textExtractionEnabled: true, hostWindow: nil).routes.isEmpty, "\(keys) on a hidden tab")
        }
        for keys in ["Space", "Return", "Backspace", "Delete", "space"] {
            let press = PageAction.press(keys: keys, target: nil)
            #expect(all.plan(for: press, textExtractionEnabled: true, hostWindow: window).routes == [.spi, .nsevent], "\(keys)")
        }
        #expect(try NSEventKeys.strokes(for: "home") == [NSEventKeys.named["Home"]!], "the NSEvent route takes a named key in any case")
        await rig.stop()
    }

    // MARK: Click

    @Test("click at a ref: trusted pointer and mouse events on the button, a checkbox toggles, the window never key, the app never active",
          .runLimit(.minutes(1)), .runsAlone)
    func click() async throws {
        let rig = try await rig("click")
        try await rig.clear()
        let outcome = try await rig.perform(.click(.ref(try rig.ref("Press"))))
        #expect(outcome.route == .nsevent && outcome.failedRoutes.isEmpty, "\(outcome)")
        let events = try await rig.events()
        for expected in ["pointerdown@button", "mousedown@button", "pointerup@button", "mouseup@button", "click@button"] {
            #expect(events.contains(expected), "\(expected) in \(events)")
        }
        #expect(!events.contains { $0.hasSuffix("!") }, "every event trusted: \(events)")
        rig.checkUnseen("button")
        _ = try await rig.perform(.click(.ref(try rig.ref("Accept terms"))))
        #expect(try await rig.values()["check"] as? Bool == true, "the checkbox toggled")
        // A click at a point, too.
        try await rig.clear()
        let point = try await rig.center("button")
        let atPoint = try await rig.perform(.click(.point(x: point.x, y: point.y)))
        #expect(atPoint.route == .nsevent)
        #expect(try await rig.events().contains("click@button"))
        await rig.stop()
    }

    @Test("a covered button is a real miss: refused before anything is sent, nothing reaches it", .runLimit(.minutes(1)), .runsAlone)
    func coveredMiss() async throws {
        let rig = try await rig("covered")
        try await rig.clear()
        let error = await rig.failure(.click(.ref(try rig.ref("Under cover"))))
        guard case .notActionable(let failure)? = error, case .covered = failure.finding else {
            Issue.record("not a covered refusal: \(String(describing: error))")
            await rig.stop()
            return
        }
        let events = try await rig.events()
        #expect(!events.contains { $0.hasSuffix("@covered") || $0.hasSuffix("@cover") }, "\(events)")
        await rig.stop()
    }

    @Test("select is a route gap and a click on a <select> is never sent: no menu, nothing reaches the page", .runLimit(.minutes(1)), .runsAlone)
    func selectRefused() async throws {
        let rig = try await rig("select")
        try await rig.clear()
        let choice = try rig.ref("Choice")
        guard case .capabilityUnavailable(let detail, .noInputRoute)? = await rig.failure(.select(.ref(choice), value: "b")) else {
            Issue.record("select was not refused before sending")
            await rig.stop()
            return
        }
        #expect(detail.contains(NSEventInput.selectDetail), "\(detail)")
        let click = await rig.failure(.click(.ref(choice)))
        guard case .capabilityUnavailable(let clickDetail, .notOnRoute(.nsevent))? = click else {
            Issue.record("the select click was not the route's gap: \(String(describing: click))")
            await rig.stop()
            return
        }
        #expect(clickDetail == NSEventInput.menuDetail)
        let point = try await rig.center("select")
        guard case .capabilityUnavailable(_, .notOnRoute(.nsevent))? = await rig.failure(.click(.point(x: point.x, y: point.y))) else {
            Issue.record("a click at the select's point was not refused")
            await rig.stop()
            return
        }
        let events = try await rig.events()
        #expect(!events.contains { $0.contains("down@select") || $0.contains("click@select") }, "\(events)")
        #expect(try await rig.values()["select"] as? String == "a")
        rig.checkUnseen("select")
        await rig.stop()
    }

    // MARK: Hover

    @Test("hover does not land: a mouse move sent to the host window reaches no :hover and no mouse event (measured), so hover is a route gap",
          .runLimit(.minutes(1)), .runsAlone)
    func hoverIsAGap() async throws {
        let rig = try await rig("hover")
        try await rig.clear()
        let box = try await rig.center("hover")
        guard case .capabilityUnavailable(let detail, .noInputRoute)? = await rig.failure(.hover(.point(x: box.x, y: box.y))) else {
            Issue.record("hover was not refused before sending")
            await rig.stop()
            return
        }
        #expect(detail.contains(NSEventInput.hoverDetail), "\(detail)")
        // The measurement behind the gap: a mouse move at the box, public API only, inside the injection scope.
        let window = try #require(rig.view.window)
        let point = try await rig.center("hover")
        let location = rig.view.convert(rig.view.isFlipped ? point : NSPoint(x: point.x, y: rig.view.bounds.height - point.y), to: nil)
        let move = try #require(NSEvent.mouseEvent(with: .mouseMoved, location: location, modifierFlags: [],
                                                   timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                                                   context: nil, eventNumber: 1, clickCount: 0, pressure: 0))
        try InjectionScope.injecting { window.sendEvent(move) }
        try await Task.sleep(for: .milliseconds(300))
        let events = try await rig.events()
        #expect(!events.contains { $0.hasPrefix("mouseover@") || $0.hasPrefix("mousemove@") || $0.hasPrefix("pointermove@") },
                "a mouse move reached the page: \(events)")
        #expect(try await rig.values()["hover"] as? Bool == false, ":hover followed a mouse move in a window that is not key")
        await rig.stop()
    }

    // MARK: Keys

    @Test("press: keys and chords with modifier flags, trusted; Shift+ArrowLeft extends the selection; a clipboard chord is refused",
          .runLimit(.minutes(1)), .runsAlone)
    func pressWithChord() async throws {
        let rig = try await rig("press")
        let field = try rig.ref("Text field")
        _ = try await rig.perform(.click(.ref(field)))
        try await rig.clear()
        let typed = try await rig.perform(.press(keys: "abc", target: nil))
        #expect(typed.route == .nsevent, "\(typed)")
        #expect(try await rig.values()["text"] as? String == "abc")
        let chord = try await rig.perform(.press(keys: "Shift+ArrowLeft", target: .ref(field)))
        #expect(chord.route == .nsevent && chord.summary?.contains("Shift+ArrowLeft") == true, "\(chord)")
        #expect(try await rig.values()["textSelection"] as? [Int] == [2, 3], "Shift+ArrowLeft selected the last character")
        _ = try await rig.perform(.press(keys: "Control+a", target: nil))
        #expect(try await rig.values()["textSelection"] as? [Int] == [0, 0], "Control+A moved the caret to the start")
        let keyDowns = try await rig.log().filter { $0["type"] as? String == "keydown" }
        #expect(keyDowns.allSatisfy { $0["trusted"] as? Bool == true }, "trusted keys")
        #expect(keyDowns.contains { $0["key"] as? String == "ArrowLeft" && ($0["mods"] as? String)?.contains("S") == true },
                "the page saw ArrowLeft with Shift: \(keyDowns)")
        #expect(keyDowns.contains { $0["key"] as? String == "a" && $0["mods"] as? String == "C" }, "the page saw Control+a: \(keyDowns)")
        // Meta: the command flag and the plain character (`metaChords` sends them).
        let meta = try NSEventKeys.strokes(for: "Meta+A")
        #expect(meta.count == 1 && meta[0].modifiers == .command && meta[0].characters == "a" && meta[0].keyCode == 0x00)
        let shifted = try NSEventKeys.strokes(for: "Meta+Shift+a")
        #expect(shifted[0].modifiers == [.command, .shift] && shifted[0].characters == "A")
        #expect(try NSEventKeys.strokes(for: "Shift++")[0].characters == "+")
        #expect(KeyChord.parse("C++") == nil && KeyChord.parse("a+b") == nil && KeyChord.parse("Enter") == nil)
        for refused in ["Meta+C", "Meta+x", "Cmd+V", "Meta+Q"] {
            guard case .invalidRequest? = await rig.failure(.press(keys: refused, target: nil)) else {
                Issue.record("\(refused) was not refused")
                continue
            }
        }
        #expect(throws: EngineError.self) { try NSEventKeys.strokes(for: "é") }
        rig.checkUnseen("press")
        await rig.stop()
    }

    @Test("Meta chords (measured): the page sees each as a trusted key with metaKey; WebKit's key bindings act on line moves and deletes; an unbound one changes nothing in the page or the app, with its beep swallowed and no menu, key window or activation",
          .runLimit(.minutes(1)), .runsAlone)
    func metaChords() async throws {
        let rig = try await rig("meta")
        let field = try rig.ref("Text field")
        _ = try await rig.perform(.click(.ref(field)))
        _ = try await rig.perform(.press(keys: "abc", target: nil))
        /// Presses `keys` at the focus and returns the key and input events the page saw, and how many beeps the process's
        /// suppression swallowed meanwhile (the test runs alone, so they are this press's). A beep the suppression misses is
        /// not counted anywhere in the process; it reaches the sound server, which only a sound interposer sees
        /// (harness/lib/c/SoundInterposer.c). So an unbound chord must be swallowed and counted: before the fix of
        /// 2026-12-26 each of the seven below played the system alert through `-[NSApplication sendEvent:]`, uncounted.
        var unbound = 0
        func press(_ keys: String, unbound isUnbound: Bool = false) async throws -> (log: [[String: Any]], swallowed: Int) {
            try await rig.clear()
            let before = AppKitPatches.suppressedBeepCount
            let outcome = try await rig.perform(.press(keys: keys, target: nil))
            #expect(outcome.route == .nsevent && outcome.failedRoutes.isEmpty, "\(keys): \(outcome)")
            if isUnbound { unbound += 1 }
            rig.checkUnseen(keys, beeps: unbound)
            #expect(NSApp.keyWindow == nil, "\(keys): a key window")
            let log = try await rig.log().filter { ($0["type"] as? String ?? "").hasPrefix("key") || ($0["type"] as? String ?? "").hasSuffix("input") }
            let swallowed = AppKitPatches.suppressedBeepCount - before
            print("NSEVENT-RECORD meta chord \(keys): beeps swallowed \(swallowed)")
            return (log, swallowed)
        }
        func sawMeta(_ log: [[String: Any]], _ key: String) -> Bool {
            let keys = log.filter { ($0["type"] as? String ?? "").hasPrefix("key") }
            return keys.contains { $0["type"] as? String == "keydown" && $0["key"] as? String == key && $0["mods"] as? String == "M" }
                && keys.allSatisfy { $0["trusted"] as? Bool == true }
        }
        // Bound by the key bindings: the caret to either end of the line, then the line deleted.
        let (left, leftBeeps) = try await press("Meta+ArrowLeft")
        #expect(sawMeta(left, "ArrowLeft") && leftBeeps == 0, "\(left), \(leftBeeps) beeps")
        #expect(try await rig.values()["textSelection"] as? [Int] == [0, 0])
        let (right, rightBeeps) = try await press("Meta+ArrowRight")
        #expect(sawMeta(right, "ArrowRight") && rightBeeps == 0, "\(right), \(rightBeeps) beeps")
        #expect(try await rig.values()["textSelection"] as? [Int] == [3, 3])
        let (deleted, deletedBeeps) = try await press("Meta+Backspace")
        #expect(sawMeta(deleted, "Backspace") && deletedBeeps == 0, "\(deleted), \(deletedBeeps) beeps")
        #expect(deleted.contains { $0["type"] as? String == "input" && $0["inputType"] as? String == "deleteHardLineBackward"
                && $0["trusted"] as? Bool == true }, "\(deleted)")
        #expect(try await rig.values()["text"] as? String == "")
        _ = try await rig.perform(.press(keys: "abc", target: nil))
        // Unbound: WebKit hands an unhandled key back to AppKit, and Offstage (like this process) has no main menu and no key
        // window, so nothing acts on it. Meta+A selects nothing: select all comes from an app's Edit menu. AppKit would beep
        // for it (it has no key window to deliver it to); the suppression drops it instead and counts it.
        for (keys, key) in [("Meta+a", "a"), ("Meta+z", "z"), ("Meta+k", "k"), ("Meta+b", "b"), ("Meta+n", "n"), ("Meta+s", "s"),
                            ("Meta+Enter", "Enter")] {
            let (log, swallowed) = try await press(keys, unbound: true)
            #expect(sawMeta(log, key) && !log.contains { $0["type"] as? String == "input" }, "\(keys): \(log)")
            #expect(swallowed == 1, "\(keys): \(swallowed) beeps swallowed; 0 means AppKit played it")
            let values = try await rig.values()
            #expect(values["text"] as? String == "abc" && values["textSelection"] as? [Int] == [3, 3], "\(keys): \(values)")
        }
        #expect(NSApp.mainMenu == nil, "the measurement holds for a process with no main menu, as Offstage is")
        await rig.stop(beeps: unbound)
    }

    @Test("fill per key: trusted keys into the field, the value read back and verified; a secret fills with the fixed summary",
          .runLimit(.minutes(1)), .runsAlone)
    func perKeyFill() async throws {
        let rig = try await rig("fill")
        try await rig.clear()
        let text = "Hello, World! 123"
        let outcome = try await rig.perform(.fill(.ref(try rig.ref("Text field")), text: text, replacing: true))
        #expect(outcome.route == .nsevent, "\(outcome)")
        #expect(outcome.textEntry?.entry == .perKey && outcome.textEntry?.verified == true, "\(String(describing: outcome.textEntry))")
        #expect(outcome.summary?.contains(ActionRoute.nsevent.summary) == true, "\(String(describing: outcome.summary))")
        #expect(try await rig.values()["text"] as? String == text)
        let events = try await rig.events()
        #expect(events.contains("keydown@text") && events.contains("input@text[insertText]"), "\(events)")
        #expect(!events.contains { $0.hasSuffix("!") && ($0.hasPrefix("key") || $0.hasPrefix("input")) }, "trusted keys and input: \(events)")
        // Replacing types over the old value.
        let again = try await rig.perform(.fill(.ref(try rig.ref("Text field")), text: "x", replacing: true))
        #expect(again.textEntry?.verified == true)
        #expect(try await rig.values()["text"] as? String == "x")
        // A role target is resolved to a ref before the route runs, so the NSEvent route takes it as it takes a ref
        // (ofs-5uz.25: the route had refused every fill target but a ref before the target was resolved).
        let byRole = try await rig.perform(.fill(.role("textbox", name: "Text field", exact: true), text: "by role", replacing: true))
        #expect(byRole.route == .nsevent && byRole.textEntry?.verified == true && byRole.resolvedTarget != nil, "\(byRole)")
        #expect(try await rig.values()["text"] as? String == "by role")
        // A secret: the fixed summary, the secret typed, nothing of it in the outcome.
        let secret = "fx-Secret-7Qz\"\\path"
        let filled = try await rig.perform(.fill(.ref(try rig.ref("Password")), text: secret, replacing: true), sensitivity: .carriesSecret)
        #expect(filled.summary == ActionOutcome.filledSummary && filled.route == .nsevent && filled.textEntry?.verified == true)
        #expect(try await rig.values()["secretLength"] as? Int == secret.count)
        #expect(!String(describing: filled).contains("fx-Secret"))
        rig.checkUnseen("fill")
        await rig.stop()
    }

    @Test("what per-key entry does not take goes to the script route in automatic mode before any key: a paste-style fill and a date field",
          .runLimit(.minutes(1)), .runsAlone)
    func fillGapsFallThrough() async throws {
        let rig = try await rig("fill-gaps", pinned: nil)
        let pasted = try await rig.perform(.fill(.ref(try rig.ref("Text field")), text: "pasted", replacing: true, entry: .pasteStyle))
        #expect(pasted.route == .scriptEditing && pasted.failedRoutes.isEmpty, "ruled out up front, not failed: \(pasted)")
        let date = try await rig.perform(.fill(.ref(try rig.ref("Date")), text: "2026-12-25", replacing: true))
        #expect(date.route == .script, "\(date)")
        #expect(date.failedRoutes == [RouteFailure(route: .nsevent, reason: .notOnRoute(NSEventInput.fixedFormReason))], "\(date.failedRoutes)")
        #expect(try await rig.values()["date"] as? String == "2026-12-25")
        let typed = try await rig.perform(.fill(.ref(try rig.ref("Text area")), text: "per key", replacing: true))
        #expect(typed.route == .nsevent && typed.textEntry?.entry == .perKey)
        rig.checkUnseen("fill gaps")
        await rig.stop()
    }

    // MARK: Scroll

    @Test("scroll: one wheel event at the scroller's point scrolls it, the page sees a trusted wheel event", .runLimit(.minutes(1)), .runsAlone)
    func scroll() async throws {
        let rig = try await rig("scroll")
        try await rig.clear()
        let outcome = try await rig.perform(.scroll(.ref(try rig.ref("Scroller")), direction: .down))
        #expect(outcome.route == .nsevent, "\(outcome)")
        let top = try await rig.values()["scrollerTop"] as? Double ?? 0
        #expect(top > 0, "the scroller scrolled: \(top)")
        let wheels = try await rig.log().filter { $0["type"] as? String == "wheel" }
        #expect(!wheels.isEmpty && wheels.allSatisfy { $0["trusted"] as? Bool == true && ($0["deltaY"] as? Int ?? 0) > 0 }, "\(wheels)")
        // The page itself, at a point outside the scroller.
        let before = try await rig.values()["scrollY"] as? Int ?? -1
        let page = try await rig.perform(.scroll(.point(x: 900, y: 400), direction: .down))
        #expect(page.route == .nsevent)
        let after = try await rig.values()["scrollY"] as? Int ?? -1
        #expect(after > before, "the page scrolled: \(before) -> \(after)")
        rig.checkUnseen("scroll")
        await rig.stop()
    }

    // MARK: Where the route applies

    @Test("a hidden-hosted tab: NSEvent is ruled out before anything is sent, automatic mode falls through to script, a pinned run is the named no-route error",
          .runLimit(.minutes(1)), .runsAlone)
    func hiddenTabFallsThrough() async throws {
        let rig = try await rig("hidden", hosting: .hidden, pinned: nil)
        try await rig.clear()
        let outcome = try await rig.perform(.click(.ref(try rig.ref("Press"))))
        #expect(outcome.route == .script && outcome.failedRoutes.isEmpty, "\(outcome)")
        #expect(try await rig.events().contains("click@button!"), "the script route's untrusted click")
        let pinned = WebKitEngine.router(pinnedBy: InputRoutePin(route: .nsevent, missing: Self.interactionSymbols), from: .standard)
        _ = try await rig.engine.pinInputRoute(.nsevent, treatingAsMissing: Self.interactionSymbols, for: rig.session)
        #expect(pinned.mode == .only(.nsevent))
        guard case .capabilityUnavailable(let detail, .noInputRoute)? = await rig.failure(.click(.ref(try rig.ref("Press")))) else {
            Issue.record("a pinned NSEvent click on a hidden tab was not the no-route error")
            await rig.stop()
            return
        }
        #expect(detail.contains(NSEventInput.windowlessDetail), "\(detail)")
        await rig.stop()
    }

    @Test("while any session is revealed the route is ruled out (and the scope refuses at send time): automatic goes to script; a web view marked revealed is refused by the sender before any span",
          .runLimit(.minutes(1)), .runsAlone)
    func revealedSessionRefusal() async throws {
        let rig = try await rig("revealed", pinned: nil)
        let standIn = NSObject()
        InjectionScope.setRevealed(true, for: standIn)
        defer { InjectionScope.setRevealed(false, for: standIn) }
        try await rig.clear()
        let outcome = try await rig.perform(.click(.ref(try rig.ref("Press"))))
        #expect(outcome.route == .script && outcome.failedRoutes.isEmpty, "\(outcome)")
        let refusal = InjectionScope.Refusal.sessionRevealed(count: 1).description
        let plan = rig.engine.inputRouter.plan(for: .click(.ref("1")), textExtractionEnabled: true, hostWindow: rig.view.window)
        #expect(plan.ruledOut.first { $0.route == .nsevent }?.reason == refusal)
        // At send time (the reveal after the router chose the route), the scope's refusal is a route failure with the reveal's
        // own gap (ofs-i77): nothing sent.
        let sender = NSEventSender(webView: rig.view)
        let buttonPoint = try await rig.center("button")
        do throws(EngineError) {
            try await sender.click(at: buttonPoint, deadline: .now + .seconds(5))
            Issue.record("the send went through while a session was revealed")
        } catch {
            guard case .capabilityUnavailable(let detail, .sessionRevealed) = error else {
                Issue.record("not the reveal's gap: \(error)")
                await rig.stop()
                return
            }
            #expect(detail == refusal)
        }
        let refusedEvents = try await rig.events()
        #expect(!refusedEvents.contains { !$0.hasSuffix("!") && $0.contains("@button") }, "no trusted event reached the button")
        InjectionScope.setRevealed(false, for: standIn)
        // The web view itself marked revealed (the product's reveal state; no window is shown and nothing is clicked): the
        // sender's own check refuses, in the scope's words, before any span opens.
        let spans = InjectionScope.spanCounts
        NativePopupSuppression.setRevealed(true, for: rig.view)
        do throws(EngineError) {
            try await NSEventSender(webView: rig.view).click(at: buttonPoint, deadline: .now + .seconds(5))
            Issue.record("the send went through to a revealed web view")
        } catch {
            if case .capabilityUnavailable(let detail, .sessionRevealed) = error {
                #expect(detail == refusal)
            } else {
                Issue.record("not the reveal's gap: \(error)")
            }
        }
        NativePopupSuppression.setRevealed(false, for: rig.view)
        #expect(InjectionScope.spanCounts.opened == spans.opened && InjectionScope.spanCounts.refused == spans.refused,
                "the sender refused before the scope: no span opened or refused")
        let after = try await rig.perform(.click(.ref(try rig.ref("Press"))))
        #expect(after.route == .nsevent, "concealed again: the route is back: \(after)")
        await rig.stop()
    }

    @Test("a tab rehosted hidden after the router chose NSEvent: the send-time check makes it a route gap, no span opened, nothing sent",
          .runLimit(.minutes(1)), .runsAlone)
    func rehostedHiddenBeforeSend() async throws {
        let rig = try await rig("rehosted")
        let press = try rig.ref("Press")
        let field = try rig.ref("Text field")
        let buttonPoint = try await rig.center("button")
        let window = try #require(rig.view.window)
        // The router's choice, made while the tab is live.
        let plan = rig.engine.inputRouter.plan(for: .click(.ref(press)), textExtractionEnabled: true, hostWindow: window)
        #expect(plan.routes.contains(.nsevent), "\(plan.routes)")
        try await rig.clear()
        // Then the tab goes hidden in place before anything is sent: the same web view, now with no window. (The hosting
        // switch takes this path when replacing the view is refused, ofs-3jg.3; a replaced view is a new view, covered by
        // HostingSwitchTests.)
        try rig.engine.tab(rig.tab).moveInPlace(to: .hidden)
        try #require(rig.view.window == nil, "the rehosted tab has no window")
        let spans = InjectionScope.spanCounts
        // What the driver runs once the router has chosen it (`NSEventInputDriver.perform`), for each kind of send.
        let actions: [PageAction] = [
            .click(.ref(press)), .click(.point(x: buttonPoint.x, y: buttonPoint.y)), .press(keys: "a", target: nil),
            .fill(.ref(field), text: "late", replacing: true), .scroll(.point(x: buttonPoint.x, y: buttonPoint.y), direction: .down),
        ]
        for action in actions {
            do throws(EngineError) {
                _ = try await rig.bridge.performByNSEvent(action, sender: NSEventSender(webView: rig.view), sensitivity: .ordinary,
                                                          redact: { $0 }, timeout: .seconds(10))
                Issue.record("\(action) was sent to a tab rehosted hidden")
            } catch {
                guard case .capabilityUnavailable(let detail, .notOnRoute(.nsevent)) = error else {
                    Issue.record("\(action): not the route's gap: \(error)")
                    continue
                }
                #expect(detail == NSEventInput.windowlessDetail, "\(action): \(detail)")
            }
        }
        #expect(InjectionScope.spanCounts.opened == spans.opened && InjectionScope.spanCounts.refused == spans.refused,
                "no injection span was opened or refused")
        let events = try await rig.events()
        #expect(!events.contains { !$0.hasSuffix("!") && ($0.hasPrefix("pointer") || $0.hasPrefix("mouse") || $0.hasPrefix("click")
                                                         || $0.hasPrefix("key") || $0.hasPrefix("wheel")) },
                "no trusted event reached the page: \(events)")
        #expect(try await rig.values()["text"] as? String == "", "nothing was typed")
        // The router itself now rules the route out up front.
        #expect(rig.engine.inputRouter.plan(for: .click(.ref(press)), textExtractionEnabled: true, hostWindow: rig.view.window)
            .ruledOut.first { $0.route == .nsevent }?.reason == NSEventInput.windowlessDetail)
        rig.checkUnseen("rehosted")
        await rig.stop()
    }

    // MARK: The dev pin

    @Test("the session pin: route and missing symbols for one session only, applied to open tabs, read back, and reset",
          .runLimit(.minutes(1)), .runsAlone)
    func sessionPin() async throws {
        let rig = try await rig("pin", pinned: nil)
        let other = try await rig.engine.createSession(SessionOptions(storage: .ephemeral))
        #expect(try await rig.engine.inputRoutePin(of: rig.session).isDefault)
        let pin = try await rig.engine.pinInputRoute(.script, treatingAsMissing: [], for: rig.session)
        #expect(try await rig.engine.inputRoutePin(of: rig.session) == pin)
        #expect(try rig.engine.inputRoute(for: .click(.ref("1")), in: rig.tab) == .script, "the open tab took the pin")
        #expect(try await rig.engine.inputRoutePin(of: other).isDefault, "another session is unchanged")
        _ = try await rig.engine.pinInputRoute(nil, treatingAsMissing: [], for: rig.session)
        #expect(try await rig.engine.inputRoutePin(of: rig.session).isDefault)
        #expect(try rig.engine.inputRoute(for: .click(.ref("1")), in: rig.tab) == .nsevent, "back to the engine's own (SPI missing, live)")
        try await rig.engine.unload(other, depth: .releasePages)
        await rig.stop()
    }
}
