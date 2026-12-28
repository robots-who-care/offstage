import AppKit
import Foundation
import ObjectiveC
import OffstageEngine
import SPIGuard
import Synchronization
import Testing
import WebKit
@_spi(Check) @testable import WebKitEngine

/// What a driven page reports about its own focus (ofs-xqd.21; spikes/01-hidden-input/README.md, section 2026-12-27):
/// `document.hasFocus()`, `document.visibilityState`, `:focus`, the active element, and which focus, blur and
/// visibilitychange events fire, before and after the product's input routes move focus into a field. Product tabs
/// (`WebKitEngine`, web views from `WebViewFactory` with beep and native popup suppression) on a loopback page, in each
/// hosting the product has: hidden (no window) and live (the session's `NativePopupSuppression.HostWindow`, parked off
/// every display, alpha 0, never key).
///
/// Everything here is a read. Nothing replaces `hasFocus`, `visibilityState`, `hidden` or the focus events in any world:
/// faking page focus is stealth, which is on the never list (docs/decisions.md, "Agent policies: dialogs, evaluate and
/// focus"). `noPageWorldOverride` scans Sources/ for such an override.
///
/// Safety, as in `NSEventInputTests`: a sentinel samples this process's on-screen windows every 10 ms and exits the process
/// at the first sighting; a tripwire exits it at the first `didBecomeActive`, `didBecomeKey` or `didBecomeMain`; after each
/// step the app must not be active or frontmost, no window may be key or main, the host window must be transparent and off
/// every display, and no menu, panel, modal or beep may appear. Nothing here makes a window key or main, orders one front or
/// activates the app. Each page test runs alone (`.runsAlone`): a live host window is ordered in, which other suites' "no
/// window visible" checks would see. The page has no `<select>`, date, color or file control.
@MainActor
@Suite("Page focus state", .serialized, .registryIsolated, .timeLimit(.hangBackstop))
struct PageFocusTests {
    init() {
        _ = NSApplication.shared
        AppKitPatches.suppressAlertBeeps()
    }

    // MARK: The page

    static let pageName = "page-focus-state.html"

    /// Records, in its own world, every focus, blur, focusin, focusout and visibilitychange event with what
    /// `document.hasFocus()` and `document.visibilityState` said at that moment; `window.__pf.state()` reads the rest.
    /// Window events are told apart from element events by their target (element focus events do not bubble, so the
    /// window's listener sees only its own unless it captures).
    static let page = """
        <!doctype html><html><head><meta charset="utf-8"><title>Page focus</title>
        <style>body{font:16px -apple-system,sans-serif;margin:12px} input,button{display:block;margin:8px 0;font:16px -apple-system,sans-serif}</style>
        </head><body>
        <form id="form"><input id="field" aria-label="Focus field"></form>
        <button id="button" type="button">Press</button>
        <script>
        (() => {
          const log = [];
          const idOf = t => t === window ? 'window' : t === document ? 'document' : (t && (t.id || t.localName)) || String(t);
          const note = (event, target) => log.push({ type: event.type, target: idOf(target), trusted: event.isTrusted,
            hasFocus: document.hasFocus(), visibility: document.visibilityState });
          for (const type of ['focus', 'blur']) {
            window.addEventListener(type, event => { if (event.target === window) note(event, window); });
          }
          for (const type of ['focus', 'blur', 'focusin', 'focusout']) {
            document.addEventListener(type, event => { if (event.target !== window) note(event, event.composedPath()[0] || event.target); }, true);
          }
          document.addEventListener('visibilitychange', event => note(event, document));
          const native = f => typeof f === 'function' && /\\{\\s*\\[native code\\]\\s*\\}/.test(Function.prototype.toString.call(f));
          window.__pf = {
            log,
            reset() { log.length = 0; },
            state() {
              const field = document.getElementById('field');
              const activation = navigator.userActivation;
              return { hasFocus: document.hasFocus(), visibility: document.visibilityState, hidden: document.hidden,
                active: idOf(document.activeElement), fieldFocus: field.matches(':focus'),
                fieldFocusVisible: field.matches(':focus-visible'), formFocusWithin: document.getElementById('form').matches(':focus-within'),
                userActivation: activation ? { isActive: activation.isActive, hasBeenActive: activation.hasBeenActive } : null,
                value: field.value };
            },
            // Whether the page's focus and visibility API is still the browser's own: no own property on the document, and
            // native functions on Document.prototype.
            nativeAPI() {
              const getter = name => (Object.getOwnPropertyDescriptor(Document.prototype, name) || {}).get;
              return { own: Object.getOwnPropertyNames(document).filter(n => ['hasFocus', 'visibilityState', 'hidden'].includes(n)),
                hasFocus: document.hasFocus === Document.prototype.hasFocus && native(Document.prototype.hasFocus),
                visibilityState: native(getter('visibilityState')), hidden: native(getter('hidden')) };
            },
          };
        })();
        </script></body></html>
        """

    // MARK: Cells

    /// A hosting and an input route the product has. Hidden hosting has no window, so the NSEvent route is a route gap
    /// there (`NSEventInputTests.order`).
    enum Cell: String, CaseIterable, Sendable, CustomTestStringConvertible {
        case hiddenSPI = "hidden/spi"
        case liveSPI = "live/spi"
        case liveNSEvent = "live/nsevent"

        var hosting: HostingMode { self == .hiddenSPI ? .hidden : .live }
        var route: ActionRoute { self == .liveNSEvent ? .nsevent : .spi }
        var testDescription: String { rawValue }
    }

    /// What the page said at one step.
    struct Reading: CustomStringConvertible {
        let step: String
        let state: [String: Any]
        let events: [[String: Any]]

        var hasFocus: Bool? { state["hasFocus"] as? Bool }
        var visibility: String? { state["visibility"] as? String }
        var active: String? { state["active"] as? String }

        /// `type@target`, `!` for an untrusted event, then what `hasFocus()` said then.
        var eventSummary: [String] {
            events.map { event in
                "\(event["type"] as? String ?? "?")@\(event["target"] as? String ?? "?")\(event["trusted"] as? Bool == true ? "" : "!")"
                    + "(hasFocus=\(event["hasFocus"] as? Bool ?? false))"
            }
        }

        func count(_ type: String, on target: String) -> Int {
            events.filter { $0["type"] as? String == type && $0["target"] as? String == target }.count
        }

        var description: String {
            let activation = state["userActivation"] as? [String: Any]
            return "step=\(step) hasFocus=\(hasFocus.map(String.init) ?? "nil") visibility=\(visibility ?? "nil") "
                + "hidden=\(state["hidden"] as? Bool ?? false) active=\(active ?? "nil") :focus=\(state["fieldFocus"] as? Bool ?? false) "
                + ":focus-visible=\(state["fieldFocusVisible"] as? Bool ?? false) :focus-within=\(state["formFocusWithin"] as? Bool ?? false) "
                + "userActivation=\(activation?["isActive"] as? Bool ?? false)/\(activation?["hasBeenActive"] as? Bool ?? false) "
                + "events=\(eventSummary)"
        }
    }

    // MARK: Guards

    /// Exits the process at the first sign that the app became active or a window of it became key or main: the run is
    /// aborted, as the screen sentinel aborts it for a window on screen.
    final class FocusTripwire: Sendable {
        nonisolated(unsafe) private let observers: [NSObjectProtocol]

        init(label: String) {
            let names = [NSApplication.didBecomeActiveNotification, NSWindow.didBecomeKeyNotification, NSWindow.didBecomeMainNotification]
            observers = names.map { name in
                NotificationCenter.default.addObserver(forName: name, object: nil, queue: nil) { _ in
                    FileHandle.standardError.write(Data("PAGE-FOCUS-ABORT \(label): \(name.rawValue); exiting\n".utf8))
                    exit(3)
                }
            }
        }

        func stop() { observers.forEach(NotificationCenter.default.removeObserver) }
        deinit { stop() }
    }

    // MARK: Rig

    @MainActor
    struct Rig {
        let cell: Cell
        let engine: WebKitEngine
        let session: SessionID
        let tab: TabID
        let view: WKWebView
        let bridge: ReaderBridge
        let server: FixtureServer
        let sentinel: NativeSurfaceTests.ScreenSentinel
        let tripwire: FocusTripwire
        let guardian: NSEventInputTests.Guardian
        let activation = NSEventInputTests.ActivationWatch()
        let menus = MenuWatch()
        let safetyNet = NativePopupSuppression.safetyNetCancellationCount
        let suppressedMenus = NativePopupSuppression.suppressedMenuCount

        func read() async throws {
            _ = try await engine.read(tab, as: .snapshot, timeout: .seconds(20))
        }

        func ref(_ name: String, sourceLocation: SourceLocation = #_sourceLocation) throws -> String {
            let held = try #require(bridge.held, sourceLocation: sourceLocation)
            return try #require(held.lines.first { $0.name == name && $0.ref != nil }?.ref, "no line \"\(name)\" with a ref",
                                sourceLocation: sourceLocation)
        }

        @discardableResult
        func perform(_ action: PageAction) async throws(EngineError) -> ActionOutcome {
            try await engine.perform(action, sensitivity: .ordinary, in: tab, timeout: .seconds(15))
        }

        func json(_ body: String) async throws -> Any {
            let text = try await view.callAsyncJavaScript("return JSON.stringify(\(body))", arguments: [:], in: nil, contentWorld: .page)
                as? String ?? "null"
            return try JSONSerialization.jsonObject(with: Data(text.utf8), options: [.fragmentsAllowed])
        }

        func clear() async throws { _ = try await json("window.__pf.reset()") }

        /// What the page says now, and the events it saw since the last `clear()`. Waits a little first, so an activity
        /// state change WebKit sends after the action reaches the page before the read.
        func reading(_ step: String) async throws -> Reading {
            try await Task.sleep(for: .milliseconds(300))
            // Settle: read until two reads 200 ms apart agree (at most 10 times), so a late activity update under load lands first.
            var state = try await json("window.__pf.state()") as? [String: Any] ?? [:]
            var events = try await json("window.__pf.log") as? [[String: Any]] ?? []
            for _ in 0..<10 {
                try await Task.sleep(for: .milliseconds(200))
                let state2 = try await json("window.__pf.state()") as? [String: Any] ?? [:]
                let events2 = try await json("window.__pf.log") as? [[String: Any]] ?? []
                let same = events2.count == events.count && NSDictionary(dictionary: state2).isEqual(to: state)
                state = state2; events = events2
                if same { break }
            }
            let reading = Reading(step: step, state: state, events: events)
            print("PAGE-FOCUS cell=\(cell.rawValue) \(reading)")
            return reading
        }

        /// Nothing reached the person and nothing took focus: checked after each step. Throws (ending the test) when the
        /// app became active or frontmost or a window became key or main.
        func checkUnseen(_ step: String, sourceLocation: SourceLocation = #_sourceLocation) throws {
            #expect(NativeSurfaceTests.ScreenSentinel.ownWindowsOnScreen().isEmpty, "\(step): a window on screen", sourceLocation: sourceLocation)
            let visible = NSApp.windows.filter { $0.isVisible && !($0 is NativePopupSuppression.HostWindow && $0.alphaValue == 0) }
            #expect(visible.isEmpty, "\(step): visible \(visible)", sourceLocation: sourceLocation)
            if let window = view.window {
                #expect(window.alphaValue == 0, "\(step): the host window is not transparent", sourceLocation: sourceLocation)
                #expect(!NSScreen.screens.contains { $0.frame.intersects(window.frame) }, "\(step): the host window is on a display",
                        sourceLocation: sourceLocation)
            }
            #expect(!NSApp.windows.contains { $0 is NSPanel }, "\(step): a panel was made", sourceLocation: sourceLocation)
            #expect(NSApp.modalWindow == nil, "\(step): a modal session", sourceLocation: sourceLocation)
            #expect(menus.trackingStarts == 0, "\(step): a menu began to track", sourceLocation: sourceLocation)
            #expect(NativePopupSuppression.safetyNetCancellationCount == safetyNet, "\(step): the menu safety net fired",
                    sourceLocation: sourceLocation)
            #expect(NativePopupSuppression.suppressedMenuCount == suppressedMenus, "\(step): a menu had to be swallowed",
                    sourceLocation: sourceLocation)
            #expect(BeepAttribution.suppressedBeepCount(for: view) == 0, "\(step): the page beeped", sourceLocation: sourceLocation)
            let focusTaken = [
                NSApp.isActive ? "NSApp.isActive" : nil,
                NSRunningApplication.current.isActive ? "NSRunningApplication.current.isActive" : nil,
                activation.activations > 0 ? "didBecomeActive posted" : nil,
                NSWorkspace.shared.frontmostApplication?.processIdentifier == getpid() ? "frontmost" : nil,
                view.window?.isKeyWindow == true ? "host window key" : nil,
                view.window?.isMainWindow == true ? "host window main" : nil,
                NSApp.keyWindow.map { "key window \($0)" },
                NSApp.mainWindow.map { "main window \($0)" },
            ].compactMap { $0 }
            try #require(focusTaken.isEmpty, "\(step): focus was taken: \(focusTaken)", sourceLocation: sourceLocation)
        }

        func stop() async {
            guardian.stopped = true
            for summary in (try? await engine.tabs(in: session)) ?? [] { try? await engine.closeTab(summary.tab) }
            server.stop()
            #expect(sentinel.samples > 0, "the sentinel never sampled")
            sentinel.stop()
            tripwire.stop()
            #expect(!InjectionScope.isInjecting, "an injection span was left open")
            #expect(!NSApp.isActive && NSApp.keyWindow == nil)
        }
    }

    /// A product tab on the focus page in `cell`'s hosting, with the engine pinned to `cell`'s route (no fallthrough). A
    /// test cancelled before it starts makes nothing; one whose setup fails takes its tab down before the error goes on.
    private func rig(_ cell: Cell) async throws -> Rig {
        try Task.checkCancellation()
        FixtureServer.inlinePages.withLock { $0[Self.pageName] = Self.page }
        let sentinel = NativeSurfaceTests.ScreenSentinel(label: "page-focus \(cell.rawValue)")
        let tripwire = FocusTripwire(label: "page-focus \(cell.rawValue)")
        let server = try await FixtureServer.start()
        let engine = WebKitEngine()
        engine.pinInputRoute(cell.route)
        if cell.route == .nsevent { engine.treatAsMissing(SPIDisableList(entries: NSEventInputTests.interactionSymbols)) }
        engine.actionabilityCap = .zero
        let session = try await engine.createSession(SessionOptions(storage: .ephemeral))
        var guardian: NSEventInputTests.Guardian?
        do {
            if cell.hosting == .live { try await engine.setHostingMode(.live, for: session) }
            let tab = try await engine.openTab(in: session)
            let view = try engine.webView(of: tab)
            guardian = NSEventInputTests.Guardian(view: view)
            try #require(NativePopupSuppression.menuRoute != nil, "the product view has the popup suppression")
            view.configuration.userContentController.add(try await ReaderPage.fence())
            _ = try await engine.navigate(tab, to: .url(server.url(Self.pageName)), timeout: .seconds(30))
            if cell.hosting == .live {
                try #require(view.window is NativePopupSuppression.HostWindow, "a live tab is in its host window")
                try #require(view.window?.canBecomeKey == false && view.window?.canBecomeMain == false, "the host window can never be key")
            } else {
                try #require(view.window == nil, "a hidden tab has no window")
            }
            let rig = Rig(cell: cell, engine: engine, session: session, tab: tab, view: view, bridge: try engine.readerBridge(for: tab),
                          server: server, sentinel: sentinel, tripwire: tripwire, guardian: guardian!)
            try await rig.read()
            return rig
        } catch {
            guardian?.stopped = true
            for summary in (try? await engine.tabs(in: session)) ?? [] { try? await engine.closeTab(summary.tab) }
            guardian?.view?.window?.orderOut(nil)
            server.stop()
            sentinel.stop()
            tripwire.stop()
            throw error
        }
    }

    // MARK: Today's answer

    /// The visibility each hosting reports: live hosting turns occlusion detection off, so its page reports visible.
    static func visibility(_ hosting: HostingMode) -> String { hosting == .live ? "visible" : "hidden" }

    @Test("a driven page reports hasFocus() false before and after the input routes move focus into a field, in each hosting; the field gets focusin but no focus event, the window no focus or blur, and nothing takes focus",
          .runLimit(.minutes(1)), .runsAlone, arguments: Cell.allCases)
    func drivenPageHasNoFocus(_ cell: Cell) async throws {
        if cell.route == .spi { try #require(SPIRegistry.isUsable(.interactionClick) && SPIRegistry.isUsable(.interactionByNode)) }
        let rig = try await rig(cell)
        do {
            try rig.checkUnseen("loaded")

            // The page's focus and visibility API is the browser's own in the product's tab, with every product script in place.
            let native = try await rig.json("window.__pf.nativeAPI()") as? [String: Any] ?? [:]
            #expect((native["own"] as? [Any])?.isEmpty == true && native["hasFocus"] as? Bool == true
                    && native["visibilityState"] as? Bool == true && native["hidden"] as? Bool == true, "\(native)")

            let before = try await rig.reading("before")
            try await rig.clear()
            let click = try await rig.perform(.click(.ref(try rig.ref("Focus field"))))
            #expect(click.route == cell.route, "\(click)")
            let clicked = try await rig.reading("click field")
            try rig.checkUnseen("click field")

            try await rig.clear()
            let fill = try await rig.perform(.fill(.ref(try rig.ref("Focus field")), text: "abc", replacing: true))
            #expect(fill.route == cell.route && fill.textEntry?.verified == true, "\(fill)")
            let filled = try await rig.reading("fill field")
            try rig.checkUnseen("fill field")

            try await rig.clear()
            let away = try await rig.perform(.click(.ref(try rig.ref("Press"))))
            #expect(away.route == cell.route, "\(away)")
            let left = try await rig.reading("click button")
            try rig.checkUnseen("click button")

            // Measured on macOS 27.3 (2026-12-27): hasFocus() is false at every step, in every hosting, on every route.
            for reading in [before, clicked, filled, left] {
                #expect(reading.hasFocus == false, "\(reading)")
                #expect(reading.visibility == Self.visibility(cell.hosting), "\(reading)")
                #expect(reading.events.allSatisfy { $0["hasFocus"] as? Bool == false }, "hasFocus() inside a handler: \(reading)")
                #expect(reading.count("focus", on: "window") == 0 && reading.count("blur", on: "window") == 0, "window focus events: \(reading)")
                #expect(reading.count("visibilitychange", on: "document") == 0, "\(reading)")
            }
            #expect(before.active == "body")
            // The field becomes the active element when the click lands and keeps it through the fill. The page hears a trusted
            // focusin, but no focus event, on every route and in both hostings, so a page's `onfocus` handler does not run...
            #expect(clicked.active == "field" && clicked.count("focusin", on: "field") == 1 && clicked.count("focus", on: "field") == 0,
                    "\(clicked)")
            #expect(clicked.events.allSatisfy { $0["trusted"] as? Bool == true }, "\(clicked)")
            #expect(filled.active == "field" && filled.state["value"] as? String == "abc" && filled.events.isEmpty, "\(filled)")
            // ...and `:focus` and `:focus-within` do not match it, though it is the active element.
            for reading in [clicked, filled] {
                #expect(reading.state["fieldFocus"] as? Bool == false && reading.state["fieldFocusVisible"] as? Bool == false
                        && reading.state["formFocusWithin"] as? Bool == false, "\(reading)")
            }
            // A click on the button (which a mouse press does not focus on macOS) takes the focus from the field: focusout in
            // both hostings, and blur only in the live host window (none in a windowless view).
            #expect(left.active == "body" && left.count("focusout", on: "field") == 1, "\(left)")
            #expect(left.count("blur", on: "field") == (cell.hosting == .live ? 1 : 0), "\(left)")

    try rig.checkUnseen("end")
        } catch {
            await rig.stop()
            throw error
        }
        await rig.stop()
    }

    // MARK: No page-world override

    /// One line of Sources/ that looks like it replaces the page's focus or visibility state.
    struct OverrideHit: CustomStringConvertible {
        let file: String
        let line: Int
        let text: String
        var description: String { "\(file):\(line): \(text)" }
    }

    /// What a page-world focus override looks like in a script: an assignment to `hasFocus`, `visibilityState` or
    /// `document.hidden`, a property definition naming them, a getter or method definition of them, or a synthetic
    /// focus, blur or visibilitychange event. Reads (`document.hasFocus()`, `visibilityState: document.visibilityState`)
    /// do not match. A Swift property of the same name assigned with a dot would match too, which is the safe side.
    nonisolated static let overridePatterns: [String] = [
        #"\.\s*(?:hasFocus|visibilityState)\s*=(?!=)"#,
        #"\bdocument\s*\.\s*hidden\s*=(?!=)"#,
        #"\[\s*['"`](?:hasFocus|visibilityState)['"`]\s*\]\s*=(?!=)"#,
        #"\bdocument\s*\[\s*['"`]hidden['"`]\s*\]\s*=(?!=)"#,
        #"(?:defineProperty|defineProperties|__defineGetter__|Reflect\s*\.\s*(?:set|defineProperty))\b.*\b(?:hasFocus|visibilityState)\b"#,
        #"(?:defineProperty|__defineGetter__|Reflect\s*\.\s*(?:set|defineProperty))\s*\(\s*(?:document|Document\.prototype|window\.document)\s*,\s*['"`]hidden['"`]"#,
        #"['"`](?:hasFocus|visibilityState)['"`]\s*,\s*(?:\{|$)"#,
        #"\b(?:hasFocus|visibilityState)\s*(?:\(\s*\)\s*\{|:\s*(?:function\b|\{|async\b|\(\s*\)\s*=>|[A-Za-z_$][\w$]*\s*=>))"#,
        #"dispatchEvent\s*\(\s*new\s+(?:Focus)?Event\s*\(\s*['"`](?:focus|blur|focusin|focusout|visibilitychange)['"`]"#,
        #"new\s+Proxy\s*\(\s*(?:document|Document)\b"#,
    ]

    /// The lines of `text` that match an override pattern.
    nonisolated static func overrideLines(in text: String) throws -> [(line: Int, text: String)] {
        let patterns = try overridePatterns.map { try Regex($0) }
        return text.components(separatedBy: "\n").enumerated().compactMap { index, line in
            patterns.contains { line.contains($0) } ? (index + 1, line.trimmingCharacters(in: .whitespaces)) : nil
        }
    }

    /// The repository's Sources/ directory, from this file's location.
    nonisolated static var sourcesDirectory: URL {
        URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Sources")
    }

    /// Every script-bearing source file under Sources/ and the override hits in them. Run off the main actor.
    nonisolated static func scanSources() throws -> (files: [String], hits: [OverrideHit]) {
        let root = sourcesDirectory
        let extensions: Set<String> = ["swift", "js", "m", "mm", "h", "c", "html"]
        guard let walker = FileManager.default.enumerator(at: root, includingPropertiesForKeys: [.isRegularFileKey]) else {
            return ([], [])
        }
        var files: [String] = []
        var hits: [OverrideHit] = []
        for case let url as URL in walker where extensions.contains(url.pathExtension) {
            let relative = String(url.path.dropFirst(root.deletingLastPathComponent().path.count + 1))
            files.append(relative)
            let text = try String(contentsOf: url, encoding: .utf8)
            guard text.contains("hasFocus") || text.contains("visibilityState") || text.contains("hidden") || text.contains("Event(") else {
                continue
            }
            hits += try overrideLines(in: text).map { OverrideHit(file: relative, line: $0.line, text: $0.text) }
        }
        return (files, hits)
    }

    @Test("no page-world focus override in Sources/: every hasFocus and visibilityState there is a read, and nothing dispatches a synthetic focus, blur or visibilitychange event",
          .runLimit(.minutes(1)))
    func noPageWorldOverride() async throws {
        // The patterns catch the overrides they are for, and leave reads alone.
        let overrides = [
            "Object.defineProperty(document, 'hasFocus', { value: () => true });",
            "Document.prototype.hasFocus = function () { return true; };",
            "document.hasFocus=()=>true",
            "Object.defineProperty(Document.prototype, 'visibilityState', { get: () => 'visible' });",
            "Object.defineProperty(document, 'hidden', { get: () => false });",
            "Object.defineProperties(Document.prototype, {\n  visibilityState: { get() { return 'visible'; } },\n});",
            "Object.defineProperty(\n  document,\n  'hasFocus',\n  { value: () => true });",
            "const fake = { hasFocus() { return true; } };",
            "window.dispatchEvent(new FocusEvent('focus'));",
            "document.dispatchEvent(new Event('visibilitychange'));",
            "document['hasFocus'] = () => true;",
            "document['hidden'] = false;",
        ]
        for sample in overrides { #expect(try !Self.overrideLines(in: sample).isEmpty, "not caught: \(sample)") }
        let reads = [
            "visibilityState: document.visibilityState, hasFocus: document.hasFocus(),",
            "if (document.hasFocus() === false && document.visibilityState == 'hidden') return;",
            "resolve({ visibility: document.visibilityState, frames: times.length });",
            "if identity.visibilityState != state { failures.append(state) }",
            "row[\"hidden\"] = [\"interactive\": 1]",
            "let keys = [\"hasFocus\", \"visibilityState\"]",
        ]
        for sample in reads { #expect(try Self.overrideLines(in: sample).isEmpty, "a read was flagged: \(sample)") }

        let (files, hits) = try await Task.detached { try Self.scanSources() }.value
        #expect(files.count > 100, "the scan read \(files.count) files under \(Self.sourcesDirectory.path)")
        #expect(files.contains("Sources/WebKitEngine/Reader/offstage-reader.js") && files.contains("Sources/WebKitEngine/NativePopupSuppression.swift"),
                "the scan covers the product's scripts")
        #expect(hits.isEmpty, "a page-world focus or visibility override in Sources/ (stealth is on the never list):\n\(hits.map(\.description).joined(separator: "\n"))")
    }

    // MARK: Experiment: per-view focus candidates (opt-in)

    /// The candidate experiment runs only with `OFFSTAGE_MEASURE_PAGE_FOCUS=1`. It lists WebKit's focus-related selectors and
    /// tries the one per-view lever that keys no window and activates nothing: the web view as first responder of its
    /// never-key host window (public AppKit). Two private WebKit methods are looked up at run time, in this test only, and
    /// only read state or call back: `_doAfterActivityStateUpdate:` (a sync point) and `WKFrameInfo._isFocused` (WebKit's
    /// focused-frame flag). Neither is declared in Sources/OffstageSPI or used by the product. Result on 2026-12-27:
    /// first responder makes WebKit treat the page as focused (focus and blur events as on a focused page) but never as
    /// active, so `hasFocus()` stays false (spikes/01-hidden-input/README.md, section 2026-12-27).
    nonisolated static let measuresCandidates = ProcessInfo.processInfo.environment["OFFSTAGE_MEASURE_PAGE_FOCUS"] == "1"

    /// Selectors whose names mention focus, activity, key status, first responder, in-window or visibility: WKWebView's own,
    /// and every other class in WebKit's image. Names only; nothing is called.
    static func focusSelectors() -> (webView: [String], others: [String]) {
        let keywords = ["focus", "activ", "keywindow", "iskey", "becomekey", "resignkey", "keyappearance", "firstresponder", "inwindow",
                        "occlu", "visib"]
        func matching(_ cls: AnyClass) -> [String] {
            var names: [String] = []
            let targets: [(AnyClass?, String)] = [(cls, "-"), (object_getClass(cls), "+")]
            for (target, prefix) in targets {
                guard let target else { continue }
                var count: UInt32 = 0
                guard let list = class_copyMethodList(target, &count) else { continue }
                defer { free(list) }
                for index in 0..<Int(count) {
                    let name = NSStringFromSelector(method_getName(list[index]))
                    let lowered = name.lowercased()
                    if keywords.contains(where: { lowered.contains($0) }) { names.append(prefix + name) }
                }
            }
            return names.sorted()
        }
        let webView = matching(WKWebView.self)
        var others: [String] = []
        if let image = class_getImageName(WKWebView.self) {
            var count: UInt32 = 0
            if let names = objc_copyClassNamesForImage(image, &count) {
                defer { free(names) }
                for index in 0..<Int(count) {
                    let name = String(cString: names[index])
                    guard name != "WKWebView", let cls = NSClassFromString(name) else { continue }
                    let found = matching(cls)
                    if !found.isEmpty { others.append("\(name): \(found.joined(separator: " "))") }
                }
            }
        }
        return (webView, others.sorted())
    }

    final class Flag: Sendable {
        let value = Mutex(false)
    }

    /// Waits for WebKit's next activity state update to reach the page, through WebKit's own completion hook for it (looked
    /// up at run time; it only calls back). False when the hook is missing or never called back within 2 s.
    static func afterActivityStateUpdate(_ view: WKWebView) async -> Bool {
        let selector = NSSelectorFromString("_doAfterActivityStateUpdate:")
        guard view.responds(to: selector), let implementation = view.method(for: selector) else { return false }
        typealias Call = @convention(c) (AnyObject, Selector, @escaping @convention(block) () -> Void) -> Void
        let done = Flag()
        unsafeBitCast(implementation, to: Call.self)(view, selector) { done.value.withLock { $0 = true } }
        let deadline = ContinuousClock.now + .seconds(2)
        while !done.value.withLock({ $0 }), ContinuousClock.now < deadline { try? await Task.sleep(for: .milliseconds(10)) }
        return done.value.withLock { $0 }
    }

    /// Hears a message from a test-only content world, so the test gets a `WKFrameInfo` for the main frame.
    @MainActor
    final class FrameProbe: NSObject, WKScriptMessageHandler {
        static let world = WKContentWorld.world(name: "offstage-test-page-focus")
        static let name = "offstageTestPageFocus"
        var last: WKFrameInfo?

        func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
            last = message.frameInfo
        }

        /// WebKit's own "this frame is focused" flag for the main frame, read from a frame info taken now (the flag is
        /// copied into each frame info when it is made). Nil when the getter is missing or no message came back.
        func mainFrameIsFocused(in view: WKWebView) async throws -> Bool? {
            last = nil
            _ = try await view.evaluateJavaScript("webkit.messageHandlers.\(Self.name).postMessage(1); true", in: nil, contentWorld: Self.world)
            let deadline = ContinuousClock.now + .seconds(2)
            while last == nil, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
            guard let frame = last else { return nil }
            let selector = NSSelectorFromString("_isFocused")
            guard frame.responds(to: selector), let implementation = frame.method(for: selector) else { return nil }
            typealias Getter = @convention(c) (AnyObject, Selector) -> Bool
            return unsafeBitCast(implementation, to: Getter.self)(frame, selector)
        }
    }

    /// Every change of a window's first responder while it lives, by class (key-value observing; reads only).
    @MainActor
    final class ResponderChanges {
        private(set) var seen: [String] = []
        private var observation: NSKeyValueObservation?

        init(window: NSWindow, view: WKWebView) {
            observation = window.observe(\.firstResponder, options: [.new]) { [weak self, weak view] window, _ in
                MainActor.assumeIsolated {
                    let name = window.firstResponder.map { String(describing: type(of: $0)) } ?? "nil"
                    self?.seen.append(window.firstResponder === view ? "\(name)(web view)" : name)
                }
            }
        }

        func stop() { observation = nil }
    }

    /// The window's first responder, by class, and whether it is the web view.
    static func responder(of window: NSWindow?, view: WKWebView) -> String {
        guard let window else { return "no window" }
        let name = window.firstResponder.map { String(describing: type(of: $0)) } ?? "nil"
        return "\(name)\(window.firstResponder === view ? " (the web view)" : "")"
    }

    @Test("experiment (OFFSTAGE_MEASURE_PAGE_FOCUS=1): WebKit's focus selectors, and the one safe per-view candidate, the web view as first responder of its never-key host window",
          .enabled(if: PageFocusTests.measuresCandidates), .runLimit(.minutes(2)), .runsAlone)
    func perViewCandidates() async throws {
        let selectors = Self.focusSelectors()
        print("PAGE-FOCUS-SELECTORS WKWebView (\(selectors.webView.count)): \(selectors.webView.joined(separator: " "))")
        print("PAGE-FOCUS-SELECTORS other WebKit classes (\(selectors.others.count)):")
        for line in selectors.others { print("  \(line)") }
        try #require(SPIRegistry.isUsable(.interactionClick) && SPIRegistry.isUsable(.interactionByNode))

        // A. Live tab: the web view made first responder of the host window, which can never become key, with no input
        // sent; then the field focused by the product's SPI click; then first responder given back to the window.
        do {
            let rig = try await rig(.liveSPI)
            let window = try #require(rig.view.window)
            let probe = FrameProbe()
            rig.view.configuration.userContentController.add(probe, contentWorld: FrameProbe.world, name: FrameProbe.name)
            try rig.checkUnseen("A loaded")
            print("PAGE-FOCUS-CANDIDATE A start responder=\(Self.responder(of: window, view: rig.view)) frameFocused=\(String(describing: try await probe.mainFrameIsFocused(in: rig.view)))")
            _ = try await rig.reading("A: before")

            try await rig.clear()
            let made = try InjectionScope.injecting { window.makeFirstResponder(rig.view) }
            let synced = await Self.afterActivityStateUpdate(rig.view)
            let firstResponder = try await rig.reading("A: web view made first responder (made \(made), activity update seen \(synced))")
            print("PAGE-FOCUS-CANDIDATE A first-responder responder=\(Self.responder(of: window, view: rig.view)) key=\(window.isKeyWindow) frameFocused=\(String(describing: try await probe.mainFrameIsFocused(in: rig.view)))")
            try rig.checkUnseen("A first responder")

            try await rig.clear()
            _ = try await rig.perform(.click(.ref(try rig.ref("Focus field"))))
            _ = await Self.afterActivityStateUpdate(rig.view)
            let clicked = try await rig.reading("A: SPI click on the field while first responder")
            try rig.checkUnseen("A click")

            try await rig.clear()
            let resignedOK = try InjectionScope.injecting { window.makeFirstResponder(nil) }
            _ = await Self.afterActivityStateUpdate(rig.view)
            let resigned = try await rig.reading("A: first responder given back to the window (made \(resignedOK))")
            try await Task.sleep(for: .seconds(1))
            let later = try await rig.reading("A: one second later")
            print("PAGE-FOCUS-CANDIDATE A resigned responder=\(Self.responder(of: window, view: rig.view)) frameFocused=\(String(describing: try await probe.mainFrameIsFocused(in: rig.view)))")
            try rig.checkUnseen("A resigned")

            // Measured 2026-12-27: WebKit marks the page focused (a trusted window focus event, then element focus events),
            // never active; giving first responder back sends no blur.
            for reading in [firstResponder, clicked, resigned, later] { #expect(reading.hasFocus == false, "\(reading)") }
            #expect(firstResponder.count("focus", on: "window") == 1 && !window.isKeyWindow, "\(firstResponder)")
            #expect(clicked.count("focus", on: "field") == 1 && clicked.state["fieldFocus"] as? Bool == false, "\(clicked)")
            #expect(resigned.events.isEmpty && later.events.isEmpty, "\(resigned) \(later)")
            rig.view.configuration.userContentController.removeScriptMessageHandler(forName: FrameProbe.name, contentWorld: FrameProbe.world)
            await rig.stop()
        }

        // B. Live tab on the NSEvent route, which makes the web view first responder inside each send: where the first
        // responder and WebKit's frame focus stand after its click and its typing.
        do {
            let rig = try await rig(.liveNSEvent)
            let window = try #require(rig.view.window)
            let probe = FrameProbe()
            rig.view.configuration.userContentController.add(probe, contentWorld: FrameProbe.world, name: FrameProbe.name)
            try rig.checkUnseen("B loaded")
            print("PAGE-FOCUS-CANDIDATE B start responder=\(Self.responder(of: window, view: rig.view)) frameFocused=\(String(describing: try await probe.mainFrameIsFocused(in: rig.view)))")
            try await rig.clear()
            let changes = ResponderChanges(window: window, view: rig.view)
            _ = try await rig.perform(.click(.ref(try rig.ref("Focus field"))))
            print("PAGE-FOCUS-CANDIDATE B after-click responder=\(Self.responder(of: window, view: rig.view)) changes=\(changes.seen)")
            changes.stop()
            _ = await Self.afterActivityStateUpdate(rig.view)
            let clicked = try await rig.reading("B: NSEvent click on the field")
            print("PAGE-FOCUS-CANDIDATE B after-click frameFocused=\(String(describing: try await probe.mainFrameIsFocused(in: rig.view)))")
            try await rig.clear()
            _ = try await rig.perform(.fill(.ref(try rig.ref("Focus field")), text: "abc", replacing: true))
            _ = await Self.afterActivityStateUpdate(rig.view)
            let filled = try await rig.reading("B: NSEvent typing")
            print("PAGE-FOCUS-CANDIDATE B after-fill responder=\(Self.responder(of: window, view: rig.view)) frameFocused=\(String(describing: try await probe.mainFrameIsFocused(in: rig.view)))")
            try rig.checkUnseen("B")
            // Measured 2026-12-27: the route's first responder, set in the same turn as its mouse-down, never makes the page
            // focused: no window focus event, no element focus event.
            for reading in [clicked, filled] { #expect(reading.hasFocus == false, "\(reading)") }
            #expect(clicked.count("focus", on: "window") == 0 && clicked.count("focus", on: "field") == 0, "\(clicked)")
            rig.view.configuration.userContentController.removeScriptMessageHandler(forName: FrameProbe.name, contentWorld: FrameProbe.world)
            await rig.stop()
        }

        // B2. Live tab on the NSEvent route with the web view made first responder on its own first, a turn before the
        // route's click.
        do {
            let rig = try await rig(.liveNSEvent)
            let window = try #require(rig.view.window)
            try rig.checkUnseen("B2 loaded")
            try await rig.clear()
            let made = try InjectionScope.injecting { window.makeFirstResponder(rig.view) }
            _ = await Self.afterActivityStateUpdate(rig.view)
            let first = try await rig.reading("B2: web view made first responder (made \(made))")
            try await rig.clear()
            let changes = ResponderChanges(window: window, view: rig.view)
            _ = try await rig.perform(.click(.ref(try rig.ref("Focus field"))))
            _ = await Self.afterActivityStateUpdate(rig.view)
            let clicked = try await rig.reading("B2: NSEvent click on the field")
            print("PAGE-FOCUS-CANDIDATE B2 after-click responder=\(Self.responder(of: window, view: rig.view)) changes=\(changes.seen)")
            changes.stop()
            try await rig.clear()
            _ = try await rig.perform(.click(.ref(try rig.ref("Press"))))
            _ = await Self.afterActivityStateUpdate(rig.view)
            let left = try await rig.reading("B2: NSEvent click on the button")
            try rig.checkUnseen("B2")
            // Measured 2026-12-27: first responder a turn ahead, then the route's click: focus events as on a focused page.
            for reading in [first, clicked, left] { #expect(reading.hasFocus == false, "\(reading)") }
            #expect(first.count("focus", on: "window") == 1 && clicked.count("focus", on: "field") == 1, "\(first) \(clicked)")
            #expect(left.count("blur", on: "field") == 1, "\(left)")
            await rig.stop()
        }

        // C. Hidden tab: no window, so no first responder; WebKit's frame focus before and after the SPI click.
        do {
            let rig = try await rig(.hiddenSPI)
            let probe = FrameProbe()
            rig.view.configuration.userContentController.add(probe, contentWorld: FrameProbe.world, name: FrameProbe.name)
            print("PAGE-FOCUS-CANDIDATE C start frameFocused=\(String(describing: try await probe.mainFrameIsFocused(in: rig.view)))")
            _ = try await rig.perform(.click(.ref(try rig.ref("Focus field"))))
            _ = await Self.afterActivityStateUpdate(rig.view)
            print("PAGE-FOCUS-CANDIDATE C after-click frameFocused=\(String(describing: try await probe.mainFrameIsFocused(in: rig.view)))")
            try rig.checkUnseen("C")
            rig.view.configuration.userContentController.removeScriptMessageHandler(forName: FrameProbe.name, contentWorld: FrameProbe.world)
            await rig.stop()
        }
    }
}
