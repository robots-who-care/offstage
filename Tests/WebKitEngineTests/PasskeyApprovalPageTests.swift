import AppKit
import CryptoKit
import Credentials
import Foundation
import MCPTools
import OffstageEngine
import SPIGuard
import Synchronization
import Testing
import WebKit
@_spi(Check) @testable import WebKitEngine

/// Whether a rig's approval sees every session paused, as the app's pause switch says.
private final class PasskeyPauseSwitch: Sendable {
    private let paused = Mutex(false)
    var isOn: Bool { paused.withLock { $0 } }
    func set(_ on: Bool) { paused.withLock { $0 = on } }
}

/// Never locked: the session's own lock state is not read, since the Mac may be locked while tests run.
private struct Unlocked: ScreenLockChecking {
    func isScreenLocked() -> Bool { false }
}

/// Agent-owned passkeys with the persistent store and the person's approval (ofs-0y0.19), in hidden product tabs fenced to
/// loopback: the vault over in-memory items and software keys (no test touches the Keychain or the Secure Enclave), the
/// app's `PersonApprovals` behind `PasskeyPersonApproval`, answered here as the menu would. A page registers and signs in
/// only after an allow; a denial and the time limit refuse; Allow for This Session covers the next sign-in; a removed
/// passkey no longer signs; a new vault over the same items (a relaunch) signs on. No answer the page gets carries key
/// material. Each test ends by checking that no window of this process was visible and that the app never became active.
@MainActor
@Suite("Agent-owned passkeys with approval in hidden tabs", .serialized, .registryIsolated, .timeLimit(.hangBackstop))
struct PasskeyApprovalPageTests {
    init() { _ = NSApplication.shared }

    nonisolated static let scope = "0f6b2c8e-1111-4a5b-9c3d-000000000001"
    nonisolated static let session = "claude-passkeys"

    @MainActor
    struct Rig {
        let engine: WebKitEngine
        let session: SessionID
        let tab: TabID
        let server: FixtureServer
        let approvals: PersonApprovals
        let items: InMemoryPasskeyItems
        let vault: PasskeyVault

        var view: WKWebView { try! engine.webView(of: tab) }
        var origin: String { "http://localhost:\(server.port)" }

        func load() async throws {
            _ = try await engine.navigate(tab, to: .url(URL(string: "\(origin)/\(PasskeyShimTests.mainPage)")!), timeout: .seconds(30))
        }

        func page(_ body: String, _ arguments: [String: Any]) async throws -> [String: Any] {
            try await view.callAsyncJavaScript(body, arguments: arguments, in: nil, contentWorld: .page) as? [String: Any] ?? [:]
        }

        func register() async throws -> [String: Any] {
            try await page(PasskeyShimTests.register, ["rpId": NSNull(), "challenge": WebAuthnEncoding.base64URL(Data(repeating: 7, count: 32))])
        }

        func signIn(challenge: UInt8 = 9) async throws -> [String: Any] {
            try await page(PasskeyShimTests.signIn, ["rpId": NSNull(), "allow": NSNull(),
                                                     "challenge": WebAuthnEncoding.base64URL(Data(repeating: challenge, count: 32))])
        }

        /// Runs `call` while answering the question it raises with `choice` (nil: nobody answers); returns the page's answer
        /// and the question asked (nil when none was asked within `within`).
        func answering(_ choice: ApprovalChoice?, within: Duration = .seconds(10),
                       _ call: @escaping @MainActor () async throws -> [String: Any]) async throws -> ([String: Any], PendingApproval?) {
            // The page's answer crosses the task as JSON, which is Sendable.
            let task = Task { @MainActor in try JSONSerialization.data(withJSONObject: try await call()) }
            var question: PendingApproval?
            let clock = ContinuousClock()
            let deadline = clock.now + within
            while clock.now < deadline {
                if let pending = approvals.pending().first {
                    question = pending
                    break
                }
                try await Task.sleep(for: .milliseconds(10))
            }
            if let question, let choice { #expect(approvals.answer(question.id, with: choice), "\(choice) was offered") }
            let answer = try JSONSerialization.jsonObject(with: try await task.value) as? [String: Any] ?? [:]
            return (answer, question)
        }

        /// Passkey notices of the session, taken as a reply takes them, until `count` have come or 5 s pass (a step reaches
        /// the session through the main queue, so it can land just after the page's answer).
        func passkeyNotices(count: Int = 1) async throws -> [PasskeyNotice] {
            var found: [PasskeyNotice] = []
            let clock = ContinuousClock()
            let deadline = clock.now + .seconds(5)
            while found.count < count, clock.now < deadline {
                for case .passkey(let step) in try await engine.takePageNotices(in: session).events { found.append(step) }
                if found.count < count { try await Task.sleep(for: .milliseconds(10)) }
            }
            return found
        }

        func stop(sourceLocation: SourceLocation = #_sourceLocation) async {
            try? await engine.closeTab(tab)
            server.stop()
            #expect(ReaderPage.noWindowVisible, "a window of the test process was visible", sourceLocation: sourceLocation)
            #expect(!NSApp.isActive, sourceLocation: sourceLocation)
        }
    }

    private func rig(items: InMemoryPasskeyItems = InMemoryPasskeyItems(), approvals: PersonApprovals = PersonApprovals(),
                     pause: PasskeyPauseSwitch = PasskeyPauseSwitch()) async throws -> Rig {
        AppKitPatches.suppressAlertBeeps()
        let server = try await FixtureServer.start()
        FixtureServer.inlinePages.withLock { $0[PasskeyShimTests.mainPage] = PasskeyShimTests.mainHTML }
        do {
            let vault = PasskeyVault(items: items, keys: PasskeyKeys.software, screenLock: Unlocked())
            let engine = WebKitEngine()
            engine.passkeys = { _, _ in
                PasskeyAuthenticator(store: vault.store(scope: Self.scope),
                                     approval: PasskeyPersonApproval(approver: approvals, session: { Self.session },
                                                                     isPaused: { pause.isOn }))
            }
            let session = try await engine.createSession(SessionOptions(storage: .ephemeral))
            let tab = try await engine.openTab(in: session)
            try engine.webView(of: tab).configuration.userContentController.add(try await ReaderPage.fence())
            return Rig(engine: engine, session: session, tab: tab, server: server, approvals: approvals, items: items, vault: vault)
        } catch {
            server.stop()
            throw error
        }
    }

    private static func data(_ value: Any?) throws -> Data {
        try #require((value as? String).flatMap(WebAuthnEncoding.data(base64URL:)))
    }

    private static func key(of registration: [String: Any], origin: String) throws -> P256.Signing.PublicKey {
        try TestRelyingParty.checkClientData(try data(registration["clientDataJSON"]), type: "webauthn.create",
                                             challenge: Data(repeating: 7, count: 32), origin: origin)
        return try TestRelyingParty.verifyAttestation(try data(registration["attestationObject"]), credentialID: try data(registration["rawId"]),
                                                      rpID: "localhost", publicKeyDER: try data(registration["publicKey"])).publicKey
    }

    private static func count(of signIn: [String: Any], key: P256.Signing.PublicKey, origin: String, challenge: UInt8 = 9) throws -> UInt32 {
        try TestRelyingParty.verifyAssertion(clientDataJSON: try data(signIn["clientDataJSON"]), authenticatorData: try data(signIn["authenticatorData"]),
                                             signature: try data(signIn["signature"]), publicKey: key, rpID: "localhost",
                                             challenge: Data(repeating: challenge, count: 32), origin: origin)
    }

    /// Every spelling of a stored key, to show none reached the page.
    private static func secretSpellings(_ items: InMemoryPasskeyItems) -> [String] {
        items.items.values.flatMap { [WebAuthnEncoding.base64URL($0.secret), $0.secret.base64EncodedString()] }
    }

    // MARK: Approve

    @Test("registering asks Allow Once or Deny and signing in asks again; with each allowed, both answers verify and are stored",
          .runLimit(.minutes(1)))
    func approveRegisterAndSignIn() async throws {
        let rig = try await rig()
        try await rig.load()
        let (registration, created) = try await rig.answering(.allowOnce) { try await rig.register() }
        #expect(registration["error"] == nil, "\(registration)")
        let question = try #require(created)
        #expect(question.request.prompt == "Create a passkey for localhost?")
        #expect(question.request.choices == [.allowOnce, .deny])
        #expect(question.request.session == Self.session)
        let key = try Self.key(of: registration, origin: rig.origin)
        #expect(rig.items.items.count == 1)

        let (signIn, asked) = try await rig.answering(.allowOnce) { try await rig.signIn() }
        #expect(signIn["error"] == nil, "\(signIn)")
        #expect(asked?.request.prompt == "Sign in to localhost with the agent's passkey?")
        #expect(asked?.request.choices == [.allowOnce, .allowForSession, .deny])
        #expect(try Self.count(of: signIn, key: key, origin: rig.origin) == 1)
        #expect(try await rig.vault.store(scope: Self.scope).credentials(relyingPartyID: "localhost").first?.signCount == 1, "the count was kept")

        let answers = String(describing: registration) + String(describing: signIn)
        #expect(!Self.secretSpellings(rig.items).contains { answers.contains($0) }, "key material reached the page")
        await rig.stop()
    }

    // MARK: Refuse

    @Test("a denied registration is NotAllowedError and stores nothing; a denied sign-in signs nothing", .runLimit(.minutes(1)))
    func deny() async throws {
        let rig = try await rig()
        try await rig.load()
        let (refused, question) = try await rig.answering(.deny) { try await rig.register() }
        #expect(question != nil)
        #expect(refused["error"] as? String == "NotAllowedError", "\(refused)")
        #expect((refused["message"] as? String)?.contains("not approved") == true, "\(refused)")
        #expect(rig.items.items.isEmpty)

        let (registration, _) = try await rig.answering(.allowOnce) { try await rig.register() }
        #expect(registration["error"] == nil, "\(registration)")
        let (signIn, _) = try await rig.answering(.deny) { try await rig.signIn() }
        #expect(signIn["error"] as? String == "NotAllowedError", "\(signIn)")
        #expect(try await rig.vault.store(scope: Self.scope).credentials(relyingPartyID: "localhost").first?.signCount == 0, "nothing was signed")
        await rig.stop()
    }

    @Test("a question nobody answers ends at the time limit with NotAllowedError, and leaves the menu", .runLimit(.minutes(1)))
    func timeOut() async throws {
        let rig = try await rig(approvals: PersonApprovals(timeLimit: .milliseconds(400)))
        try await rig.load()
        let started = ContinuousClock.now
        let (refused, question) = try await rig.answering(nil) { try await rig.register() }
        #expect(question != nil, "the question was asked")
        #expect(refused["error"] as? String == "NotAllowedError", "\(refused)")
        #expect(ContinuousClock.now - started < .seconds(10))
        #expect(rig.approvals.pending().isEmpty)
        #expect(rig.items.items.isEmpty)
        await rig.stop()
    }

    // MARK: Notices to the agent (ofs-5uz.34)

    @Test("a request that waits is said once on the next reply, its outcome once after, with the site and nothing of the key",
          .runLimit(.minutes(1)))
    func noticesWaitingThenOutcome() async throws {
        let rig = try await rig()
        try await rig.load()
        // Waiting: asked, nobody answered yet.
        let pending = Task { @MainActor in try JSONSerialization.data(withJSONObject: try await rig.register()) }
        var question: PendingApproval?
        for _ in 0..<1000 where question == nil {
            question = rig.approvals.pending().first
            if question == nil { try await Task.sleep(for: .milliseconds(10)) }
        }
        let waiting = try await rig.passkeyNotices()
        #expect(waiting.map(\.phase) == [.waiting], "\(waiting)")
        #expect(waiting.first?.relyingPartyID == "localhost" && waiting.first?.action == .create && waiting.first?.tab == rig.tab)
        let lines = PageNoticeText.notices(for: PageNotices(events: waiting.map { .passkey($0) }), actingOn: rig.tab)
        #expect(lines.first?.line.contains("waiting for the person's approval in Offstage's menu bar menu") == true)
        #expect(lines.first?.pageText?.contains("localhost") == true)
        // Not repeated: nothing more until the outcome.
        #expect(try await rig.engine.takePageNotices(in: rig.session).events.isEmpty)

        rig.approvals.answer(try #require(question).id, with: .deny)
        _ = try await pending.value
        let denied = try await rig.passkeyNotices()
        #expect(denied.map(\.phase) == [.ended(.denied)], "\(denied)")
        #expect(try await rig.passkeyNotices(count: 1).isEmpty, "the outcome is said once")
        await rig.stop()
    }

    @Test("an outcome that comes before any reply replaces its waiting notice: created, signed in, denied, timed out, paused, no passkey",
          .runLimit(.minutes(1)))
    func noticesOutcomes() async throws {
        let pause = PasskeyPauseSwitch()
        let approvals = PersonApprovals(timeLimit: .seconds(2), isPaused: { pause.isOn })
        let rig = try await rig(approvals: approvals, pause: pause)
        try await rig.load()

        // No passkey yet: a sign-in is refused before anybody is asked.
        _ = try await rig.answering(nil, within: .milliseconds(200)) { try await rig.signIn() }
        #expect(try await rig.passkeyNotices().map(\.phase) == [.ended(.noPasskey)])

        let (registration, _) = try await rig.answering(.allowOnce) { try await rig.register() }
        #expect(registration["error"] == nil, "\(registration)")
        #expect(try await rig.passkeyNotices().map(\.phase) == [.ended(.created)], "no waiting notice is left behind")

        let (signIn, _) = try await rig.answering(.allowOnce) { try await rig.signIn() }
        #expect(signIn["error"] == nil, "\(signIn)")
        let signed = try await rig.passkeyNotices()
        #expect(signed.map(\.phase) == [.ended(.signedIn)] && signed.first?.action == .signIn, "\(signed)")

        _ = try await rig.answering(.deny) { try await rig.signIn() }
        #expect(try await rig.passkeyNotices().map(\.phase) == [.ended(.denied)])

        _ = try await rig.answering(nil, within: .seconds(5)) { try await rig.signIn() }
        #expect(try await rig.passkeyNotices().map(\.phase) == [.ended(.timedOut)])

        pause.set(true)
        approvals.pauseBegan()
        _ = try await rig.answering(nil, within: .milliseconds(200)) { try await rig.signIn() }
        #expect(try await rig.passkeyNotices().map(\.phase) == [.ended(.paused)])

        // Whatever the notices say, no credential ID, user handle or key is in them.
        let spelled = String(describing: signed) + String(describing: registration["rawId"] ?? "")
        #expect(!Self.secretSpellings(rig.items).contains { spelled.contains($0) })
        await rig.stop()
    }

    @Test("a click on the loopback fixture page that starts a request shows on the session's next notices, then its outcome",
          .runLimit(.minutes(1)))
    func noticesOnFixturePage() async throws {
        let rig = try await rig()
        _ = try await rig.engine.navigate(rig.tab, to: .url(URL(string: "\(rig.origin)/passkey.html")!), timeout: .seconds(30))
        _ = try await rig.page("document.getElementById('register').click(); return {};", [:])
        var question: PendingApproval?
        for _ in 0..<1000 where question == nil {
            question = rig.approvals.pending().first
            if question == nil { try await Task.sleep(for: .milliseconds(10)) }
        }
        #expect(try await rig.passkeyNotices().map(\.phase) == [.waiting])
        rig.approvals.answer(try #require(question).id, with: .allowOnce)
        #expect(try await rig.passkeyNotices().map(\.phase) == [.ended(.created)])
        await rig.stop()
    }

    // MARK: Allow for the session, removal, relaunch

    @Test("Allow for This Session covers the next sign-in to the site without a question, and counts go on", .runLimit(.minutes(1)))
    func allowForSessionReused() async throws {
        let rig = try await rig()
        try await rig.load()
        let (registration, _) = try await rig.answering(.allowOnce) { try await rig.register() }
        let key = try Self.key(of: registration, origin: rig.origin)
        let (first, asked) = try await rig.answering(.allowForSession) { try await rig.signIn() }
        #expect(asked != nil)
        #expect(try Self.count(of: first, key: key, origin: rig.origin) == 1)
        let (second, again) = try await rig.answering(nil, within: .milliseconds(300)) { try await rig.signIn(challenge: 5) }
        #expect(again == nil, "no question the second time")
        #expect(try Self.count(of: second, key: key, origin: rig.origin, challenge: 5) == 2)
        // Creating still asks.
        let (_, creating) = try await rig.answering(.deny) { try await rig.register() }
        #expect(creating?.request.choices == [.allowOnce, .deny])
        await rig.stop()
    }

    @Test("a pause refuses a sign-in that Allow for This Session covers: NotAllowedError, no question, nothing signed",
          .runLimit(.minutes(1)))
    func pauseRefusesAllowedSignIn() async throws {
        let pause = PasskeyPauseSwitch()
        let approvals = PersonApprovals(isPaused: { pause.isOn })
        let rig = try await rig(approvals: approvals, pause: pause)
        try await rig.load()
        let (registration, _) = try await rig.answering(.allowOnce) { try await rig.register() }
        #expect(registration["error"] == nil, "\(registration)")
        let (first, asked) = try await rig.answering(.allowForSession) { try await rig.signIn() }
        #expect(first["error"] == nil && asked != nil, "\(first)")

        pause.set(true)
        approvals.pauseBegan()
        let (refused, question) = try await rig.answering(nil, within: .milliseconds(300)) { try await rig.signIn(challenge: 5) }
        #expect(refused["error"] as? String == "NotAllowedError", "\(refused)")
        #expect(question == nil, "a paused app asks nobody")
        #expect(try await rig.vault.store(scope: Self.scope).credentials(relyingPartyID: "localhost").first?.signCount == 1, "nothing was signed")
        await rig.stop()
    }

    @Test("a passkey removed from the store no longer signs: the page gets NotAllowedError and no question is asked",
          .runLimit(.minutes(1)))
    func removedPasskeyNoLongerSigns() async throws {
        let rig = try await rig()
        try await rig.load()
        let (registration, _) = try await rig.answering(.allowOnce) { try await rig.register() }
        #expect(registration["error"] == nil, "\(registration)")
        #expect(try await rig.vault.removeSite("localhost", scope: Self.scope) == 1)
        let (signIn, asked) = try await rig.answering(.allowOnce, within: .milliseconds(300)) { try await rig.signIn() }
        #expect(signIn["error"] as? String == "NotAllowedError", "\(signIn)")
        #expect((signIn["message"] as? String)?.contains("holds no passkey for localhost") == true, "\(signIn)")
        #expect(asked == nil, "nothing to sign with, so nobody is asked")
        await rig.stop()
    }

    // MARK: The e2e fixture

    /// Clicks `button` on harness/fixtures/pages/passkey.html (a page-world click: same-origin, no activation needed) and
    /// answers the question with `choice`; returns the status line once it leaves `previous`.
    private func press(_ button: String, on rig: Rig, answering choice: ApprovalChoice?, previous: String) async throws -> String {
        let (_, _) = try await rig.answering(choice, within: choice == nil ? .milliseconds(300) : .seconds(10)) {
            try await rig.page("document.getElementById(id).click(); return {};", ["id": button])
        }
        for _ in 0..<500 {
            let line = try await rig.page("return { text: document.getElementById('msg').textContent };", [:])["text"] as? String ?? ""
            if line != previous { return line }
            try await Task.sleep(for: .milliseconds(10))
        }
        return previous
    }

    @Test("the e2e fixture page verifies its own registration and sign-ins as a relying party (WebCrypto ES256, counts rising)",
          .runLimit(.minutes(1)))
    func fixturePageVerifies() async throws {
        let rig = try await rig()
        _ = try await rig.engine.navigate(rig.tab, to: .url(URL(string: "\(rig.origin)/passkey.html")!), timeout: .seconds(30))
        #expect(try await press("register", on: rig, answering: .allowOnce, previous: "fx-ready") == "fx-registered")
        #expect(try await press("sign-in", on: rig, answering: .allowForSession, previous: "fx-registered") == "fx-signed-in 1")
        #expect(try await press("sign-in", on: rig, answering: nil, previous: "fx-signed-in 1") == "fx-signed-in 2", "no question the second time")
        let state = try await rig.page("return window.__passkey;", [:])
        #expect(state["checks"] as? [String] == ["registration verified", "sign-in 1 verified", "sign-in 2 verified"], "\(state)")
        #expect((state["errors"] as? [Any])?.isEmpty == true, "\(state)")
        #expect(try await press("register", on: rig, answering: .deny, previous: "fx-signed-in 2")
                == "fx-error NotAllowedError: The passkey request was not approved.")
        await rig.stop()
    }

    @Test("a new vault over the same items, as after a relaunch, signs in with the passkey made before", .runLimit(.minutes(1)))
    func survivesRelaunch() async throws {
        let items = InMemoryPasskeyItems()
        let first = try await rig(items: items)
        try await first.load()
        let (registration, _) = try await first.answering(.allowOnce) { try await first.register() }
        let key = try Self.key(of: registration, origin: first.origin)
        await first.stop()

        let second = try await rig(items: items)
        try await second.load()
        let (signIn, _) = try await second.answering(.allowOnce) { try await second.signIn() }
        #expect(signIn["error"] == nil, "\(signIn)")
        #expect(try Self.count(of: signIn, key: key, origin: second.origin) == 1)
        await second.stop()
    }
}
