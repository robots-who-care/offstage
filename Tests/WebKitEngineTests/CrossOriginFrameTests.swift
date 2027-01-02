import AppKit
import Credentials
import FixtureCredentials
import Foundation
import MCP
import OffstageEngine
import RelayWire
@_spi(Check) import SPIGuard
import Testing
import WebKit
@testable import MCPHost
@testable import MCPTools
@_spi(Check) @testable import WebKitEngine

/// Cross-origin frames as far as spike 9 allows (ofs-285.1): reads and snapshots include a cross-origin frame's content with
/// refs that resolve into that frame; click, fill, press and wait work on those refs through the trusted route, with
/// main-frame points from WebKit's frame mapping; sign_in binds a saved login to the frame's own origin and refuses an item
/// for another one; and with a frame feature missing the tools say "cross-origin frame not reachable", a capability error.
///
/// Hidden product tabs on two loopback servers (`FixtureServer.startPair`): the top page on `127.0.0.1:<port>`, a sign-in
/// frame on `localhost:<port + 1>` (the fixture provider's `totp` login), and, three levels deep, a sign-in frame on
/// `127.0.0.1:<port + 1>` inside a frame on `localhost:<port + 1>`: every frame is of another origin than the one above it.
/// Pages are inline (`FixtureServer.inlinePages`). Values come from `FixtureCredentialProvider` (harness/fixtures/creds.json:
/// test data, loopback only); nothing contacts a password manager, and no value is printed. The frame's page records every
/// click, key and input event with `isTrusted`. Features are stubbed in each test's own engine (`RegistrySwap.ownFeatures()`),
/// never in the process-wide registry. No test clicks or keys into a `<select>`, date, color or datalist control.
///
/// Every test ends with the invisibility and silence checks: no window visible or panel made, the app never active, no
/// beep, no menu began to track, no popover or menu swallowed, no write from this process on the system clipboard.
@MainActor
@Suite("Cross-origin frames", .serialized, .registryIsolated, .timeLimit(.hangBackstop))
struct CrossOriginFrameTests {
    init() {
        _ = NSApplication.shared
        AppKitPatches.suppressAlertBeeps()
        FixtureServer.inlinePages.withLock {
            $0["xo-top.html"] = Self.topHTML
            $0["xo-nest.html"] = Self.nestHTML
            $0["xo-middle.html"] = Self.middleHTML
            $0["xo-login.html"] = Self.loginHTML
            $0["xo-editor.html"] = Self.editorHTML
            $0["xo-editor-frame.html"] = Self.editorFrameHTML
            $0["xo-done.html"] = """
                <!doctype html><meta charset="utf-8"><title>Frame signed in</title><p>fx-frame-signed-in</p>
                """
        }
    }

    /// The top page: a site search box and the sign-in frame on `localhost:<port + 1>`, which gets the top page's query. The
    /// events the frame records come up to this page too, in its own `__x.events`, so they outlast the frame's navigation
    /// and the evaluate tool (main frame only) can read them.
    static let topHTML = """
        <!doctype html><meta charset="utf-8"><title>Embedded sign-in</title>
        <h1>Embedded sign-in</h1>
        <input id="search" type="search" aria-label="Search the site" style="width:300px">
        <script>window.__x = { events: [] };
        addEventListener('message', e => { if (e.data && typeof e.data.xoEvent === 'string') __x.events.push(e.data.xoEvent); });</script>
        <script>document.write('<iframe id="login" title="Sign-in frame" style="width:440px;height:300px" src="http://localhost:'
          + (Number(location.port) + 1) + '/xo-login.html' + location.search + '"></iframe>');</script>
        """

    /// Three levels: the top page on `127.0.0.1:<port>`, a frame on `localhost:<port + 1>`, and in it the sign-in frame on
    /// `127.0.0.1:<port + 1>`.
    static let nestHTML = """
        <!doctype html><meta charset="utf-8"><title>Nested sign-in</title>
        <h1>Nested sign-in</h1>
        <script>document.write('<iframe id="middle" title="Middle frame" style="width:480px;height:360px" src="http://localhost:'
          + (Number(location.port) + 1) + '/xo-middle.html' + location.search + '"></iframe>');</script>
        """

    static let middleHTML = """
        <!doctype html><meta charset="utf-8"><title>Middle frame</title><p>fx-middle-frame</p>
        <script>document.write('<iframe id="inner" title="Inner sign-in frame" style="width:440px;height:300px" src="http://127.0.0.1:'
          + location.port + '/xo-login.html' + location.search + '"></iframe>');</script>
        """

    /// The sign-in form. Its document records every click, key and input event as `type id` (` untrusted` appended for an
    /// untrusted one) in `__x.events`, and posts each to its parent. A submit goes to `xo-done.html` in the frame; with `?stay`
    /// it shows `fx-frame-submitted` and keeps the form. With `?widget` the page also has a tab in a closed shadow root with
    /// no listener of its own, which WebKit's extraction gives no node id: an orphan, with a script ref only.
    static let loginHTML = """
        <!doctype html><meta charset="utf-8"><title>Frame sign-in</title>
        <style>input { width: 300px; display: block; margin: 6px 0; } #remember { width: auto; display: inline; }</style>
        <p>fx-frame-form</p>
        <form id="f"><label for="user">Username</label><input id="user" name="username" autocomplete="username">
        <label for="pass">Password</label><input id="pass" type="password" name="password" autocomplete="current-password">
        <label><input id="remember" type="checkbox"> Remember me</label>
        <button id="go" type="submit">Sign in</button></form><p id="msg" role="status"></p>
        <script>
        window.__x = { events: [], submits: 0 };
        for (const type of ['click', 'keydown', 'beforeinput', 'input', 'change']) {
          document.addEventListener(type, e => {
            const entry = type + ' ' + (e.target.id || e.target.localName) + (e.isTrusted ? '' : ' untrusted');
            __x.events.push(entry);
            if (parent !== window) parent.postMessage({ xoEvent: entry }, '*');
          }, true);
        }
        if (new URLSearchParams(location.search).has('widget')) {
          customElements.define('x-frame-widget', class extends HTMLElement {
            constructor() {
              super();
              this.attachShadow({ mode: 'closed' }).innerHTML = '<div role="tab" tabindex="0" aria-selected="false">Frame tab</div>';
            }
          });
          const widget = document.createElement('x-frame-widget');
          widget.id = 'widget';
          document.body.append(widget);
        }
        const stay = new URLSearchParams(location.search).has('stay');
        document.getElementById('f').addEventListener('submit', e => {
          e.preventDefault();
          __x.submits += 1;
          if (stay) { document.getElementById('msg').textContent = 'fx-frame-submitted'; return; }
          location.href = 'xo-done.html?u=' + encodeURIComponent(document.getElementById('user').value);
        });
        </script>
        """

    /// An iframe-based rich text editor: the top page on `127.0.0.1:<port>` holds a frame on `localhost:<port + 1>` whose
    /// body is the editing host (`contenteditable`, or with `?design` the document in `designMode`), so the frame's focus
    /// rests on its body. The frame records key and input events in `__x.events` as the sign-in form does.
    static let editorHTML = """
        <!doctype html><meta charset="utf-8"><title>Embedded editor</title>
        <h1>Embedded editor</h1>
        <script>document.write('<iframe id="editor" title="Editor frame" style="width:440px;height:200px" src="http://localhost:'
          + (Number(location.port) + 1) + '/xo-editor-frame.html' + location.search + '"></iframe>');</script>
        """

    static let editorFrameHTML = """
        <!doctype html><html><head><meta charset="utf-8"><title>Editor</title></head>
        <body style="min-height:160px;margin:8px">fx-editor-text
        <script>
        window.__x = { events: [] };
        for (const type of ['click', 'keydown', 'beforeinput', 'input']) {
          document.addEventListener(type, e => __x.events.push(type + ' ' + (e.target.id || e.target.localName) + (e.isTrusted ? '' : ' untrusted')), true);
        }
        if (new URLSearchParams(location.search).has('design')) document.designMode = 'on';
        else document.body.contentEditable = 'true';
        </script></body></html>
        """

    // MARK: Rig

    @MainActor
    struct Rig {
        let engine: WebKitEngine
        let registry: SessionRegistry
        let handler: ContractToolHandler
        let caller: CallerIdentity
        let tab: TabID
        let view: WKWebView
        let server: FixtureServer
        let other: FixtureServer
        let fixture: FixtureCredentialProvider
        /// The engine's own SPI view: it reads the registry until a test stubs it.
        let features: SPIFeatures
        let menus = MenuWatch()
        let safetyNet = NativePopupSuppression.safetyNetCancellationCount
        let popovers = NativePopupSuppression.suppressedPopoverCount
        let suppressedMenus = NativePopupSuppression.suppressedMenuCount
        let clipboard = SystemClipboardWatch()

        var loginOrigin: String { "http://localhost:\(other.port)" }
        var innerOrigin: String { "http://127.0.0.1:\(other.port)" }
        var bridge: ReaderBridge { get throws { try engine.readerBridge(for: tab) } }

        func call(_ tool: V1Tool, _ arguments: [String: MCP.Value] = [:]) async throws -> (text: String, isError: Bool) {
            let result = try await handler.handle(ToolCall(tool: tool, arguments: arguments, caller: caller))
            return (result.content.compactMap { if case .text(let text, _, _) = $0 { text } else { nil } }.joined(separator: "\n"),
                    result.isError ?? false)
        }

        func load(_ page: String) async throws {
            let (loaded, failed) = try await call(.navigate, ["url": .string(server.url(page).absoluteString)])
            #expect(!failed, "\(loaded)")
        }

        /// The snapshot read, as the read tool makes it; the bridge holds it.
        @discardableResult
        func read() async throws -> OffstageEngine.PageContent {
            try await engine.read(tab, as: .snapshot, timeout: .seconds(20))
        }

        /// The held read's line `name` with a ref.
        func line(_ name: String, sourceLocation: SourceLocation = #_sourceLocation) throws -> ReaderLine {
            let held = try #require(try bridge.held, sourceLocation: sourceLocation)
            return try #require(held.lines.first { $0.name == name && $0.ref != nil },
                                "no line \"\(name)\" with a ref in \(held.lines.compactMap { $0.ref == nil ? nil : "\($0.role) \($0.name)" })",
                                sourceLocation: sourceLocation)
        }

        func ref(_ name: String, sourceLocation: SourceLocation = #_sourceLocation) throws -> String {
            try #require(try line(name, sourceLocation: sourceLocation).ref, sourceLocation: sourceLocation)
        }

        /// The frame of the held read that holds the sign-in form (the one whose address is `xo-login.html`).
        func loginFrame(sourceLocation: SourceLocation = #_sourceLocation) throws -> ReaderReadFrame {
            let held = try #require(try bridge.held, sourceLocation: sourceLocation)
            return try #require(held.frames.first { $0.url?.path == "/xo-login.html" }, sourceLocation: sourceLocation)
        }

        /// A function body in the page's own world of `frame`.
        func page(_ body: String, in frame: WKFrameInfo?, _ arguments: [String: Any] = [:]) async throws -> Any? {
            try await view.callAsyncJavaScript(body, arguments: arguments, in: frame, contentWorld: .page)
        }

        /// What the sign-in frame's document recorded.
        func events(in frame: WKFrameInfo?) async throws -> [String] {
            try await page("return __x.events", in: frame) as? [String] ?? []
        }

        func clearEvents(in frame: WKFrameInfo?) async throws {
            _ = try await page("__x.events = []; return true", in: frame)
        }

        /// Stubs exactly `symbols` in this engine's own view, for the rest of the test.
        func stub(_ symbols: [String]) {
            RegistrySwap.stub(entries: symbols, in: features)
        }

        func stop(sourceLocation: SourceLocation = #_sourceLocation) async {
            RegistrySwap.restore(features)
            if let id = caller.claudeSessionID { await registry.end(claudeSessionID: id) }
            server.stop()
            other.stop()
            #expect(ReaderPage.noWindowVisible, "a window of the test process was visible", sourceLocation: sourceLocation)
            #expect(!NSApp.windows.contains { $0 is NSPanel }, "a panel was created", sourceLocation: sourceLocation)
            #expect(NSApp.modalWindow == nil, sourceLocation: sourceLocation)
            #expect(!NSApp.isActive, sourceLocation: sourceLocation)
            #expect(BeepAttribution.suppressedBeepCount(for: view) == 0, "the page beeped", sourceLocation: sourceLocation)
            #expect(menus.trackingStarts == 0, "a menu began to track", sourceLocation: sourceLocation)
            #expect(NativePopupSuppression.safetyNetCancellationCount == safetyNet, sourceLocation: sourceLocation)
            #expect(NativePopupSuppression.suppressedPopoverCount == popovers, "a popover had to be swallowed", sourceLocation: sourceLocation)
            #expect(NativePopupSuppression.suppressedMenuCount == suppressedMenus, "a menu had to be swallowed", sourceLocation: sourceLocation)
            clipboard.check(sourceLocation: sourceLocation)
        }
    }

    /// A rig with one agent tab on `page`, fenced to loopback, pinned to the SPI route: the tool router and the contract
    /// handler over the real engine and session registry, with the fixture provider behind the registering wrapper.
    private func rig(_ page: String) async throws -> Rig {
        let (server, other) = try await FixtureServer.startPair()
        let redaction = RedactionSet()
        let fixture = FixtureCredentialProvider()
        let provider = RegisteringCredentialProvider(fixture) { resolved, retention in
            redaction.registerResolved(resolved.revealedString(), keptFor: retention.duration)
        }
        let features = RegistrySwap.ownFeatures()
        let engine = WebKitEngine(redactingWith: redaction.redact, spiFeatures: features)
        engine.inputRouter = .spiOnly
        let registry = SessionRegistry(engine: engine)
        let handler = ContractToolHandler(runner: ToolRouter.standard(engine: engine, tabs: registry, credentials: provider),
                                          contract: ResponseContract(redaction: redaction, spillStore: MemorySpill()), gate: registry)
        let id = "frames-\(UUID().uuidString.prefix(8))"
        let attachment = registry.ledger.attach(HelperHello(
            claudeSessionID: id, claudeProjectDirectory: "/work/project", currentDirectory: "/work/project",
            parentProcessID: 4400, helperProcessID: 4401, isReconnect: false, profileFlag: nil, profileEnvironment: nil))
        let caller = CallerIdentity(claudeSessionID: id, projectDirectory: "/work/project", connectionID: attachment.connectionID)
        let opened = try await handler.handle(ToolCall(tool: .tabs, arguments: ["action": "new"], caller: caller))
        let openedText = opened.content.compactMap { if case .text(let text, _, _) = $0 { text } else { nil } }.joined()
        let tab = TabID(String(openedText.prefix { $0 != ":" }))
        let view = try engine.webView(of: tab)
        #expect(NativePopupSuppression.menuRoute != nil, "the product view has the popup suppression")
        view.configuration.userContentController.add(try await ReaderPage.fence())
        let rig = Rig(engine: engine, registry: registry, handler: handler, caller: caller, tab: tab, view: view, server: server,
                      other: other, fixture: fixture, features: features)
        try await rig.load(page)
        return rig
    }

    /// Runs a page test once the registry is checked to be the environment's, with the interaction SPI and both frame features.
    private func exclusive(_ body: () async throws -> Void) async throws {
        try await RegistrySwap.unstubbed {
            try #require(SPIRegistry.isUsable(.interactionByNode))
            try #require(SPIRegistry.isUsable(.interactionClick))
            try #require(SPIRegistry.isUsable(.interactionKeyPress))
            try #require(SPIRegistry.isUsable(.frameExtraction) && SPIRegistry.isUsable(.frameRectConversion))
            try await body()
        }
    }

    /// The symbols only `feature` needs, beyond the text extraction and the click it shares them with.
    private static func ownSymbols(of feature: SPIFeature) -> [String] {
        let shared = Set(SPIFeature.textExtraction.requiredSymbols + SPIFeature.interactionClick.requiredSymbols)
        return feature.requiredSymbols.filter { !shared.contains($0) }
    }

    // MARK: Reads

    @Test("text and snapshot reads include the cross-origin frame's content; its refs resolve into that frame, in the reply and the file",
          .runLimit(.minutes(2)))
    func reads() async throws {
        try await exclusive {
            let rig = try await rig("xo-top.html")
            let content = try await rig.read()
            let snapshot = try #require(content.snapshot)
            #expect(snapshot.omittedFrames == 0 && snapshot.degraded.isEmpty, "\(snapshot.degraded)")
            #expect(snapshot.frames.count == 2 && snapshot.frames.last?.isCrossOrigin == true, "\(snapshot.frames)")
            #expect(snapshot.frames.last?.url?.absoluteString == "\(rig.loginOrigin)/xo-login.html", "\(snapshot.frames)")
            // Each field of the frame has a WebKit node id in the frame (5_<frame>_<node>) and the frame's index.
            let loginKey = try rig.loginFrame().key
            for name in ["Username", "Password", "Sign in", "Remember me"] {
                let line = try #require(snapshot.lines.first { $0.name == name && $0.ref != nil }, "\(name)")
                #expect(line.frame == 1, "\(name) is in frame \(String(describing: line.frame))")
                #expect(line.ref?.split(separator: "_").count == 3, "\(name): \(line.ref ?? "")")
                let target = try await rig.bridge.resolve(try #require(line.ref))
                #expect(target.frame?.key == loginKey, "\(name) resolves into the sign-in frame")
            }
            let search = try #require(snapshot.lines.first { $0.name == "Search the site" })
            #expect((search.frame ?? 0) == 0, "the top page's own field is in the main frame")

            // The read tool: the frame's elements inline with [frame=1].
            let reply = try await rig.call(.read, ["mode": "snapshot"])
            #expect(!reply.isError, "\(reply.text)")
            let password = try rig.ref("Password")
            #expect(reply.text.contains("textbox \"Password\" [ref=\(password)]") && reply.text.contains("[frame=1]"), "\(reply.text)")
            #expect(reply.text.contains("0 frames the read could not reach"), "\(reply.text)")

            let text = try await rig.call(.read, ["mode": "text"])
            #expect(!text.isError && text.text.contains("--- frame \(rig.loginOrigin)/xo-login.html ---"), "\(text.text)")
            #expect(text.text.contains("fx-frame-form"))
            await rig.stop()
        }
    }

    @Test("a frame of another origin inside a cross-origin frame, three levels down, is read with refs that resolve into it",
          .runLimit(.minutes(2)))
    func nestedReads() async throws {
        try await exclusive {
            let rig = try await rig("xo-nest.html")
            let snapshot = try #require(try await rig.read().snapshot)
            #expect(snapshot.omittedFrames == 0 && snapshot.degraded.isEmpty, "\(snapshot.degraded)")
            #expect(snapshot.frames.count == 3 && snapshot.frames.dropFirst().allSatisfy(\.isCrossOrigin), "\(snapshot.frames)")
            #expect(snapshot.frames.map { $0.url?.absoluteString ?? "" } == [
                rig.server.url("xo-nest.html").absoluteString, "\(rig.loginOrigin)/xo-middle.html", "\(rig.innerOrigin)/xo-login.html",
            ])
            #expect(snapshot.frames.last?.path.count == 2, "the sign-in frame is two levels below the main frame")
            let innerKey = try rig.loginFrame().key
            for name in ["Username", "Password", "Sign in"] {
                let line = try #require(snapshot.lines.first { $0.name == name && $0.ref != nil }, "\(name)")
                #expect(line.frame == 2, "\(name)")
                #expect(try await rig.bridge.resolve(try #require(line.ref)).frame?.key == innerKey, "\(name)")
            }
            let text = try await rig.call(.read, ["mode": "text"])
            #expect(text.text.contains("fx-middle-frame") && text.text.contains("--- frame \(rig.innerOrigin)/xo-login.html ---"), "\(text.text)")
            await rig.stop()
        }
    }

    // MARK: Input

    @Test("click, fill, press (at a ref and at the focus) and wait land in the cross-origin frame, every event trusted",
          .runLimit(.minutes(2)))
    func input() async throws {
        try await exclusive {
            let rig = try await rig("xo-top.html?stay")
            try await rig.read()
            let frame = try rig.loginFrame().info

            // Click: the checkbox toggles, at a point WebKit's mapping put in the main frame.
            try await rig.clearEvents(in: frame)
            let remember = try rig.ref("Remember me")
            let target = try await rig.bridge.pointTarget(remember)
            #expect(target.guardTargets.count == 2, "the guard covers the frame and the main frame: \(target.guardTargets)")
            let clicked = try await rig.engine.perform(.click(.ref(remember)), in: rig.tab, timeout: .seconds(15))
            #expect(clicked.route == .spi)
            #expect(try await rig.events(in: frame) == ["click remember", "input remember", "change remember"])
            #expect(try await rig.page("return document.getElementById('remember').checked", in: frame) as? Bool == true)

            // Fill: paste-style by the node id, trusted input, the value read back in the frame.
            try await rig.clearEvents(in: frame)
            let filled = try await rig.engine.perform(.fill(.ref(try rig.ref("Username")), text: "frame-user", replacing: true),
                                                      in: rig.tab, timeout: .seconds(15))
            #expect(filled.route == .spi, "\(filled)")
            let fillEvents = try await rig.events(in: frame)
            #expect(fillEvents.contains("input user") && !fillEvents.contains { $0.hasSuffix("untrusted") }, "\(fillEvents)")
            #expect(try await rig.page("return document.getElementById('user').value", in: frame) as? String == "frame-user")

            // Press with no target after a click into the password field: the key goes to the focused field in the frame,
            // not to the main frame's document.
            let password = try rig.ref("Password")
            _ = try await rig.engine.perform(.click(.ref(password)), in: rig.tab, timeout: .seconds(15))
            try await rig.clearEvents(in: frame)
            let pressed = try await rig.engine.perform(.press(keys: "x", target: nil), in: rig.tab, timeout: .seconds(15))
            #expect(pressed.route == .spi)
            #expect(try await rig.events(in: frame) == ["keydown pass", "beforeinput pass", "input pass"])
            #expect(try await rig.page("return document.getElementById('pass').value.length", in: frame) as? Int == 1)
            let mainFocus = try await rig.page("return document.activeElement && document.activeElement.id", in: nil) as? String
            #expect(mainFocus == "login", "the main frame's focus is the frame element")

            // The press tool takes the same way, and its reply names the field the key went to, not the frame element.
            let tool = try await rig.call(.press, ["key": "y"])
            #expect(!tool.isError, "\(tool.text)")
            #expect(tool.text.contains("focus: textbox \"Password\" (input), inside a frame"), "\(tool.text)")
            #expect(try await rig.page("return document.getElementById('pass').value.length", in: frame) as? Int == 2)

            // Enter at the password field's ref submits the frame's form (its implicit submission), trusted.
            try await rig.clearEvents(in: frame)
            _ = try await rig.engine.perform(.press(keys: "Enter", target: .ref(password)), in: rig.tab, timeout: .seconds(15))
            let enterEvents = try await rig.events(in: frame)
            #expect(enterEvents == ["keydown pass", "change pass", "click go"], "\(enterEvents)")
            #expect(try await rig.page("return __x.submits", in: frame) as? Int == 1)

            // Wait: text that appears in the frame is seen.
            let waited = try await rig.call(.wait, ["text": "fx-frame-submitted", "timeoutMs": 5000])
            #expect(!waited.isError, "\(waited.text)")
            await rig.stop()
        }
    }

    @Test("three levels down: a click and a fill land in the inner frame, trusted, and the press at the focus reaches it",
          .runLimit(.minutes(2)))
    func nestedInput() async throws {
        try await exclusive {
            let rig = try await rig("xo-nest.html?stay")
            try await rig.read()
            let frame = try rig.loginFrame().info
            let remember = try rig.ref("Remember me")
            #expect(try await rig.bridge.pointTarget(remember).guardTargets.count == 3, "a guard in each of the three frames")
            _ = try await rig.engine.perform(.click(.ref(remember)), in: rig.tab, timeout: .seconds(15))
            _ = try await rig.engine.perform(.fill(.ref(try rig.ref("Username")), text: "inner", replacing: true),
                                             in: rig.tab, timeout: .seconds(15))
            _ = try await rig.engine.perform(.click(.ref(try rig.ref("Password"))), in: rig.tab, timeout: .seconds(15))
            _ = try await rig.engine.perform(.press(keys: "z", target: nil), in: rig.tab, timeout: .seconds(15))
            let events = try await rig.events(in: frame)
            #expect(events.contains("click remember") && events.contains("input user") && events.contains("keydown pass"), "\(events)")
            #expect(!events.contains { $0.hasSuffix("untrusted") }, "\(events)")
            #expect(try await rig.page("return [document.getElementById('user').value, document.getElementById('pass').value]", in: frame)
                    as? [String] == ["inner", "z"])
            await rig.stop()
        }
    }

    @Test("a press at the focus follows it to a field the held read has not seen (a new read names it), and never sends a key to the main frame for a focus on the frame's page",
          .runLimit(.minutes(2)))
    func pressAtFocusEdges() async throws {
        try await exclusive {
            let rig = try await rig("xo-top.html?stay")
            try await rig.read()
            let frame = try rig.loginFrame().info
            // The page adds a field after the read and focuses it itself.
            _ = try await rig.page("""
                const extra = document.createElement('input'); extra.id = 'extra'; extra.setAttribute('aria-label', 'Extra');
                document.getElementById('f').append(extra); extra.focus(); return true
                """, in: frame)
            _ = try await rig.engine.perform(.click(.ref(try rig.ref("Username"))), in: rig.tab, timeout: .seconds(15))
            _ = try await rig.page("document.getElementById('extra').focus(); return true", in: frame)
            #expect(try rig.bridge.held?.lines.contains { $0.name == "Extra" } == false, "the held read predates the field")
            try await rig.clearEvents(in: frame)
            _ = try await rig.engine.perform(.press(keys: "q", target: nil), in: rig.tab, timeout: .seconds(15))
            #expect(try await rig.events(in: frame) == ["keydown extra", "beforeinput extra", "input extra"])
            #expect(try rig.bridge.held?.lines.contains { $0.name == "Extra" } == true, "the new read became the held read")

            // A click on the frame's text focuses the frame's page, not an element: the press is refused before anything is sent.
            let offset = try #require(await rig.bridge.liveOffset(of: frame))
            let box = try #require(try await rig.page("const r = document.querySelector('p').getBoundingClientRect(); return [r.left, r.top, r.height]",
                                                      in: frame) as? [Double])
            _ = try await rig.engine.perform(.click(.point(x: offset.x + box[0] + 4, y: offset.y + box[1] + box[2] / 2)), in: rig.tab,
                                             timeout: .seconds(15))
            #expect(try await rig.page("return document.activeElement === document.body", in: frame) as? Bool == true)
            try await rig.clearEvents(in: frame)
            do {
                _ = try await rig.engine.perform(.press(keys: "w", target: nil), in: rig.tab, timeout: .seconds(15))
                Issue.record("the press went through")
            } catch let error as EngineError {
                guard case .capabilityUnavailable(let detail, _) = error else { Issue.record("\(error)"); return await rig.stop() }
                #expect(detail.hasPrefix(ReaderBridge.subframeFocusUnreachable) && detail.contains("rests on the frame's page"), "\(detail)")
            }
            #expect(try await rig.events(in: frame) == [], "nothing reached the frame")
            await rig.stop()
        }
    }

    @Test("a press at an orphan's ref in the frame clicks it first; when the key cannot follow the focus there, the error says the click went through and the key was not sent",
          .runLimit(.minutes(2)))
    func pressAtFrameOrphan() async throws {
        try await exclusive {
            let rig = try await rig("xo-top.html?stay&widget")
            try await rig.read()
            let frame = try rig.loginFrame().info
            let tab = try rig.line("Frame tab")
            try #require(tab.uid == nil && tab.isOrphan, "the closed root's tab has a script ref only: uid \(tab.uid ?? "-")")
            let ref = try #require(tab.ref)
            try await rig.clearEvents(in: frame)
            do {
                _ = try await rig.engine.perform(.press(keys: "Enter", target: .ref(ref)), in: rig.tab, timeout: .seconds(15))
                Issue.record("the press went through")
            } catch let error as EngineError {
                guard case .capabilityUnavailable(let detail, _) = error else { Issue.record("\(error)"); return await rig.stop() }
                #expect(detail.hasPrefix("\(ReaderBridge.clickedButNotPressed(ref)): \(ReaderBridge.subframeFocusUnreachable)"), "\(detail)")
                #expect(!detail.contains("nothing was sent"), "the click was sent: \(detail)")
            }
            // The click reached the tab (its host, seen from the document); no key did.
            #expect(try await rig.events(in: frame) == ["click widget"])
            await rig.stop()
        }
    }

    @Test("a press at the focus reaches a frame whose body is the editing host (contenteditable, or designMode), as iframe-based rich text editors have",
          .runLimit(.minutes(2)))
    func pressIntoFrameEditor() async throws {
        try await exclusive {
            let rig = try await rig("xo-editor.html")
            for variant in ["contenteditable", "designMode"] {
                if variant == "designMode" { try await rig.load("xo-editor.html?design") }
                try await rig.read()
                let held = try #require(try rig.bridge.held)
                let frame = try #require(held.frames.first { $0.url?.path == "/xo-editor-frame.html" }, "\(variant)").info
                // A click into the editor's text, at its place in the page.
                let offset = try #require(await rig.bridge.liveOffset(of: frame))
                _ = try await rig.engine.perform(.click(.point(x: offset.x + 60, y: offset.y + 16)), in: rig.tab, timeout: .seconds(15))
                #expect(try await rig.page("return document.activeElement === document.body", in: frame) as? Bool == true, "\(variant)")
                try await rig.clearEvents(in: frame)
                let pressed = try await rig.engine.perform(.press(keys: "q", target: nil), in: rig.tab, timeout: .seconds(15))
                #expect(pressed.route == .spi, "\(variant)")
                let events = try await rig.events(in: frame)
                #expect(events == ["keydown body", "beforeinput body", "input body"], "\(variant): \(events)")
                let text = try await rig.page("return document.body.textContent", in: frame) as? String ?? ""
                #expect(text.contains("q"), "\(variant): \(text)")
            }
            await rig.stop()
        }
    }

    @Test("without the menu gate, a key press at a field's ref in the cross-origin frame is judged in that frame: Enter goes in and submits the form",
          .runLimit(.minutes(2)))
    func pressAtRefWithoutMenuGate() async throws {
        try await exclusive {
            let rig = try await rig("xo-top.html?stay")
            try await rig.read()
            let frame = try rig.loginFrame().info
            RegistrySwap.stub(disabling: .popupMenuGate, in: rig.features)
            #expect(NativePopupSuppression.menuRefusalDetail(for: rig.view) != nil, "the menu gate is missing for this tab")
            try await rig.clearEvents(in: frame)
            let pressed = try await rig.engine.perform(.press(keys: "Enter", target: .ref(try rig.ref("Password"))), in: rig.tab,
                                                       timeout: .seconds(15))
            #expect(pressed.route == .spi)
            let events = try await rig.events(in: frame)
            #expect(events.first == "keydown pass" && !events.contains { $0.hasSuffix("untrusted") }, "\(events)")
            #expect(try await rig.page("return __x.submits", in: frame) as? Int == 1)
            await rig.stop()
        }
    }

    // MARK: sign_in

    @Test("sign_in finds the form in the cross-origin frame, fills it from the login for the frame's origin and submits it there",
          .runLimit(.minutes(2)))
    func signInFrame() async throws {
        try await exclusive {
            let rig = try await rig("xo-top.html")
            guard case .found(let form) = try await rig.engine.signInForm(SignInFormRequest(), in: rig.tab, timeout: .seconds(20)) else {
                Issue.record("no form found")
                return await rig.stop()
            }
            #expect(form.origin == CredentialOrigin(url: URL(string: rig.loginOrigin)!) && !form.isMainFrame, "\(form)")
            let frame = try rig.loginFrame().info
            let password = try await rig.fixture.resolve(SecretRequest(item: CredentialItemID(rawValue: "fixture/totp"), field: .password,
                                                                       origin: CredentialOrigin(url: URL(string: rig.loginOrigin)!)!))
                .revealedString()
            let reply = try await rig.call(.signIn)
            #expect(!reply.isError, "\(reply.text.contains(password) ? "(holds the password)" : reply.text)")
            #expect(reply.text.contains("no field holds the filled values any more (its sign-in frame moved on or loaded another page)"),
                    "\(reply.text)")
            #expect(reply.text.contains("login: item \"fixture/totp\""), "\(reply.text)")
            #expect(reply.text.contains("frame origin: \(rig.loginOrigin)"), "\(reply.text)")
            #expect(reply.text.contains("pressed Enter in the password field"), "\(reply.text)")
            #expect(!reply.text.contains(password), "the password is in the reply")
            // The frame went to its signed-in page; the top page stayed.
            let url = try await rig.page("return location.href", in: frame) as? String ?? ""
            #expect(url.hasPrefix("\(rig.loginOrigin)/xo-done.html"), "\(url)")
            #expect(rig.view.url == rig.server.url("xo-top.html"))
            #expect(try await rig.engine.fillLock(blocking: rig.tab) == nil, "the lock lifted once the frame left its form")
            let text = try await rig.call(.read, ["mode": "text"])
            #expect(text.text.contains("fx-frame-signed-in"), "\(text.text)")
            // evaluate runs once the secret left with the frame's form (the filled-field check reaches the frame), and the
            // events the frame sent up to the top page were every one trusted.
            let evaluated = try await rig.call(.evaluate, ["script": "return __x.events", "world": "page"])
            #expect(!evaluated.isError, "\(evaluated.text)")
            for entry in ["input user", "input pass", "keydown pass"] {
                #expect(evaluated.text.contains("\"\(entry)\""), "\(entry): \(evaluated.text)")
            }
            #expect(!evaluated.text.contains(" untrusted\""), "\(evaluated.text)")
            #expect(!evaluated.text.contains(password), "the password is in the reply")
            await rig.stop()
        }
    }

    @Test("a login for the top page's origin is refused in the cross-origin frame: origin_mismatch naming the frame, nothing typed",
          .runLimit(.minutes(2)))
    func signInMismatchedFrame() async throws {
        try await exclusive {
            let rig = try await rig("xo-top.html")
            try await rig.read()
            let frame = try rig.loginFrame().info
            // login-a is for http://127.0.0.1:*, the top page's site; the frame is localhost's.
            let reply = try await rig.call(.signIn, ["item": "fixture/login-a"])
            #expect(reply.isError, "\(reply.text)")
            #expect(reply.text.contains("origin_mismatch: the login \"fixture/login-a\" is not for this frame's origin; nothing was filled."),
                    "\(reply.text)")
            #expect(reply.text.contains("frame_origin: \(rig.loginOrigin)"), "\(reply.text)")
            #expect(reply.text.contains("item_domains: 127.0.0.1:*"), "\(reply.text)")
            #expect(try await rig.events(in: frame) == [], "the frame got events")
            #expect(try await rig.page("return [document.getElementById('user').value.length, document.getElementById('pass').value.length, __x.submits]",
                                       in: frame) as? [Int] == [0, 0, 0])
            #expect(try await rig.engine.fillLock(blocking: rig.tab) == nil)
            await rig.stop()
        }
    }

    @Test("three levels down, the inner frame's own origin decides: its login fills and submits, the middle frame's is refused",
          .runLimit(.minutes(2)))
    func signInNested() async throws {
        try await exclusive {
            let rig = try await rig("xo-nest.html")
            try await rig.read()
            let frame = try rig.loginFrame().info
            // The middle frame is localhost's, whose login is totp: not for the inner frame (127.0.0.1:<port + 1>).
            let refused = try await rig.call(.signIn, ["item": "fixture/totp"])
            #expect(refused.isError && refused.text.contains("frame_origin: \(rig.innerOrigin)"), "\(refused.text)")
            #expect(try await rig.events(in: frame) == [])
            // Two logins match 127.0.0.1: listed, nothing typed; then the first by id.
            let listed = try await rig.call(.signIn)
            #expect(!listed.isError && listed.text.contains("choose a login: 2 saved logins match \(rig.innerOrigin)"), "\(listed.text)")
            #expect(try await rig.events(in: frame) == [])
            let signed = try await rig.call(.signIn, ["item": "fixture/login-a"])
            #expect(!signed.isError && signed.text.contains("frame origin: \(rig.innerOrigin)"), "\(signed.text)")
            let url = try await rig.page("return location.href", in: frame) as? String ?? ""
            #expect(url.hasPrefix("\(rig.innerOrigin)/xo-done.html"), "\(url)")
            await rig.stop()
        }
    }

    @Test("a secret fill bound to the frame: an item for another origin is refused with nothing typed, the frame's own goes in",
          .runLimit(.minutes(2)))
    func secretFillBinding() async throws {
        try await exclusive {
            let rig = try await rig("xo-nest.html?stay")
            try await rig.read()
            let frame = try rig.loginFrame().info
            let pass = try rig.ref("Password")
            do {
                _ = try await rig.engine.fillSecret(SecretFillRequest(target: .ref(pass), item: CredentialItemID(rawValue: "fixture/totp"),
                                                                      field: .password), from: rig.fixture, in: rig.tab, timeout: .seconds(30))
                Issue.record("the fill of another origin's item went through")
            } catch let error as EngineError {
                #expect(error == .actionFailed(SecretActionFailure.originMismatch.message), "\(error)")
            }
            #expect(try await rig.events(in: frame) == [])
            let outcome = try await rig.engine.fillSecret(SecretFillRequest(target: .ref(pass), item: CredentialItemID(rawValue: "fixture/login-b"),
                                                                            field: .password), from: rig.fixture, in: rig.tab, timeout: .seconds(30))
            #expect(outcome.summary == ActionOutcome.filledSummary, "\(outcome.summary ?? "")")
            let events = try await rig.events(in: frame)
            #expect(events.contains("input pass") && !events.contains { $0.hasSuffix("untrusted") }, "\(events)")
            // Clear the field so the test leaves no held secret.
            _ = try await rig.engine.perform(.fill(.ref(pass), text: "", replacing: true), in: rig.tab, timeout: .seconds(15))
            await rig.stop()
        }
    }

    // MARK: Missing features

    @Test("without WebKit's frame mapping a click in the frame is 'cross-origin frame not reachable' with nothing sent; input by node still works",
          .runLimit(.minutes(2)))
    func withoutFrameMapping() async throws {
        try await exclusive {
            let rig = try await rig("xo-top.html?stay")
            try await rig.read()
            let frame = try rig.loginFrame().info
            // The checkbox's place in the page, while the mapping is there, for the script route's click at a point.
            let offset = try #require(await rig.bridge.liveOffset(of: frame))
            let box = try #require(try await rig.page(
                "const r = document.getElementById('remember').getBoundingClientRect(); return [r.left + r.width / 2, r.top + r.height / 2]",
                in: frame) as? [Double])
            rig.stub(Self.ownSymbols(of: .frameRectConversion))
            #expect(!rig.features.isUsable(.frameRectConversion) && rig.features.isUsable(.frameExtraction))
            try await rig.clearEvents(in: frame)
            let remember = try rig.ref("Remember me")
            for action in [PageAction.click(.ref(remember)), .hover(.ref(remember))] {
                do {
                    _ = try await rig.engine.perform(action, in: rig.tab, timeout: .seconds(15))
                    Issue.record("\(action) went through")
                } catch let error as EngineError {
                    guard case .capabilityUnavailable(let detail, gap: .system) = error else { Issue.record("\(action): \(error)"); continue }
                    #expect(detail.hasPrefix("cross-origin frame not reachable: ref \(remember) is inside a cross-origin frame"), "\(detail)")
                    #expect(detail.contains(SPIFeature.frameRectConversion.rawValue) && detail.contains("nothing was sent"), "\(detail)")
                }
            }
            // The script route's click at a point inside the frame says the same, before anything is sent.
            let session = try rig.engine.lookup(rig.tab).session.id
            _ = try await rig.engine.pinInputRoute(.script, treatingAsMissing: [], for: session)
            let point = (x: offset.x + box[0], y: offset.y + box[1])
            do {
                _ = try await rig.engine.perform(.click(.point(x: point.x, y: point.y)), in: rig.tab, timeout: .seconds(15))
                Issue.record("the script route's click at a point in the frame went through")
            } catch let error as EngineError {
                guard case .capabilityUnavailable(let detail, gap: .system) = error else { Issue.record("script route: \(error)"); return await rig.stop() }
                let label = ReaderBridge.pointLabel(point.x, point.y)
                #expect(detail.hasPrefix("cross-origin frame not reachable: \(label) is inside a cross-origin frame"), "\(detail)")
                #expect(detail.contains("nothing was sent"), "\(detail)")
            }
            _ = try await rig.engine.pinInputRoute(.spi, treatingAsMissing: [], for: session)
            #expect(try await rig.events(in: frame) == [], "nothing reached the frame")
            let clickTool = try await rig.call(.click, ["ref": .string(remember)])
            #expect(clickTool.isError && clickTool.text.contains("cross-origin frame not reachable"), "\(clickTool.text)")
            // The screenshot of an element in the frame needs the same mapping.
            let shot = try await rig.call(.screenshot, ["target": "element", "ref": .string(remember)])
            #expect(shot.isError && shot.text.contains("cross-origin frame not reachable"), "\(shot.text)")
            // A fill goes by the node id, which needs no place.
            _ = try await rig.engine.perform(.fill(.ref(try rig.ref("Username")), text: "by-node", replacing: true), in: rig.tab,
                                             timeout: .seconds(15))
            #expect(try await rig.page("return document.getElementById('user').value", in: frame) as? String == "by-node")
            await rig.stop()
        }
    }

    @Test("without additional frames in the extraction, the snapshot says 'cross-origin frame not reachable' and so does sign_in",
          .runLimit(.minutes(2)))
    func withoutAdditionalFrames() async throws {
        try await exclusive {
            let rig = try await rig("xo-top.html")
            rig.stub(Self.ownSymbols(of: .frameExtraction))
            #expect(!rig.features.isUsable(.frameExtraction) && rig.features.isUsable(.textExtraction))
            let snapshot = try #require(try await rig.read().snapshot)
            #expect(snapshot.degraded == ["cross-origin frame not reachable: 1 cross-origin frame left out, because frames.additional-frames is unavailable"],
                    "\(snapshot.degraded)")
            #expect(snapshot.omittedFrames == 1)
            #expect(!snapshot.lines.contains { $0.name == "Password" }, "the frame's fields are not in the read")
            let reply = try await rig.call(.read, ["mode": "snapshot"])
            #expect(reply.text.contains("incomplete read: cross-origin frame not reachable"), "\(reply.text)")
            // The text read reaches the frame by script all the same.
            let text = try await rig.call(.read, ["mode": "text"])
            #expect(text.text.contains("fx-frame-form"), "\(text.text)")
            await #expect(throws: EngineError.self) { _ = try await rig.engine.signInForm(SignInFormRequest(), in: rig.tab, timeout: .seconds(20)) }
            let signIn = try await rig.call(.signIn)
            #expect(signIn.isError && signIn.text.contains("capability unavailable: cross-origin frame not reachable: 1 cross-origin frame left out"),
                    "\(signIn.text)")
            #expect(signIn.text.contains("so a sign-in form inside one cannot be found; nothing was filled"), "\(signIn.text)")
            await rig.stop()
        }
    }
}
