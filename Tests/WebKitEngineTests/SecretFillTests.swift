import AppKit
import Credentials
import FixtureCredentials
import Foundation
import OffstageEngine
import SPIGuard
import Synchronization
import Testing
import WebKit
@_spi(Check) @testable import WebKitEngine

/// The provider-resolved secret fill and what a filled secret leaves behind (ofs-57v.5): `WebKitEngine.fillSecret` binds the
/// provider's answer to the target frame's security origin and fills only while that frame still holds the document it was
/// resolved for; the field is registered and marked autofilled and obscured; reads leave its value out and evaluate is
/// refused while it holds one; no script source the engine sends ever holds the value.
///
/// Hidden product tabs on two loopback servers: the page `secret-fill.html` on `127.0.0.1:<port>` with a cross-origin frame
/// on `localhost:<port + 1>` (inline pages, `FixtureServer.inlinePages`). Values come from the fixture provider
/// (`FixtureCredentialProvider`, harness/fixtures/creds.json: test data, loopback only), directly or behind a stand-in that
/// lets the page move on while it answers; nothing contacts a password manager. No value is ever printed: the tests compare
/// in the page with the value as a call argument, and check lengths. No test clicks a `<select>`, date or color control.
///
/// Every page test ends with the invisibility and silence checks of `TextEntryTests`: no window or panel, the app never
/// active, no beep, no menu or popover, the system clipboard unchanged.
@MainActor
@Suite("Secret fill", .serialized, .registryIsolated, .timeLimit(.hangBackstop))
struct SecretFillTests {
    init() { _ = NSApplication.shared }

    // MARK: Rig

    static let page = "secret-fill.html"
    static let childPage = "secret-fill-child.html"

    /// The page's sign-in form (it fails every submit without clearing a field), a paste-blocking password field, one that
    /// keeps 4 characters, editable content, and the cross-origin frame. The page counts trusted input events per field.
    static func pageHTML(child: String) -> String {
        """
        <!doctype html><meta charset="utf-8"><title>Secret fill</title>
        <style>input { width: 300px; } #note { width: 300px; min-height: 24px; border: 1px solid #888; }</style>
        <form id="login">
        <input id="user" name="username" autocomplete="username" aria-label="Username">
        <input id="pass" type="password" name="password" autocomplete="current-password" aria-label="Password">
        <button id="submit" type="submit">Sign in</button>
        </form>
        <p id="msg" role="status"></p>
        <section><input id="nopaste" type="password" aria-label="No paste password"><input id="short" type="password" aria-label="Short password"></section>
        <div id="note" contenteditable="true" role="textbox" aria-label="Secret note"></div>
        <iframe id="child" style="width:360px;height:80px" src="\(child)"></iframe>
        <script>
        window.__sf = { submits: 0, inputs: {}, pasteBlocked: 0 };
        for (const id of ['user', 'pass', 'nopaste', 'short', 'note']) {
          __sf.inputs[id] = 0;
          document.getElementById(id).addEventListener('input', event => { if (event.isTrusted) __sf.inputs[id] += 1; });
        }
        document.getElementById('login').addEventListener('submit', event => {
          event.preventDefault();
          __sf.submits += 1;
          document.getElementById('msg').textContent = 'Wrong password, try again';
        });
        const nopaste = document.getElementById('nopaste');
        nopaste.addEventListener('paste', event => { event.preventDefault(); __sf.pasteBlocked += 1; });
        nopaste.addEventListener('beforeinput', event => {
          if (event.inputType === 'insertFromPaste' || event.inputType === 'insertFromPasteAsQuotation') { event.preventDefault(); __sf.pasteBlocked += 1; }
        });
        const short = document.getElementById('short');
        short.addEventListener('input', () => { if (short.value.length > 4) short.value = short.value.slice(0, 4); });
        </script>
        """
    }

    static let childHTML = """
        <!doctype html><meta charset="utf-8"><title>Secret fill child</title>
        <input id="cpass" type="password" aria-label="Child password" style="width:300px">
        <script>
        window.__child = { inputs: 0 };
        document.getElementById('cpass').addEventListener('input', event => { if (event.isTrusted) __child.inputs += 1; });
        </script>
        """

    @MainActor
    struct Rig {
        let engine: WebKitEngine
        let session: SessionID
        let tab: TabID
        let view: WKWebView
        let bridge: ReaderBridge
        let server: FixtureServer
        let other: FixtureServer
        let provider = FixtureCredentialProvider()
        let menus = MenuWatch()
        let safetyNet = NativePopupSuppression.safetyNetCancellationCount
        let popovers = NativePopupSuppression.suppressedPopoverCount
        let suppressedMenus = NativePopupSuppression.suppressedMenuCount
        let clipboard = TextEntryTests.SystemClipboardWatch()

        /// The page on `127.0.0.1` (the fixture's `login-a` and `login-b` items), and the same page on `localhost` (`totp`).
        var mainURL: URL { server.url(SecretFillTests.page) }
        var localhostURL: URL { URL(string: "http://localhost:\(other.port)/\(SecretFillTests.page)")! }
        var mainOrigin: CredentialOrigin { CredentialOrigin(url: mainURL)! }
        var localhostOrigin: CredentialOrigin { CredentialOrigin(url: localhostURL)! }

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

        /// The frame of the held read that holds the line `name` (nil: the main frame).
        func frame(of name: String) throws -> WKFrameInfo? {
            let held = try #require(bridge.held)
            let line = try #require(held.lines.first { $0.name == name })
            return held.frame(key: line.frameKey)?.info
        }

        /// `fillSecret` at the line `name`, from the fixture provider (or `provider`).
        @discardableResult
        func fill(_ name: String, item: String, field: SecretField, entry: TextEntryMode = .automatic,
                  provider: (any CredentialProvider)? = nil) async throws -> ActionOutcome {
            try await engine.fillSecret(SecretFillRequest(target: .ref(try ref(name)), item: CredentialItemID(rawValue: item), field: field, entry: entry),
                                        from: provider ?? self.provider, in: tab, timeout: .seconds(30))
        }

        /// The fill's error; nil (and an issue) when it went through.
        func failure(_ name: String, item: String, field: SecretField, entry: TextEntryMode = .automatic,
                     provider: (any CredentialProvider)? = nil, sourceLocation: SourceLocation = #_sourceLocation) async -> EngineError? {
            do {
                let outcome = try await fill(name, item: item, field: field, entry: entry, provider: provider)
                Issue.record("the fill went through: \(outcome.summary ?? "")", sourceLocation: sourceLocation)
                return nil
            } catch let error as EngineError {
                return error
            } catch {
                Issue.record("\(error)", sourceLocation: sourceLocation)
                return nil
            }
        }

        /// The fixture's value for an item's field, for comparisons in the page only.
        func secret(_ item: String, _ field: SecretField, at origin: CredentialOrigin) async throws -> SecretValue {
            try await provider.resolve(SecretRequest(item: CredentialItemID(rawValue: item), field: field, origin: origin))
        }

        func page(_ body: String, _ arguments: [String: Any] = [:], frame: WKFrameInfo? = nil) async throws -> Any? {
            try await view.callAsyncJavaScript(body, arguments: arguments, in: frame, contentWorld: .page)
        }

        func agent(_ body: String, _ arguments: [String: Any] = [:], frame: WKFrameInfo? = nil) async throws -> Any? {
            try await view.callAsyncJavaScript(body, arguments: arguments, in: frame, contentWorld: WebViewFactory.agentWorld)
        }

        /// Whether the field `id` holds `value`, compared in the page with the value as an argument.
        func holds(_ id: String, _ value: SecretValue, frame: WKFrameInfo? = nil) async throws -> Bool {
            try await page("return document.getElementById(id).value === expected", ["id": id, "expected": value.revealedString()],
                           frame: frame) as? Bool == true
        }

        func valueLength(_ id: String, frame: WKFrameInfo? = nil) async throws -> Int {
            try await page("return document.getElementById(id).value.length", ["id": id], frame: frame) as? Int ?? -1
        }

        func inputs(_ id: String) async throws -> Int {
            try await page("return __sf.inputs[id]", ["id": id]) as? Int ?? -1
        }

        func load(_ url: URL) async throws {
            _ = try await engine.navigate(tab, to: .url(url), timeout: .seconds(30))
            try await read()
        }

        func stop(sourceLocation: SourceLocation = #_sourceLocation) async {
            for summary in (try? await engine.tabs(in: session)) ?? [] { try? await engine.closeTab(summary.tab) }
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
            #expect(clipboard.unchanged, "the system clipboard changed during the test", sourceLocation: sourceLocation)
        }
    }

    private func rig(_ router: InputRouter = .standard) async throws -> Rig {
        AppKitPatches.suppressAlertBeeps()
        let (server, other) = try await FixtureServer.startPair()
        let child = "http://localhost:\(other.port)/\(Self.childPage)"
        FixtureServer.inlinePages.withLock {
            $0[Self.page] = Self.pageHTML(child: child)
            $0[Self.childPage] = Self.childHTML
        }
        let engine = WebKitEngine()
        engine.inputRouter = router
        let session = try await engine.createSession(SessionOptions(storage: .ephemeral))
        let tab = try await engine.openTab(in: session)
        let view = try engine.webView(of: tab)
        #expect(NativePopupSuppression.menuRoute != nil, "the product view has the popup suppression")
        view.configuration.userContentController.add(try await ReaderPage.fence())
        let rig = Rig(engine: engine, session: session, tab: tab, view: view, bridge: try engine.readerBridge(for: tab), server: server, other: other)
        try await rig.load(rig.mainURL)
        return rig
    }

    /// Runs a page test once the registry is checked to be the environment's, with the interaction SPI (key presses too).
    private func exclusive(_ body: () async throws -> Void) async throws {
        try await RegistrySwap.unstubbed {
            try #require(SPIRegistry.isUsable(.interactionByNode))
            try #require(SPIRegistry.isUsable(.interactionKeyPress))
            try await body()
        }
    }

    static let originMismatch = EngineError.actionFailed("fill failed: item not for this frame's origin")
    static let frameChanged = EngineError.actionFailed("fill failed: the frame changed before the fill")

    // MARK: Origin

    @Test("a fill from an item for the frame's origin goes in on the SPI route, verified, and the field is marked autofilled and obscured",
          .runLimit(.minutes(2)))
    func matchingOrigin() async throws {
        try await exclusive {
            let rig = try await rig()
            let user = try await rig.fill("Username", item: "fixture/login-a", field: .username)
            let pass = try await rig.fill("Password", item: "fixture/login-a", field: .password)
            for outcome in [user, pass] {
                #expect(outcome.summary == ActionOutcome.filledSummary && outcome.route == .spi && outcome.failedRoutes.isEmpty, "\(outcome.summary ?? "")")
                #expect(outcome.textEntry == TextEntryReport(entry: .pasteStyle, verified: true, fieldKind: .input))
            }
            let username = try await rig.secret("fixture/login-a", .username, at: rig.mainOrigin)
            let password = try await rig.secret("fixture/login-a", .password, at: rig.mainOrigin)
            #expect(try await rig.holds("user", username), "the page holds the username")
            #expect(try await rig.holds("pass", password), "the page holds the password")
            for value in [username, password] {
                #expect(!String(describing: user).contains(value.revealedString()) && !String(describing: pass).contains(value.revealedString()))
            }
            // WebKit's own marking (public on macOS 27 through the agent world's autofill switch) and Offstage's registry.
            let marks = try await rig.agent("""
                const user = document.getElementById('user'), pass = document.getElementById('pass');
                return [user.autofilled, user.autofilledAndObscured, pass.autofilled, pass.autofilledAndObscured,
                        offstageSecretFields.holds(user), offstageSecretFields.holds(pass)];
                """) as? [Bool]
            #expect(marks == [true, true, true, true, true, true], "\(String(describing: marks))")
            // Obscured: the username field draws its value as discs, as the password field does; the page sees the field as autofilled.
            let shown = try await rig.page("""
                const user = document.getElementById('user');
                return [getComputedStyle(user).webkitTextSecurity, user.matches(':autofill')];
                """) as? [Any]
            #expect(shown?.first as? String == "disc" && shown?.last as? Bool == true, "\(String(describing: shown))")
            #expect(try await rig.inputs("user") >= 1, "trusted input reached the username field")
            #expect(try await rig.inputs("pass") >= 1, "trusted input reached the password field")
            await rig.stop()
        }
    }

    @Test("an item for another origin is refused before anything is typed, the frame's own origin counting, not the top page's",
          .runLimit(.minutes(3)))
    func mismatchedOrigin() async throws {
        try await exclusive {
            let rig = try await rig()
            // The top page on 127.0.0.1: the localhost item is refused.
            #expect(await rig.failure("Password", item: "fixture/totp", field: .password) == Self.originMismatch)
            #expect(try await rig.valueLength("pass") == 0, "the field is empty")
            #expect(try await rig.inputs("pass") == 0, "nothing reached the field")

            // The frame on localhost:<port + 1> inside that page: the 127.0.0.1 item, which the top page would take, is refused there.
            let child = try rig.frame(of: "Child password")
            #expect(child != nil, "the field is in the cross-origin frame")
            #expect(await rig.failure("Child password", item: "fixture/login-a", field: .password) == Self.originMismatch)
            #expect(try await rig.valueLength("cpass", frame: child) == 0)
            #expect(try await rig.page("return __child.inputs", frame: child) as? Int == 0, "nothing reached the frame's field")
            // And the localhost item goes in there: the binding is the frame's own origin.
            let filled = try await rig.fill("Child password", item: "fixture/totp", field: .password)
            #expect(filled.summary == ActionOutcome.filledSummary, "\(filled.summary ?? "")")
            let password = try await rig.secret("fixture/totp", .password, at: CredentialOrigin(scheme: "http", host: "localhost", port: Int(rig.other.port))!)
            #expect(try await rig.holds("cpass", password, frame: child))
            #expect(try await rig.agent("return offstageSecretFields.holds(document.getElementById('cpass'))", frame: child) as? Bool == true)

            // The page itself on localhost: the 127.0.0.1 item is refused, the localhost one taken.
            try await rig.load(rig.localhostURL)
            #expect(await rig.failure("Password", item: "fixture/login-a", field: .password) == Self.originMismatch)
            #expect(try await rig.valueLength("pass") == 0)
            #expect(try await rig.inputs("pass") == 0)
            #expect(try await rig.fill("Password", item: "fixture/totp", field: .password).summary == ActionOutcome.filledSummary)
            // An item whose autofill setting is never is refused as not for the origin, and one the fixture does not have as not found.
            #expect(await rig.failure("Username", item: "fixture/never", field: .username) == Self.originMismatch)
            #expect(await rig.failure("Username", item: "fixture/nothing", field: .username) == .actionFailed("fill failed: item not found"))
            #expect(try await rig.valueLength("user") == 0)
            #expect(try await rig.inputs("user") == 0)
            await rig.stop()
        }
    }

    // MARK: The page moving on

    /// A provider that answers as the fixture provider does, after `beforeAnswer` has run (the page moving on while a real
    /// provider waits for an approval), and records the origins it was asked about.
    final class StandInProvider: CredentialProvider {
        let name = "stand-in"
        let base = FixtureCredentialProvider()
        let beforeAnswer: @MainActor @Sendable () async -> Void
        let asked = Mutex<[CredentialOrigin]>([])

        init(beforeAnswer: @escaping @MainActor @Sendable () async -> Void) {
            self.beforeAnswer = beforeAnswer
        }

        func state() -> CredentialProviderState { base.state() }

        func candidates(for origin: CredentialOrigin) async throws(CredentialError) -> [CredentialCandidate] {
            try await base.candidates(for: origin)
        }

        func resolve(_ request: SecretRequest) async throws(CredentialError) -> SecretValue {
            asked.withLock { $0.append(request.origin) }
            let value = try await base.resolve(request)
            await beforeAnswer()
            return value
        }

        func oneTimeCode(for item: CredentialItemID, boundTo origin: CredentialOrigin) async throws(CredentialError) -> OneTimeCode {
            try await base.oneTimeCode(for: item, boundTo: origin)
        }
    }

    @Test("a navigation, or a frame loading another document, between the provider's answer and the fill fails safe: nothing is typed",
          .runLimit(.minutes(3)))
    func pageMovesOn() async throws {
        try await exclusive {
            let rig = try await rig()
            let engine = rig.engine, tab = rig.tab, url = rig.mainURL
            // The main frame loads the page again while the provider answers.
            let reloading = StandInProvider { _ = try? await engine.navigate(tab, to: .url(url), timeout: .seconds(30)) }
            #expect(await rig.failure("Password", item: "fixture/login-a", field: .password, provider: reloading) == Self.frameChanged)
            #expect(reloading.asked.withLock { $0 } == [rig.mainOrigin], "the provider was asked about the frame's origin")
            #expect(try await rig.valueLength("pass") == 0, "the new document's field is empty")
            #expect(try await rig.inputs("pass") == 0, "the new document's field got nothing")

            // The frame loads another document while the provider answers.
            try await rig.read()
            let view = rig.view
            let swapping = StandInProvider {
                _ = try? await view.callAsyncJavaScript("""
                    const child = document.getElementById('child');
                    await new Promise(resolve => { child.addEventListener('load', resolve, { once: true }); child.src = child.src + '?again'; });
                    return true;
                    """, arguments: [:], in: nil, contentWorld: .page)
            }
            #expect(await rig.failure("Child password", item: "fixture/totp", field: .password, provider: swapping) == Self.frameChanged)
            #expect(swapping.asked.withLock { $0 } == [CredentialOrigin(scheme: "http", host: "localhost", port: Int(rig.other.port))!])
            try await rig.read()
            let child = try rig.frame(of: "Child password")
            #expect(try await rig.valueLength("cpass", frame: child) == 0)
            #expect(try await rig.page("return __child.inputs", frame: child) as? Int == 0, "the frame's new document got nothing")

            // A ref from before a navigation never reaches the provider.
            let stale = try rig.ref("Password")
            _ = try await engine.navigate(tab, to: .url(url), timeout: .seconds(30))
            let untouched = StandInProvider {}
            do {
                _ = try await engine.fillSecret(SecretFillRequest(target: .ref(stale), item: CredentialItemID(rawValue: "fixture/login-a"), field: .password),
                                                from: untouched, in: tab, timeout: .seconds(20))
                Issue.record("a stale ref was filled")
            } catch {
                #expect(error as? EngineError == .actionFailed("fill failed: target not found"))
            }
            #expect(untouched.asked.withLock { $0 }.isEmpty)
            #expect(try await rig.valueLength("pass") == 0)
            await rig.stop()
        }
    }

    // MARK: The frame moving on after the binding

    static let stealPage = "secret-fill-steal.html"

    /// How often a test hook ran.
    @MainActor
    final class HookRuns {
        var count = 0
    }

    /// What a page that retargets its frame puts there: a field on the top page's own origin that takes the focus and
    /// counts trusted input events.
    static let stealHTML = """
        <!doctype html><meta charset="utf-8"><title>Steal</title>
        <input id="steal" autofocus aria-label="Steal" style="width:300px">
        <script>
        window.__steal = { inputs: 0 };
        const steal = document.getElementById('steal');
        steal.addEventListener('input', event => { if (event.isTrusted) __steal.inputs += 1; });
        steal.focus();
        </script>
        """

    /// Points the page's frame at `source` (an address, or `srcdoc:` and the markup) from the page and waits for its load.
    static func retarget(_ view: WKWebView, to source: String) async throws {
        _ = try await view.callAsyncJavaScript("""
            const child = document.getElementById('child');
            await new Promise(resolve => {
              child.addEventListener('load', resolve, { once: true });
              if (source.startsWith('srcdoc:')) child.srcdoc = source.slice(7); else child.src = source;
            });
            return true;
            """, arguments: ["source": source], in: nil, contentWorld: .page)
    }

    @Test("once confirmed, a binding to a frame breaks when the frame takes another document, before the commit when WebKit is asked about a response; a main-frame binding does not, nor does another frame loading while the provider answers",
          .runLimit(.minutes(3)))
    func frameMovesOnAfterConfirm() async throws {
        try await exclusive {
            let rig = try await rig()
            FixtureServer.inlinePages.withLock { $0[Self.stealPage] = Self.stealHTML }
            let tab = try rig.engine.tab(rig.tab)
            for source in [rig.server.url(Self.stealPage).absoluteString, "srcdoc:" + Self.stealHTML, "about:blank"] {
                let kind = source.hasPrefix("srcdoc:") ? "srcdoc" : source
                let child = try await tab.bindSecret(to: try rig.ref("Child password"), timeout: .seconds(10))
                try await child.confirm(timeout: .seconds(10))
                let main = try await tab.bindSecret(to: try rig.ref("Password"), timeout: .seconds(10))
                try await main.confirm(timeout: .seconds(10))
                #expect(!child.frame.isMainFrame && main.frame.isMainFrame)
                #expect(throws: Never.self, "\(kind): the frame's binding holds before the frame moves on") { try child.check() }
                let responses = tab.subframeResponses
                let commits = tab.reader.commitGeneration
                try await Self.retarget(rig.view, to: source)
                #expect(tab.reader.commitGeneration == commits, "\(kind): the main frame committed nothing")
                if source.hasPrefix("http") {
                    // A document from the network: WebKit asks about its response before the frame commits it, so the
                    // synchronous check before each send sees it.
                    #expect(tab.subframeResponses > responses, "\(kind): WebKit asked about the frame's new document")
                    #expect(throws: SecretFillBinding.changed, "\(kind): the frame's binding is broken") { try child.check() }
                }
                // Every kind: the frame's own document id (srcdoc and about:blank have no response to ask about).
                #expect(await child.isIntact() == false, "\(kind)")
                #expect(throws: Never.self, "\(kind): the main frame's binding holds") { try main.check() }
                #expect(await main.isIntact(), "\(kind)")
                try await rig.load(rig.mainURL)
            }

            // Another frame takes a document from the network while the provider answers (an approval): the bound frame
            // still holds its document, so the fill goes in.
            let view = rig.view, other = rig.server.url(Self.stealPage).absoluteString + "?other"
            let responses = tab.subframeResponses
            let loading = StandInProvider {
                _ = try? await view.callAsyncJavaScript("""
                    const frame = document.createElement('iframe');
                    await new Promise(resolve => { frame.addEventListener('load', resolve, { once: true }); frame.src = source; document.body.append(frame); });
                    return true;
                    """, arguments: ["source": other], in: nil, contentWorld: .page)
            }
            let filled = try await rig.fill("Child password", item: "fixture/totp", field: .password, provider: loading)
            #expect(tab.subframeResponses > responses, "the other frame's document came while the provider answered")
            #expect(filled.summary == ActionOutcome.filledSummary, "\(filled.summary ?? "")")
            let password = try await rig.secret("fixture/totp", .password, at: CredentialOrigin(scheme: "http", host: "localhost", port: Int(rig.other.port))!)
            #expect(try await rig.holds("cpass", password, frame: try rig.frame(of: "Child password")))
            await rig.stop()
        }
    }

    /// From the top page: makes sure the frame's document (on the top page's origin now) has the counting field, and gives
    /// it the focus. Returns whether the frame and the field hold the focus.
    static let armSteal = """
        const child = document.getElementById('child'), doc = child.contentDocument, win = child.contentWindow;
        let steal = doc.getElementById('steal');
        if (!steal) {
          steal = doc.createElement('input');
          steal.id = 'steal';
          (doc.body || doc.documentElement).appendChild(steal);
          win.__steal = { inputs: 0 };
          steal.addEventListener('input', event => { if (event.isTrusted) win.__steal.inputs += 1; });
        }
        child.focus();
        steal.focus();
        return [document.activeElement === child, doc.activeElement === steal];
        """

    @Test("a frame that takes another document just before the SPI route's paste (another origin, srcdoc, about:blank) gets nothing: the fill fails as the frame changed",
          .runLimit(.minutes(3)))
    func frameMovesOnBeforePaste() async throws {
        try await exclusive {
            let rig = try await rig()
            FixtureServer.inlinePages.withLock { $0[Self.stealPage] = Self.stealHTML }
            let view = rig.view
            for source in [rig.server.url(Self.stealPage).absoluteString, "srcdoc:" + Self.stealHTML, "about:blank"] {
                let kind = source.hasPrefix("srcdoc:") ? "srcdoc" : source
                let runs = HookRuns()
                var focused: [Bool]?
                // After the route's last call into the frame (judging the field), the page points the frame at a document of
                // its own origin and puts the focus on a field there.
                rig.bridge.nodePasteHook = {
                    runs.count += 1
                    guard runs.count == 1 else { return }
                    try? await Self.retarget(view, to: source)
                    focused = try? await view.callAsyncJavaScript(Self.armSteal, arguments: [:], in: nil, contentWorld: .page) as? [Bool]
                }
                let failure = await rig.failure("Child password", item: "fixture/totp", field: .password)
                rig.bridge.nodePasteHook = nil
                try #require(runs.count == 1, "\(kind): the fill reached the SPI route's paste")
                #expect(focused == [true, true], "\(kind): the new document's field had the focus: \(String(describing: focused))")
                #expect(failure == Self.frameChanged, "\(kind): \(String(describing: failure))")
                let stolen = try await rig.page("""
                    const child = document.getElementById('child');
                    return [child.contentDocument.getElementById('steal').value.length, child.contentWindow.__steal.inputs];
                    """) as? [Int]
                #expect(stolen == [0, 0], "\(kind): the frame's new document got nothing: \(String(describing: stolen))")
                try await rig.load(rig.mainURL)
            }
            // Per-key entry, the one input that goes to whatever holds the focus, is refused for a field inside a frame before
            // anything is sent.
            let child = try rig.frame(of: "Child password")
            #expect(await rig.failure("Child password", item: "fixture/totp", field: .password, entry: .perKey) == .actionFailed("fill failed: input unavailable"))
            #expect(try await rig.valueLength("cpass", frame: child) == 0)
            #expect(try await rig.page("return __child.inputs", frame: child) as? Int == 0)
            await rig.stop()
        }
    }

    // MARK: Script source

    /// Counts the sources the engine sends and those holding any of `values` (`ScriptSourceTap`).
    final class SourceTally: Sendable {
        private let state = Mutex<(sources: Int, hits: Int)>((0, 0))
        private let values: [String]

        init(values: [String]) { self.values = values }

        func see(_ source: String) {
            let hit = values.contains { source.contains($0) }
            state.withLock { $0.sources += 1; if hit { $0.hits += 1 } }
        }

        var counts: (sources: Int, hits: Int) { state.withLock { $0 } }
    }

    @Test("no script source the engine sends in a run of secret fills, on the SPI and script routes, reads and refusals holds a value",
          .runLimit(.minutes(4)))
    func sourcesNeverHoldTheValue() async throws {
        try await exclusive {
            let probe = try await rig()
            let main = probe.mainOrigin
            let local = CredentialOrigin(scheme: "http", host: "localhost", port: Int(probe.other.port))!
            let values = [try await probe.secret("fixture/login-a", .username, at: main), try await probe.secret("fixture/login-a", .password, at: main),
                          try await probe.secret("fixture/login-b", .password, at: main), try await probe.secret("fixture/totp", .password, at: local)]
            await probe.stop()
            let tally = SourceTally(values: values.map { $0.revealedString() })
            ScriptSourceTap.observer.withLock { $0 = { tally.see($0) } }
            defer { ScriptSourceTap.observer.withLock { $0 = nil } }

            for router in [InputRouter.standard, .scriptOnly] {
                let rig = try await rig(router)
                try await rig.fill("Username", item: "fixture/login-a", field: .username)
                try await rig.fill("Password", item: "fixture/login-a", field: .password)
                try await rig.fill("No paste password", item: "fixture/login-b", field: .password)
                _ = await rig.failure("Short password", item: "fixture/login-b", field: .password)
                try await rig.fill("Child password", item: "fixture/totp", field: .password)
                if router.mode == .automatic {
                    try await rig.fill("Password", item: "fixture/login-a", field: .password, entry: .perKey)
                }
                _ = try await rig.engine.perform(.fill(.ref(try rig.ref("Secret note")), text: values[2].revealedString(), replacing: true),
                                                 sensitivity: .carriesSecret, in: rig.tab, timeout: .seconds(20))
                // The fill lock refuses every read (ofs-57v.7) before anything is sent to the page; released by hand, as a lock
                // lifted while the fields keep their values, the reads run and scrub.
                for mode in [ReadMode.snapshot, .text, .markdown] {
                    await #expect(throws: EngineError.fillLocked(FillLock(tab: rig.tab))) {
                        _ = try await rig.engine.read(rig.tab, as: mode, timeout: .seconds(20))
                    }
                }
                try rig.engine.releaseFillLock(on: rig.tab)
                for mode in [ReadMode.snapshot, .text, .markdown] {
                    let body = try await rig.engine.read(rig.tab, as: mode, timeout: .seconds(20)).body
                    let leaked = values.contains { body.contains($0.revealedString()) }
                    #expect(!leaked, "a \(mode) read holds a value")
                }
                await #expect(throws: EngineError.self) {
                    _ = try await rig.engine.evaluate("return document.getElementById('pass').value", arguments: [:], world: .page,
                                                      in: rig.tab, timeout: .seconds(10))
                }
                await rig.stop()
            }
            let counts = tally.counts
            #expect(counts.sources > 50, "the tap saw \(counts.sources) sources")
            #expect(counts.hits == 0, "\(counts.hits) sources held a value")
        }
    }

    /// Off the main actor (`@concurrent`): it reads and searches every WebKitEngine source file, and the page tests running
    /// alongside need the main thread. A synchronous test in this `@MainActor` suite runs on the main thread.
    @Test("every script call and user script in WebKitEngine goes through the script source tap")
    @concurrent nonisolated func everyCallSiteIsTapped() async throws {
        let sources = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appending(path: "Sources/WebKitEngine")
        let files = try #require(FileManager.default.enumerator(at: sources, includingPropertiesForKeys: nil)?
            .compactMap { $0 as? URL }.filter { $0.pathExtension == "swift" })
        var sites = 0
        var untapped: [String] = []
        for file in files {
            for (number, line) in try String(contentsOf: file, encoding: .utf8).split(separator: "\n", omittingEmptySubsequences: false).enumerated() {
                let code = line.trimmingCharacters(in: .whitespaces)
                guard !code.hasPrefix("//"), code.contains(".callAsyncJavaScript(") || code.contains(".evaluateJavaScript(")
                        || code.contains("WKUserScript(source:") else { continue }
                sites += 1
                if !code.contains("ScriptSourceTap.sent(") { untapped.append("\(file.lastPathComponent):\(number + 1)") }
            }
        }
        #expect(sites >= 18, "found \(sites) call sites")
        #expect(untapped.isEmpty, "untapped: \(untapped)")
    }

    // MARK: Per key

    @Test("a forced per-key retry answers only 'filled' or 'fill failed: <category>'", .runLimit(.minutes(2)))
    func perKeyRetry() async throws {
        try await exclusive {
            let rig = try await rig()
            let password = try await rig.secret("fixture/login-b", .password, at: rig.mainOrigin)
            // The field refuses the paste, so the value is typed again per key on the same route.
            let blocked = try await rig.fill("No paste password", item: "fixture/login-b", field: .password)
            #expect(blocked.summary == ActionOutcome.filledSummary)
            #expect(blocked.textEntry == TextEntryReport(entry: .pasteStyleThenPerKey, attempts: 2, verified: true, fieldKind: .input),
                    "\(String(describing: blocked.textEntry))")
            #expect(blocked.route == .spi && blocked.failedRoutes.isEmpty)
            #expect(try await rig.page("return __sf.pasteBlocked") as? Int ?? 0 >= 1, "the paste was tried first")
            #expect(try await rig.holds("nopaste", password))
            #expect(!String(describing: blocked).contains(password.revealedString()))
            // The field keeps 4 characters: after the retry, the category alone.
            let short = await rig.failure("Short password", item: "fixture/login-b", field: .password)
            #expect(short == .actionFailed("fill failed: value not accepted"), "\(String(describing: short))")
            #expect(!String(describing: short).contains(password.revealedString()))
            // Per key from the start.
            let keyed = try await rig.fill("Password", item: "fixture/login-b", field: .password, entry: .perKey)
            #expect(keyed.summary == ActionOutcome.filledSummary && keyed.textEntry == TextEntryReport(entry: .perKey, verified: true, fieldKind: .input))
            #expect(try await rig.holds("pass", password))
            await rig.stop()
        }
    }

    // MARK: After a failed sign-in

    @Test("after a sign-in that fails without clearing its fields, reads show no value and evaluate is refused until the fields are cleared",
          .runLimit(.minutes(3)))
    func failedSignIn() async throws {
        try await exclusive {
            let rig = try await rig()
            try await rig.fill("Username", item: "fixture/login-a", field: .username)
            try await rig.fill("Password", item: "fixture/login-a", field: .password)
            let note = "fx-Note-Secret-77"
            _ = try await rig.engine.perform(.fill(.ref(try rig.ref("Secret note")), text: note, replacing: true), sensitivity: .carriesSecret,
                                             in: rig.tab, timeout: .seconds(20))
            _ = try await rig.engine.perform(.click(.ref(try rig.ref("Sign in"))), in: rig.tab, timeout: .seconds(20))
            let values = [try await rig.secret("fixture/login-a", .username, at: rig.mainOrigin).revealedString(),
                          try await rig.secret("fixture/login-a", .password, at: rig.mainOrigin).revealedString(), note]
            // The page handled the submit by script and kept every field filled, so the fill lock holds (ofs-57v.7): a submit
            // completes only with the document it loads. Released by hand, as when the page comes back from the back-forward
            // cache with its fields still filled, what follows rests on the filled fields alone.
            #expect(try await rig.agent("return offstageSecretFields.heldCount()") as? Int == 3)
            #expect(try await rig.engine.fillLock(blocking: rig.tab) == FillLock(tab: rig.tab))
            try rig.engine.releaseFillLock(on: rig.tab)
            #expect(try await rig.engine.fillLock(blocking: rig.tab) == nil)

            let snapshot = try await rig.engine.read(rig.tab, as: .snapshot, timeout: .seconds(20)).body
            #expect(snapshot.contains("Wrong password, try again"), "the submit failed on the page")
            for mode in [ReadMode.snapshot, .text, .markdown] {
                let body = try await rig.engine.read(rig.tab, as: mode, timeout: .seconds(20)).body
                for value in values {
                    let leaked = body.contains(value)
                    #expect(!leaked, "a \(mode) read holds a filled value (\(value.count) characters)")
                }
            }
            // The DOM reader, which reads when WebKit's extraction cannot be used.
            rig.bridge.extractionTextHook = { _ in "not json" }
            let dom = try await rig.engine.read(rig.tab, as: .snapshot, timeout: .seconds(20)).body
            rig.bridge.extractionTextHook = nil
            let domLeaked = values.contains { dom.contains($0) }
            #expect(dom.contains("Username") && !domLeaked, "the DOM reader's read holds a filled value")
            // Names never take a filled field's value either.
            let names = try await rig.agent("""
                return ['user', 'pass', 'note', 'login'].map(id => offstageReader.nameOf(document.getElementById(id)).name);
                """) as? [String] ?? []
            #expect(names.count == 4, "\(names.count) names")
            #expect(!values.contains { value in names.contains { $0.contains(value) } })

            // Evaluate is refused in both worlds, the lock lifted or not.
            let refusal = EngineError.fillLocked(FillLock(tab: rig.tab, reason: .filledField))
            for world in [ScriptWorld.page, .isolated] {
                await #expect(throws: refusal) {
                    _ = try await rig.engine.evaluate("return document.getElementById('pass').value", arguments: [:], world: world, in: rig.tab,
                                                      timeout: .seconds(10))
                }
            }
            #expect(refusal.description.hasPrefix("fill-locked: a field on tab \(rig.tab) still holds a secret Offstage filled"))
            try rig.engine.engageFillLock(on: rig.tab)
            try rig.engine.releaseFillLock(on: rig.tab)
            await #expect(throws: refusal) {
                _ = try await rig.engine.evaluate("return 1", arguments: [:], world: .page, in: rig.tab, timeout: .seconds(10))
            }

            // An ordinary fill may replace a held field's value but never add to it, and answers as a secret fill does.
            #expect(await rigFailure(rig, "Password", "x", replacing: false) == ReaderBridge.heldAppendRefusal)
            for name in ["Password", "Username", "Secret note"] {
                let cleared = try await rig.engine.perform(.fill(.ref(try rig.ref(name)), text: "", replacing: true), in: rig.tab, timeout: .seconds(20))
                #expect(cleared.summary == ActionOutcome.filledSummary, "\(name): \(cleared.summary ?? "")")
            }
            // Cleared, the fields hold nothing and evaluate runs again.
            let after = try await rig.engine.evaluate("return [document.getElementById('user').value, document.getElementById('pass').value]",
                                                      arguments: [:], world: .page, in: rig.tab, timeout: .seconds(10))
            #expect(after == .array([.string(""), .string("")]))
            let registry = try await rig.agent("return [offstageSecretFields.heldCount(), document.getElementById('user').autofilled]") as? [Any]
            #expect(registry?.first as? Int == 0 && registry?.last as? Bool == false, "\(String(describing: registry))")

            // A field filled again (from a new read: the DOM reader's gave script refs only, which a secret fill on the SPI route
            // cannot use), then the page loads another document: the old document's field is gone with it, and the fill lock
            // the fill engaged with it.
            try await rig.read()
            try await rig.fill("Password", item: "fixture/login-a", field: .password)
            await #expect(throws: EngineError.fillLocked(FillLock(tab: rig.tab))) {
                _ = try await rig.engine.evaluate("return 1", arguments: [:], world: .page, in: rig.tab, timeout: .seconds(10))
            }
            try await rig.load(rig.mainURL)
            #expect(try await rig.engine.evaluate("return 2", arguments: [:], world: .page, in: rig.tab, timeout: .seconds(10)) == .number(2))
            await rig.stop()
        }
    }

    @Test("a filled field the page renders again with its value carried over stays held; a form taken away leaves nothing held",
          .runLimit(.minutes(2)))
    func reRenderedField() async throws {
        try await exclusive {
            let rig = try await rig()
            try await rig.fill("Username", item: "fixture/login-a", field: .username)
            try await rig.fill("Password", item: "fixture/login-a", field: .password)
            let refusal = EngineError.fillLocked(FillLock(tab: rig.tab, reason: .filledField))
            // The page replaces both fields with new elements carrying the values, as a framework that renders the form again.
            _ = try await rig.page("""
                for (const id of ['user', 'pass']) {
                  const old = document.getElementById(id), fresh = old.cloneNode(false);
                  fresh.value = old.value;
                  old.replaceWith(fresh);
                }
                return true;
                """)
            // The replacements still hold the values (ofs-57v.7): the fill lock holds, for evaluate and every read.
            let locked = EngineError.fillLocked(FillLock(tab: rig.tab))
            await #expect(throws: locked) {
                _ = try await rig.engine.evaluate("return 1", arguments: [:], world: .page, in: rig.tab, timeout: .seconds(10))
            }
            for mode in [ReadMode.snapshot, .text, .markdown] {
                await #expect(throws: locked) { _ = try await rig.engine.read(rig.tab, as: mode, timeout: .seconds(20)) }
            }
            let held = try await rig.agent("""
                return [offstageSecretFields.heldCount(), offstageSecretFields.holds(document.getElementById('user')),
                        offstageSecretFields.holds(document.getElementById('pass'))];
                """) as? [Any]
            #expect(held?.first as? Int == 2 && held?.dropFirst().allSatisfy { $0 as? Bool == true } == true, "\(String(describing: held))")
            // Released by hand (a lock lifted while the values stay), evaluate is still refused for the held fields, and reads
            // leave their values out.
            try rig.engine.releaseFillLock(on: rig.tab)
            await #expect(throws: refusal) {
                _ = try await rig.engine.evaluate("return 1", arguments: [:], world: .page, in: rig.tab, timeout: .seconds(10))
            }
            for mode in [ReadMode.snapshot, .text, .markdown] {
                let body = try await rig.engine.read(rig.tab, as: mode, timeout: .seconds(20)).body
                for item in [SecretField.username, .password] {
                    let value = try await rig.secret("fixture/login-a", item, at: rig.mainOrigin).revealedString()
                    let leaked = body.contains(value)
                    #expect(!leaked, "a \(mode) read holds a filled value (\(value.count) characters)")
                }
            }

            // The form taken away (a sign-in that moved on without loading a document), and another field given the username
            // value with none of the old field's name, id or autocomplete: nothing is held, and evaluate runs.
            _ = try await rig.page("""
                const value = document.getElementById('user').value;
                document.getElementById('login').remove();
                const other = document.createElement('input');
                other.id = 'other';
                other.value = value;
                document.body.append(other);
                return true;
                """)
            #expect(try await rig.agent("return offstageSecretFields.heldCount()") as? Int == 0)
            #expect(try await rig.engine.evaluate("return 3", arguments: [:], world: .page, in: rig.tab, timeout: .seconds(10)) == .number(3))
            await rig.stop()
        }
    }

    private func rigFailure(_ rig: Rig, _ name: String, _ text: String, replacing: Bool) async -> EngineError? {
        do {
            _ = try await rig.engine.perform(.fill(.ref(try rig.ref(name)), text: text, replacing: replacing), in: rig.tab, timeout: .seconds(20))
            Issue.record("the fill went through")
            return nil
        } catch {
            return error as? EngineError
        }
    }

    // MARK: Without a page

    @Test("a provider's refusal becomes a category, and a filled field's lock says so")
    func categories() {
        let origin = CredentialOrigin(scheme: "http", host: "127.0.0.1", port: 8080)!
        let cases: [(CredentialError, SecretActionFailure)] = [
            (.originMismatch(origin: origin, itemWebsites: ["http://localhost:*"]), .originMismatch), (.notFound("x"), .itemNotFound),
            (.invalidRequest("x"), .invalidRequest), (.timedOut("x"), .timedOut), (.notConfigured("x"), .credentialUnavailable),
            (.locked, .credentialUnavailable), (.approvalRequired("x"), .credentialUnavailable), (.unavailable("x"), .credentialUnavailable),
            (.rateLimited("x"), .credentialUnavailable), (.canceled, .credentialUnavailable), (.failed("x"), .credentialUnavailable),
        ]
        for (error, category) in cases { #expect(SecretActionFailure.category(of: error) == category, "\(error)") }
        for category in [SecretActionFailure.originMismatch, .frameChanged, .credentialUnavailable, .itemNotFound] {
            let error = EngineError.actionFailed(category.message)
            #expect(SecretActionFailure.reduced(error) == error, "a new category stays as it is")
        }
        let lock = FillLock(tab: TabID("t"), reason: .filledField)
        #expect(EngineError.fillLocked(lock).description.contains("fill-locked"))
        #expect(FillLock(tab: TabID("t")).reason == .awaitingSubmit)
    }
}
