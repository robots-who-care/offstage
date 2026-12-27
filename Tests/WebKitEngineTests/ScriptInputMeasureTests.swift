import AppKit
import Foundation
import OffstageEngine
import SPIGuard
import Testing
import WebKit
@_spi(Check) @testable import WebKitEngine

/// The measurements behind the script input route's design (ofs-vhe.9; docs/architecture.md, "Script input route"): what
/// a synthetic event dispatched from Offstage's agent world carries and triggers in WebKit, in hidden product tabs on the
/// loopback fixture `script-input.html`. Opt-in, because it asserts nothing about the product and takes about a minute:
/// `OFFSTAGE_MEASURE_SCRIPT_INPUT=1 scripts/swiftpm.zsh test --filter ScriptInputMeasureTests`. It prints one JSON line per
/// measurement, prefixed `script-input-measure:`. The gesture is probed only with `window.open` (a hidden popup tab);
/// nothing here clicks a picker, touches the clipboard or asks for fullscreen, a camera or a location.
@MainActor
@Suite("Script input measurements", .serialized,
       .enabled(if: ProcessInfo.processInfo.environment["OFFSTAGE_MEASURE_SCRIPT_INPUT"] == "1"), .registryIsolated, .timeLimit(.hangBackstop))
struct ScriptInputMeasureTests {
    init() {
        _ = NSApplication.shared
        AppKitPatches.suppressAlertBeeps()
    }

    @MainActor
    struct Page {
        let engine: WebKitEngine
        let session: SessionID
        let tab: TabID
        let view: WKWebView
        let server: FixtureServer

        static func open(_ page: String = "script-input.html") async throws -> Page {
            let server = try await FixtureServer.start()
            let engine = WebKitEngine()
            let session = try await engine.createSession(SessionOptions(storage: .ephemeral))
            let tab = try await engine.openTab(in: session)
            let view = try engine.webView(of: tab)
            view.configuration.userContentController.add(try await ReaderPage.fence())
            _ = try await engine.navigate(tab, to: .url(server.url(page)), timeout: .seconds(30))
            return Page(engine: engine, session: session, tab: tab, view: view, server: server)
        }

        func close() async {
            for summary in (try? await engine.tabs(in: session)) ?? [] { try? await engine.closeTab(summary.tab) }
            server.stop()
            #expect(ReaderPage.noWindowVisible, "a window of the test process was visible")
            #expect(!NSApp.windows.contains { $0 is NSPanel }, "a panel was created")
            #expect(!NSApp.isActive)
            #expect(BeepAttribution.suppressedBeepCount(for: view) == 0, "the page beeped")
        }

        /// A function body in Offstage's agent world (the reader's world), through `callAsyncJavaScript`.
        func agent(_ body: String, _ arguments: [String: Any] = [:]) async throws -> Any? {
            try await view.callAsyncJavaScript(body, arguments: arguments, in: nil, contentWorld: WebViewFactory.agentWorld)
        }

        /// A function body in the page's world.
        func page(_ body: String) async throws -> Any? {
            try await view.callAsyncJavaScript(body, arguments: [:], in: nil, contentWorld: .page)
        }

        func json(_ body: String) async throws -> Any {
            let text = try await page("return JSON.stringify(\(body))") as? String ?? "null"
            return try JSONSerialization.jsonObject(with: Data(text.utf8), options: [.fragmentsAllowed])
        }

        func log() async throws -> [[String: Any]] { try await json("window.__si.log") as? [[String: Any]] ?? [] }
        func values() async throws -> [String: Any] { try await json("window.__si.values()") as? [String: Any] ?? [:] }
        func state() async throws -> [String: Any] { try await json("window.__si.state") as? [String: Any] ?? [:] }
        func reset() async throws { _ = try await page("window.__si.reset(); return true") }

        func processState() -> String {
            guard let pid = try? SPIWebView(view).webContentProcessIdentifier(), pid > 0,
                  let snapshot = (try? SPIProcesses.webContentProcesses())?.first(where: { $0.pid == pid }) else { return "none" }
            switch snapshot.state {
            case .foreground: return "fg"
            case .background: return "bg"
            case .suspended: return "susp"
            case .unknown(let raw): return "unknown\(raw)"
            }
        }

        func waitUntilSuspended(timeout: Duration = .seconds(45)) async -> Bool {
            let start = ContinuousClock.now
            while start.duration(to: .now) < timeout {
                if processState() == "susp" { return true }
                try? await Task.sleep(for: .milliseconds(100))
            }
            return false
        }

        func url() -> String { view.url?.absoluteString ?? "" }

        func waitForURL(containing text: String, timeout: Duration = .seconds(4)) async -> Bool {
            let deadline = ContinuousClock.now + timeout
            while ContinuousClock.now < deadline {
                if url().contains(text) { return true }
                try? await Task.sleep(for: .milliseconds(50))
            }
            return url().contains(text)
        }

        func center(_ id: String) async throws -> ElementTarget {
            let value = try await agent("const r = document.getElementById(id).getBoundingClientRect(); return [r.left + r.width / 2, r.top + r.height / 2]",
                                        ["id": id]) as? [Double] ?? [0, 0]
            return .point(x: value[0], y: value[1])
        }
    }

    private func emit(_ name: String, _ values: [String: Any]) {
        var record = values
        record["name"] = name
        let data = (try? JSONSerialization.data(withJSONObject: record, options: [.sortedKeys])) ?? Data()
        print("script-input-measure: " + (String(data: data, encoding: .utf8) ?? "?"))
    }

    /// One line per event: `type@id` and `!` for an untrusted one, `[inputType]` for input events.
    private func compact(_ log: [[String: Any]]) -> [String] {
        log.map { entry in
            var text = "\(entry["type"] as? String ?? "?")@\(entry["id"] as? String ?? "?")"
            if let inputType = entry["inputType"] as? String { text += "[\(inputType)]" }
            if entry["trusted"] as? Bool != true { text += "!" }
            return text
        }
    }

    /// The agent world's synthetic click: one `click` MouseEvent dispatched at the element's centre.
    private static let dispatchClick = """
        const el = document.getElementById(id);
        const r = el.getBoundingClientRect();
        const ok = el.dispatchEvent(new MouseEvent('click', { bubbles: true, cancelable: true, composed: true, view: window, detail: 1,
          button: 0, buttons: 0, clientX: r.left + r.width / 2, clientY: r.top + r.height / 2 }));
        return ok;
        """

    // MARK: (a) The gesture

    @Test("(a) a click dispatched from the agent world carries a user gesture to the page's handler", .runLimit(.seconds(90)))
    func gesture() async throws {
        for (label, id, suspend) in [("sync", "popup", false), ("sync after suspension", "popup", true),
                                     ("handler timer 50 ms", "popupLater", false), ("handler fetch 300 ms", "popupAwait", false),
                                     ("handler fetch 300 ms after suspension", "popupAwait", true)] {
            let page = try await Page.open()
            var suspended = false
            if suspend { suspended = await page.waitUntilSuspended() }
            let before = page.processState()
            _ = try await page.agent(Self.dispatchClick, ["id": id])
            let deadline = ContinuousClock.now + .seconds(5)
            var popups: [String] = []
            while ContinuousClock.now < deadline {
                popups = try await page.state()["popups"] as? [String] ?? []
                if !popups.isEmpty { break }
                try await Task.sleep(for: .milliseconds(100))
            }
            try await Task.sleep(for: .milliseconds(400))
            let tabs = try await page.engine.tabs(in: page.session)
            var windowless = true
            for tab in tabs where tab.tab != page.tab {
                let popupView = try page.engine.webView(of: tab.tab)
                if popupView.window != nil { windowless = false }
            }
            emit("gesture \(label)", ["windowOpen": popups, "tabs": tabs.count, "popupWindowless": windowless,
                                      "suspendedBefore": suspended, "stateBefore": before])
            await page.close()
        }
    }

    // MARK: (b) Activation behaviours

    @Test("(b) what a synthetic click activates: links, checkboxes, radios, labels, submit, details", .runLimit(.minutes(1)))
    func activation() async throws {
        // Links and submit navigate, so each case gets a fresh page.
        do {
            let page = try await Page.open()
            _ = try await page.agent(Self.dispatchClick, ["id": "link"])
            let navigated = await page.waitForURL(containing: "from=script-input-link")
            emit("activation link", ["navigated": navigated, "url": page.url().replacingOccurrences(of: page.server.url("").absoluteString, with: "/")])
            await page.close()
        }
        do {
            let page = try await Page.open()
            _ = try await page.agent("document.getElementById('formField').value = 'abc'; return true")
            _ = try await page.agent(Self.dispatchClick, ["id": "submit"])
            let navigated = await page.waitForURL(containing: "from=script-input-form")
            let submit = try await page.page("return sessionStorage.getItem('script-input-submit')") as? String
            emit("activation submit", ["navigated": navigated, "submitEvent": submit ?? "none",
                                       "url": page.url().replacingOccurrences(of: page.server.url("").absoluteString, with: "/")])
            await page.close()
        }
        let page = try await Page.open()
        for (label, id) in [("checkbox", "check"), ("radio", "radioB"), ("label for a checkbox", "forLabel"),
                            ("wrapping label's text", "checkLabel"), ("summary", "summary")] {
            try await page.reset()
            let before = try await page.values()
            _ = try await page.agent(Self.dispatchClick, ["id": id])
            try await Task.sleep(for: .milliseconds(200))
            let after = try await page.values()
            let changed = ["check", "forTarget", "radioA", "radioB", "details", "active"].filter {
                String(describing: before[$0] ?? "nil") != String(describing: after[$0] ?? "nil")
            }.map { "\($0): \(before[$0] ?? "nil") -> \(after[$0] ?? "nil")" }
            emit("activation \(label)", ["changed": changed, "events": compact(try await page.log())])
        }
        // HTMLElement.click() for comparison: the platform's own synthetic click.
        try await page.reset()
        _ = try await page.agent("document.getElementById('check').click(); return true")
        emit("activation checkbox by HTMLElement.click()", ["events": compact(try await page.log()), "checked": try await page.values()["check"] ?? "?"])
        await page.close()
    }

    // MARK: (c) Text entry

    private static let setterEntry = """
        const el = document.getElementById(id);
        el.focus();
        const editable = el.isContentEditable;
        const go = el.dispatchEvent(new InputEvent('beforeinput', { bubbles: true, cancelable: true, composed: true, inputType: 'insertText', data: text }));
        if (go) {
          if (editable) el.textContent = text;
          else if (plain) el.value = text;
          else Object.getOwnPropertyDescriptor(Object.getPrototypeOf(el), 'value').set.call(el, text);
          el.dispatchEvent(new InputEvent('input', { bubbles: true, composed: true, inputType: 'insertText', data: text }));
          if (!editable) el.dispatchEvent(new Event('change', { bubbles: true }));
        }
        return go;
        """

    private static let execCommandEntry = """
        const el = document.getElementById(id);
        el.focus();
        if (el.isContentEditable) {
          const range = document.createRange();
          range.selectNodeContents(el);
          range.collapse(false);
          const selection = getSelection();
          selection.removeAllRanges();
          selection.addRange(range);
        } else {
          el.setSelectionRange(el.value.length, el.value.length);
        }
        return document.execCommand('insertText', false, text);
        """

    @Test("(c) text entry from the agent world: the native setter with dispatched events, and execCommand insertText", .runLimit(.minutes(1)))
    func textEntry() async throws {
        for (method, script, plain) in [("setter", Self.setterEntry, false), ("plain assignment", Self.setterEntry, true),
                                        ("execCommand", Self.execCommandEntry, false)] {
            for id in ["text", "area", "editable", "react", "limited"] {
                if method == "plain assignment", id != "react" { continue }
                let page = try await Page.open()
                try await page.reset()
                let text = id == "limited" ? "abcdefgh" : "hello"
                let result = try await page.agent(script, ["id": id, "text": text, "plain": plain])
                try await Task.sleep(for: .milliseconds(150))
                let values = try await page.values()
                let state = try await page.state()
                let valueKey = id == "editable" ? "editable" : id
                var record: [String: Any] = ["result": result ?? "nil", "events": compact(try await page.log()),
                                             "value": values[valueKey] ?? "nil", "active": values["active"] ?? "nil"]
                if id == "react" { record["reactSetterCalls"] = state["reactSetterCalls"] ?? -1; record["reactChanges"] = state["reactChanges"] ?? -1 }
                emit("text \(method) \(id)", record)
                await page.close()
            }
        }
    }

    // MARK: (d) Select

    @Test("(d) select by value and by label: selected state, input and change, no pointer event, no menu", .runLimit(.minutes(1)))
    func select() async throws {
        let watch = MenuWatch()
        let menusBefore = NativePopupSuppression.suppressedMenuCount
        let page = try await Page.open()
        for (label, wanted) in [("by value", "b"), ("by label", "Delta")] {
            try await page.reset()
            let chosen = try await page.agent("""
                const el = document.getElementById('select');
                const options = Array.from(el.options);
                const match = options.find(o => o.value === wanted) || options.find(o => o.label.trim() === wanted.trim());
                if (!match) return null;
                match.selected = true;
                el.dispatchEvent(new Event('input', { bubbles: true, composed: true }));
                el.dispatchEvent(new Event('change', { bubbles: true }));
                return match.value;
                """, ["wanted": wanted])
            let values = try await page.values()
            emit("select \(label)", ["chosen": chosen ?? "nil", "value": values["select"] ?? "nil", "selectedIndex": values["selectedIndex"] ?? -1,
                                     "events": compact(try await page.log())])
        }
        emit("select menus", ["trackingStarts": watch.trackingStarts, "suppressedMenus": NativePopupSuppression.suppressedMenuCount - menusBefore])
        await page.close()
    }

    // MARK: (e) Focus and hover, trusted against synthetic

    @Test("(e) what a trusted click focuses on macOS, and whether :hover follows a trusted or a synthetic hover", .runLimit(.minutes(1)))
    func focusAndHover() async throws {
        let page = try await Page.open()
        // Keep the link and the submit button where they are.
        _ = try await page.page("document.getElementById('link').addEventListener('click', e => e.preventDefault()); return true")
        for id in ["button", "link", "check", "text", "focusTarget", "plainDiv", "noFocus", "pointerCancel", "summary", "forLabel"] {
            _ = try await page.agent("document.getElementById('text').focus(); return true")
            try await page.reset()
            _ = try await page.engine.perform(.click(try await page.center(id)), in: page.tab, timeout: .seconds(10))
            try await Task.sleep(for: .milliseconds(100))
            let values = try await page.values()
            emit("focus trusted click \(id)", ["active": values["active"] ?? "nil", "events": compact(try await page.log())])
        }
        try await page.reset()
        _ = try await page.engine.perform(.hover(try await page.center("hover")), in: page.tab, timeout: .seconds(10))
        try await Task.sleep(for: .milliseconds(100))
        emit("hover trusted", ["hover": try await page.values()["hover"] ?? "nil", "events": compact(try await page.log())])
        _ = try await page.engine.perform(.hover(try await page.center("plainDiv")), in: page.tab, timeout: .seconds(10))
        try await page.reset()
        _ = try await page.agent("""
            const el = document.getElementById('hover');
            const r = el.getBoundingClientRect();
            const init = { bubbles: true, cancelable: true, composed: true, view: window, clientX: r.left + 5, clientY: r.top + 5 };
            for (const type of ['pointerover', 'mouseover', 'pointermove', 'mousemove']) {
              el.dispatchEvent(type.startsWith('pointer') ? new PointerEvent(type, Object.assign({ pointerType: 'mouse', isPrimary: true }, init)) : new MouseEvent(type, init));
            }
            return true
            """)
        try await Task.sleep(for: .milliseconds(100))
        emit("hover synthetic", ["hover": try await page.values()["hover"] ?? "nil", "events": compact(try await page.log())])
        await page.close()
    }
}
