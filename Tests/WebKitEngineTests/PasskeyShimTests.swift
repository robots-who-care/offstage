import AppKit
import CryptoKit
import Credentials
import Foundation
import OffstageEngine
import SPIGuard
import Testing
import WebKit
@_spi(Check) @testable import WebKitEngine

/// The agent-owned passkey shim (ofs-0y0.18) in hidden product tabs fenced to loopback, answering from an in-memory key
/// store: a page registers and signs in, and the answers verify as a relying party checks them (its own CBOR reader and
/// CryptoKit); the relying party ID rules; frames (same-origin, cross-origin without and with the permissions policy, a
/// sandboxed frame); a page that forges its origin; the page-visible shapes (native-looking functions, no `window.webkit`,
/// availability checks); abort, conditional mediation and option errors; where the shim is installed. Inline pages on a
/// fixture server; no window is shown and no test writes a file. No request reaches WebKit's own WebAuthn: every call made
/// here carries `publicKey`, which the shim answers. Each test ends by checking that no window of this process was visible
/// and that the app never became active.
@MainActor
@Suite("Agent-owned passkeys in hidden tabs", .serialized, .registryIsolated, .timeLimit(.hangBackstop))
struct PasskeyShimTests {
    init() { _ = NSApplication.shared }

    static let mainPage = "passkeys-main.html"
    static let mainHTML = "<!doctype html><meta charset=\"utf-8\"><title>Passkeys</title><p>passkey fixture</p>"

    /// Page-world helpers every script below starts with.
    static let helpers = """
        const b64 = (buffer) => {
          const bytes = new Uint8Array(buffer);
          let text = '';
          for (const byte of bytes) text += String.fromCharCode(byte);
          return btoa(text).replace(/\\+/g, '-').replace(/\\//g, '_').replace(/=+$/, '');
        };
        const unb64 = (text) => {
          const raw = atob(text.replace(/-/g, '+').replace(/_/g, '/') + '==='.slice((text.length + 3) % 4));
          return Uint8Array.from(raw, (c) => c.charCodeAt(0));
        };
        const failure = (error) => ({ error: error && error.name, message: error && error.message });
        """

    /// Registers `agent@fixture.test` (user handle 1 2 3 4) with `challenge`, naming `rpId` unless it is null.
    static let register = helpers + """
        try {
          const credential = await navigator.credentials.create({ publicKey: {
            rp: rpId === null ? { name: 'Fixture' } : { name: 'Fixture', id: rpId },
            user: { id: new Uint8Array([1, 2, 3, 4]), name: 'agent@fixture.test', displayName: 'Agent' },
            challenge: unb64(challenge),
            pubKeyCredParams: [{ type: 'public-key', alg: -7 }, { type: 'public-key', alg: -257 }],
            authenticatorSelection: { residentKey: 'required', userVerification: 'required' },
            attestation: 'direct',
            extensions: { credProps: true },
          } });
          return {
            id: credential.id, rawId: b64(credential.rawId), type: credential.type,
            isPublicKeyCredential: credential instanceof PublicKeyCredential,
            isAttestationResponse: credential.response instanceof AuthenticatorAttestationResponse,
            attachment: credential.authenticatorAttachment,
            clientDataJSON: b64(credential.response.clientDataJSON),
            attestationObject: b64(credential.response.attestationObject),
            authenticatorData: b64(credential.response.getAuthenticatorData()),
            publicKey: b64(credential.response.getPublicKey()),
            algorithm: credential.response.getPublicKeyAlgorithm(),
            transports: credential.response.getTransports(),
            extensions: credential.getClientExtensionResults(),
            json: JSON.stringify(credential),
          };
        } catch (error) { return failure(error); }
        """

    /// Signs in with `challenge`, naming `rpId` unless it is null and allowing only `allow` unless it is null.
    static let signIn = helpers + """
        try {
          const credential = await navigator.credentials.get({ publicKey: Object.assign(
            { challenge: unb64(challenge), userVerification: 'required' },
            rpId === null ? {} : { rpId },
            allow === null ? {} : { allowCredentials: [{ type: 'public-key', id: unb64(allow) }] }) });
          return {
            id: credential.id, rawId: b64(credential.rawId), type: credential.type,
            isPublicKeyCredential: credential instanceof PublicKeyCredential,
            isAssertionResponse: credential.response instanceof AuthenticatorAssertionResponse,
            clientDataJSON: b64(credential.response.clientDataJSON),
            authenticatorData: b64(credential.response.authenticatorData),
            signature: b64(credential.response.signature),
            userHandle: b64(credential.response.userHandle),
            json: JSON.stringify(credential),
          };
        } catch (error) { return failure(error); }
        """

    @MainActor
    struct Rig {
        let engine: WebKitEngine
        let session: SessionID
        let tab: TabID
        let server: FixtureServer
        let store: InMemoryPasskeyKeyStore

        var view: WKWebView { try! engine.webView(of: tab) }
        var port: UInt16 { server.port }
        var localhostOrigin: String { "http://localhost:\(port)" }
        var addressOrigin: String { "http://127.0.0.1:\(port)" }

        func load(_ origin: String, _ page: String) async throws {
            _ = try await engine.navigate(tab, to: .url(URL(string: "\(origin)/\(page)")!), timeout: .seconds(30))
        }

        /// Runs `body` in the page world of `frame` (the main frame when nil) and returns its object.
        func page(_ body: String, _ arguments: [String: Any] = [:], in frame: WKFrameInfo? = nil) async throws -> [String: Any] {
            let value = try await view.callAsyncJavaScript(body, arguments: arguments, in: frame, contentWorld: .page)
            return value as? [String: Any] ?? [:]
        }

        func register(rpID: String? = nil, challenge: Data = Data(repeating: 7, count: 32), in frame: WKFrameInfo? = nil) async throws -> [String: Any] {
            try await page(PasskeyShimTests.register, ["rpId": rpID ?? NSNull(), "challenge": WebAuthnEncoding.base64URL(challenge)], in: frame)
        }

        func signIn(rpID: String? = nil, allow: String? = nil, challenge: Data = Data(repeating: 9, count: 32),
                    in frame: WKFrameInfo? = nil) async throws -> [String: Any] {
            try await page(PasskeyShimTests.signIn, ["rpId": rpID ?? NSNull(), "allow": allow ?? NSNull(),
                                                     "challenge": WebAuthnEncoding.base64URL(challenge)], in: frame)
        }

        /// The session's passkey notices, taken as a reply takes them, until one ends with `result` or 5 s pass.
        func passkeyNotices(endingWith result: PasskeyNotice.Result) async throws -> [PasskeyNotice] {
            var found: [PasskeyNotice] = []
            let clock = ContinuousClock()
            let deadline = clock.now + .seconds(5)
            while !found.contains(where: { $0.phase == .ended(result) }), clock.now < deadline {
                for case .passkey(let step) in try await engine.takePageNotices(in: session).events { found.append(step) }
                if !found.contains(where: { $0.phase == .ended(result) }) { try await Task.sleep(for: .milliseconds(10)) }
            }
            return found
        }

        /// Expects the agent's notice of a refusal the page read only as the generic text (ofs-wgr): the action and the
        /// reason's category, with the frame's host as the site when given.
        func expectRefusalNotice(_ result: PasskeyNotice.Result, action: PasskeyNotice.Action, site: String? = nil,
                                 sourceLocation: SourceLocation = #_sourceLocation) async throws {
            let notices = try await passkeyNotices(endingWith: result)
            let refusal = notices.last { $0.phase == .ended(result) }
            #expect(refusal?.action == action, "\(notices)", sourceLocation: sourceLocation)
            if let site { #expect(refusal?.relyingPartyID == site, "\(notices)", sourceLocation: sourceLocation) }
        }

        /// The frame at `position` in the reader's breadth-first list (1: the first frame below the main frame).
        func subframe(_ position: Int = 1) async throws -> WKFrameInfo {
            let frames = try await ReaderFrames(webView: view).enumerate().frames
            #expect(frames.count > position, "\(frames.map(\.origin))")
            return try #require(frames.count > position ? frames[position].info : nil)
        }

        func stop(sourceLocation: SourceLocation = #_sourceLocation) async {
            for summary in (try? await engine.tabs(in: session)) ?? [] { try? await engine.closeTab(summary.tab) }
            server.stop()
            #expect(ReaderPage.noWindowVisible, "a window of the test process was visible", sourceLocation: sourceLocation)
            #expect(!NSApp.isActive, sourceLocation: sourceLocation)
        }
    }

    private func rig(passkeys: Bool = true, approval: any PasskeyApproving = AutomaticPasskeyApproval(),
                     pages: [String: String] = [:]) async throws -> Rig {
        AppKitPatches.suppressAlertBeeps()
        let server = try await FixtureServer.start()
        let port = server.port
        FixtureServer.inlinePages.withLock {
            $0[Self.mainPage] = Self.mainHTML
            for (name, html) in pages { $0[name] = html.replacingOccurrences(of: "PORT", with: String(port)) }
        }
        do {
            let store = InMemoryPasskeyKeyStore()
            let engine = WebKitEngine()
            if passkeys {
                let authenticator = PasskeyAuthenticator(store: store, approval: approval)
                engine.passkeys = { _, _ in authenticator }
            }
            let session = try await engine.createSession(SessionOptions(storage: .ephemeral))
            let tab = try await engine.openTab(in: session)
            try engine.webView(of: tab).configuration.userContentController.add(try await ReaderPage.fence())
            return Rig(engine: engine, session: session, tab: tab, server: server, store: store)
        } catch {
            server.stop()
            throw error
        }
    }

    private static func data(_ value: Any?) throws -> Data {
        try #require((value as? String).flatMap(WebAuthnEncoding.data(base64URL:)))
    }

    /// Checks a registration answer as a relying party does and returns its key.
    private static func verifiedKey(_ answer: [String: Any], origin: String, rpID: String = "localhost",
                                    challenge: Data = Data(repeating: 7, count: 32)) throws -> P256.Signing.PublicKey {
        try TestRelyingParty.checkClientData(try data(answer["clientDataJSON"]), type: "webauthn.create", challenge: challenge, origin: origin)
        return try TestRelyingParty.verifyAttestation(try data(answer["attestationObject"]), credentialID: try data(answer["rawId"]), rpID: rpID,
                                                      publicKeyDER: try data(answer["publicKey"])).publicKey
    }

    /// Checks a sign-in answer as a relying party does and returns its sign count.
    private static func verifiedCount(_ answer: [String: Any], key: P256.Signing.PublicKey, origin: String, rpID: String = "localhost",
                                      challenge: Data = Data(repeating: 9, count: 32)) throws -> UInt32 {
        try TestRelyingParty.verifyAssertion(clientDataJSON: try data(answer["clientDataJSON"]), authenticatorData: try data(answer["authenticatorData"]),
                                             signature: try data(answer["signature"]), publicKey: key, rpID: rpID, challenge: challenge, origin: origin)
    }

    // MARK: Register and sign in

    @Test("a page registers a passkey and signs in with it, and both answers verify as a relying party checks them", .runLimit(.minutes(1)))
    func registerThenSignIn() async throws {
        let rig = try await rig()
        try await rig.load(rig.localhostOrigin, Self.mainPage)
        let registration = try await rig.register()
        #expect(registration["error"] == nil, "\(registration)")
        #expect(registration["type"] as? String == "public-key")
        #expect(registration["isPublicKeyCredential"] as? Bool == true)
        #expect(registration["isAttestationResponse"] as? Bool == true)
        #expect(registration["attachment"] as? String == "platform")
        #expect(registration["algorithm"] as? Int == -7)
        #expect(registration["transports"] as? [String] == ["internal"])
        #expect((registration["extensions"] as? [String: Any])?["credProps"] as? [String: Bool] == ["rk": true])
        #expect(registration["id"] as? String == registration["rawId"] as? String)
        let key = try Self.verifiedKey(registration, origin: rig.localhostOrigin)
        let jsonText = try #require(registration["json"] as? String)
        let json = try #require(try JSONSerialization.jsonObject(with: Data(jsonText.utf8)) as? [String: Any])
        #expect(json["id"] as? String == registration["id"] as? String)
        #expect((json["response"] as? [String: Any])?["attestationObject"] as? String == registration["attestationObject"] as? String)
        #expect(rig.store.allRecords.map(\.relyingPartyID) == ["localhost"])

        let credentialID = try #require(registration["id"] as? String)
        let first = try await rig.signIn(allow: credentialID)
        #expect(first["error"] == nil, "\(first)")
        #expect(first["isPublicKeyCredential"] as? Bool == true)
        #expect(first["isAssertionResponse"] as? Bool == true)
        #expect(first["id"] as? String == credentialID)
        #expect(first["userHandle"] as? String == "AQIDBA", "the user handle 1 2 3 4")
        #expect(try Self.verifiedCount(first, key: key, origin: rig.localhostOrigin) == 1)

        // Discoverable: no allowCredentials, and the RP ID named.
        let second = try await rig.signIn(rpID: "localhost", challenge: Data(repeating: 3, count: 32))
        #expect(second["id"] as? String == credentialID, "\(second)")
        #expect(try Self.verifiedCount(second, key: key, origin: rig.localhostOrigin, challenge: Data(repeating: 3, count: 32)) == 2)
        let clientData = try TestRelyingParty.clientData(try Self.data(second["clientDataJSON"]))
        #expect(clientData["crossOrigin"] as? Bool == false)
        #expect(clientData["topOrigin"] == nil)
        await rig.stop()
    }

    @Test("a page cannot choose the origin: a forged window.origin and location do not reach the client data", .runLimit(.minutes(1)))
    func originIsNotPageData() async throws {
        let rig = try await rig()
        try await rig.load(rig.localhostOrigin, Self.mainPage)
        _ = try await rig.page("""
            Object.defineProperty(window, 'origin', { get: () => 'https://bank.example', configurable: true });
            Object.defineProperty(Document.prototype, 'domain', { get: () => 'bank.example', configurable: true });
            return {};
            """)
        let registration = try await rig.register(rpID: "localhost")
        _ = try Self.verifiedKey(registration, origin: rig.localhostOrigin)
        let refused = try await rig.register(rpID: "bank.example")
        #expect(refused["error"] as? String == "SecurityError", "\(refused)")
        await rig.stop()
    }

    // MARK: Relying party ID

    @Test("an RP ID that is not a registrable suffix of the origin is a SecurityError, and an IP address origin has none", .runLimit(.minutes(1)))
    func relyingPartyRefused() async throws {
        let rig = try await rig()
        try await rig.load(rig.localhostOrigin, Self.mainPage)
        for rpID in ["example.com", "other.localhost", "calhost"] {
            let created = try await rig.register(rpID: rpID)
            #expect(created["error"] as? String == "SecurityError", "\(rpID): \(created)")
            #expect((created["message"] as? String)?.contains("not a registrable domain suffix") == true, "\(created)")
        }
        let registration = try await rig.register()
        let signIn = try await rig.signIn(rpID: "example.com", allow: registration["id"] as? String)
        #expect(signIn["error"] as? String == "SecurityError", "\(signIn)")

        try await rig.load(rig.addressOrigin, Self.mainPage)
        let address = try await rig.register()
        #expect(address["error"] as? String == "SecurityError", "\(address)")
        #expect((address["message"] as? String)?.contains("IP address") == true, "\(address)")
        let addressRP = try await rig.register(rpID: "localhost")
        #expect(addressRP["error"] as? String == "SecurityError", "\(addressRP)")
        #expect(rig.store.allRecords.count == 1, "only the valid registration was stored")
        await rig.stop()
    }

    // MARK: Frames

    static func topPage(frameOrigin: String, attributes: String = "") -> String {
        """
        <!doctype html><meta charset="utf-8"><title>Top</title><p>top</p>
        <iframe src="\(frameOrigin)/passkeys-frame.html" \(attributes) width="300" height="150"></iframe>
        """
    }
    static let framePage = "<!doctype html><meta charset=\"utf-8\"><title>Frame</title><p>frame</p>"

    @Test("a same-origin frame registers and signs in, with crossOrigin false, unless an allow attribute disables the feature",
          .runLimit(.minutes(1)))
    func sameOriginFrame() async throws {
        let rig = try await rig(pages: ["passkeys-top-same.html": Self.topPage(frameOrigin: "http://localhost:PORT"),
                                        "passkeys-top-same-none.html": Self.topPage(frameOrigin: "http://localhost:PORT",
                                                                                    attributes: #"allow="publickey-credentials-get 'none'""#),
                                        "passkeys-frame.html": Self.framePage])
        try await rig.load(rig.localhostOrigin, "passkeys-top-same.html")
        let frame = try await rig.subframe()
        let registration = try await rig.register(in: frame)
        let key = try Self.verifiedKey(registration, origin: rig.localhostOrigin)
        let signIn = try await rig.signIn(in: frame)
        #expect(try Self.verifiedCount(signIn, key: key, origin: rig.localhostOrigin) == 1)
        let clientData = try TestRelyingParty.clientData(try Self.data(signIn["clientDataJSON"]))
        #expect(clientData["crossOrigin"] as? Bool == false)

        try await rig.load(rig.localhostOrigin, "passkeys-top-same-none.html")
        let disabledFrame = try await rig.subframe()
        let disabled = try await rig.signIn(in: disabledFrame)
        #expect(disabled["error"] as? String == "NotAllowedError", "\(disabled)")
        #expect(disabled["message"] as? String == PasskeyBridge.genericNotAllowedMessage, "\(disabled)")
        try await rig.expectRefusalNotice(.framePolicy, action: .signIn, site: "localhost")
        let stillCreates = try await rig.register(challenge: Data(repeating: 4, count: 32), in: disabledFrame)
        #expect(stillCreates["error"] == nil, "only get was disabled: \(stillCreates)")
        await rig.stop()
    }

    @Test("a cross-origin frame without the permissions policy is refused, even with a passkey for its site", .runLimit(.minutes(1)))
    func crossOriginFrameRefused() async throws {
        let rig = try await rig(pages: ["passkeys-top-cross.html": Self.topPage(frameOrigin: "http://localhost:PORT"),
                                        "passkeys-frame.html": Self.framePage])
        try await rig.load(rig.localhostOrigin, Self.mainPage)
        let registration = try await rig.register()
        #expect(registration["error"] == nil, "\(registration)")

        try await rig.load(rig.addressOrigin, "passkeys-top-cross.html")
        let frame = try await rig.subframe()
        let signIn = try await rig.signIn(allow: registration["id"] as? String, in: frame)
        #expect(signIn["error"] as? String == "NotAllowedError", "\(signIn)")
        #expect(signIn["message"] as? String == PasskeyBridge.genericNotAllowedMessage, "\(signIn)")
        try await rig.expectRefusalNotice(.framePolicy, action: .signIn, site: "localhost")
        let created = try await rig.register(in: frame)
        #expect(created["error"] as? String == "NotAllowedError", "\(created)")
        #expect(created["message"] as? String == PasskeyBridge.genericNotAllowedMessage, "\(created)")
        try await rig.expectRefusalNotice(.framePolicy, action: .create, site: "localhost")
        #expect(rig.store.allRecords.count == 1)
        #expect(rig.store.allRecords.first?.signCount == 0, "nothing was signed")
        await rig.stop()
    }

    @Test("a cross-origin frame the page delegates publickey-credentials-get to signs in, and the client data names the top origin",
          .runLimit(.minutes(1)))
    func crossOriginFrameDelegated() async throws {
        let rig = try await rig(pages: [
            "passkeys-top-get.html": Self.topPage(frameOrigin: "http://localhost:PORT", attributes: #"allow="publickey-credentials-get""#),
            "passkeys-top-both.html": Self.topPage(frameOrigin: "http://localhost:PORT",
                                                   attributes: #"allow="publickey-credentials-get; publickey-credentials-create http://localhost:PORT""#),
            "passkeys-top-other.html": Self.topPage(frameOrigin: "http://localhost:PORT", attributes: #"allow="publickey-credentials-get http://other.test""#),
            "passkeys-frame.html": Self.framePage,
        ])
        try await rig.load(rig.localhostOrigin, Self.mainPage)
        let registration = try await rig.register()
        let key = try Self.verifiedKey(registration, origin: rig.localhostOrigin)

        try await rig.load(rig.addressOrigin, "passkeys-top-get.html")
        var frame = try await rig.subframe()
        let signIn = try await rig.signIn(allow: registration["id"] as? String, in: frame)
        #expect(signIn["error"] == nil, "\(signIn)")
        #expect(try Self.verifiedCount(signIn, key: key, origin: rig.localhostOrigin) == 1)
        let clientData = try TestRelyingParty.clientData(try Self.data(signIn["clientDataJSON"]))
        #expect(clientData["crossOrigin"] as? Bool == true)
        #expect(clientData["topOrigin"] as? String == rig.addressOrigin)
        // get is delegated, create is not.
        let created = try await rig.register(in: frame)
        #expect(created["error"] as? String == "NotAllowedError", "\(created)")

        // An allowlist that names another origin delegates nothing to this frame.
        try await rig.load(rig.addressOrigin, "passkeys-top-other.html")
        frame = try await rig.subframe()
        let other = try await rig.signIn(allow: registration["id"] as? String, in: frame)
        #expect(other["error"] as? String == "NotAllowedError", "\(other)")

        // Both delegated: create needs a user activation, which a script call's gesture gives.
        try await rig.load(rig.addressOrigin, "passkeys-top-both.html")
        frame = try await rig.subframe()
        let second = try await rig.register(challenge: Data(repeating: 5, count: 32), in: frame)
        #expect(second["error"] == nil, "\(second)")
        if second["error"] == nil {
            _ = try Self.verifiedKey(second, origin: rig.localhostOrigin, challenge: Data(repeating: 5, count: 32))
            let created = try TestRelyingParty.clientData(try Self.data(second["clientDataJSON"]))
            #expect(created["crossOrigin"] as? Bool == true)
            #expect(created["topOrigin"] as? String == rig.addressOrigin)
        }
        let late = try await rig.page("""
            await new Promise((resolve) => setTimeout(resolve, 6000));
            try {
              await navigator.credentials.create({ publicKey: { rp: { name: 'F' }, user: { id: new Uint8Array([9]), name: 'b', displayName: 'B' },
                challenge: new Uint8Array(16), pubKeyCredParams: [{ type: 'public-key', alg: -7 }] } });
              return { error: null };
            } catch (error) { return { error: error.name, message: error.message }; }
            """, in: frame)
        #expect(late["error"] as? String == "NotAllowedError", "without an activation: \(late)")
        #expect(late["message"] as? String == PasskeyBridge.genericNotAllowedMessage, "\(late)")
        try await rig.expectRefusalNotice(.noActivation, action: .create, site: "localhost")
        await rig.stop()
    }

    @Test("a frame two levels down signs in only when every container on the way delegates the feature", .runLimit(.minutes(1)))
    func nestedCrossOriginFrames() async throws {
        let inner = try await FixtureServer.start()
        defer { inner.stop() }
        let innerOrigin = "http://localhost:\(inner.port)"
        let middle = { (allow: String) in
            "<!doctype html><title>Middle</title><p>middle</p><iframe src=\"\(innerOrigin)/passkeys-frame.html\" \(allow)></iframe>"
        }
        let rig = try await rig(pages: [
            "passkeys-nest-top.html": Self.topPage(frameOrigin: "http://localhost:PORT", attributes: #"allow="publickey-credentials-get""#)
                .replacingOccurrences(of: "passkeys-frame.html", with: "passkeys-nest-middle.html"),
            "passkeys-nest-top-plain.html": Self.topPage(frameOrigin: "http://localhost:PORT")
                .replacingOccurrences(of: "passkeys-frame.html", with: "passkeys-nest-middle.html"),
            "passkeys-nest-middle.html": middle(#"allow="publickey-credentials-get""#),
            "passkeys-frame.html": Self.framePage,
        ])
        try await rig.load(innerOrigin, Self.mainPage)
        let registration = try await rig.register()
        let key = try Self.verifiedKey(registration, origin: innerOrigin)

        try await rig.load(rig.addressOrigin, "passkeys-nest-top.html")
        let signIn = try await rig.signIn(allow: registration["id"] as? String, in: try await rig.subframe(2))
        #expect(signIn["error"] == nil, "\(signIn)")
        if signIn["error"] == nil {
            #expect(try Self.verifiedCount(signIn, key: key, origin: innerOrigin) == 1)
            let clientData = try TestRelyingParty.clientData(try Self.data(signIn["clientDataJSON"]))
            #expect(clientData["crossOrigin"] as? Bool == true)
            #expect(clientData["topOrigin"] as? String == rig.addressOrigin)
        }

        try await rig.load(rig.addressOrigin, "passkeys-nest-top-plain.html")
        let refused = try await rig.signIn(allow: registration["id"] as? String, in: try await rig.subframe(2))
        #expect(refused["error"] as? String == "NotAllowedError", "the middle frame never had the feature to pass on: \(refused)")
        await rig.stop()
    }

    @Test("a page's abort cancels a request still waiting for approval, and nothing is created", .runLimit(.minutes(1)))
    func abortCancelsWaitingRequest() async throws {
        let approval = WaitingApproval()
        let rig = try await rig(approval: approval)
        try await rig.load(rig.localhostOrigin, Self.mainPage)
        let result = try await rig.page("""
            const controller = new AbortController();
            const request = navigator.credentials.create({ signal: controller.signal, publicKey: { rp: { name: 'F' },
              user: { id: new Uint8Array([1]), name: 'a', displayName: 'A' }, challenge: new Uint8Array(16),
              pubKeyCredParams: [{ type: 'public-key', alg: -7 }] } });
            await new Promise((resolve) => setTimeout(resolve, 300));
            controller.abort();
            try { await request; return { error: null }; } catch (error) { return { error: error.name }; }
            """)
        #expect(result["error"] as? String == "AbortError", "\(result)")
        for _ in 0..<100 where !approval.wasCanceled { try await Task.sleep(for: .milliseconds(20)) }
        #expect(approval.asked == 1)
        #expect(approval.wasCanceled, "the waiting approval heard the page's abort")
        #expect(rig.store.allRecords.isEmpty)
        await rig.stop()
    }

    @Test("a sandboxed frame with an opaque origin is refused", .runLimit(.minutes(1)))
    func sandboxedFrameRefused() async throws {
        let rig = try await rig(pages: [
            "passkeys-top-sandbox.html": Self.topPage(frameOrigin: "http://localhost:PORT",
                                                      attributes: #"sandbox="allow-scripts" allow="publickey-credentials-get *; publickey-credentials-create *""#),
            "passkeys-frame.html": Self.framePage,
        ])
        try await rig.load(rig.localhostOrigin, "passkeys-top-sandbox.html")
        let frame = try await rig.subframe()
        let created = try await rig.register(in: frame)
        #expect(created["error"] as? String == "NotAllowedError", "\(created)")
        #expect(created["message"] as? String == PasskeyBridge.genericNotAllowedMessage, "\(created)")
        try await rig.expectRefusalNotice(.frameOrigin, action: .create)
        #expect(rig.store.allRecords.isEmpty)
        await rig.stop()
    }

    // MARK: What the page sees

    @Test("the replaced functions look native, the page world gains no window.webkit, and the availability checks answer",
          .runLimit(.minutes(1)))
    func pageVisibleShapes() async throws {
        let rig = try await rig()
        try await rig.load(rig.localhostOrigin, Self.mainPage)
        let shapes = try await rig.page("""
            const c = navigator.credentials;
            return {
              createSource: String(c.create), getSource: String(c.get),
              createName: c.create.name, getName: c.get.name, createLength: c.create.length,
              webkit: typeof window.webkit,
              uvpaa: await PublicKeyCredential.isUserVerifyingPlatformAuthenticatorAvailable(),
              uvpaaSource: String(PublicKeyCredential.isUserVerifyingPlatformAuthenticatorAvailable),
              conditional: typeof PublicKeyCredential.isConditionalMediationAvailable === 'function'
                ? await PublicKeyCredential.isConditionalMediationAvailable() : null,
              capabilities: typeof PublicKeyCredential.getClientCapabilities === 'function'
                ? await PublicKeyCredential.getClientCapabilities() : null,
              keys: Object.keys(window).filter((k) => k.toLowerCase().includes('offstage')),
            };
            """)
        #expect((shapes["createSource"] as? String)?.contains("[native code]") == true, "\(shapes)")
        #expect((shapes["getSource"] as? String)?.contains("[native code]") == true, "\(shapes)")
        #expect(shapes["createName"] as? String == "create")
        #expect(shapes["getName"] as? String == "get")
        #expect(shapes["webkit"] as? String == "undefined", "no message handler is visible to the page")
        #expect(shapes["uvpaa"] as? Bool == true)
        #expect((shapes["uvpaaSource"] as? String)?.contains("[native code]") == true)
        if !(shapes["conditional"] is NSNull) { #expect(shapes["conditional"] as? Bool == false) }
        if let capabilities = shapes["capabilities"] as? [String: Any] {
            #expect(capabilities["passkeyPlatformAuthenticator"] as? Bool == true)
            #expect(capabilities["conditionalGet"] as? Bool == false)
        }
        #expect((shapes["keys"] as? [Any])?.isEmpty == true, "\(shapes)")
        await rig.stop()
    }

    @Test("an aborted signal rejects with its reason, a conditional get waits until aborted, a conditional create is the generic NotAllowedError, and bad options are a TypeError",
          .runLimit(.minutes(1)))
    func abortConditionalAndTypeErrors() async throws {
        let rig = try await rig()
        try await rig.load(rig.localhostOrigin, Self.mainPage)
        let results = try await rig.page("""
            const outcome = async (promise) => {
              try { await promise; return 'resolved'; } catch (error) { return error.name; }
            };
            const pk = { challenge: new Uint8Array(16) };
            const before = new AbortController();
            before.abort();
            const preAborted = await outcome(navigator.credentials.get({ publicKey: pk, signal: before.signal }));
            const during = new AbortController();
            const conditional = navigator.credentials.get({ publicKey: pk, mediation: 'conditional', signal: during.signal });
            let settled = false;
            conditional.then(() => { settled = true; }, () => { settled = true; });
            await new Promise((resolve) => setTimeout(resolve, 300));
            const pendingBeforeAbort = !settled;
            during.abort();
            const conditionalOutcome = await outcome(conditional);
            const noChallenge = await outcome(navigator.credentials.get({ publicKey: {} }));
            const stringChallenge = await outcome(navigator.credentials.get({ publicKey: { challenge: 'abc' } }));
            const noUser = await outcome(navigator.credentials.create({ publicKey: { rp: { name: 'x' }, challenge: new Uint8Array(16),
              pubKeyCredParams: [] } }));
            const longUser = await outcome(navigator.credentials.create({ publicKey: { rp: { name: 'x' }, challenge: new Uint8Array(16),
              user: { id: new Uint8Array(65), name: 'a', displayName: 'A' }, pubKeyCredParams: [] } }));
            const noAlgorithm = await outcome(navigator.credentials.create({ publicKey: { rp: { name: 'x' }, challenge: new Uint8Array(16),
              user: { id: new Uint8Array(4), name: 'a', displayName: 'A' }, pubKeyCredParams: [{ type: 'public-key', alg: -257 }] } }));
            const noPasskey = await outcome(navigator.credentials.get({ publicKey: { challenge: new Uint8Array(16) } }));
            let conditionalCreate = null;
            try {
              await navigator.credentials.create({ mediation: 'conditional', publicKey: { rp: { name: 'x' }, challenge: new Uint8Array(16),
                user: { id: new Uint8Array(4), name: 'a', displayName: 'A' }, pubKeyCredParams: [{ type: 'public-key', alg: -7 }] } });
            } catch (error) { conditionalCreate = { name: error.name, message: error.message, isDOMException: error instanceof DOMException }; }
            return { preAborted, pendingBeforeAbort, conditionalOutcome, noChallenge, stringChallenge, noUser, longUser, noAlgorithm, noPasskey,
                     conditionalCreate };
            """)
        #expect(results["preAborted"] as? String == "AbortError", "\(results)")
        #expect(results["pendingBeforeAbort"] as? Bool == true, "\(results)")
        #expect(results["conditionalOutcome"] as? String == "AbortError", "\(results)")
        #expect(results["noChallenge"] as? String == "TypeError", "\(results)")
        #expect(results["stringChallenge"] as? String == "TypeError", "\(results)")
        #expect(results["noUser"] as? String == "TypeError", "\(results)")
        #expect(results["longUser"] as? String == "TypeError", "\(results)")
        #expect(results["noAlgorithm"] as? String == "NotSupportedError", "\(results)")
        #expect(results["noPasskey"] as? String == "NotAllowedError", "\(results)")
        let conditionalCreate = results["conditionalCreate"] as? [String: Any]
        #expect(conditionalCreate?["name"] as? String == "NotAllowedError", "\(results)")
        #expect(conditionalCreate?["message"] as? String == PasskeyBridge.genericNotAllowedMessage, "the page's own refusal names nothing: \(results)")
        #expect(conditionalCreate?["isDOMException"] as? Bool == true, "\(results)")
        #expect(rig.store.allRecords.isEmpty)
        await rig.stop()
    }

    // MARK: Where the shim is

    @Test("the shim is installed on every tab and popup of a session with an authenticator, and on none without", .runLimit(.minutes(1)))
    func installation() async throws {
        let with = try await rig()
        #expect(PasskeyShim.isInstalled(on: with.view.configuration.userContentController))
        let session = try #require(with.engine.sessions[with.session])
        let popupConfiguration = try #require(with.view.configuration.copy() as? WKWebViewConfiguration)
        let popup = try #require(session.tab(with.tab, wantsPopupWith: popupConfiguration))
        #expect(PasskeyShim.isInstalled(on: popup.configuration.userContentController))
        #expect(popup.configuration.userContentController !== with.view.configuration.userContentController)
        // Installing again leaves one copy.
        PasskeyShim.install(on: with.view, authenticator: PasskeyAuthenticator(store: InMemoryPasskeyKeyStore(), approval: AutomaticPasskeyApproval()))
        #expect(with.view.configuration.userContentController.userScripts.filter { $0.source == PasskeyShim.worldSource }.count == 1)
        await with.stop()

        let without = try await rig(passkeys: false)
        #expect(!PasskeyShim.isInstalled(on: without.view.configuration.userContentController))
        await without.stop()
    }
}

/// The permissions policy rules a cross-origin frame's passkey request is judged by (ofs-0y0.18), without a page.
@Suite("Passkey frame policy", .registryIsolated, .timeLimit(.hangBackstop))
struct PasskeyFramePolicyTests {
    static let top = CredentialOrigin(scheme: "https", host: "shop.example", port: nil)!
    static let frame = CredentialOrigin(scheme: "https", host: "pay.example", port: nil)!

    static func iframe(_ allow: String?, src: String = "https://pay.example/checkout", srcdoc: Bool = false,
                       sandbox: String? = nil) -> PasskeyFramePolicy.Container {
        PasskeyFramePolicy.Container(tag: "iframe", allow: allow, source: src, hasSrcdoc: srcdoc, sandbox: sandbox)
    }

    @Test("allow attributes parse as Permissions Policy directives")
    func parsing() {
        typealias Source = PasskeyFramePolicy.Source
        let feature = PasskeyFramePolicy.getFeature
        #expect(PasskeyFramePolicy.allowlist(for: feature, in: nil) == nil)
        #expect(PasskeyFramePolicy.allowlist(for: feature, in: "camera; fullscreen") == nil)
        #expect(PasskeyFramePolicy.allowlist(for: feature, in: "publickey-credentials-get") == [.src])
        #expect(PasskeyFramePolicy.allowlist(for: feature, in: " camera 'none' ;publickey-credentials-get * ") == [.any])
        #expect(PasskeyFramePolicy.allowlist(for: feature, in: "publickey-credentials-get 'self' 'src' https://pay.example:8443 not-a-url")
            == [.selfOrigin, .src, .origin(CredentialOrigin(scheme: "https", host: "pay.example", port: 8443)!)])
        #expect(PasskeyFramePolicy.allowlist(for: feature, in: "publickey-credentials-get 'none'; publickey-credentials-get *") == [Source.none],
                "the first directive for a feature counts")
        #expect(PasskeyFramePolicy.allowlist(for: feature, in: "publickey-credentials-getter") == nil)
        #expect(PasskeyFramePolicy.allowlist(for: PasskeyFramePolicy.createFeature, in: "publickey-credentials-get") == nil)
    }

    @Test("a cross-origin frame has the feature only when its container delegates it to the frame's origin")
    func oneLevel() {
        let feature = PasskeyFramePolicy.getFeature
        func enabled(_ container: PasskeyFramePolicy.Container?, child: CredentialOrigin = Self.frame) -> Bool {
            PasskeyFramePolicy.isEnabled(feature, links: [.init(parentOrigin: Self.top, childOrigin: child, container: container)])
        }
        #expect(!enabled(Self.iframe(nil)))
        #expect(!enabled(Self.iframe("fullscreen")))
        #expect(enabled(Self.iframe("publickey-credentials-get")))
        #expect(enabled(Self.iframe("publickey-credentials-get *")))
        #expect(enabled(Self.iframe("publickey-credentials-get https://pay.example")))
        #expect(!enabled(Self.iframe("publickey-credentials-get https://other.example")))
        #expect(!enabled(Self.iframe("publickey-credentials-get 'self'")))
        #expect(!enabled(Self.iframe("publickey-credentials-get 'none'")))
        #expect(!enabled(Self.iframe("publickey-credentials-get", src: "https://other.example/")), "'src' is the src attribute's origin")
        #expect(!enabled(Self.iframe("publickey-credentials-get", sandbox: "allow-scripts")), "an opaque declared origin matches nothing")
        #expect(enabled(Self.iframe("publickey-credentials-get", sandbox: "allow-scripts allow-same-origin")))
        #expect(!enabled(nil), "a container that was not found refuses")
        #expect(!enabled(PasskeyFramePolicy.Container(tag: "frame", allow: "publickey-credentials-get *", source: "https://pay.example/",
                                                      hasSrcdoc: false, sandbox: nil)), "only an iframe delegates")
        #expect(enabled(Self.iframe(nil), child: Self.top), "a same-origin child inherits the default 'self'")
        #expect(!enabled(Self.iframe("publickey-credentials-get 'none'"), child: Self.top), "a declaration can take it from a same-origin child")
        #expect(enabled(Self.iframe("publickey-credentials-get", srcdoc: true), child: Self.top), "srcdoc's 'src' is the parent")
    }

    @Test("every container on the way down must pass the feature on")
    func nested() {
        let feature = PasskeyFramePolicy.getFeature
        let middle = CredentialOrigin(scheme: "https", host: "widget.example", port: nil)!
        let delegateToMiddle = Self.iframe("publickey-credentials-get", src: "https://widget.example/")
        let delegateToFrame = Self.iframe("publickey-credentials-get")
        #expect(PasskeyFramePolicy.isEnabled(feature, links: [
            .init(parentOrigin: Self.top, childOrigin: middle, container: delegateToMiddle),
            .init(parentOrigin: middle, childOrigin: Self.frame, container: delegateToFrame),
        ]))
        #expect(!PasskeyFramePolicy.isEnabled(feature, links: [
            .init(parentOrigin: Self.top, childOrigin: middle, container: Self.iframe(nil, src: "https://widget.example/")),
            .init(parentOrigin: middle, childOrigin: Self.frame, container: delegateToFrame),
        ]), "the middle frame never had it to pass on")
        #expect(PasskeyFramePolicy.isEnabled(feature, links: [
            .init(parentOrigin: Self.top, childOrigin: Self.top, container: Self.iframe(nil, src: "https://shop.example/inner")),
            .init(parentOrigin: Self.top, childOrigin: Self.frame, container: delegateToFrame),
        ]), "a same-origin middle frame inherits it")
    }
}

/// An approval that waits until its task is canceled, and records that it was.
final class WaitingApproval: PasskeyApproving, @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0
    private var canceled = false

    var asked: Int { lock.withLock { count } }
    var wasCanceled: Bool { lock.withLock { canceled } }

    func approve(_ request: PasskeyApprovalRequest) async -> Bool {
        lock.withLock { count += 1 }
        do {
            try await Task.sleep(for: .seconds(60))
        } catch {
            lock.withLock { canceled = true }
        }
        return false
    }
}
