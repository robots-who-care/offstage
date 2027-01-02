import CryptoKit
import Foundation
import Testing
@testable import Credentials

/// The agent-owned passkey authenticator (ofs-0y0.18) without a page: the relying party ID rules, the encodings, a
/// registration checked the way a relying party checks it (with its own CBOR reader, not the encoder's), assertions
/// verified with the registered key and their sign counts, credential choice, exclusion, algorithms, approval and abort,
/// and the forwarded options' validation.
@Suite("Passkey authenticator")
struct PasskeyAuthenticatorTests {
    static let origin = CredentialOrigin(scheme: "https", host: "login.example.com", port: nil)!
    static let caller = PasskeyCaller(origin: origin)

    static func creation(rpID: String? = "example.com", user: UInt8 = 1, algorithms: [Int] = [-7, -257], exclude: [Data] = [],
                         attachment: String? = nil, credProps: Bool = false, challenge: Data = Data(repeating: 7, count: 32)) -> PasskeyCreationOptions {
        PasskeyCreationOptions(relyingPartyID: rpID, relyingPartyName: "Example",
                               account: PasskeyAccount(userHandle: Data([user, 2, 3]), name: "agent\(user)@example.com", displayName: "Agent \(user)"),
                               challenge: challenge, algorithms: algorithms, excludedCredentials: exclude, authenticatorAttachment: attachment,
                               wantsCredentialProperties: credProps)
    }

    static func request(rpID: String? = "example.com", allow: [Data] = [], challenge: Data = Data(repeating: 9, count: 32)) -> PasskeyRequestOptions {
        PasskeyRequestOptions(challenge: challenge, relyingPartyID: rpID, allowedCredentials: allow)
    }

    // MARK: Relying party ID

    @Test("the relying party ID is the host or a registrable suffix of it, never a public suffix, an IP address or another site",
          arguments: [
              ("https://login.example.com", nil, "login.example.com"),
              ("https://login.example.com", "example.com", "example.com"),
              ("https://login.example.com", "login.example.com", "login.example.com"),
              ("https://login.example.com", "LOGIN.Example.COM.", "login.example.com"),
              ("https://a.b.example.co.uk", "example.co.uk", "example.co.uk"),
              ("https://a.b.example.co.uk", "b.example.co.uk", "b.example.co.uk"),
              ("http://localhost:8080", nil, "localhost"),
              ("http://localhost:8080", "localhost", "localhost"),
              ("https://xn--bcher-kva.de", "bücher.de", "xn--bcher-kva.de"),
              ("https://github.io", "github.io", "github.io"),
          ] as [(String, String?, String)])
    func relyingPartyAccepted(origin: String, requested: String?, expected: String) throws {
        let frame = try #require(CredentialOrigin(url: URL(string: origin)!))
        #expect(try RelyingPartyID.resolve(requested, for: frame) == expected)
    }

    @Test("an RP ID that is not a registrable suffix of the origin, or an origin that cannot hold passkeys, is a SecurityError",
          arguments: [
              ("https://login.example.com", "other.com", "not a registrable domain suffix"),
              ("https://login.example.com", "ample.com", "not a registrable domain suffix"),
              ("https://login.example.com", "evil.login.example.com", "not a registrable domain suffix"),
              ("https://login.example.com", "com", "public suffix"),
              ("https://a.example.co.uk", "co.uk", "public suffix"),
              ("https://a.github.io", "github.io", "public suffix"),
              ("https://a.localhost", "localhost", "public suffix"),
              ("https://login.example.com", "", "not a valid domain"),
              ("https://login.example.com", "exa mple.com", "not a valid domain"),
              ("https://login.example.com", "127.0.0.1", "IP address"),
              ("http://127.0.0.1:8080", nil, "IP address"),
              ("https://[::1]", nil, "IP address"),
              ("http://example.com", nil, "not secure"),
              ("http://example.com", "example.com", "not secure"),
              ("ftp://example.com", nil, "not secure"),
          ] as [(String, String?, String)])
    func relyingPartyRefused(origin: String, requested: String?, reason: String) throws {
        let frame = try #require(CredentialOrigin(url: URL(string: origin)!))
        let error = #expect(throws: PasskeyError.self) { try RelyingPartyID.resolve(requested, for: frame) }
        guard case .security(let message)? = error else {
            Issue.record("not a SecurityError: \(String(describing: error))")
            return
        }
        #expect(message.contains(reason), "\(message)")
    }

    @Test("the page's error names match the DOMException names browsers use")
    func errorNames() {
        #expect(PasskeyError.notAllowed("x").errorName == "NotAllowedError")
        #expect(PasskeyError.security("x").errorName == "SecurityError")
        #expect(PasskeyError.notSupported("x").errorName == "NotSupportedError")
        #expect(PasskeyError.invalidState("x").errorName == "InvalidStateError")
        #expect(PasskeyError.invalidOptions("x").errorName == "TypeError")
        #expect(PasskeyError.aborted.errorName == "AbortError")
    }

    // MARK: Encodings

    @Test("base64url round-trips every length, refuses standard base64's characters, and reads padded text")
    func base64URL() {
        #expect(WebAuthnEncoding.base64URL(Data()) == "")
        #expect(WebAuthnEncoding.base64URL(Data([0xFB, 0xFF])) == "-_8")
        #expect(WebAuthnEncoding.base64URL(Data("hello".utf8)) == "aGVsbG8")
        for length in 0..<70 {
            let bytes = Data((0..<length).map { UInt8(($0 * 37 + 11) & 0xFF) })
            #expect(WebAuthnEncoding.data(base64URL: WebAuthnEncoding.base64URL(bytes)) == bytes)
            #expect(WebAuthnEncoding.base64URL(bytes) == bytes.base64EncodedString().replacingOccurrences(of: "+", with: "-")
                .replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: ""))
        }
        #expect(WebAuthnEncoding.data(base64URL: "aGVsbG8=") == Data("hello".utf8))
        #expect(WebAuthnEncoding.data(base64URL: "a+b/") == nil)
        #expect(WebAuthnEncoding.data(base64URL: "abcde") == nil)
        #expect(WebAuthnEncoding.data(base64URL: "ab=c") == nil)
    }

    @Test("CBOR uses the shortest heads and the CTAP2 canonical key order")
    func cbor() {
        #expect(CBORValue.int(-7).encoded == Data([0x26]))
        #expect(CBORValue.int(-257).encoded == Data([0x39, 0x01, 0x00]))
        #expect(CBORValue.int(23).encoded == Data([0x17]))
        #expect(CBORValue.int(24).encoded == Data([0x18, 0x18]))
        #expect(CBORValue.int(65_536).encoded == Data([0x1A, 0x00, 0x01, 0x00, 0x00]))
        #expect(CBORValue.text("fmt").encoded == Data([0x63, 0x66, 0x6D, 0x74]))
        #expect(CBORValue.bytes(Data(count: 32)).encoded.prefix(2) == Data([0x58, 0x20]))
        let map = CBORValue.map([(.text("authData"), .int(1)), (.text("fmt"), .int(2)), (.text("attStmt"), .int(3)), (.int(-1), .int(4)), (.int(3), .int(5))])
        let keys = try? TestCBOR.read(map.encoded).mapKeys
        #expect(keys == [.int(3), .int(-1), .text("fmt"), .text("attStmt"), .text("authData")])
    }

    @Test("client data is the specification's exact JSON: member order, escapes, crossOrigin and topOrigin")
    func clientData() {
        let same = WebAuthnEncoding.clientDataJSON(type: "webauthn.get", challenge: Data([1, 2, 3]), origin: "https://a.example",
                                                   crossOrigin: false, topOrigin: "https://ignored.example")
        #expect(String(decoding: same, as: UTF8.self) == #"{"type":"webauthn.get","challenge":"AQID","origin":"https://a.example","crossOrigin":false}"#)
        let cross = WebAuthnEncoding.clientDataJSON(type: "webauthn.create", challenge: Data(), origin: "https://frame.example",
                                                    crossOrigin: true, topOrigin: "https://top.example")
        #expect(String(decoding: cross, as: UTF8.self)
            == #"{"type":"webauthn.create","challenge":"","origin":"https://frame.example","crossOrigin":true,"topOrigin":"https://top.example"}"#)
        #expect(WebAuthnEncoding.clientDataString("a\"b\\c\u{01}\u{1F}é") == "\"a\\\"b\\\\c\\u0001\\u001fé\"")
    }

    @Test("an origin is serialized as a page writes it")
    func serializedOrigins() {
        #expect(PasskeyCaller.serialized(CredentialOrigin(scheme: "https", host: "Login.Example.com.", port: 443)!) == "https://login.example.com")
        #expect(PasskeyCaller.serialized(CredentialOrigin(scheme: "http", host: "localhost", port: 8080)!) == "http://localhost:8080")
        #expect(PasskeyCaller.serialized(CredentialOrigin(scheme: "http", host: "[::1]", port: 81)!) == "http://[::1]:81")
        #expect(PasskeyCaller.serialized(CredentialOrigin(scheme: "https", host: "bücher.de", port: nil)!) == "https://xn--bcher-kva.de")
    }

    // MARK: Registration and assertion

    @Test("a registration verifies as a relying party checks it: client data, attestation none, flags, sign count 0, COSE key")
    func registrationVerifies() async throws {
        let store = InMemoryPasskeyKeyStore()
        let authenticator = PasskeyAuthenticator(store: store, approval: AutomaticPasskeyApproval())
        let challenge = Data((0..<32).map { UInt8($0) })
        let registration = try await authenticator.register(Self.creation(credProps: true, challenge: challenge), caller: Self.caller)
        let verified = try TestRelyingParty.verifyRegistration(registration, rpID: "example.com", challenge: challenge,
                                                               origin: "https://login.example.com")
        #expect(verified.credentialID == registration.credentialID)
        #expect(registration.credentialID.count == 32)
        #expect(registration.publicKeyAlgorithm == -7)
        #expect(registration.credentialProperties == true)
        #expect(verified.flags == 0x45, "user present, user verified, attested credential data; not backup eligible")
        #expect(verified.signCount == 0)
        #expect(store.allRecords.count == 1)
        #expect(store.allRecords.first?.account.name == "agent1@example.com")
    }

    @Test("assertions verify with the registered key, count up from 1, and carry the user handle")
    func assertionsVerify() async throws {
        let store = InMemoryPasskeyKeyStore()
        let authenticator = PasskeyAuthenticator(store: store, approval: AutomaticPasskeyApproval())
        let registration = try await authenticator.register(Self.creation(), caller: Self.caller)
        let key = try TestRelyingParty.verifyRegistration(registration, rpID: "example.com", challenge: Data(repeating: 7, count: 32),
                                                          origin: "https://login.example.com").publicKey
        for expected in 1...3 {
            let challenge = Data(repeating: UInt8(expected), count: 32)
            let assertion = try await authenticator.authenticate(Self.request(allow: [registration.credentialID], challenge: challenge),
                                                                 caller: Self.caller)
            let count = try TestRelyingParty.verifyAssertion(assertion, publicKey: key, rpID: "example.com", challenge: challenge,
                                                             origin: "https://login.example.com")
            #expect(count == UInt32(expected))
            #expect(assertion.signCount == UInt32(expected))
            #expect(assertion.userHandle == Data([1, 2, 3]))
            #expect(assertion.credentialID == registration.credentialID)
        }
        #expect(store.allRecords.first?.signCount == 3)
    }

    @Test("a signature over other data, or with another credential's key, does not verify")
    func forgeriesFail() async throws {
        let authenticator = PasskeyAuthenticator(store: InMemoryPasskeyKeyStore(), approval: AutomaticPasskeyApproval())
        let first = try await authenticator.register(Self.creation(user: 1), caller: Self.caller)
        let second = try await authenticator.register(Self.creation(user: 2), caller: Self.caller)
        let secondKey = try TestRelyingParty.verifyRegistration(second, rpID: "example.com", challenge: Data(repeating: 7, count: 32),
                                                                origin: "https://login.example.com").publicKey
        let assertion = try await authenticator.authenticate(Self.request(allow: [first.credentialID]), caller: Self.caller)
        #expect(throws: TestRelyingParty.Failure.self) {
            try TestRelyingParty.verifyAssertion(assertion, publicKey: secondKey, rpID: "example.com", challenge: Data(repeating: 9, count: 32),
                                                 origin: "https://login.example.com")
        }
        #expect(throws: TestRelyingParty.Failure.self) {
            try TestRelyingParty.verifyAssertion(assertion, publicKey: secondKey, rpID: "example.com", challenge: Data(repeating: 8, count: 32),
                                                 origin: "https://login.example.com")
        }
    }

    @Test("a discoverable sign-in uses the most recently used passkey; allowCredentials picks one; an unknown ID is refused")
    func credentialChoice() async throws {
        let clock = TestClock()
        let store = InMemoryPasskeyKeyStore(now: { clock.next() })
        let authenticator = PasskeyAuthenticator(store: store, approval: AutomaticPasskeyApproval())
        let first = try await authenticator.register(Self.creation(user: 1), caller: Self.caller)
        let second = try await authenticator.register(Self.creation(user: 2), caller: Self.caller)
        #expect(try await authenticator.authenticate(Self.request(), caller: Self.caller).credentialID == second.credentialID)
        #expect(try await authenticator.authenticate(Self.request(allow: [first.credentialID]), caller: Self.caller).credentialID == first.credentialID)
        #expect(try await authenticator.authenticate(Self.request(), caller: Self.caller).credentialID == first.credentialID,
                "the one just used comes first")
        await #expect(throws: PasskeyError.notAllowed("Offstage holds no passkey for example.com that this request allows.")) {
            try await authenticator.authenticate(Self.request(allow: [Data([9, 9, 9])]), caller: Self.caller)
        }
    }

    @Test("a passkey is scoped to its relying party ID: another site's request finds nothing")
    func scopedToRelyingParty() async throws {
        let authenticator = PasskeyAuthenticator(store: InMemoryPasskeyKeyStore(), approval: AutomaticPasskeyApproval())
        let registration = try await authenticator.register(Self.creation(rpID: "login.example.com"), caller: Self.caller)
        await #expect(throws: PasskeyError.self) {
            try await authenticator.authenticate(Self.request(rpID: "example.com", allow: [registration.credentialID]), caller: Self.caller)
        }
        let other = PasskeyCaller(origin: CredentialOrigin(scheme: "https", host: "other.example.net", port: nil)!)
        await #expect(throws: PasskeyError.self) {
            try await authenticator.authenticate(Self.request(rpID: nil, allow: [registration.credentialID]), caller: other)
        }
        #expect(try await authenticator.authenticate(Self.request(rpID: nil), caller: Self.caller).credentialID == registration.credentialID)
    }

    @Test("registering the same account again replaces its passkey; an excluded credential is InvalidStateError")
    func replaceAndExclude() async throws {
        let store = InMemoryPasskeyKeyStore()
        let authenticator = PasskeyAuthenticator(store: store, approval: AutomaticPasskeyApproval())
        let first = try await authenticator.register(Self.creation(user: 1), caller: Self.caller)
        await #expect(throws: PasskeyError.invalidState("A passkey this request excludes is already registered for example.com.")) {
            try await authenticator.register(Self.creation(user: 1, exclude: [first.credentialID]), caller: Self.caller)
        }
        let second = try await authenticator.register(Self.creation(user: 1), caller: Self.caller)
        #expect(second.credentialID != first.credentialID)
        #expect(store.allRecords.map(\.credentialID) == [second.credentialID])
    }

    @Test("only ES256 is offered; no algorithm list means ES256 or RS256; a security key request is refused")
    func algorithmsAndAttachment() async throws {
        let authenticator = PasskeyAuthenticator(store: InMemoryPasskeyKeyStore(), approval: AutomaticPasskeyApproval())
        await #expect(throws: PasskeyError.self) {
            try await authenticator.register(Self.creation(algorithms: [-257, -8]), caller: Self.caller)
        }
        do {
            _ = try await authenticator.register(Self.creation(algorithms: [-257, -8]), caller: Self.caller)
        } catch {
            #expect(error.errorName == "NotSupportedError")
        }
        _ = try await authenticator.register(Self.creation(algorithms: []), caller: Self.caller)
        _ = try await authenticator.register(Self.creation(attachment: "platform"), caller: Self.caller)
        await #expect(throws: PasskeyError.notAllowed("Offstage has no security key; it creates platform passkeys only.")) {
            try await authenticator.register(Self.creation(attachment: "cross-platform"), caller: Self.caller)
        }
    }

    @Test("a cross-origin caller's client data says so and names the top-level origin")
    func crossOriginClientData() async throws {
        let authenticator = PasskeyAuthenticator(store: InMemoryPasskeyKeyStore(), approval: AutomaticPasskeyApproval())
        let top = CredentialOrigin(scheme: "https", host: "shop.example.net", port: nil)!
        let caller = PasskeyCaller(origin: Self.origin, isCrossOrigin: true, topOrigin: top)
        let registration = try await authenticator.register(Self.creation(), caller: caller)
        let clientData = try #require(try JSONSerialization.jsonObject(with: registration.clientDataJSON) as? [String: Any])
        #expect(clientData["crossOrigin"] as? Bool == true)
        #expect(clientData["topOrigin"] as? String == "https://shop.example.net")
        #expect(clientData["origin"] as? String == "https://login.example.com")
    }

    // MARK: Approval

    @Test("a refused approval creates and signs nothing; the store is asked only after the approval")
    func approvalRefused() async throws {
        let store = InMemoryPasskeyKeyStore()
        let allowing = PasskeyAuthenticator(store: store, approval: AutomaticPasskeyApproval())
        let registration = try await allowing.register(Self.creation(), caller: Self.caller)
        let refusing = PasskeyAuthenticator(store: store, approval: RecordingApproval(answer: false))
        await #expect(throws: PasskeyError.notAllowed("The passkey request was not approved.")) {
            try await refusing.register(Self.creation(user: 5), caller: Self.caller)
        }
        await #expect(throws: PasskeyError.notAllowed("The passkey request was not approved.")) {
            try await refusing.authenticate(Self.request(allow: [registration.credentialID]), caller: Self.caller)
        }
        #expect(store.allRecords.count == 1)
        #expect(store.allRecords.first?.signCount == 0)
    }

    @Test("the approval hears the action, the relying party ID and the caller")
    func approvalHearsTheRequest() async throws {
        let approval = RecordingApproval(answer: true)
        let authenticator = PasskeyAuthenticator(store: InMemoryPasskeyKeyStore(), approval: approval)
        let registration = try await authenticator.register(Self.creation(), caller: Self.caller)
        _ = try await authenticator.authenticate(Self.request(allow: [registration.credentialID]), caller: Self.caller)
        let heard = approval.heard
        #expect(heard.count == 2)
        guard heard.count == 2 else { return }
        if case .create(let account) = heard[0].action { #expect(account.name == "agent1@example.com") } else { Issue.record("not a create") }
        if case .signIn(let record) = heard[1].action { #expect(record.credentialID == registration.credentialID) } else { Issue.record("not a sign-in") }
        #expect(heard.allSatisfy { $0.relyingPartyID == "example.com" && $0.caller == Self.caller })
    }

    @Test("a request whose task is canceled while it waits for approval is aborted")
    func canceledWhileWaiting() async throws {
        let authenticator = PasskeyAuthenticator(store: InMemoryPasskeyKeyStore(), approval: NeverAnswering())
        let task = Task { try await authenticator.register(Self.creation(), caller: Self.caller) }
        try await Task.sleep(for: .milliseconds(100))
        task.cancel()
        await #expect(throws: PasskeyError.aborted) { try await task.value }
    }

    /// Collects what an authenticator tells its observer.
    final class Progress: @unchecked Sendable {
        private let lock = NSLock()
        private var steps: [PasskeyProgress] = []
        var observer: PasskeyObserver { { [self] step in lock.withLock { steps.append(step) } } }
        var all: [PasskeyProgress] { lock.withLock { steps } }
    }

    @Test("the observer hears waiting, then created and signed in, naming the site only (ofs-5uz.34)")
    func observerHearsSuccess() async throws {
        let authenticator = PasskeyAuthenticator(store: InMemoryPasskeyKeyStore(), approval: AutomaticPasskeyApproval())
        let progress = Progress()
        let registration = try await authenticator.register(Self.creation(), caller: Self.caller, observer: progress.observer)
        _ = try await authenticator.authenticate(Self.request(allow: [registration.credentialID]), caller: Self.caller, observer: progress.observer)
        #expect(progress.all == [
            .waiting(.create, relyingPartyID: "example.com"), .finished(.create, relyingPartyID: "example.com", .created),
            .waiting(.signIn, relyingPartyID: "example.com"), .finished(.signIn, relyingPartyID: "example.com", .signedIn),
        ])
        #expect(!String(describing: progress.all).contains(WebAuthnEncoding.base64URL(registration.credentialID)))
    }

    @Test("the observer hears why a request was refused: denied, timed out, paused, no session, ended", arguments: [
        (PasskeyApprovalDecision.denied, PasskeyOutcome.denied), (.timedOut, .timedOut), (.paused, .paused),
        (.noSession, .noSession), (.canceled, .canceled),
    ] as [(PasskeyApprovalDecision, PasskeyOutcome)])
    func observerHearsRefusal(decision: PasskeyApprovalDecision, outcome: PasskeyOutcome) async throws {
        let authenticator = PasskeyAuthenticator(store: InMemoryPasskeyKeyStore(), approval: DecidingApproval(decision: decision))
        let progress = Progress()
        await #expect(throws: PasskeyError.self) { try await authenticator.register(Self.creation(), caller: Self.caller, observer: progress.observer) }
        #expect(progress.all == [.waiting(.create, relyingPartyID: "example.com"), .finished(.create, relyingPartyID: "example.com", outcome)])
    }

    @Test("a sign-in with no passkey for the site is finished as no passkey, without waiting; the page's own time limit is timed out")
    func observerNoPasskeyAndTimeout() async throws {
        let authenticator = PasskeyAuthenticator(store: InMemoryPasskeyKeyStore(), approval: AutomaticPasskeyApproval())
        let progress = Progress()
        await #expect(throws: PasskeyError.self) { try await authenticator.authenticate(Self.request(), caller: Self.caller, observer: progress.observer) }
        #expect(progress.all == [.finished(.signIn, relyingPartyID: "example.com", .noPasskey)])

        let slow = PasskeyAuthenticator(store: InMemoryPasskeyKeyStore(), approval: NeverAnswering())
        let timed = Progress()
        var options = Self.creation()
        options.timeoutMilliseconds = 15_000
        await #expect(throws: PasskeyError.notAllowed("The passkey request timed out waiting for approval.")) {
            try await slow.register(options, caller: Self.caller, observer: timed.observer)
        }
        #expect(timed.all.last == .finished(.create, relyingPartyID: "example.com", .timedOut))
    }

    @Test("a request whose page aborts while it waits is finished as canceled")
    func observerHearsAbort() async throws {
        let authenticator = PasskeyAuthenticator(store: InMemoryPasskeyKeyStore(), approval: NeverAnswering())
        let progress = Progress()
        let task = Task { try await authenticator.register(Self.creation(), caller: Self.caller, observer: progress.observer) }
        try await Task.sleep(for: .milliseconds(100))
        task.cancel()
        await #expect(throws: PasskeyError.aborted) { try await task.value }
        #expect(progress.all.last == .finished(.create, relyingPartyID: "example.com", .canceled))
    }

    /// An in-memory store whose signatures and creations fail with `error` once `failing` is set.
    final class FailingStore: PasskeyKeyStore, @unchecked Sendable {
        let inner = InMemoryPasskeyKeyStore()
        let error: PasskeyStoreError
        private let failing = NSLock()
        private var isFailing = false
        init(_ error: PasskeyStoreError) { self.error = error }
        func fail() { failing.withLock { isFailing = true } }
        private var shouldFail: Bool { failing.withLock { isFailing } }
        func createCredential(relyingPartyID: String, account: PasskeyAccount) async throws(PasskeyStoreError) -> PasskeyRecord {
            if shouldFail { throw error }
            return try await inner.createCredential(relyingPartyID: relyingPartyID, account: account)
        }
        func credentials(relyingPartyID: String) async throws(PasskeyStoreError) -> [PasskeyRecord] {
            try await inner.credentials(relyingPartyID: relyingPartyID)
        }
        func sign(credentialID: Data, relyingPartyID: String,
                  message: @escaping @Sendable (UInt32) -> Data) async throws(PasskeyStoreError) -> PasskeySignature {
            if shouldFail { throw error }
            return try await inner.sign(credentialID: credentialID, relyingPartyID: relyingPartyID, message: message)
        }
        func removeCredential(credentialID: Data, relyingPartyID: String) async throws(PasskeyStoreError) {
            try await inner.removeCredential(credentialID: credentialID, relyingPartyID: relyingPartyID)
        }
    }

    /// Collects the authenticator's log lines.
    final class Lines: @unchecked Sendable {
        private let lock = NSLock()
        private var lines: [String] = []
        var log: @Sendable (String) -> Void { { [self] line in lock.withLock { lines.append(line) } } }
        var all: [String] { lock.withLock { lines } }
    }

    @Test("a store locked after approval: the page gets NotAllowedError naming the lock, the observer locked, the log the lock line (ofs-ub8)")
    func storeLocked() async throws {
        let store = FailingStore(.locked)
        let lines = Lines()
        let authenticator = PasskeyAuthenticator(store: store, approval: AutomaticPasskeyApproval(), log: lines.log)
        _ = try await authenticator.register(Self.creation(), caller: Self.caller)
        store.fail()
        let progress = Progress()
        await #expect(throws: PasskeyError.notAllowed("The Mac is locked; Offstage's passkeys sign only while it is unlocked.")) {
            try await authenticator.authenticate(Self.request(), caller: Self.caller, observer: progress.observer)
        }
        #expect(progress.all == [.waiting(.signIn, relyingPartyID: "example.com"), .finished(.signIn, relyingPartyID: "example.com", .locked)])
        await #expect(throws: PasskeyError.notAllowed(PasskeyAuthenticator.lockedMessage)) {
            try await authenticator.register(Self.creation(user: 2), caller: Self.caller, observer: progress.observer)
        }
        #expect(progress.all.last == .finished(.create, relyingPartyID: "example.com", .locked))
        #expect(lines.all == [
            "passkey: a sign-in was refused: the Mac is locked; Offstage's passkeys sign only while it is unlocked",
            "passkey: a creation was refused: the Mac is locked; Offstage's passkeys sign only while it is unlocked",
        ])
    }

    @Test("any other store failure after approval is failed, and its reason is logged without the site")
    func storeFailed() async throws {
        let store = FailingStore(.unavailable("the Keychain could not read a passkey's key: no message (-25293)"))
        let lines = Lines()
        let authenticator = PasskeyAuthenticator(store: store, approval: AutomaticPasskeyApproval(), log: lines.log)
        _ = try await authenticator.register(Self.creation(), caller: Self.caller)
        store.fail()
        let progress = Progress()
        await #expect(throws: PasskeyError.notAllowed("The passkey store is unavailable: the Keychain could not read a passkey's key: no message (-25293).")) {
            try await authenticator.authenticate(Self.request(), caller: Self.caller, observer: progress.observer)
        }
        #expect(progress.all.last == .finished(.signIn, relyingPartyID: "example.com", .failed))
        #expect(lines.all == ["passkey: a sign-in could not be completed: the Keychain could not read a passkey's key: no message (-25293)"])
        #expect(PasskeyAuthenticator.outcome(after: .aborted) == .canceled)
        #expect(PasskeyAuthenticator.outcome(after: .invalidState("x")) == .failed)
    }

    @Test("the page's timeout is held between 15 s and 10 min, and defaults to 5 min")
    func timeoutBounds() {
        #expect(PasskeyAuthenticator.timeout(milliseconds: nil) == .seconds(300))
        #expect(PasskeyAuthenticator.timeout(milliseconds: 0) == .seconds(300))
        #expect(PasskeyAuthenticator.timeout(milliseconds: 1_000) == .seconds(15))
        #expect(PasskeyAuthenticator.timeout(milliseconds: 60_000) == .seconds(60))
        #expect(PasskeyAuthenticator.timeout(milliseconds: 1e12) == .seconds(600))
    }

    // MARK: Options

    @Test("forwarded creation options are read, and a missing or ill-typed member is a TypeError")
    func creationOptionsParse() throws {
        let good: [String: Any] = [
            "rp": ["name": "Example", "id": "example.com"],
            "user": ["id": "AQID", "name": "a@example.com", "displayName": "A"],
            "challenge": "BwcH",
            "pubKeyCredParams": [["type": "public-key", "alg": -7], ["type": "other", "alg": -8], ["type": "public-key", "alg": -257]],
            "excludeCredentials": [["type": "public-key", "id": "CQk"]],
            "authenticatorSelection": ["authenticatorAttachment": "platform"],
            "timeout": 60000,
            "extensions": ["credProps": true],
        ]
        let options = try PasskeyCreationOptions(json: good)
        #expect(options.relyingPartyID == "example.com")
        #expect(options.account == PasskeyAccount(userHandle: Data([1, 2, 3]), name: "a@example.com", displayName: "A"))
        #expect(options.challenge == Data([7, 7, 7]))
        #expect(options.algorithms == [-7, -257])
        #expect(options.excludedCredentials == [Data([9, 9])])
        #expect(options.authenticatorAttachment == "platform")
        #expect(options.timeoutMilliseconds == 60000)
        #expect(options.wantsCredentialProperties)

        func refused(_ edit: (inout [String: Any]) -> Void) -> Bool {
            var json = good
            edit(&json)
            do {
                _ = try PasskeyCreationOptions(json: json)
                return false
            } catch {
                return error.errorName == "TypeError"
            }
        }
        #expect(refused { $0["rp"] = nil })
        #expect(refused { $0["rp"] = ["id": "example.com"] })
        #expect(refused { $0["user"] = ["id": "AQID", "name": "a"] })
        #expect(refused { $0["user"] = ["id": "", "name": "a", "displayName": "A"] })
        #expect(refused { $0["user"] = ["id": WebAuthnEncoding.base64URL(Data(count: 65)), "name": "a", "displayName": "A"] })
        #expect(refused { $0["user"] = ["id": "not base64!", "name": "a", "displayName": "A"] })
        #expect(refused { $0["challenge"] = nil })
        #expect(refused { $0["pubKeyCredParams"] = nil })
        #expect(refused { $0["pubKeyCredParams"] = [["type": "public-key", "alg": "ES256"]] })
        #expect(refused { $0["excludeCredentials"] = [["type": "public-key"]] })
        #expect(refused { $0["timeout"] = "soon" })
    }

    @Test("forwarded request options are read, and a missing challenge is a TypeError")
    func requestOptionsParse() throws {
        let options = try PasskeyRequestOptions(json: ["challenge": "AQID", "rpId": "example.com",
                                                       "allowCredentials": [["type": "public-key", "id": "CQk"], ["type": "x", "id": "AA"]]])
        #expect(options == PasskeyRequestOptions(challenge: Data([1, 2, 3]), relyingPartyID: "example.com", allowedCredentials: [Data([9, 9])]))
        #expect(throws: PasskeyError.self) { try PasskeyRequestOptions(json: ["rpId": "example.com"]) }
    }
}

// MARK: Stand-ins

/// Dates one second apart, so "most recently used" has an order.
final class TestClock: @unchecked Sendable {
    private let lock = NSLock()
    private var date = Date(timeIntervalSince1970: 1_800_000_000)

    func next() -> Date {
        lock.withLock {
            date += 1
            return date
        }
    }
}

/// Approves or refuses everything, and records what it was asked.
final class RecordingApproval: PasskeyApproving, @unchecked Sendable {
    private let lock = NSLock()
    private var requests: [PasskeyApprovalRequest] = []
    let answer: Bool

    init(answer: Bool) { self.answer = answer }

    var heard: [PasskeyApprovalRequest] { lock.withLock { requests } }

    func approve(_ request: PasskeyApprovalRequest) async -> Bool {
        lock.withLock { requests.append(request) }
        return answer
    }
}

/// Never answers until its task is canceled.
struct NeverAnswering: PasskeyApproving {
    func approve(_ request: PasskeyApprovalRequest) async -> Bool {
        try? await Task.sleep(for: .seconds(3600))
        return true
    }
}

/// Answers every request with one decision.
struct DecidingApproval: PasskeyApproving {
    let decision: PasskeyApprovalDecision
    func approve(_ request: PasskeyApprovalRequest) async -> Bool { decision == .allowed }
    func decide(_ request: PasskeyApprovalRequest) async -> PasskeyApprovalDecision { decision }
}
