import AppKit
import Credentials
import FixtureCredentials
import Foundation
import MCP
import OffstageEngine
import RelayWire
@_spi(Check) import SPIGuard
import Synchronization
import Testing
import WebKit
@testable import MCPHost
@testable import MCPTools
@_spi(Check) @testable import WebKitEngine

/// sign_in end to end on the fixture provider (ofs-57v.8): the engine's form search on real pages, and the tool through the
/// router and the contract handler over the real engine and session registry, as the app wires them (the provider behind a
/// registering wrapper whose registrar fills a redaction set of the test's own).
///
/// Hidden product tabs on two loopback servers: `127.0.0.1:<port>`, where the fixture has two logins (`login-a`, `login-b`),
/// and `localhost:<port + 1>`, where it has one (`totp`). Values come from `FixtureCredentialProvider`
/// (harness/fixtures/creds.json: test data, loopback only); nothing contacts a password manager. No value is ever printed:
/// the tests compare in the page with the value as a call argument, and search replies for every spelling of it. The
/// sign-in page counts trusted input events per field. No test clicks a `<select>`, date or color control.
///
/// Every page test ends with the invisibility and silence checks of `TextEntryTests`: no window or panel, the app never
/// active, no beep, no menu or popover, the system clipboard unchanged.
@MainActor
@Suite("Sign-in", .serialized, .registryIsolated, .timeLimit(.hangBackstop))
struct SignInTests {
    init() {
        _ = NSApplication.shared
        AppKitPatches.suppressAlertBeeps()
        FixtureServer.inlinePages.withLock {
            $0["sign-in.html"] = Self.signInHTML
            $0["sign-in-done.html"] = """
                <!doctype html><meta charset="utf-8"><title>Signed in</title><p>fx-signed-in</p>
                """
            $0["sign-in-step.html"] = Self.stepHTML
            $0["sign-up.html"] = """
                <!doctype html><meta charset="utf-8"><title>Sign up</title>
                <form><input id="user" type="email" aria-label="Email" style="width:300px">
                <input id="pass" type="password" aria-label="New password" style="width:300px">
                <input id="again" type="password" aria-label="Repeat the password" style="width:300px">
                <button type="submit">Create</button></form>
                """
        }
    }

    /// A sign-in form under a site search box, with a checkbox and a button. With `?fail` every submit shows an error and
    /// keeps the fields; otherwise a submit goes to `sign-in-done.html` with the username in its address (so a reply that
    /// names the page shows it, and the call's redaction must hide it).
    static let signInHTML = """
        <!doctype html><meta charset="utf-8"><title>Sign-in fixture</title>
        <style>input { width: 300px; display: block; margin: 8px 0; }</style>
        <header><input id="search" type="search" aria-label="Search the site"></header>
        <form id="login">
        <label for="user">Username</label><input id="user" name="username" autocomplete="username">
        <label for="pass">Password</label><input id="pass" type="password" name="password" autocomplete="current-password">
        <label><input id="remember" type="checkbox"> Remember me</label>
        <button id="submit" type="submit">Sign in</button>
        </form>
        <p id="msg" role="status"></p>
        <script>
        window.__si = { submits: 0, inputs: { user: 0, pass: 0 } };
        for (const id of ['user', 'pass']) {
          document.getElementById(id).addEventListener('input', event => { if (event.isTrusted) __si.inputs[id] += 1; });
        }
        const failing = new URLSearchParams(location.search).has('fail');
        document.getElementById('login').addEventListener('submit', event => {
          event.preventDefault();
          __si.submits += 1;
          if (failing) { document.getElementById('msg').textContent = 'fx-wrong-password'; return; }
          location.href = 'sign-in-done.html?u=' + encodeURIComponent(document.getElementById('user').value);
        });
        </script>
        """

    /// A two-step sign-in in one document: an email field and Next; Next replaces the form with a password field.
    static let stepHTML = """
        <!doctype html><meta charset="utf-8"><title>Step sign-in</title>
        <style>input { width: 300px; display: block; margin: 8px 0; }</style>
        <form id="step1"><label for="email">Email or phone</label><input id="email" type="text" name="identifier" autocomplete="username">
        <button type="submit">Next</button></form>
        <script>
        window.__st = { steps: 0 };
        document.getElementById('step1').addEventListener('submit', event => {
          event.preventDefault();
          window.__st.steps += 1;
          const form = document.createElement('form');
          form.id = 'step2';
          form.innerHTML = '<label for="pw">Password</label><input id="pw" type="password" name="password"><button type="submit">Sign in</button>';
          form.addEventListener('submit', next => { next.preventDefault(); location.href = 'sign-in-done.html'; });
          document.getElementById('step1').replaceWith(form);
        });
        </script>
        """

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
        let redaction: RedactionSet
        let menus = MenuWatch()
        let safetyNet = NativePopupSuppression.safetyNetCancellationCount
        let popovers = NativePopupSuppression.suppressedPopoverCount
        let suppressedMenus = NativePopupSuppression.suppressedMenuCount
        let clipboard = TextEntryTests.SystemClipboardWatch()

        func url(_ page: String, localhost: Bool = false) -> URL {
            localhost ? URL(string: "http://localhost:\(other.port)/\(page)")! : server.url(page)
        }

        func origin(localhost: Bool = false) -> CredentialOrigin { CredentialOrigin(url: url("x", localhost: localhost))! }

        func call(_ tool: V1Tool, _ arguments: [String: MCP.Value] = [:]) async throws -> (text: String, isError: Bool) {
            let result = try await handler.handle(ToolCall(tool: tool, arguments: arguments, caller: caller))
            return (result.content.compactMap { if case .text(let text, _, _) = $0 { text } else { nil } }.joined(separator: "\n"),
                    result.isError ?? false)
        }

        func load(_ url: URL) async throws {
            let (loaded, failed) = try await call(.navigate, ["url": .string(url.absoluteString)])
            #expect(!failed, "\(loaded)")
        }

        func page(_ body: String, _ arguments: [String: Any] = [:]) async throws -> Any? {
            try await view.callAsyncJavaScript(body, arguments: arguments, in: nil, contentWorld: .page)
        }

        /// Trusted input events on the sign-in page's username and password fields.
        func inputs() async throws -> [Int] {
            let counts = try await page("return [__si.inputs.user, __si.inputs.pass]") as? [Int]
            return counts ?? []
        }

        /// The fixture's value for an item's field, for comparisons in the page and searches of replies only.
        func secret(_ item: String, _ field: SecretField, localhost: Bool = false) async throws -> String {
            try await fixture.resolve(SecretRequest(item: CredentialItemID(rawValue: item), field: field, origin: origin(localhost: localhost)))
                .revealedString()
        }

        /// Whether the field `id` holds `value`, compared in the page.
        func holds(_ id: String, _ value: String) async throws -> Bool {
            try await page("return document.getElementById(id).value === expected", ["id": id, "expected": value]) as? Bool == true
        }

        /// The lengths of the sign-in page's username and password values.
        func valueLengths() async throws -> [Int] {
            try await page("return [document.getElementById('user').value.length, document.getElementById('pass').value.length]") as? [Int] ?? []
        }

        /// Whether `text` holds any spelling of `value` (`ToolReply.spellings`).
        static func leaks(_ value: String, in text: String) -> Bool {
            ToolReply.spellings(of: value).contains { text.contains($0) }
        }

        func stop(sourceLocation: SourceLocation = #_sourceLocation) async {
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
            #expect(clipboard.unchanged, "the system clipboard changed during the test", sourceLocation: sourceLocation)
        }
    }

    /// A rig with one agent tab, fenced to loopback, on `page` (127.0.0.1 unless `localhost`). `fixtureURL` replaces the
    /// fixture file.
    private func rig(_ page: String = "sign-in.html", localhost: Bool = false, fixtureURL: URL? = nil) async throws -> Rig {
        let (server, other) = try await FixtureServer.startPair()
        let redaction = RedactionSet()
        let fixture = fixtureURL.map { FixtureCredentialProvider(fixtureURL: $0) } ?? FixtureCredentialProvider()
        let provider = RegisteringCredentialProvider(fixture) { resolved, retention in
            redaction.registerResolved(resolved.revealedString(), keptFor: retention.duration)
        }
        let engine = WebKitEngine(redactingWith: redaction.redact)
        let registry = SessionRegistry(engine: engine)
        let handler = ContractToolHandler(runner: ToolRouter.standard(engine: engine, tabs: registry, credentials: provider),
                                          contract: ResponseContract(redaction: redaction, spillStore: MemorySpill()), gate: registry)
        let id = "sign-in-\(UUID().uuidString.prefix(8))"
        let attachment = registry.ledger.attach(HelperHello(
            claudeSessionID: id, claudeProjectDirectory: "/work/project", currentDirectory: "/work/project",
            parentProcessID: 4300, helperProcessID: 4301, isReconnect: false, profileFlag: nil, profileEnvironment: nil))
        let caller = CallerIdentity(claudeSessionID: id, projectDirectory: "/work/project", connectionID: attachment.connectionID)
        let opened = try await handler.handle(ToolCall(tool: .tabs, arguments: ["action": "new"], caller: caller))
        let openedText = opened.content.compactMap { if case .text(let text, _, _) = $0 { text } else { nil } }.joined()
        let tab = TabID(String(openedText.prefix { $0 != ":" }))
        let view = try engine.webView(of: tab)
        #expect(NativePopupSuppression.menuRoute != nil, "the product view has the popup suppression")
        view.configuration.userContentController.add(try await ReaderPage.fence())
        let rig = Rig(engine: engine, registry: registry, handler: handler, caller: caller, tab: tab, view: view, server: server,
                      other: other, fixture: fixture, redaction: redaction)
        try await rig.load(rig.url(page, localhost: localhost))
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

    // MARK: The form

    @Test("the engine finds the username and password fields past a search box, reads their frame's origin, and refuses unclear forms",
          .runLimit(.minutes(2)))
    func formSearch() async throws {
        try await exclusive {
            let rig = try await rig()
            guard case .found(let form) = try await rig.engine.signInForm(SignInFormRequest(), in: rig.tab, timeout: .seconds(20)) else {
                Issue.record("no form found")
                return await rig.stop()
            }
            let held = try #require(try rig.engine.readerBridge(for: rig.tab).held)
            let name = { (ref: String?) in held.lines.first { $0.ref == ref }?.name }
            #expect(name(form.username) == "Username" && name(form.password) == "Password", "\(form)")
            #expect(form.origin == rig.origin() && form.isMainFrame)

            let button = try #require(held.lines.first { $0.name == "Sign in" }?.ref)
            #expect(try await rig.engine.signInForm(SignInFormRequest(password: button), in: rig.tab, timeout: .seconds(20))
                == .missing(.notATextField(button)))

            try await rig.load(rig.url("sign-up.html"))
            guard case .missing(.severalPasswordFields(let refs)) = try await rig.engine.signInForm(SignInFormRequest(), in: rig.tab,
                                                                                                     timeout: .seconds(20)) else {
                Issue.record("two password fields were not refused")
                return await rig.stop()
            }
            #expect(refs.count == 2)

            try await rig.load(rig.url("sign-in-step.html", localhost: true))
            guard case .found(let step) = try await rig.engine.signInForm(SignInFormRequest(), in: rig.tab, timeout: .seconds(20)) else {
                Issue.record("the username step was not found")
                return await rig.stop()
            }
            #expect(step.password == nil && step.username != nil && step.origin == rig.origin(localhost: true))
            await rig.stop()
        }
    }

    // MARK: Candidates and the fill

    @Test("two matching logins are listed and nothing is typed; then by id both fields fill, Enter submits, the next page loads and the lock is gone",
          .runLimit(.minutes(2)))
    func candidatesThenByID() async throws {
        try await exclusive {
            let rig = try await rig()
            let list = try await rig.call(.signIn)
            #expect(!list.isError, "\(list.text)")
            #expect(list.text.contains("choose a login: 2 saved logins match \(rig.origin())"), "\(list.text)")
            #expect(list.text.contains("item \"fixture/login-a\"") && list.text.contains("item \"fixture/login-b\""))
            #expect(list.text.contains("one-time code: no"))
            #expect(try await rig.inputs() == [0, 0], "nothing was typed for a list")
            #expect(try await rig.valueLengths() == [0, 0])

            let username = try await rig.secret("fixture/login-a", .username)
            let password = try await rig.secret("fixture/login-a", .password)
            let signedIn = try await rig.call(.signIn, ["item": "fixture/login-a"])
            #expect(!signedIn.isError, "\(signedIn.text.count) characters")
            #expect(signedIn.text.contains("Filled the username and the password of the saved login and pressed Enter in the password field to submit. "
                + "The page then loaded a new page."), "\(Rig.leaks(password, in: signedIn.text) ? "(holds the password)" : signedIn.text)")
            #expect(signedIn.text.contains("title: Signed in"))
            #expect(!Rig.leaks(password, in: signedIn.text), "the password is in the reply")
            #expect(!Rig.leaks(username, in: signedIn.text), "the resolved username is in the reply (the page's address holds it)")
            #expect(signedIn.text.contains("u=\(RedactionSet.replacement)") || signedIn.text.contains(RedactionSet.replacement))
            #expect(try await rig.engine.fillLock(blocking: rig.tab) == nil, "the load released the lock")
            let read = try await rig.call(.read, ["mode": "text"])
            #expect(!read.isError && read.text.contains("fx-signed-in"), "\(read.text.prefix(300))")
            await rig.stop()
        }
    }

    @Test("one matching login on localhost fills from it without asking, and the submit signs in", .runLimit(.minutes(2)))
    func singleMatch() async throws {
        try await exclusive {
            let rig = try await rig(localhost: true)
            let password = try await rig.secret("fixture/totp", .password, localhost: true)
            let reply = try await rig.call(.signIn)
            #expect(!reply.isError, "\(Rig.leaks(password, in: reply.text) ? "(holds the password)" : reply.text)")
            #expect(reply.text.contains("login: item \"fixture/totp\""))
            #expect(reply.text.contains("The page then loaded a new page."))
            #expect(!Rig.leaks(password, in: reply.text))
            await rig.stop()
        }
    }

    @Test("a page that leaves at the Enter keydown: the submit's keys beep nowhere, and any suppressed beep is logged with its source (ofs-sv7)",
          .runLimit(.minutes(2)))
    func leavesAtKeydown() async throws {
        try await exclusive {
            let rig = try await rig("sign-in.html?navonkeydown", localhost: true)
            let before = BeepLog.recentLines.withLock { $0.count }
            let reply = try await rig.call(.signIn)
            #expect(!reply.isError, "\(reply.text.prefix(300))")
            let lines = BeepLog.recentLines.withLock { Array($0.dropFirst(min(before, $0.count))) }
            #expect(lines.isEmpty, "suppressed beeps: \(lines)")
            await rig.stop()
        }
    }

    @Test("a two-step sign-in: the username goes in and Next moves on in place; the second call fills the password and signs in",
          .runLimit(.minutes(2)))
    func twoSteps() async throws {
        try await exclusive {
            let rig = try await rig("sign-in-step.html", localhost: true)
            let first = try await rig.call(.signIn, ["item": "fixture/totp"])
            #expect(!first.isError && first.text.contains("Filled the username of the saved login and pressed Enter in the username field to submit."),
                    "\(first.text)")
            #expect(first.text.contains("moved on in place") && first.text.contains("call sign_in again with item \"fixture/totp\""))
            #expect(try await rig.page("return __st.steps") as? Int == 1)
            let second = try await rig.call(.signIn, ["item": "fixture/totp"])
            #expect(!second.isError && second.text.contains("Filled the password of the saved login and pressed Enter in the password field"),
                    "\(second.text)")
            #expect(second.text.contains("The page then loaded a new page."))
            await rig.stop()
        }
    }

    // MARK: Refusals

    @Test("an item for another origin is origin_mismatch with the frame's origin and the item's domains, and the fields get 0 input events",
          .runLimit(.minutes(2)))
    func originMismatch() async throws {
        try await exclusive {
            let rig = try await rig()
            let reply = try await rig.call(.signIn, ["item": "fixture/totp"])
            #expect(reply.isError, "\(reply.text)")
            #expect(reply.text.contains("origin_mismatch: the login \"fixture/totp\" is not for this frame's origin; nothing was filled."))
            #expect(reply.text.contains("frame_origin: \(rig.origin())"))
            #expect(reply.text.contains("item_domains: localhost:*"))
            #expect(try await rig.inputs() == [0, 0], "the login fields got input events")
            #expect(try await rig.valueLengths() == [0, 0])
            #expect(try await rig.page("return __si.submits") as? Int == 0)
            #expect(try await rig.engine.fillLock(blocking: rig.tab) == nil)
            await rig.stop()
        }
    }

    @Test("no login for the frame's origin is no_matching_item", .runLimit(.minutes(2)))
    func noMatch() async throws {
        try await exclusive {
            let file = FileManager.default.temporaryDirectory.appending(path: "offstage-sign-in-\(UUID().uuidString).json")
            let document: [String: Any] = [
                "marker": FixtureCredentialProvider.marker, "version": 1,
                "items": [["id": "elsewhere", "title": "Fixture login for localhost only",
                           "websites": [["url": "http://localhost:*", "autofill": "anywhereOnWebsite"]],
                           "username": "fx-elsewhere-user", "password": "fx-elsewhere-pass"]],
            ]
            try JSONSerialization.data(withJSONObject: document).write(to: file, options: .atomic)
            defer { try? FileManager.default.removeItem(at: file) }
            let rig = try await rig(fixtureURL: file)
            let reply = try await rig.call(.signIn)
            #expect(reply.isError && reply.text.contains("no_matching_item: no saved login matches \(rig.origin())"), "\(reply.text)")
            #expect(try await rig.inputs() == [0, 0])
            await rig.stop()
        }
    }

    @Test("a sign-in form on an http page off this Mac is refused before the provider is asked", .runLimit(.minutes(2)))
    func httpRefused() async throws {
        try await exclusive {
            let rig = try await rig()
            // A document with an http origin that is not loopback, made in place: it makes no request.
            rig.view.loadHTMLString(Self.signInHTML, baseURL: URL(string: "http://sign-in.fixture.example/")!)
            for _ in 0..<100 where rig.view.isLoading || rig.view.url?.host != "sign-in.fixture.example" {
                try await Task.sleep(for: .milliseconds(50))
            }
            try await Task.sleep(for: .milliseconds(200))
            let reply = try await rig.call(.signIn, ["item": "fixture/login-a"])
            #expect(reply.isError && reply.text.contains("http_refused: the sign-in form's frame is http://sign-in.fixture.example"),
                    "\(reply.text)")
            #expect(try await rig.inputs() == [0, 0])
            await rig.stop()
        }
    }

    // MARK: The lock after the submit

    @Test("a submit that does not move on: the call clears both fields, the lock lifts, and a read shows the page's error",
          .runLimit(.minutes(2)))
    func failedSubmitClears() async throws {
        try await exclusive {
            let rig = try await rig()
            try await rig.load(rig.url("sign-in.html?fail=1"))
            let password = try await rig.secret("fixture/login-b", .password)
            let reply = try await rig.call(.signIn, ["item": "fixture/login-b"])
            #expect(!reply.isError, "\(Rig.leaks(password, in: reply.text) ? "(holds the password)" : reply.text)")
            #expect(reply.text.contains("The sign-in did not move on"), "\(reply.text)")
            #expect(reply.text.contains("so the fill lock lifted"))
            #expect(!Rig.leaks(password, in: reply.text))
            #expect(try await rig.page("return __si.submits") as? Int == 1)
            #expect(try await rig.valueLengths() == [0, 0], "the fields were cleared")
            #expect(try await rig.engine.fillLock(blocking: rig.tab) == nil)
            let read = try await rig.call(.read, ["mode": "text"])
            #expect(!read.isError && read.text.contains("fx-wrong-password"), "\(read.text.prefix(300))")
            await rig.stop()
        }
    }

    @Test("submit false fills both fields from the item and leaves the page fill-locked: a read is refused until the fields are cleared",
          .runLimit(.minutes(2)))
    func noSubmitHoldsTheLock() async throws {
        try await exclusive {
            let rig = try await rig()
            let username = try await rig.secret("fixture/login-a", .username)
            let password = try await rig.secret("fixture/login-a", .password)
            let reply = try await rig.call(.signIn, ["item": "fixture/login-a", "submit": false])
            #expect(!reply.isError && reply.text.contains("Not submitted (submit false)"), "\(reply.text)")
            #expect(reply.text.contains("fill lock: held"))
            let holdsUser = try await rig.holds("user", username)
            let holdsPass = try await rig.holds("pass", password)
            #expect(holdsUser && holdsPass, "the fields hold the item's values")
            let inputs = try await rig.inputs()
            #expect(inputs.count == 2 && inputs.allSatisfy { $0 >= 1 }, "each field took trusted input: \(inputs)")
            let refused = try await rig.call(.read, ["mode": "text"])
            #expect(refused.isError && refused.text.contains("fill-locked"), "\(refused.text.prefix(300))")
            await rig.stop()
        }
    }
}
