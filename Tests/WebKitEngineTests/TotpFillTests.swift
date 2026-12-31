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

/// fill_totp's engine half (ofs-57v.9): `SecretFillRequest.oneTimeCode` through `WebKitEngine.fillSecret` on the fixture pages
/// `totp-single.html`, `totp-six-box.html` and `totp-frame.html`, served on `localhost` where the fixture provider's `totp`
/// item is. The provider runs on a fixed clock, so the code the page expects is known in the test and nothing waits for a
/// period to turn. The code is never printed: the page compares it as a call argument, and the tests check counts.
///
/// Each digit is one trusted keydown and one trusted keyup on the field (or the box), no paste, and the summary is `filled`
/// (or `filled, not verified` for a page that leaves at the last digit). A page that rejects the code fails `value not
/// accepted`; with no key-press route, or for a field inside a frame, the fill fails `input unavailable` and nothing is typed
/// (the code is never pasted). Every test ends with the invisibility and silence checks of `SecretFillTests`.
@MainActor
@Suite("fill_totp page tests", .serialized, .registryIsolated, .timeLimit(.hangBackstop))
struct TotpFillTests {
    init() { _ = NSApplication.shared }

    /// A clock that never moves: 10 s into a 30 s period.
    struct FixedClock: CredentialClock {
        func now() -> Duration { .zero }
        func sleep(until deadline: Duration) async throws {}
        func currentDate() -> Date { Date(timeIntervalSince1970: 1_700_000_010) }
    }

    @MainActor
    struct Rig {
        let engine: WebKitEngine
        let session: SessionID
        let tab: TabID
        let view: WKWebView
        let bridge: ReaderBridge
        let server: FixtureServer
        let other: FixtureServer
        let provider = FixtureCredentialProvider(clock: FixedClock())
        let menus = MenuWatch()
        let safetyNet = NativePopupSuppression.safetyNetCancellationCount
        let popovers = NativePopupSuppression.suppressedPopoverCount
        let suppressedMenus = NativePopupSuppression.suppressedMenuCount
        let clipboard = TextEntryTests.SystemClipboardWatch()

        var origin: CredentialOrigin { CredentialOrigin(scheme: "http", host: "localhost", port: Int(other.port))! }

        func url(_ page: String) -> URL { URL(string: "http://localhost:\(other.port)/\(page)")! }

        /// The code the fixture provider gives for the item at the fixed clock; page tests only compare it in the page.
        func code() async throws -> SecretValue {
            try await provider.oneTimeCode(for: CredentialItemID(rawValue: "fixture/totp"), boundTo: origin).code
        }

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

        func load(_ page: String) async throws {
            _ = try await engine.navigate(tab, to: .url(url(page)), timeout: .seconds(30))
            try await read()
        }

        func page(_ body: String, _ arguments: [String: Any] = [:], frame: WKFrameInfo? = nil) async throws -> Any? {
            try await view.callAsyncJavaScript(body, arguments: arguments, in: frame, contentWorld: .page)
        }

        /// The page accepts exactly the provider's code (a page test, so the fixture server's check is not involved).
        func expectTheCode() async throws {
            let expected = try await code().revealedString()
            _ = try await page("window.__totpExpect = expected", ["expected": expected])
        }

        /// `fillSecret` of the item's code at the line `name`.
        @discardableResult
        func type(at name: String, item: String = "fixture/totp") async throws -> ActionOutcome {
            try await engine.fillSecret(SecretFillRequest.oneTimeCode(target: .ref(try ref(name)), item: CredentialItemID(rawValue: item)),
                                        from: provider, in: tab, timeout: .seconds(30))
        }

        func failure(at name: String, item: String = "fixture/totp", sourceLocation: SourceLocation = #_sourceLocation) async -> EngineError? {
            do {
                let outcome = try await type(at: name, item: item)
                Issue.record("the fill went through: \(outcome.summary ?? "")", sourceLocation: sourceLocation)
                return nil
            } catch let error as EngineError {
                return error
            } catch {
                Issue.record("\(error)", sourceLocation: sourceLocation)
                return nil
            }
        }

        /// The page's record of keys: the event types, whether every one was trusted, the digits' boxes, and the pastes.
        func keys() async throws -> (types: [String], trusted: Bool, boxes: [Int], pastes: Int) {
            let record = try #require(try await page("return JSON.stringify(window.__totp)") as? String)
            let parsed = try #require(try JSONSerialization.jsonObject(with: Data(record.utf8)) as? [String: Any])
            let events = try #require(parsed["keys"] as? [[String: Any]])
            return (events.compactMap { $0["type"] as? String }, events.allSatisfy { $0["isTrusted"] as? Bool == true },
                    events.filter { $0["type"] as? String == "keydown" }.compactMap { $0["box"] as? Int }, parsed["pastes"] as? Int ?? -1)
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

    private func rig(_ page: String, router: InputRouter = .standard) async throws -> Rig {
        AppKitPatches.suppressAlertBeeps()
        let (server, other) = try await FixtureServer.startPair()
        let engine = WebKitEngine()
        engine.inputRouter = router
        let session = try await engine.createSession(SessionOptions(storage: .ephemeral))
        let tab = try await engine.openTab(in: session)
        let view = try engine.webView(of: tab)
        #expect(NativePopupSuppression.menuRoute != nil, "the product view has the popup suppression")
        view.configuration.userContentController.add(try await ReaderPage.fence())
        let rig = Rig(engine: engine, session: session, tab: tab, view: view, bridge: try engine.readerBridge(for: tab), server: server, other: other)
        try await rig.load(page)
        return rig
    }

    private func exclusive(_ body: () async throws -> Void) async throws {
        try await RegistrySwap.unstubbed {
            try #require(SPIRegistry.isUsable(.interactionByNode))
            try #require(SPIRegistry.isUsable(.interactionKeyPress))
            try await body()
        }
    }

    static let unavailable = EngineError.actionFailed("fill failed: input unavailable")

    // MARK: A single field

    @Test("a single code field takes one trusted keydown and keyup per digit, no paste, verified, summary filled, and the code is in no outcome",
          .runLimit(.minutes(2)))
    func single() async throws {
        try await exclusive {
            let rig = try await rig("totp-single.html")
            try await rig.expectTheCode()
            let outcome = try await rig.type(at: "Verification code")
            #expect(outcome.summary == ActionOutcome.filledSummary && outcome.route == .spi, "\(outcome.summary ?? "")")
            #expect(outcome.textEntry == TextEntryReport(entry: .perKey, target: .oneTimeCodeField, verified: true, fieldKind: .input),
                    "\(String(describing: outcome.textEntry))")
            let keys = try await rig.keys()
            #expect(keys.types.filter { $0 == "keydown" }.count == 6 && keys.types.filter { $0 == "keyup" }.count == 6, "\(keys.types)")
            #expect(keys.trusted, "every key event was trusted")
            #expect(keys.pastes == 0, "the code was pasted")
            let code = try await rig.code().revealedString()
            let held = try await rig.page("return document.getElementById('code').value === expected", ["expected": code]) as? Bool
            #expect(held == true, "the field holds the code")
            #expect(!String(describing: outcome).contains(code))
            // Obscured and marked, as every secret fill's field is; the fill lock holds until the page loads another document.
            await #expect(throws: EngineError.fillLocked(FillLock(tab: rig.tab))) {
                _ = try await rig.engine.read(rig.tab, as: .text, timeout: .seconds(20))
            }
            await rig.stop()
        }
    }

    @Test("a page that rejects the code at the last digit and clears the field fails as value not accepted, with nothing held",
          .runLimit(.minutes(2)))
    func rejected() async throws {
        try await exclusive {
            let rig = try await rig("totp-single.html?reject=1")
            try await rig.expectTheCode()
            let failure = await rig.failure(at: "Verification code")
            #expect(failure == .actionFailed("fill failed: value not accepted"), "\(String(describing: failure))")
            #expect(!String(describing: failure).contains(try await rig.code().revealedString()))
            #expect(try await rig.page("return document.getElementById('code').value.length") as? Int == 0)
            #expect(try await rig.keys().pastes == 0)
            await rig.stop()
        }
    }

    @Test("a page that submits itself at the last digit and loads another document ends filled, or filled, not verified: success either way",
          .runLimit(.minutes(2)))
    func autoSubmit() async throws {
        try await exclusive {
            let rig = try await rig("totp-single.html?auto=1")
            try await rig.expectTheCode()
            let outcome = try await rig.type(at: "Verification code")
            #expect([ActionOutcome.filledSummary, ActionOutcome.unverifiedFillSummary].contains(outcome.summary ?? ""), "\(outcome.summary ?? "")")
            var url = ""
            for _ in 0..<50 where !url.hasSuffix("verified=1") {
                try await Task.sleep(for: .milliseconds(100))
                url = (try? await rig.page("return location.search") as? String) ?? ""
            }
            #expect(url.hasSuffix("verified=1"), "the page took the code and moved on: \(url)")
            await rig.stop()
        }
    }

    // MARK: Six boxes

    @Test("a six-box code, reached from any box, is typed from the first: one trusted keydown and keyup per digit, the keydowns in boxes 0 to 5 in order",
          .runLimit(.minutes(2)))
    func sixBoxes() async throws {
        try await exclusive {
            for name in ["Digit 1", "Digit 4"] {
                let rig = try await rig("totp-six-box.html")
                try await rig.expectTheCode()
                let outcome = try await rig.type(at: name)
                #expect(outcome.summary == ActionOutcome.filledSummary, "\(name): \(outcome.summary ?? "")")
                #expect(outcome.textEntry == TextEntryReport(entry: .perKey, target: .oneTimeCodeGroup(boxes: 6), verified: true, fieldKind: .input),
                        "\(name): \(String(describing: outcome.textEntry))")
                let keys = try await rig.keys()
                #expect(keys.types == Array(repeating: ["keydown", "keyup"], count: 6).flatMap { $0 }, "\(name): \(keys.types)")
                // The keyup of a digit lands on the next box (the page moved the focus on input), so the order is read from the keydowns.
                #expect(keys.boxes == Array(0..<6), "\(name): typed from the first box: \(keys.boxes)")
                #expect(keys.trusted && keys.pastes == 0, "\(name)")
                let code = try await rig.code().revealedString()
                let joined = try await rig.page("return [...document.querySelectorAll('#verify-form input')].map(b => b.value).join('') === expected",
                                                ["expected": code]) as? Bool
                #expect(joined == true, "\(name): the boxes hold the code")
                await rig.stop()
            }
        }
    }

    @Test("a six-box page that rejects the code and clears the boxes fails as value not accepted", .runLimit(.minutes(2)))
    func sixBoxesRejected() async throws {
        try await exclusive {
            let rig = try await rig("totp-six-box.html?reject=1")
            try await rig.expectTheCode()
            let failure = await rig.failure(at: "Digit 1")
            #expect(failure == .actionFailed("fill failed: value not accepted"), "\(String(describing: failure))")
            await rig.stop()
        }
    }

    @Test("an empty fill into one box of six that hold a filled code clears every box and lets go of the lock; a group holding no secret loses only that box",
          .runLimit(.minutes(2)))
    func sixBoxesCleared() async throws {
        try await exclusive {
            let rig = try await rig("totp-six-box.html")
            try await rig.type(at: "Digit 1")
            let joined = "return [...document.querySelectorAll('#verify-form input')].map(b => b.value).join('').length"
            #expect(try await rig.page(joined) as? Int == 6)
            // The clear names box 4 only, as fill_totp's does when the agent gave that box (ofs-5uz.12).
            let cleared = try await rig.engine.perform(.fill(.ref(try rig.ref("Digit 4")), text: "", replacing: true), in: rig.tab,
                                                       timeout: .seconds(20))
            #expect(cleared.textEntry?.target == .oneTimeCodeGroup(boxes: 6), "\(String(describing: cleared.textEntry))")
            #expect(try await rig.page(joined) as? Int == 0, "every box is empty")
            #expect(try await rig.engine.fillLock(blocking: rig.tab) == nil, "nothing holds the lock")

            // Digits a person typed (no secret): an empty fill clears the one box, as before.
            _ = try await rig.page("document.querySelectorAll('#verify-form input').forEach((b, i) => { b.value = String(i); })")
            try await rig.read()
            _ = try await rig.engine.perform(.fill(.ref(try rig.ref("Digit 4")), text: "", replacing: true), in: rig.tab, timeout: .seconds(20))
            #expect(try await rig.page("return [...document.querySelectorAll('#verify-form input')].map(b => b.value).join('')") as? String == "01245")
            await rig.stop()
        }
    }

    // MARK: No key press

    @Test("with no key-press route the fill fails as input unavailable, and the code is never pasted", .runLimit(.minutes(2)))
    func noKeyPress() async throws {
        try await exclusive {
            for router in [InputRouter.withoutInteractionSPI, .scriptOnly] {
                for page in ["totp-single.html", "totp-six-box.html"] {
                    let rig = try await rig(page, router: router)
                    try await rig.expectTheCode()
                    let failure = await rig.failure(at: page == "totp-single.html" ? "Verification code" : "Digit 1")
                    #expect(failure == Self.unavailable, "\(page): \(String(describing: failure))")
                    let keys = try await rig.keys()
                    #expect(keys.types.isEmpty && keys.pastes == 0, "\(page): nothing was typed or pasted: \(keys)")
                    let length = try await rig.page("return [...document.querySelectorAll('input')].map(b => b.value).join('').length") as? Int
                    #expect(length == 0, "\(page): the field holds nothing")
                    await rig.stop()
                }
            }
        }
    }

    @Test("a code field inside a frame fails as input unavailable: no key press reaches it, and the code is never pasted", .runLimit(.minutes(2)))
    func inFrame() async throws {
        try await exclusive {
            let rig = try await rig("totp-frame.html")
            let held = try #require(rig.bridge.held)
            let line = try #require(held.lines.first { $0.name == "Verification code" && $0.ref != nil })
            let frame = held.frame(key: line.frameKey)?.info
            try await rig.page("window.__totpExpect = expected", ["expected": try await rig.code().revealedString()], frame: frame)
            let failure = await rig.failure(at: "Verification code")
            #expect(failure == Self.unavailable, "\(String(describing: failure))")
            let record = try await rig.page("return JSON.stringify(window.__totp)", frame: frame) as? String
            #expect(record == #"{"keys":[],"pastes":0,"submits":0}"#, "\(String(describing: record))")
            #expect(try await rig.page("return document.getElementById('code').value.length", frame: frame) as? Int == 0)
            await rig.stop()
        }
    }

    // MARK: Origins

    @Test("an item for another origin is refused before anything is typed, and the code never appears in a script source",
          .runLimit(.minutes(2)))
    func originAndSources() async throws {
        try await exclusive {
            let probe = try await rig("totp-single.html")
            let code = try await probe.code().revealedString()
            await probe.stop()
            let tally = SecretFillTests.SourceTally(values: [code])
            ScriptSourceTap.observer.withLock { $0 = { tally.see($0) } }
            defer { ScriptSourceTap.observer.withLock { $0 = nil } }

            let rig = try await rig("totp-single.html")
            try await rig.expectTheCode()
            let failure = await rig.failure(at: "Verification code", item: "fixture/login-a")
            #expect(failure == .actionFailed("fill failed: item not for this frame's origin"), "\(String(describing: failure))")
            #expect(try await rig.keys().types.isEmpty, "nothing was typed")
            let missing = await rig.failure(at: "Verification code", item: "fixture/login-a-missing")
            #expect(missing != nil)
            try await rig.type(at: "Verification code")
            let counts = tally.counts
            #expect(counts.sources > 5, "the tap saw \(counts.sources) sources")
            #expect(counts.hits == 0, "\(counts.hits) sources held the code")
            await rig.stop()
        }
    }
}
