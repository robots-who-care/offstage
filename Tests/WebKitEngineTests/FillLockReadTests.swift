import AppKit
import Credentials
import FixtureCredentials
import Foundation
import OffstageEngine
import SPIGuard
import Testing
import WebKit
@_spi(Check) @testable import WebKitEngine

/// Reads under the fill lock (ofs-57v.7): a secret fill engages the tab's lock, and until the document its form's submit
/// loads commits in the main frame, or the filled fields are cleared, every read mode, evaluate and screenshot of the tab
/// and its opener family is refused with `fill-locked:`, while a tab outside the family still reads. A page script that
/// copies the filled value into visible text in an encoding the reader's scrubbing cannot know is never read meanwhile.
/// A submit the page handles by script and that leaves the fields filled (a failed sign-in) keeps the lock. A read the
/// lock overlaps drops what it read. After the lock lifts, 57v.5's scrubbing still keeps the value out. A history
/// navigation that restores the filled page from the back-forward cache engages the lock again until its fields are
/// cleared (ofs-fph); one that loads the page again finds nothing held and leaves it off.
///
/// Hidden product tabs on a loopback fixture server (inline pages, `FixtureServer.inlinePages`); values from the fixture
/// provider (harness/fixtures/creds.json: test data, loopback only). Values are compared in the page with the value as a
/// call argument, never printed. No test clicks a `<select>`, date or colour control. Every test ends with the invisibility
/// and silence checks of `SecretFillTests`.
@MainActor
@Suite("Fill lock on reads", .serialized, .registryIsolated, .timeLimit(.hangBackstop))
struct FillLockReadTests {
    init() { _ = NSApplication.shared }

    static let page = "fill-lock.html"
    static let nextPage = "fill-lock-next.html"

    /// A sign-in form posted to the server (post, redirect, get) unless `?submit=fail`, where the page cancels the submit and
    /// says the password was wrong without clearing a field; with `?submit=cross` it is posted to the next port's server on
    /// `localhost`, another site, so the next page loads in another web content process. The page copies the password, base64-encoded and reversed,
    /// into visible text on every input: what no scrubbing of the exact value can catch. It records each `pageshow`'s
    /// `persisted` (`__fl.shows`), so a test can tell a document restored from the back-forward cache (the same document,
    /// shown again) from one loaded again (a new `__fl`).
    static let pageHTML = """
        <!doctype html><meta charset="utf-8"><title>Fill lock</title>
        <style>input { width: 300px; }</style>
        <form id="login" method="post" action="/see-other?to=/\(nextPage)">
        <input id="user" name="username" autocomplete="username" aria-label="Username">
        <input id="pass" type="password" name="password" autocomplete="current-password" aria-label="Password">
        <button id="submit" type="submit">Sign in</button>
        </form>
        <input id="locked" type="password" readonly aria-label="Locked password">
        <p id="copy">fx-copy none</p>
        <p id="msg" role="status"></p>
        <script>
        window.__fl = { submits: 0, shows: [] };
        window.addEventListener('pageshow', event => { __fl.shows.push(event.persisted); });
        const failing = new URLSearchParams(location.search).get('submit') === 'fail';
        if (new URLSearchParams(location.search).get('submit') === 'cross') {
          document.getElementById('login').action = 'http://localhost:' + (Number(location.port) + 1) + '/see-other?to=/\(nextPage)';
        }
        const pass = document.getElementById('pass');
        pass.addEventListener('input', () => {
          document.getElementById('copy').textContent = pass.value ? 'fx-copy ' + btoa(pass.value).split('').reverse().join('') : 'fx-copy none';
        });
        document.getElementById('login').addEventListener('submit', event => {
          __fl.submits += 1;
          if (!failing) return;
          event.preventDefault();
          document.getElementById('msg').textContent = 'Wrong password, try again';
        });
        </script>
        """

    static let nextHTML = """
        <!doctype html><meta charset="utf-8"><title>Signed in</title><p id="done">fx-signed-in</p>
        """

    @MainActor
    struct Rig {
        let engine: WebKitEngine
        let session: SessionID
        let tab: TabID
        let view: WKWebView
        let bridge: ReaderBridge
        let server: FixtureServer
        /// The second server of a pair (`localhost` on the next port), for a cross-site submit; nil otherwise.
        var otherServer: FixtureServer?
        let provider = FixtureCredentialProvider()
        let menus = MenuWatch()
        let safetyNet = NativePopupSuppression.safetyNetCancellationCount
        let popovers = NativePopupSuppression.suppressedPopoverCount
        let suppressedMenus = NativePopupSuppression.suppressedMenuCount
        let clipboard = TextEntryTests.SystemClipboardWatch()

        var origin: CredentialOrigin { CredentialOrigin(url: server.url(FillLockReadTests.page))! }

        func read() async throws {
            _ = try await engine.read(tab, as: .snapshot, timeout: .seconds(20))
        }

        func ref(_ name: String, sourceLocation: SourceLocation = #_sourceLocation) throws -> String {
            let held = try #require(bridge.held, sourceLocation: sourceLocation)
            return try #require(held.lines.first { $0.name == name && $0.ref != nil }?.ref, "no line \"\(name)\" with a ref",
                                sourceLocation: sourceLocation)
        }

        /// `fillSecret` from the fixture's `login-a` at the line `name`.
        func fill(_ name: String, field: SecretField) async throws {
            _ = try await engine.fillSecret(SecretFillRequest(target: .ref(try ref(name)), item: CredentialItemID(rawValue: "fixture/login-a"), field: field),
                                            from: provider, in: tab, timeout: .seconds(30))
        }

        func secret(_ field: SecretField) async throws -> String {
            try await provider.resolve(SecretRequest(item: CredentialItemID(rawValue: "fixture/login-a"), field: field, origin: origin)).revealedString()
        }

        func page(_ body: String, _ arguments: [String: Any] = [:], in view: WKWebView? = nil) async throws -> Any? {
            try await (view ?? self.view).callAsyncJavaScript(body, arguments: arguments, in: nil, contentWorld: .page)
        }

        /// Whether the page's visible copy is the password's encoded form, compared in the page.
        func copyIsEncoded(_ password: String) async throws -> Bool {
            let encoded = String(Data(password.utf8).base64EncodedString().reversed())
            return try await page("return document.getElementById('copy').textContent === 'fx-copy ' + expected", ["expected": encoded]) as? Bool == true
        }

        /// Every read mode, evaluate in both worlds and a screenshot of `tab` throw `lock`.
        func expectLocked(_ tab: TabID, by lock: FillLock, sourceLocation: SourceLocation = #_sourceLocation) async {
            for mode in [ReadMode.snapshot, .text, .markdown] {
                await #expect(throws: EngineError.fillLocked(lock), "\(mode)", sourceLocation: sourceLocation) {
                    _ = try await engine.read(tab, as: mode, timeout: .seconds(20))
                }
            }
            for world in ScriptWorld.allCases {
                await #expect(throws: EngineError.fillLocked(lock), "\(world)", sourceLocation: sourceLocation) {
                    _ = try await engine.evaluate("return document.body.innerText", arguments: [:], world: world, in: tab, timeout: .seconds(10))
                }
            }
            await #expect(throws: EngineError.fillLocked(lock), "screenshot", sourceLocation: sourceLocation) {
                _ = try await engine.screenshot(.viewport, in: tab, timeout: .seconds(20))
            }
        }

        /// Submits the form with a trusted click and waits for the next page's commit to release the lock, then reads it.
        func submitAndRead(sourceLocation: SourceLocation = #_sourceLocation) async throws {
            _ = try await engine.perform(.click(.ref(try ref("Sign in"))), in: tab, timeout: .seconds(20))
            #expect(try await waitForRelease(of: tab), "the lock outlived the submit's document", sourceLocation: sourceLocation)
            let body = try await engine.read(tab, as: .text, timeout: .seconds(20)).body
            #expect(body.contains("fx-signed-in"), "the read is of the next page: \(body.count) characters", sourceLocation: sourceLocation)
        }

        /// Marks the shown document in its page world, so a test can tell later whether a history navigation restored this
        /// same document (the mark is still there) or loaded the page again.
        func stampDocument() async throws {
            _ = try await page("window.__flStamp = 'kept'; return null")
        }

        /// How the shown fill-lock document came: `restored` when it is the stamped document shown again from the
        /// back-forward cache (the stamp kept, and after the first load's `pageshow` only ones with `persisted`), `reloaded`
        /// when it is a new document (no stamp, one `pageshow` that was not persisted).
        func documentOrigin() async throws -> DocumentOrigin {
            let stamp = try await page("return window.__flStamp || null") as? String
            let shows = try await page("return window.__fl ? window.__fl.shows : null") as? [Bool]
            if stamp == "kept", let shows, shows.count >= 2, shows.first == false, shows.dropFirst().allSatisfy({ $0 }) { return .restored }
            if stamp == nil, shows == [false] { return .reloaded }
            return .unclear
        }

        /// Clears a field by its role and name, as an agent does after a read is refused: the locator reads the page again
        /// (not refused by the lock) and the empty fill replaces the value.
        func clear(_ name: String) async throws {
            _ = try await engine.perform(.fill(.role("textbox", name: name, exact: true), text: "", replacing: true), in: tab, timeout: .seconds(20))
        }

        /// Whether both sign-in fields are empty, read in the page world.
        func fieldsEmpty() async throws -> Bool {
            try await page("return document.getElementById('user').value === '' && document.getElementById('pass').value === ''") as? Bool == true
        }

        /// Waits up to 15 s for a main-frame commit after `commits` that shows `query` (nil: any) on the fill-lock page.
        func waitForCommit(after commits: Int, query: String?) async throws -> Bool {
            let webKitTab = try engine.tab(tab)
            let deadline = ContinuousClock.now + .seconds(15)
            while ContinuousClock.now < deadline {
                if webKitTab.mainFrameCommits > commits, view.url?.lastPathComponent == FillLockReadTests.page,
                   query == nil || view.url?.query == query, !view.isLoading { return true }
                try await Task.sleep(for: .milliseconds(50))
            }
            return false
        }

        /// Every read mode, evaluate in both worlds and a screenshot of `tab` succeed.
        func expectUnlocked(_ tab: TabID, sourceLocation: SourceLocation = #_sourceLocation) async throws {
            for mode in [ReadMode.snapshot, .text, .markdown] {
                _ = try await engine.read(tab, as: mode, timeout: .seconds(20))
            }
            for world in ScriptWorld.allCases {
                _ = try await engine.evaluate("return 1", arguments: [:], world: world, in: tab, timeout: .seconds(10))
            }
            _ = try await engine.screenshot(.viewport, in: tab, timeout: .seconds(20))
        }

        /// Waits up to 15 s for the lock on `tab` to lift (a navigation commits on its own time).
        func waitForRelease(of tab: TabID) async throws -> Bool {
            let deadline = ContinuousClock.now + .seconds(15)
            while ContinuousClock.now < deadline {
                if try await engine.fillLock(blocking: tab) == nil { return true }
                try await Task.sleep(for: .milliseconds(100))
            }
            return false
        }

        func stop(sourceLocation: SourceLocation = #_sourceLocation) async {
            let views = ((try? await engine.tabs(in: session)) ?? []).compactMap { try? engine.webView(of: $0.tab) }
            for summary in (try? await engine.tabs(in: session)) ?? [] { try? await engine.closeTab(summary.tab) }
            server.stop()
            otherServer?.stop()
            #expect(ReaderPage.noWindowVisible, "a window of the test process was visible", sourceLocation: sourceLocation)
            #expect(!NSApp.windows.contains { $0 is NSPanel }, "a panel was created", sourceLocation: sourceLocation)
            #expect(NSApp.modalWindow == nil, sourceLocation: sourceLocation)
            #expect(!NSApp.isActive, sourceLocation: sourceLocation)
            for view in views + [view] {
                #expect(BeepAttribution.suppressedBeepCount(for: view) == 0, "a page beeped", sourceLocation: sourceLocation)
            }
            #expect(menus.trackingStarts == 0, "a menu began to track", sourceLocation: sourceLocation)
            #expect(NativePopupSuppression.safetyNetCancellationCount == safetyNet, sourceLocation: sourceLocation)
            #expect(NativePopupSuppression.suppressedPopoverCount == popovers, "a popover had to be swallowed", sourceLocation: sourceLocation)
            #expect(NativePopupSuppression.suppressedMenuCount == suppressedMenus, "a menu had to be swallowed", sourceLocation: sourceLocation)
            #expect(clipboard.unchanged, "the system clipboard changed during the test", sourceLocation: sourceLocation)
        }
    }

    private func rig(query: String = "", pair: Bool = false) async throws -> Rig {
        AppKitPatches.suppressAlertBeeps()
        let (server, otherServer): (FixtureServer, FixtureServer?) = pair ? try await FixtureServer.startPair() : (try await FixtureServer.start(), nil)
        FixtureServer.inlinePages.withLock {
            $0[Self.page] = Self.pageHTML
            $0[Self.nextPage] = Self.nextHTML
        }
        let engine = WebKitEngine()
        let session = try await engine.createSession(SessionOptions(storage: .ephemeral))
        let tab = try await engine.openTab(in: session)
        let view = try engine.webView(of: tab)
        #expect(NativePopupSuppression.menuRoute != nil, "the product view has the popup suppression")
        view.configuration.userContentController.add(try await ReaderPage.fence())
        var rig = Rig(engine: engine, session: session, tab: tab, view: view, bridge: try engine.readerBridge(for: tab), server: server)
        rig.otherServer = otherServer
        _ = try await engine.navigate(tab, to: .url(server.url(Self.page + query)), timeout: .seconds(30))
        try await rig.read()
        return rig
    }

    /// Runs a page test once the registry is checked to be the environment's, with the interaction SPI.
    private func exclusive(_ body: () async throws -> Void) async throws {
        try await RegistrySwap.unstubbed {
            try #require(SPIRegistry.isUsable(.interactionByNode))
            try await body()
        }
    }

    @Test("after a fixture fill, every read mode, evaluate and screenshot are refused with fill-locked: until the submit's document commits; the page's encoded copy is never read",
          .runLimit(.minutes(2)))
    func lockedUntilTheSubmitCompletes() async throws {
        try await exclusive {
            let rig = try await rig()
            #expect(try await rig.engine.fillLock(blocking: rig.tab) == nil)
            try await rig.fill("Username", field: .username)
            let lock = FillLock(tab: rig.tab)
            #expect(try await rig.engine.fillLock(blocking: rig.tab) == lock, "the first secret fill engages the lock")
            try await rig.fill("Password", field: .password)
            let password = try await rig.secret(.password)
            // Not vacuous: the page shows the password in an encoding no scrubbing of the value can know.
            #expect(try await rig.copyIsEncoded(password), "the page does not show its encoded copy")
            await rig.expectLocked(rig.tab, by: lock)
            #expect(EngineError.fillLocked(lock).description.hasPrefix("fill-locked: a secret filled on tab \(rig.tab) has not been submitted yet"))

            // The submit: a trusted click, the form posted, a redirect, and the next document commits in the main frame.
            _ = try await rig.engine.perform(.click(.ref(try rig.ref("Sign in"))), in: rig.tab, timeout: .seconds(20))
            #expect(try await rig.waitForRelease(of: rig.tab), "the lock outlived the submit's document")
            let body = try await rig.engine.read(rig.tab, as: .text, timeout: .seconds(20)).body
            #expect(body.contains("fx-signed-in"), "the read is of the next page: \(body.count) characters")
            #expect(rig.server.served.contains { $0.method == "POST" && $0.path == "/see-other" }, "the form was posted")
            await rig.stop()
        }
    }

    @Test("a submit the page cancels, leaving the fields filled, keeps the lock; clearing the filled fields lifts it, and the page's copy goes with the value",
          .runLimit(.minutes(2)))
    func failedSubmitKeepsTheLockUntilCleared() async throws {
        try await exclusive {
            let rig = try await rig(query: "?submit=fail")
            try await rig.fill("Username", field: .username)
            try await rig.fill("Password", field: .password)
            let password = try await rig.secret(.password)
            _ = try await rig.engine.perform(.click(.ref(try rig.ref("Sign in"))), in: rig.tab, timeout: .seconds(20))
            #expect(try await rig.page("return __fl.submits") as? Int == 1, "the page saw the submit")
            #expect(try await rig.page("return document.getElementById('msg').textContent") as? String == "Wrong password, try again")
            #expect(try await rig.copyIsEncoded(password))
            await rig.expectLocked(rig.tab, by: FillLock(tab: rig.tab))

            // Clearing one field is not enough: the other still holds its value.
            _ = try await rig.engine.perform(.fill(.ref(try rig.ref("Password")), text: "", replacing: true), in: rig.tab, timeout: .seconds(20))
            #expect(try await rig.page("return document.getElementById('copy').textContent") as? String == "fx-copy none")
            await #expect(throws: EngineError.fillLocked(FillLock(tab: rig.tab))) {
                _ = try await rig.engine.read(rig.tab, as: .text, timeout: .seconds(20))
            }
            _ = try await rig.engine.perform(.fill(.ref(try rig.ref("Username")), text: "", replacing: true), in: rig.tab, timeout: .seconds(20))
            let text = try await rig.engine.read(rig.tab, as: .text, timeout: .seconds(20)).body
            #expect(text.contains("fx-copy none") && text.contains("Wrong password, try again"), "\(text.count) characters")
            #expect(try await rig.engine.fillLock(blocking: rig.tab) == nil)
            _ = try await rig.engine.evaluate("return 1", arguments: [:], world: .page, in: rig.tab, timeout: .seconds(10))
            await rig.stop()
        }
    }

    @Test("the lock covers the tab's opener family only: its popup is refused, naming the opener, while another tab of the session still reads",
          .runLimit(.minutes(2)))
    func openerFamilyOnly() async throws {
        try await exclusive {
            let rig = try await rig()
            let events = try await rig.engine.events(for: rig.session)
            _ = try await rig.engine.evaluate("window.open(address); return null", arguments: ["address": .string(rig.server.url(Self.nextPage).absoluteString)],
                                              world: .page, in: rig.tab, timeout: .seconds(10))
            let popup = try #require(await Self.nextPopup(from: events))
            let other = try await rig.engine.openTab(in: rig.session)
            try rig.engine.webView(of: other).configuration.userContentController.add(try await ReaderPage.fence())
            _ = try await rig.engine.navigate(other, to: .url(rig.server.url(Self.nextPage)), timeout: .seconds(30))

            try await rig.fill("Password", field: .password)
            let lock = FillLock(tab: rig.tab)
            await rig.expectLocked(popup, by: lock)
            let otherText = try await rig.engine.read(other, as: .text, timeout: .seconds(20)).body
            #expect(otherText.contains("fx-signed-in"), "a tab outside the opener family still reads")
            // The popup leaving its page does not lift the opener's lock; the opener's own field cleared does.
            _ = try await rig.engine.navigate(popup, to: .url(rig.server.url(Self.nextPage + "?again")), timeout: .seconds(30))
            #expect(try await rig.engine.fillLock(blocking: popup) == lock)
            _ = try await rig.engine.perform(.fill(.ref(try rig.ref("Password")), text: "", replacing: true), in: rig.tab, timeout: .seconds(20))
            #expect(try await rig.engine.fillLock(blocking: popup) == nil)
            #expect(try await rig.engine.read(popup, as: .text, timeout: .seconds(20)).body.contains("fx-signed-in"))
            await rig.stop()
        }
    }

    @Test("a read the lock overlaps drops what it read, and once the lock lifts the reader's scrubbing still leaves the value out",
          .runLimit(.minutes(2)))
    func overlapAndScrubbing() async throws {
        try await exclusive {
            let rig = try await rig(query: "?submit=fail")
            // A lock that engages and releases while a read runs (a secret fill in its family meanwhile) drops the read.
            let webKitTab = try rig.engine.tab(rig.tab)
            let engine = rig.engine, tab = rig.tab
            webKitTab.readAttemptHook = { _, _ in
                try? engine.engageFillLock(on: tab)
                try? engine.releaseFillLock(on: tab)
            }
            await #expect(throws: EngineError.fillLocked(FillLock(tab: rig.tab))) {
                _ = try await rig.engine.read(rig.tab, as: .markdown, timeout: .seconds(20))
            }
            webKitTab.readAttemptHook = nil
            _ = try await rig.engine.read(rig.tab, as: .markdown, timeout: .seconds(20))

            // Filled, then released by hand with the values still in place (a lock lifted while the fields keep their values):
            // reads leave the exact values out.
            try await rig.fill("Username", field: .username)
            try await rig.fill("Password", field: .password)
            try rig.engine.releaseFillLock(on: rig.tab)
            let values = [try await rig.secret(.username), try await rig.secret(.password)]
            for mode in [ReadMode.snapshot, .text, .markdown] {
                let body = try await rig.engine.read(rig.tab, as: mode, timeout: .seconds(20)).body
                for value in values {
                    let leaked = body.contains(value)
                    #expect(!leaked, "a \(mode) read holds a filled value (\(value.count) characters)")
                }
            }
            await rig.stop()
        }
    }

    @Test("a secret fill that put nothing into a field (its target not actionable) leaves no lock once it has ended", .runLimit(.minutes(2)))
    func failedFillLeavesNoLock() async throws {
        try await exclusive {
            let rig = try await rig()
            let password = try await rig.secret(.password)
            await #expect(throws: EngineError.self) {
                _ = try await rig.engine.perform(.fill(.ref(try rig.ref("Locked password")), text: password, replacing: true), sensitivity: .carriesSecret,
                                                 in: rig.tab, timeout: .seconds(20))
            }
            #expect(try await rig.page("return document.getElementById('locked').value.length") as? Int == 0)
            #expect(try await rig.engine.fillLock(blocking: rig.tab) == nil, "the lock outlived a fill that filled nothing")
            let text = try await rig.engine.read(rig.tab, as: .text, timeout: .seconds(20)).body
            #expect(text.contains("fx-copy none"))
            await rig.stop()
        }
    }

    /// What the secret action's hook saw once the commit it let in had landed.
    @MainActor
    final class CommitSeen {
        var landed = false
        var lockHeld = false
    }

    @Test("a main-frame commit while a secret fill still runs keeps the lock until a check after the fill finds no filled field",
          .runLimit(.minutes(2)))
    func commitDuringSecretFillKeepsTheLock() async throws {
        try await exclusive {
            let rig = try await rig()
            let password = try await rig.secret(.password)
            let ref = try rig.ref("Password")
            let webKitTab = try rig.engine.tab(rig.tab)
            let view = rig.view, next = rig.server.url(Self.nextPage)
            let seen = CommitSeen()
            // Once the fill has engaged the lock, and before it sends anything, the page loads another document.
            webKitTab.secretActionHook = {
                let commits = webKitTab.mainFrameCommits
                view.load(URLRequest(url: next))
                let deadline = ContinuousClock.now + .seconds(15)
                while webKitTab.mainFrameCommits == commits, ContinuousClock.now < deadline { try? await Task.sleep(for: .milliseconds(20)) }
                seen.landed = webKitTab.mainFrameCommits != commits
                seen.lockHeld = webKitTab.fillLockState.isHeld
            }
            // The fill's ref is of the document the commit replaced, so it sends nothing anywhere.
            await #expect(throws: EngineError.self) {
                _ = try await rig.engine.perform(.fill(.ref(ref), text: password, replacing: true), sensitivity: .carriesSecret,
                                                 in: rig.tab, timeout: .seconds(20))
            }
            webKitTab.secretActionHook = nil
            #expect(seen.landed, "the commit did not land while the fill ran")
            #expect(seen.lockHeld, "the commit released the lock while the fill still ran")
            #expect(webKitTab.fillLockState.isHeld, "the lock was released when the fill ended, before any check")
            #expect(try await rig.engine.fillLock(blocking: rig.tab) == nil, "the new page holds no filled secret, yet the check kept the lock")
            let body = try await rig.engine.read(rig.tab, as: .text, timeout: .seconds(20)).body
            #expect(body.contains("fx-signed-in"), "the read is of the new page: \(body.count) characters")
            await rig.stop()
        }
    }

    // MARK: Documents a history navigation brings back (ofs-fph)

    /// How a history navigation brought the fill-lock document back (`Rig.documentOrigin`).
    enum DocumentOrigin: Equatable {
        case restored, reloaded, unclear
    }

    /// What takes the tab back to the filled page.
    enum Return: String, CaseIterable, Sendable, CustomTestStringConvertible {
        /// The engine's back navigation, to the item the page committed with.
        case engineBack = "the engine's back"
        /// The page's own `history.back()`, to an entry the page pushed after the fill (`pushState`): a history item the
        /// document added while it was shown.
        case pageBackToPushedEntry = "the page's history.back() to an entry it pushed"
        /// The engine's back after a submit to another site, whose page loaded in another web content process: the filled
        /// page comes back from the process it was suspended in.
        case engineBackAcrossSites = "the engine's back from another site"

        var testDescription: String { rawValue }
    }

    @Test("a filled page the back-forward cache restores after the submit is locked again (fill-locked: on every read, evaluate and screenshot) until its fields are cleared",
          .runLimit(.minutes(2)), arguments: Return.allCases)
    func restoredFilledPageLocksAgain(_ way: Return) async throws {
        try await exclusive {
            let rig = try await rig(query: way == .engineBackAcrossSites ? "?submit=cross" : "", pair: way == .engineBackAcrossSites)
            let webKitTab = try rig.engine.tab(rig.tab)
            try await rig.stampDocument()
            try await rig.fill("Username", field: .username)
            try await rig.fill("Password", field: .password)
            let password = try await rig.secret(.password)
            let pageProcess = webKitTab.webContentProcessIdentifier
            if way == .pageBackToPushedEntry {
                _ = try await rig.page("history.pushState({}, '', location.pathname + '?step=password'); return null")
            }
            try await rig.submitAndRead()
            let engagements = webKitTab.fillLockState.engagements
            if way == .engineBackAcrossSites {
                #expect(rig.view.url?.host == "localhost", "the submit did not reach the other site")
                #expect(pageProcess != nil && webKitTab.webContentProcessIdentifier != pageProcess, "the other site's page shares the process")
            }

            let commits = webKitTab.mainFrameCommits
            switch way {
            case .engineBack, .engineBackAcrossSites:
                _ = try await rig.engine.navigate(rig.tab, to: .back, timeout: .seconds(30))
            case .pageBackToPushedEntry:
                // Later than the script's answer, so the call ends before the page leaves (a commit inside it would drop its
                // answer under the lock it engages).
                _ = try? await rig.engine.evaluate("setTimeout(() => history.back(), 100); return null", arguments: [:], world: .page, in: rig.tab,
                                                   timeout: .seconds(10))
            }
            #expect(try await rig.waitForCommit(after: commits, query: way == .pageBackToPushedEntry ? "step=password" : nil),
                    "the history navigation did not bring the filled page back")
            // Not vacuous: this is the filled document itself, from the cache, still showing the encoded copy of the password.
            #expect(try await rig.documentOrigin() == .restored, "the page did not come from the back-forward cache")
            #expect(try await rig.copyIsEncoded(password), "the restored page does not show its encoded copy")
            #expect(webKitTab.fillLockState.engagements == engagements + 1, "the restore did not engage the lock")
            let lock = FillLock(tab: rig.tab)
            await rig.expectLocked(rig.tab, by: lock)

            // Clearing one field is not enough: the other still holds its value.
            try await rig.clear("Password")
            #expect(try await rig.page("return document.getElementById('copy').textContent") as? String == "fx-copy none")
            await #expect(throws: EngineError.fillLocked(lock)) {
                _ = try await rig.engine.read(rig.tab, as: .text, timeout: .seconds(20))
            }
            try await rig.clear("Username")
            #expect(try await rig.engine.fillLock(blocking: rig.tab) == nil, "clearing both fields did not lift the lock")
            let text = try await rig.engine.read(rig.tab, as: .text, timeout: .seconds(20)).body
            #expect(text.contains("fx-copy none"), "\(text.count) characters")
            try await rig.expectUnlocked(rig.tab)

            // Restored once more, with the fields cleared: the check finds nothing held, and nothing is refused.
            _ = try await rig.engine.navigate(rig.tab, to: .forward, timeout: .seconds(30))
            _ = try await rig.engine.navigate(rig.tab, to: .back, timeout: .seconds(30))
            #expect(try await rig.documentOrigin() == .restored)
            #expect(try await rig.fieldsEmpty())
            try await rig.expectUnlocked(rig.tab)
            await rig.stop()
        }
    }

    @Test("a filled page that is not in the back-forward cache comes back as a new document holding nothing: the lock is not left on",
          .runLimit(.minutes(2)))
    func reloadedFilledPageIsNotLocked() async throws {
        try await exclusive {
            let rig = try await rig()
            let webKitTab = try rig.engine.tab(rig.tab)
            try await rig.stampDocument()
            try await rig.fill("Username", field: .username)
            try await rig.fill("Password", field: .password)
            try await rig.submitAndRead()
            // The page cache lives in the web content process: ending it on the next page leaves the filled page uncached.
            try SPIWebView(rig.view).terminateWebContentProcess()
            let engagements = webKitTab.fillLockState.engagements
            _ = try await rig.engine.navigate(rig.tab, to: .back, timeout: .seconds(30))
            #expect(rig.view.url?.lastPathComponent == Self.page)
            #expect(try await rig.documentOrigin() == .reloaded, "the page came from the back-forward cache")
            // The new document's registry is new and empty, and WebKit restored no field (no form state outlives the process).
            #expect(try await rig.fieldsEmpty(), "a field came back with a value")
            // The history navigation to a filled page engages the lock pending the check, and the check lifts it before any
            // refusal: nothing filled is held.
            #expect(webKitTab.fillLockState.engagements == engagements + 1, "the history navigation to the filled page was not seen")
            #expect(try await rig.engine.fillLock(blocking: rig.tab) == nil, "the reloaded page holds no filled secret, yet the lock stayed")
            try await rig.expectUnlocked(rig.tab)
            await rig.stop()
        }
    }

    @Test("navigations that bring back no filled document leave the lock alone: a reload of the filled page after it pushed an entry, a new page, a reload, and back and forward between pages with no secret",
          .runLimit(.minutes(2)))
    func otherNavigationsLeaveTheLockAlone() async throws {
        try await exclusive {
            let rig = try await rig()
            let webKitTab = try rig.engine.tab(rig.tab)
            // The filled page pushes an entry and reloads: a new document on the pushed item, released by its commit as before.
            try await rig.fill("Password", field: .password)
            _ = try await rig.page("history.pushState({}, '', location.pathname + '?step=password'); return null")
            let filled = webKitTab.fillLockState.engagements
            _ = try await rig.engine.navigate(rig.tab, to: .reload, timeout: .seconds(30))
            #expect(rig.view.url?.query == "step=password")
            #expect(webKitTab.fillLockState.engagements == filled, "the reload engaged the lock")
            #expect(!webKitTab.fillLockState.isHeld, "the reload's commit did not release the lock")
            #expect(try await rig.fieldsEmpty())
            try await rig.expectUnlocked(rig.tab)

            try await rig.read()
            try await rig.fill("Username", field: .username)
            try await rig.fill("Password", field: .password)
            _ = try await rig.engine.perform(.click(.ref(try rig.ref("Sign in"))), in: rig.tab, timeout: .seconds(20))
            // The submit's commit itself releases the lock, as before: no check runs here.
            let deadline = ContinuousClock.now + .seconds(15)
            while webKitTab.fillLockState.isHeld, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(50)) }
            #expect(!webKitTab.fillLockState.isHeld, "the submit's commit did not release the lock")
            let engagements = webKitTab.fillLockState.engagements
            let steps: [(String, NavigationTarget)] = [
                ("a new page", .url(rig.server.url(Self.nextPage + "?again"))),
                ("a reload", .reload),
                ("back to the page after the submit", .back),
                ("forward to the new page", .forward),
            ]
            for (label, target) in steps {
                _ = try await rig.engine.navigate(rig.tab, to: target, timeout: .seconds(30))
                #expect(webKitTab.fillLockState.engagements == engagements, "\(label) engaged the lock")
                #expect(!webKitTab.fillLockState.isHeld, "\(label) left the lock held")
                let body = try await rig.engine.read(rig.tab, as: .text, timeout: .seconds(20)).body
                #expect(body.contains("fx-signed-in"), "\(label): \(body.count) characters")
            }
            await rig.stop()
        }
    }

    @Test("a restored filled page that reloads is a new document: the reload's commit releases the lock and does not engage it again",
          .runLimit(.minutes(2)))
    func reloadOfRestoredPageReleases() async throws {
        try await exclusive {
            let rig = try await rig()
            let webKitTab = try rig.engine.tab(rig.tab)
            try await rig.stampDocument()
            try await rig.fill("Username", field: .username)
            try await rig.fill("Password", field: .password)
            try await rig.submitAndRead()
            _ = try await rig.engine.navigate(rig.tab, to: .back, timeout: .seconds(30))
            #expect(try await rig.documentOrigin() == .restored, "the page did not come from the back-forward cache")
            #expect(webKitTab.fillLockState.isHeld, "the restore did not engage the lock")
            let engagements = webKitTab.fillLockState.engagements
            // The same history item, a new document: released by the commit, as any next document releases it.
            _ = try await rig.engine.navigate(rig.tab, to: .reload, timeout: .seconds(30))
            #expect(!webKitTab.fillLockState.isHeld, "the reload's commit did not release the lock")
            #expect(webKitTab.fillLockState.engagements == engagements, "the reload engaged the lock again")
            #expect(try await rig.documentOrigin() == .reloaded)
            #expect(try await rig.fieldsEmpty())
            try await rig.expectUnlocked(rig.tab)
            await rig.stop()
        }
    }

    @Test("a restored page whose secret went where the registry could not follow stays locked, cleared fields or not, until the next document commits",
          .runLimit(.minutes(2)))
    func restoredUnregisteredFillKeepsTheLock() async throws {
        try await exclusive {
            let rig = try await rig()
            let webKitTab = try rig.engine.tab(rig.tab)
            try await rig.stampDocument()
            try await rig.fill("Username", field: .username)
            try await rig.fill("Password", field: .password)
            // As a secret fill into a field the private world could not reach records it (a uid line the read's join missed).
            rig.bridge.secretFillRecord.unregisteredGeneration = rig.bridge.commitGeneration
            try await rig.submitAndRead()
            _ = try await rig.engine.navigate(rig.tab, to: .back, timeout: .seconds(30))
            #expect(try await rig.documentOrigin() == .restored, "the page did not come from the back-forward cache")
            let lock = FillLock(tab: rig.tab)
            await rig.expectLocked(rig.tab, by: lock)
            try await rig.clear("Password")
            try await rig.clear("Username")
            #expect(try await rig.fieldsEmpty())
            #expect(try await rig.engine.fillLock(blocking: rig.tab) == lock, "the page cannot tell, so the lock must stay")
            // The next document releases it, as for the fill itself.
            _ = try await rig.engine.navigate(rig.tab, to: .forward, timeout: .seconds(30))
            #expect(!webKitTab.fillLockState.isHeld)
            let body = try await rig.engine.read(rig.tab, as: .text, timeout: .seconds(20)).body
            #expect(body.contains("fx-signed-in"))
            await rig.stop()
        }
    }

    private static func nextPopup(from events: AsyncStream<EngineEvent>, limit: Duration = .seconds(5)) async -> TabID? {
        await withTaskGroup(of: TabID?.self) { group in
            group.addTask {
                for await event in events { if case .tabOpened(let tab, _) = event { return tab } }
                return nil
            }
            group.addTask {
                try? await Task.sleep(for: limit)
                return nil
            }
            let first = await group.next() ?? nil
            group.cancelAll()
            return first
        }
    }
}
