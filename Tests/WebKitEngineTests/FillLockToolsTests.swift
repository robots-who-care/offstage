import AppKit
import Credentials
import FixtureCredentials
import Foundation
import MCP
import OffstageEngine
import RelayWire
import SPIGuard
import Synchronization
import Testing
import WebKit
@testable import MCPHost
@testable import MCPTools
@_spi(Check) @testable import WebKitEngine

/// The fill lock on every tool that reads the page, clearing on failure, and one secret fill at a time (ofs-5uz.12), end to end:
/// the real session registry over the real engine, every call through the router and the contract handler with an in-memory
/// spill store, the fixture provider behind the registering wrapper (as the app wires it), hidden product tabs on two loopback
/// servers (`127.0.0.1:<port>`, where the fixture has `login-a` and `login-b`, and `localhost:<port + 1>`, where it has `totp`).
///
/// - After sign_in fills a form and does not submit, read, evaluate in both worlds, screenshot, pdf, console, fetch on both
///   routes and requests (its list and a detail) answer exactly what read answers (`fill-locked: ...`), nothing reaches the fetch server and no file is saved, while
///   the page shows the password base64-encoded and reversed and logs that copy to its console. The submit's next page, or
///   clearing the fields, lets every one of them run. A lock that engages while a fetch is out drops its response, on both
///   routes.
/// - A failed submit clears what was filled: sign_in with a submit button that stays disabled, sign_in with a password field
///   that keeps only part of the value, fill_totp with a wrong code on six boxes and on one field, and the fill tool's secret
///   field after a submit the page cancels. Each leaves every field empty and the lock lifted.
/// - Two secret fills in one session never overlap: while sign_in waits for the provider inside its fill, a second sign_in on
///   the tab and fill_totp on another tab of the session are refused with `fill_busy`, and their pages take no input.
///
/// Values come from `FixtureCredentialProvider` (harness/fixtures/creds.json: test data, loopback only); nothing contacts a
/// password manager. No value is printed: the page compares with the value as a call argument, and replies are searched for
/// every spelling of it. No test clicks a `<select>`, date or color control or writes the clipboard. Every test ends with the
/// invisibility and silence checks of `SignInTests`.
@MainActor
@Suite("Fill lock on every reading tool, clear on failure, one secret fill at a time", .serialized, .registryIsolated,
       .timeLimit(.hangBackstop))
struct FillLockToolsTests {
    init() {
        _ = NSApplication.shared
        AppKitPatches.suppressAlertBeeps()
        FixtureServer.inlinePages.withLock {
            $0[Self.page] = Self.pageHTML
            $0[Self.nextPage] = """
                <!doctype html><meta charset="utf-8"><title>Fill lock tools: signed in</title><p>fx-tools-signed-in</p>
                """
        }
    }

    static let page = "fill-lock-tools.html"
    static let nextPage = "fill-lock-tools-next.html"

    /// A sign-in form posted to the server (post, redirect, get), with a Continue button that stays disabled. On every input the
    /// page copies the password, base64-encoded and reversed, into visible text and into its console: what no scrubbing of the
    /// exact value catches. `?wrong` cancels every submit and shows an error, keeping the fields; `?truncate` keeps only the
    /// first 4 characters of the password field. The page counts trusted input events per field.
    static let pageHTML = """
        <!doctype html><meta charset="utf-8"><title>Fill lock tools</title>
        <style>input { width: 300px; display: block; margin: 8px 0; }</style>
        <form id="login" method="post" action="/see-other?to=/\(nextPage)">
        <label for="user">Username</label><input id="user" name="username" autocomplete="username">
        <label for="pass">Password</label><input id="pass" type="password" name="password" autocomplete="current-password">
        <button id="submit" type="submit">Sign in</button>
        <button id="later" type="button" disabled>Continue</button>
        </form>
        <p id="copy">fx-copy none</p>
        <p id="msg" role="status"></p>
        <script>
        window.__ft = { submits: 0, inputs: { user: 0, pass: 0 } };
        const params = new URLSearchParams(location.search);
        const pass = document.getElementById('pass');
        for (const id of ['user', 'pass']) {
          document.getElementById(id).addEventListener('input', event => { if (event.isTrusted) __ft.inputs[id] += 1; });
        }
        pass.addEventListener('input', () => {
          if (params.has('truncate') && pass.value.length > 4) pass.value = pass.value.slice(0, 4);
          const copy = pass.value ? 'fx-copy ' + btoa(pass.value).split('').reverse().join('') : 'fx-copy none';
          document.getElementById('copy').textContent = copy;
          console.log(copy);
        });
        document.getElementById('login').addEventListener('submit', event => {
          __ft.submits += 1;
          if (!params.has('wrong')) return;
          event.preventDefault();
          document.getElementById('msg').textContent = 'fx-wrong-password';
        });
        </script>
        """

    /// A provider whose first resolve waits until `open()`, so the call that asked is inside its fill, holding the session's turn.
    final class HoldingProvider: CredentialProvider {
        private let base: any CredentialProvider
        private let release: AsyncStream<Void>
        private let releaser: AsyncStream<Void>.Continuation
        private let calls = Mutex(0)

        init(_ base: any CredentialProvider) {
            self.base = base
            (release, releaser) = AsyncStream<Void>.makeStream()
        }

        var resolves: Int { calls.withLock { $0 } }
        func open() {
            releaser.yield()
            releaser.finish()
        }

        var name: String { base.name }
        func state() -> CredentialProviderState { base.state() }
        func candidates(for origin: CredentialOrigin) async throws(CredentialError) -> [CredentialCandidate] {
            try await base.candidates(for: origin)
        }
        func searchCandidates(for origin: CredentialOrigin) async throws(CredentialError) -> CandidateSearch {
            try await base.searchCandidates(for: origin)
        }
        func resolve(_ request: SecretRequest) async throws(CredentialError) -> SecretValue {
            let first = calls.withLock { count in
                count += 1
                return count == 1
            }
            if first { for await _ in release { break } }
            return try await base.resolve(request)
        }
        func oneTimeCode(for item: CredentialItemID, boundTo origin: CredentialOrigin) async throws(CredentialError) -> OneTimeCode {
            try await base.oneTimeCode(for: item, boundTo: origin)
        }
        func scrubbedDetail(of error: CredentialError) -> String? { base.scrubbedDetail(of: error) }
    }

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
        let holding: HoldingProvider?
        let files: FetchTests.Files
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

        /// `call` on `tab` (several tabs: a call naming none is refused).
        func call(_ tool: V1Tool, on tab: TabID, _ arguments: [String: MCP.Value] = [:]) async throws -> (text: String, isError: Bool) {
            var arguments = arguments
            arguments["tab"] = .string(tab.rawValue)
            return try await call(tool, arguments)
        }

        func load(_ url: URL, on tab: TabID? = nil) async throws {
            let (loaded, failed) = try await call(.navigate, on: tab ?? self.tab, ["url": .string(url.absoluteString)])
            #expect(!failed, "\(loaded)")
        }

        /// A second agent tab in the session, fenced to loopback.
        func openTab() async throws -> TabID {
            let (opened, failed) = try await call(.tabs, ["action": "new"])
            #expect(!failed, "\(opened)")
            let tab = TabID(String(opened.prefix { $0 != ":" }))
            try engine.webView(of: tab).configuration.userContentController.add(try await ReaderPage.fence())
            return tab
        }

        func page(_ body: String, _ arguments: [String: Any] = [:], on tab: TabID? = nil) async throws -> Any? {
            let view = try tab.map { try engine.webView(of: $0) } ?? self.view
            return try await view.callAsyncJavaScript(body, arguments: arguments, in: nil, contentWorld: .page)
        }

        func secret(_ item: String, _ field: SecretField) async throws -> String {
            try await fixture.resolve(SecretRequest(item: CredentialItemID(rawValue: item), field: field, origin: origin())).revealedString()
        }

        func holds(_ id: String, _ value: String) async throws -> Bool {
            try await page("return document.getElementById(id).value === expected", ["id": id, "expected": value]) as? Bool == true
        }

        func valueLengths() async throws -> [Int] {
            try await page("return [document.getElementById('user').value.length, document.getElementById('pass').value.length]") as? [Int] ?? []
        }

        func inputs() async throws -> [Int] {
            try await page("return [__ft.inputs.user, __ft.inputs.pass]") as? [Int] ?? []
        }

        /// The ref a reply's `<name> field: ref N` line names.
        static func ref(_ name: String, in text: String, sourceLocation: SourceLocation = #_sourceLocation) throws -> String {
            let line = try #require(text.components(separatedBy: "\n").first { $0.hasPrefix("\(name) field: ref ") }, "no \(name) field line: \(text)",
                                    sourceLocation: sourceLocation)
            return String(line.dropFirst("\(name) field: ref ".count))
        }

        /// The ref of the line `name` in a new snapshot read of `tab`.
        func snapshotRef(_ name: String, on tab: TabID? = nil, sourceLocation: SourceLocation = #_sourceLocation) async throws -> String {
            let tab = tab ?? self.tab
            _ = try await engine.read(tab, as: .snapshot, timeout: .seconds(20))
            let held = try #require(try engine.readerBridge(for: tab).held, sourceLocation: sourceLocation)
            return try #require(held.lines.first { $0.name == name && $0.ref != nil }?.ref, "no line \"\(name)\"", sourceLocation: sourceLocation)
        }

        /// Requests the two servers saw for `path`.
        func served(_ path: String) -> Int { (server.served + other.served).filter { $0.path == path }.count }

        static func leaks(_ value: String, in text: String) -> Bool {
            ToolReply.spellings(of: value).contains { text.contains($0) }
        }

        func stop(sourceLocation: SourceLocation = #_sourceLocation) async {
            var views = [view]
            if let session = try? await registry.resolveTab(for: caller, requested: tab.rawValue).session {
                views = ((try? await engine.tabs(in: session)) ?? []).compactMap { try? engine.webView(of: $0.tab) }
            }
            if let id = caller.claudeSessionID { await registry.end(claudeSessionID: id) }
            server.stop()
            other.stop()
            #expect(ReaderPage.noWindowVisible, "a window of the test process was visible", sourceLocation: sourceLocation)
            #expect(!NSApp.windows.contains { $0 is NSPanel }, "a panel was created", sourceLocation: sourceLocation)
            #expect(NSApp.modalWindow == nil, sourceLocation: sourceLocation)
            #expect(!NSApp.isActive, sourceLocation: sourceLocation)
            for view in views { #expect(BeepAttribution.suppressedBeepCount(for: view) == 0, "a page beeped", sourceLocation: sourceLocation) }
            #expect(menus.trackingStarts == 0, "a menu began to track", sourceLocation: sourceLocation)
            #expect(NativePopupSuppression.safetyNetCancellationCount == safetyNet, sourceLocation: sourceLocation)
            #expect(NativePopupSuppression.suppressedPopoverCount == popovers, "a popover had to be swallowed", sourceLocation: sourceLocation)
            #expect(NativePopupSuppression.suppressedMenuCount == suppressedMenus, "a menu had to be swallowed", sourceLocation: sourceLocation)
            #expect(clipboard.unchanged, "the system clipboard changed during the test", sourceLocation: sourceLocation)
        }
    }

    /// A rig with one agent tab on `page`. `holding` puts a `HoldingProvider` in front of the fixture; `actionabilityCap` shortens
    /// the wait for a control that stays disabled.
    private func rig(_ page: String = FillLockToolsTests.page, localhost: Bool = false, holding: Bool = false,
                     actionabilityCap: Duration? = nil) async throws -> Rig {
        let (server, other) = try await FixtureServer.startPair()
        let redaction = RedactionSet()
        let fixture = FixtureCredentialProvider()
        let registering = RegisteringCredentialProvider(fixture) { resolved, retention in
            redaction.registerResolved(resolved.revealedString(), keptFor: retention.duration)
        }
        let holder = holding ? HoldingProvider(registering) : nil
        let engine = WebKitEngine(redactingWith: redaction.redact)
        if let actionabilityCap { engine.setActionabilityCap(actionabilityCap) }
        let registry = SessionRegistry(engine: engine)
        let files = FetchTests.Files()
        let handler = ContractToolHandler(runner: ToolRouter.standard(engine: engine, tabs: registry, credentials: holder ?? registering),
                                          contract: ResponseContract(redaction: redaction, spillStore: files), gate: registry)
        let id = "fill-lock-tools-\(UUID().uuidString.prefix(8))"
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
                      other: other, fixture: fixture, holding: holder, files: files)
        try await rig.load(rig.url(page, localhost: localhost))
        return rig
    }

    private func exclusive(_ body: () async throws -> Void) async throws {
        try await RegistrySwap.unstubbed {
            try #require(SPIRegistry.isUsable(.interactionByNode))
            try #require(SPIRegistry.isUsable(.interactionKeyPress))
            try await body()
        }
    }

    /// Every tool the lock refuses, with arguments that would read the locked page or fetch through its tab: both evaluate worlds,
    /// a screenshot, a PDF, the console, fetch on the page's own origin (from the page) and on the other server (Offstage's
    /// own connection, with copied cookies), and the request list and the detail of its first request (the page's own GET,
    /// which a detail fetches again).
    private static func lockedCalls(_ rig: Rig) -> [(name: String, tool: V1Tool, arguments: [String: MCP.Value])] {
        [
            ("evaluate in the isolated world", .evaluate, ["script": "return document.getElementById('copy')?.textContent ?? 'no copy'"]),
            ("evaluate in the page's world", .evaluate, ["script": "return document.getElementById('copy')?.textContent ?? 'no copy'", "world": "page"]),
            ("screenshot", .screenshot, [:]),
            ("pdf", .pdf, [:]),
            ("console", .console, [:]),
            ("fetch from the page", .fetch, ["url": "/api/delay?ms=0&tag=fx-page"]),
            ("fetch on Offstage's own connection", .fetch, ["url": .string("http://localhost:\(rig.other.port)/api/delay?ms=0&tag=fx-copied")]),
            ("requests", .requests, [:]),
            ("requests detail", .requests, ["detail": 1]),
        ]
    }

    /// Fills the form from `login-a` with sign_in, not submitted, and checks the page is locked: the values in, the copy shown.
    private func fillWithoutSubmit(_ rig: Rig) async throws -> (text: String, password: String) {
        let password = try await rig.secret("fixture/login-a", .password)
        let filled = try await rig.call(.signIn, ["item": "fixture/login-a", "submit": false])
        #expect(!filled.isError && filled.text.contains("fill lock: held: read, evaluate, screenshot, pdf, console, fetch and requests on this page"),
                "\(Rig.leaks(password, in: filled.text) ? "(holds the password)" : filled.text)")
        #expect(try await rig.holds("pass", password), "the password field holds the value")
        return (filled.text, password)
    }

    /// Each locked call answers exactly `expected` (read's reply), and nothing reaches a server or the spill store.
    private func expectRefused(_ rig: Rig, as expected: String, password: String, sourceLocation: SourceLocation = #_sourceLocation) async throws {
        for (name, tool, arguments) in Self.lockedCalls(rig) {
            let reply = try await rig.call(tool, arguments)
            #expect(reply.isError && reply.text == expected, "\(name): \(reply.text.prefix(400))", sourceLocation: sourceLocation)
            #expect(!Rig.leaks(password, in: reply.text) && !reply.text.contains("fx-copy "), "\(name) leaked", sourceLocation: sourceLocation)
        }
        #expect(rig.served("/api/delay") == 0, "a locked fetch reached a server", sourceLocation: sourceLocation)
        #expect(rig.files.files.isEmpty, "a locked call saved a file: \(rig.files.files.map(\.path))", sourceLocation: sourceLocation)
    }

    /// Each call runs, the screenshot and PDF saved as files and both fetches answered by their servers.
    private func expectRunning(_ rig: Rig, password: String, sourceLocation: SourceLocation = #_sourceLocation) async throws {
        let filesBefore = rig.files.files.count
        let servedBefore = rig.served("/api/delay")
        for (name, tool, arguments) in Self.lockedCalls(rig) {
            let reply = try await rig.call(tool, arguments)
            #expect(!reply.isError && !reply.text.hasPrefix("fill-locked:"), "\(name): \(reply.text.prefix(400))", sourceLocation: sourceLocation)
            #expect(!Rig.leaks(password, in: reply.text), "\(name) holds the password", sourceLocation: sourceLocation)
        }
        #expect(rig.served("/api/delay") == servedBefore + 2, "both fetches reached their servers", sourceLocation: sourceLocation)
        #expect(rig.files.files.count >= filesBefore + 4, "the screenshot, the PDF and both bodies were saved", sourceLocation: sourceLocation)
    }

    // MARK: Every reading tool is refused

    @Test("after sign_in fills without submitting, evaluate (both worlds), screenshot, pdf, console, fetch (both routes) and requests answer exactly what read answers; the submit's next page lets each run",
          .runLimit(.minutes(3)))
    func refusedUntilSubmit() async throws {
        try await exclusive {
            let rig = try await rig()
            let (_, password) = try await fillWithoutSubmit(rig)
            let read = try await rig.call(.read, ["mode": "text"])
            let expected = EngineToolCall.message(for: .fillLocked(FillLock(tab: rig.tab)))
            #expect(read.isError && read.text == expected, "\(read.text.prefix(400))")
            try await expectRefused(rig, as: read.text, password: password)

            // The agent submits (an action, which the lock allows); the posted form's next page releases it.
            let submitted = try await rig.call(.click, ["role": "button", "name": "Sign in"])
            #expect(!submitted.isError && submitted.text.contains("The page then loaded a new page."), "\(submitted.text.prefix(400))")
            #expect(try await rig.engine.fillLock(blocking: rig.tab) == nil)
            try await expectRunning(rig, password: password)
            let after = try await rig.call(.read, ["mode": "text"])
            #expect(!after.isError && after.text.contains("fx-tools-signed-in"), "\(after.text.prefix(300))")
            await rig.stop()
        }
    }

    @Test("after sign_in fills without submitting, every reading tool is refused until the agent clears both fields; then each runs and the page's copy is gone",
          .runLimit(.minutes(3)))
    func refusedUntilCleared() async throws {
        try await exclusive {
            let rig = try await rig()
            let (filled, password) = try await fillWithoutSubmit(rig)
            let expected = EngineToolCall.message(for: .fillLocked(FillLock(tab: rig.tab)))
            try await expectRefused(rig, as: expected, password: password)

            let user = try Rig.ref("username", in: filled)
            let pass = try Rig.ref("password", in: filled)
            let cleared = try await rig.call(.fill, ["fields": [["ref": .string(user), "value": ""], ["ref": .string(pass), "value": ""]]])
            #expect(!cleared.isError, "\(cleared.text.prefix(400))")
            #expect(try await rig.valueLengths() == [0, 0])
            try await expectRunning(rig, password: password)
            let evaluated = try await rig.call(.evaluate, ["script": "return document.getElementById('copy').textContent"])
            #expect(evaluated.text.contains("fx-copy none"), "\(evaluated.text.prefix(400))")
            await rig.stop()
        }
    }

    @Test("a lock that engages while a fetch is out drops its response, from the page and on Offstage's own connection, with read's words and no file",
          .runLimit(.minutes(2)))
    func lockDuringFetch() async throws {
        try await exclusive {
            let rig = try await rig()
            let expected = EngineToolCall.message(for: .fillLocked(FillLock(tab: rig.tab)))
            for url in ["/delay/800", "http://localhost:\(rig.other.port)/delay/800"] {
                let before = rig.served("/delay/800")
                let fetching = Task { try await rig.call(.fetch, ["url": .string(url)]) }
                for _ in 0..<100 where rig.served("/delay/800") == before { try await Task.sleep(for: .milliseconds(20)) }
                #expect(rig.served("/delay/800") == before + 1, "\(url): the request went out")
                // A secret fill starting and ending while the response is out, as the engine's own seam records one.
                try rig.engine.engageFillLock(on: rig.tab)
                try rig.engine.releaseFillLock(on: rig.tab)
                let reply = try await fetching.value
                #expect(reply.isError && reply.text == expected, "\(url): \(reply.text.prefix(400))")
            }
            #expect(rig.files.files.isEmpty, "a dropped response was saved")
            await rig.stop()
        }
    }

    // MARK: A failed submit clears what was filled

    @Test("sign_in whose submit button stays disabled: the click fails, the call clears both fields, the lock lifts and the page reads",
          .runLimit(.minutes(2)))
    func signInSubmitFails() async throws {
        try await exclusive {
            let rig = try await rig(actionabilityCap: .seconds(1))
            let later = try await rig.snapshotRef("Continue")
            let password = try await rig.secret("fixture/login-a", .password)
            let reply = try await rig.call(.signIn, ["item": "fixture/login-a", "submitRef": .string(later)])
            #expect(reply.isError, "\(reply.text)")
            #expect(reply.text.contains("Did not submit: clicking ref \(later) failed (see the submit line), so Offstage cleared the filled fields; "
                + "call sign_in again with submitRef"), "\(Rig.leaks(password, in: reply.text) ? "(holds the password)" : reply.text)")
            #expect(reply.text.contains("so the fill lock lifted"))
            #expect(!Rig.leaks(password, in: reply.text))
            #expect(try await rig.valueLengths() == [0, 0], "the fields were cleared")
            #expect(try await rig.page("return __ft.submits") as? Int == 0)
            #expect(try await rig.engine.fillLock(blocking: rig.tab) == nil)
            let read = try await rig.call(.read, ["mode": "text"])
            #expect(!read.isError && read.text.contains("fx-copy none"), "\(read.text.prefix(300))")
            await rig.stop()
        }
    }

    @Test("sign_in into a password field that keeps 4 characters: value not accepted, and both fields are cleared, the partial password too, so the lock lifts",
          .runLimit(.minutes(2)))
    func signInFieldKeepsPart() async throws {
        try await exclusive {
            let rig = try await rig("\(Self.page)?truncate=1")
            let password = try await rig.secret("fixture/login-a", .password)
            let reply = try await rig.call(.signIn, ["item": "fixture/login-a"])
            #expect(reply.isError && reply.text.hasPrefix("fill failed: value not accepted."), "\(reply.text)")
            #expect(reply.text.contains("cleared: the filled fields (ref "), "\(reply.text)")
            #expect(reply.text.contains("so the fill lock lifted"), "\(reply.text)")
            #expect(!Rig.leaks(password, in: reply.text))
            #expect(try await rig.valueLengths() == [0, 0], "no part of the password is left in the field")
            #expect(try await rig.page("return __ft.submits") as? Int == 0, "nothing was submitted")
            #expect(try await rig.engine.fillLock(blocking: rig.tab) == nil)
            let read = try await rig.call(.read, ["mode": "text"])
            #expect(!read.isError && read.text.contains("fx-copy none"), "\(read.text.prefix(300))")
            await rig.stop()
        }
    }

    @Test("fill_totp with a wrong code on six boxes (reached from box 4) and on one field: the page keeps the code, so the call clears every box and the lock lifts",
          .runLimit(.minutes(3)))
    func totpWrongCodeClears() async throws {
        try await exclusive {
            for (page, name, script) in [
                ("totp-six-box.html", "Digit 4", "return [...document.querySelectorAll('#verify-form input')].map(b => b.value).join('').length"),
                ("totp-single.html", "Verification code", "return document.getElementById('code').value.length"),
            ] {
                let rig = try await rig(page, localhost: true)
                // The page takes no code: every submit shows fx-bad-code and keeps what was typed.
                _ = try await rig.page("window.__totpExpect = 'fx-never-a-code'")
                let ref = try await rig.snapshotRef(name)
                let reply = try await rig.call(.fillTotp, ["ref": .string(ref), "item": "fixture/totp"])
                #expect(!reply.isError, "\(page): \(reply.text)")
                #expect(reply.text.contains("The code did not take within the settle time"), "\(page): \(reply.text)")
                #expect(reply.text.contains("cleared: the code field (ref \(ref)), so the fill lock lifted"), "\(page): \(reply.text)")
                #expect(try await rig.page(script) as? Int == 0, "\(page): every box is empty")
                #expect(try await rig.page("return window.__totp.submits") as? Int == 1, "\(page)")
                #expect(try await rig.engine.fillLock(blocking: rig.tab) == nil, "\(page)")
                let read = try await rig.call(.read, ["mode": "text"])
                #expect(!read.isError && read.text.contains("fx-bad-code"), "\(page): \(read.text.prefix(300))")
                await rig.stop()
            }
        }
    }

    /// What a test hook saw while a secret fill ran.
    @MainActor
    private final class HookSeen {
        var text: String?
    }

    /// The page's own text in a reply or a snapshot file: the untrusted block when there is one, without its address line, the
    /// file's header lines or any bracket tag (refs and states are Offstage's and hold node ids, which may share digits with a
    /// code).
    private static func pageText(_ text: String) -> String {
        var body = text
        if let open = text.range(of: "<untrusted-page-content>"),
           let close = text.range(of: "</untrusted-page-content>", range: open.upperBound..<text.endIndex) {
            body = String(text[open.upperBound..<close.lowerBound])
        }
        return body.split(separator: "\n", omittingEmptySubsequences: false)
            .filter { !$0.hasPrefix("url:") && !$0.hasPrefix("#") }
            .map { $0.replacing(#/\[[^\]\n]*\]/#, with: "") }
            .joined(separator: "\n")
    }

    /// Whether `text` holds a run of three or more of `code`'s characters.
    private static func holdsRun(of code: String, in text: String) -> Bool {
        let characters = Array(code)
        guard characters.count >= 3 else { return text.contains(code) }
        return (0...(characters.count - 3)).contains { text.contains(String(characters[$0..<($0 + 3)])) }
    }

    @Test("fill_totp on a page that keeps part of the code and will not let it be cleared: every read mode shows the page's error with no run of the code, everything else stays refused, a new code takes reads back, and the page letting go lifts the lock",
          .runLimit(.minutes(3)))
    func totpStuckFieldReads() async throws {
        try await exclusive {
            let rig = try await rig("totp-single.html?stuck=1", localhost: true)
            let ref = try await rig.snapshotRef("Verification code")
            let reply = try await rig.call(.fillTotp, ["ref": .string(ref), "item": "fixture/totp"])
            let stuck = try #require(try await rig.page("return window.__totpStuck") as? [String: String], "the page saw the code")
            let code = try #require(stuck["seen"]), kept = try #require(stuck["kept"])
            #expect(code.count == 6 && kept == String(code.prefix(3)))
            #expect(reply.isError && reply.text.hasPrefix("fill failed: value not accepted."), "\(Rig.leaks(code, in: reply.text) ? "(holds the code)" : reply.text)")
            #expect(reply.text.contains("could not be cleared, so the fill lock holds for evaluate, screenshot, pdf, console, fetch and requests "
                + "on this page until it loads another page or the field is cleared; read goes through, with the field and the code left out"),
                    "\(Rig.leaks(code, in: reply.text) ? "(holds the code)" : reply.text)")
            #expect(try await rig.page("return document.getElementById('code').value") as? String == kept, "the field kept three digits")
            #expect(try await rig.engine.fillLock(blocking: rig.tab) == FillLock(tab: rig.tab, reason: .rejectedCode))

            // Every read mode goes through without a reload and shows the error, the echoed digits scrubbed.
            var texts = [reply.text]
            for mode in ["text", "markdown", "snapshot"] {
                let read = try await rig.call(.read, ["mode": .string(mode)])
                #expect(!read.isError, "\(mode): \(Rig.leaks(code, in: read.text) ? "(holds the code)" : String(read.text.prefix(400)))")
                texts.append(read.text)
            }
            #expect(texts[1].contains("fx-code-stuck: [redacted] is not a whole code"), "\(Self.pageText(texts[1]).prefix(400))")
            #expect(texts[2].contains("fx-code-stuck: [redacted] is not a whole code"), "\(Self.pageText(texts[2]).prefix(400))")
            #expect(texts[3].contains("\"Verification code\""), "\(Self.pageText(texts[3]).prefix(400))")
            let snapshotFiles = rig.files.files.compactMap(\.text)
            #expect(snapshotFiles.count == 1 && snapshotFiles[0].contains("fx-code-stuck: [redacted] is not a whole code"),
                    "the snapshot file")
            for (index, text) in (texts + snapshotFiles).enumerated() {
                #expect(!Rig.leaks(code, in: text), "reply \(index) holds the code")
                #expect(!Self.holdsRun(of: code, in: Self.pageText(text)), "reply \(index) holds a run of the code's digits")
            }

            // Everything that could read the value back stays refused, with the lock's own words.
            let expected = EngineToolCall.message(for: .fillLocked(FillLock(tab: rig.tab, reason: .rejectedCode)))
            #expect(expected.hasPrefix("fill-locked: a field on tab \(rig.tab) still holds part of a one-time code"))
            for (name, tool, arguments) in Self.lockedCalls(rig) {
                let refused = try await rig.call(tool, arguments)
                #expect(refused.isError && refused.text == expected, "\(name): \(refused.text.prefix(400))")
            }
            #expect(rig.served("/api/delay") == 0, "a locked fetch reached a server")
            #expect(rig.files.files.count == 1, "a locked call saved a file: \(rig.files.files.map(\.path))")

            // A new code takes reads back while it goes in; the page keeps it out again, so reads come back.
            let webKitTab = try rig.engine.tab(rig.tab)
            let during = HookSeen()
            let engine = rig.engine, tab = rig.tab
            webKitTab.secretActionHook = {
                do {
                    _ = try await engine.read(tab, as: .text, timeout: .seconds(10))
                    during.text = "read went through"
                } catch {
                    during.text = (error as? EngineError)?.description ?? "\(error)"
                }
            }
            let again = try await rig.call(.fillTotp, ["ref": .string(ref), "item": "fixture/totp", "submit": false])
            webKitTab.secretActionHook = nil
            #expect(during.text?.hasPrefix("fill-locked: a secret filled on tab \(rig.tab) has not been submitted yet") == true,
                    "\(during.text ?? "the hook did not run")")
            #expect(again.isError && again.text.contains("read goes through, with the field and the code left out"), "\(again.text.prefix(600))")
            let reread = try await rig.call(.read, ["mode": "text"])
            #expect(!reread.isError && reread.text.contains("fx-code-stuck: [redacted]"), "\(reread.text.prefix(300))")

            // The page lets go and empties the field: the next check lifts the lock, and evaluate runs.
            _ = try await rig.page("window.__totpStuck = null; document.getElementById('code').value = ''")
            let evaluated = try await rig.call(.evaluate, ["script": "return document.getElementById('msg').textContent.length"])
            #expect(!evaluated.isError, "\(evaluated.text.prefix(300))")
            #expect(try await rig.engine.fillLock(blocking: rig.tab) == nil)
            await rig.stop()
        }
    }

    @Test("a lock over a password is never eased for reads: after sign_in fills without submitting, the engine refuses and the read stays refused",
          .runLimit(.minutes(2)))
    func passwordLockNotEased() async throws {
        try await exclusive {
            let rig = try await rig()
            let (_, password) = try await fillWithoutSubmit(rig)
            #expect(try await rig.engine.allowReadsAfterRejectedCode(in: rig.tab) == false)
            let read = try await rig.call(.read, ["mode": "text"])
            #expect(read.isError && read.text.hasPrefix("fill-locked: a secret filled on tab \(rig.tab) has not been submitted yet"),
                    "\(Rig.leaks(password, in: read.text) ? "(holds the password)" : read.text)")
            #expect(try await rig.engine.fillLock(blocking: rig.tab) == FillLock(tab: rig.tab))
            await rig.stop()
        }
    }

    @Test("the fill tool's secret field after a submit the page cancels: the call clears the secret field, the lock lifts, the page's error reads",
          .runLimit(.minutes(2)))
    func fillToolSecretCleared() async throws {
        try await exclusive {
            let rig = try await rig("\(Self.page)?wrong=1")
            let user = try await rig.snapshotRef("Username")
            let pass = try await rig.snapshotRef("Password")
            let value = "fx-agent-secret-5r8t"
            let reply = try await rig.call(.fill, ["fields": [["ref": .string(user), "value": "fx-agent-user"],
                                                              ["ref": .string(pass), "value": .string(value), "secret": true]], "submit": true])
            #expect(reply.text.contains("Pressed Enter in field 2 to submit."), "\(reply.text)")
            #expect(reply.text.contains("The page still held the filled secret fields after the submit and loaded no new page, so Offstage cleared "
                + "them; read the page to see what it says."), "\(reply.text)")
            #expect(reply.text.contains("cleared: the secret fields (ref \(pass)), so the fill lock lifted"), "\(reply.text)")
            #expect(!Rig.leaks(value, in: reply.text))
            #expect(try await rig.valueLengths() == [13, 0], "the secret field is empty; the ordinary one keeps its value")
            #expect(try await rig.engine.fillLock(blocking: rig.tab) == nil)
            let read = try await rig.call(.read, ["mode": "text"])
            #expect(!read.isError && read.text.contains("fx-wrong-password"), "\(read.text.prefix(300))")
            await rig.stop()
        }
    }

    // MARK: One secret fill at a time

    @Test("while sign_in waits inside its fill, a second sign_in on the tab and fill_totp on another tab of the session are refused with fill_busy and type nothing; after it, the fields hold one login whole and fill_totp runs",
          .runLimit(.minutes(3)))
    func concurrentFills() async throws {
        try await exclusive {
            let rig = try await rig(holding: true)
            let holding = try #require(rig.holding)
            let second = try await rig.openTab()
            try await rig.load(rig.url("totp-single.html", localhost: true), on: second)
            let code = try await rig.snapshotRef("Verification code", on: second)

            let first = Task { try await rig.call(.signIn, on: rig.tab, ["item": "fixture/login-a", "submit": false]) }
            for _ in 0..<500 where holding.resolves < 1 { try await Task.sleep(for: .milliseconds(10)) }
            try #require(holding.resolves == 1, "the first sign_in reached the provider")

            let again = try await rig.call(.signIn, on: rig.tab, ["item": "fixture/login-b", "submit": false])
            #expect(again.isError && again.text.hasPrefix("fill_busy: a sign_in call is filling a secret on tab \(rig.tab) of this session"),
                    "\(again.text)")
            let totp = try await rig.call(.fillTotp, on: second, ["ref": .string(code), "item": "fixture/totp", "submit": false])
            #expect(totp.isError && totp.text.hasPrefix("fill_busy: a sign_in call is filling a secret on tab \(rig.tab)"), "\(totp.text)")
            #expect(holding.resolves == 1, "a refused call asked the provider")
            #expect(try await rig.inputs() == [0, 0], "nothing was typed into the sign-in form yet")
            #expect(try await rig.page("return window.__totp.keys.length", on: second) as? Int == 0, "the code field took no key")

            holding.open()
            let done = try await first.value
            #expect(!done.isError && done.text.contains("Filled the username and the password of the saved login"), "\(done.text.prefix(300))")
            let username = try await rig.secret("fixture/login-a", .username)
            let password = try await rig.secret("fixture/login-a", .password)
            let whole = try await rig.holds("user", username)
            let wholePassword = try await rig.holds("pass", password)
            #expect(whole && wholePassword, "each field holds login-a's value whole")

            let typed = try await rig.call(.fillTotp, on: second, ["ref": .string(code), "item": "fixture/totp", "submit": false])
            #expect(!typed.isError && typed.text.contains("Typed the one-time code"), "the turn is free again: \(typed.text.prefix(300))")
            #expect(try await rig.page("return window.__totp.keys.length", on: second) as? Int == 12, "one keydown and keyup per digit")
            await rig.stop()
        }
    }
}
