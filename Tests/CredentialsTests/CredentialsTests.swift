import Foundation
import Testing
@testable import Credentials

/// The provider-neutral interface: the redacted secret type, origins, `credentials.json`, the lock decision and the
/// error texts (the origin matcher has its own suite, OriginMatcherTests). No password manager is involved.
@Suite("Credentials interface")
struct CredentialsTests {
    /// A made-up value; real secrets never appear in tests.
    static let secretText = "fixture-secret-Zq8!"

    // MARK: SecretValue

    @Test("every way Swift prints a secret is redacted, and only revealedString gives the value")
    func secretValueIsRedacted() {
        let secret = SecretValue(Self.secretText)
        var dumped = ""
        dump(secret, to: &dumped)
        let printed = [
            secret.description, secret.debugDescription, "\(secret)", String(describing: secret), String(reflecting: secret),
            dumped, "\(Mirror(reflecting: secret).children.map { "\($0.label ?? ""):\($0.value)" })",
            "\([secret])", "\(Optional(secret) as Any)",
        ]
        for text in printed {
            #expect(!text.contains(Self.secretText), "a description shows the secret: \(text.count) characters")
            #expect(!text.contains("Zq8"))
        }
        #expect(secret.description == SecretValue.redacted)
        #expect(secret.debugDescription == SecretValue.redacted)
        #expect(Mirror(reflecting: secret).children.isEmpty)
        #expect(secret.revealedString() == Self.secretText)
        #expect(secret.count == Self.secretText.utf8.count)
        #expect(secret.withUnsafeBytes { Array($0) } == Array(Self.secretText.utf8))
    }

    @Test("a secret built from a buffer copies it: zeroing the source leaves the secret intact")
    func secretValueCopies() {
        var bytes = Array("0123".utf8)
        let secret = bytes.withUnsafeBytes { SecretValue(copying: $0) }
        for index in bytes.indices { bytes[index] = 0 }
        #expect(secret.revealedString() == "0123")
        #expect(OneTimeCode(code: secret, period: .seconds(30)).code.description == SecretValue.redacted)
    }

    // MARK: Origins

    @Test("origins normalize case, a trailing dot, default ports and IPv6 brackets")
    func originNormalization() throws {
        let origin = try #require(CredentialOrigin(scheme: "HTTPS", host: "Example.COM.", port: 443))
        #expect(origin == CredentialOrigin(scheme: "https", host: "example.com", port: nil))
        #expect(origin == CredentialOrigin(scheme: "https", host: "example.com", port: 0))
        #expect(origin.description == "https://example.com")
        #expect(origin.effectivePort == 443)
        #expect(CredentialOrigin(scheme: "http", host: "localhost", port: 8080)?.description == "http://localhost:8080")
        #expect(CredentialOrigin(scheme: "http", host: "[::1]", port: 80)?.description == "http://[::1]")
        #expect(CredentialOrigin(scheme: "http", host: "[::1]", port: 80)?.isLoopback == true)
        #expect(CredentialOrigin(scheme: "http", host: "127.0.0.2", port: nil)?.isLoopback == true, "all of 127.0.0.0/8")
        #expect(CredentialOrigin(scheme: "http", host: "LocalHost.", port: nil)?.isLoopback == true)
        #expect(CredentialOrigin(scheme: "http", host: "localhost.example.com", port: nil)?.isLoopback == false)
        #expect(CredentialOrigin(scheme: "http", host: "192.0.2.1", port: nil)?.isLoopback == false)
        #expect(CredentialOrigin(url: URL(string: "https://Sub.Example.com:8443/login?x=1")!)?.description == "https://sub.example.com:8443")
        #expect(CredentialOrigin(scheme: "", host: "example.com", port: nil) == nil)
        #expect(CredentialOrigin(scheme: "https", host: "", port: nil) == nil)
        #expect(CredentialOrigin(scheme: "https", host: "a b", port: nil) == nil)
        #expect(CredentialOrigin(scheme: "https", host: "example.com", port: 70_000) == nil)
        #expect(CredentialOrigin(scheme: "1http", host: "example.com", port: nil) == nil)
        #expect(CredentialOrigin(url: URL(string: "about:blank")!) == nil)
    }

    // MARK: credentials.json

    @Test("credentials.json: a missing file, a missing section, and each malformed shape")
    func configLookups() throws {
        func lookup(_ json: String) -> CredentialsConfigFile.Lookup {
            CredentialsConfigFile.section(for: "demo", in: Data(json.utf8))
        }
        #expect(lookup(#"{"version": 1}"#) == .missingSection)
        #expect(lookup(#"{"version": 1, "providers": {}}"#) == .missingSection)
        #expect(lookup(#"{"version": 1, "providers": {"other": {}}}"#) == .missingSection)
        #expect(lookup("{") == .malformed("it is not valid JSON"))
        #expect(lookup("[1]") == .malformed("its top level is not a JSON object"))
        #expect(lookup(#"{"providers": {}}"#) == .malformed("its \"version\" is not 1"))
        #expect(lookup(#"{"version": 2, "providers": {}}"#) == .malformed("its \"version\" is not 1"))
        #expect(lookup(#"{"version": "1", "providers": {}}"#) == .malformed("its \"version\" is not 1"))
        #expect(lookup(#"{"version": true, "providers": {}}"#) == .malformed("its \"version\" is not 1"))
        #expect(lookup(#"{"version": 1, "providers": []}"#) == .malformed("its \"providers\" is not an object"))
        #expect(lookup(#"{"version": 1, "providers": {"demo": "x"}}"#) == .malformed("its \"providers\".\"demo\" is not an object"))
        let section = lookup(#"{"version": 1, "later": true, "providers": {"demo": {"account": "a"}}}"#)
        guard case .section(let data) = section else {
            Issue.record("expected a section, got \(section)")
            return
        }
        #expect(String(decoding: data, as: UTF8.self) == #"{"account":"a"}"#)
        #expect(CredentialsConfigFile.section(for: "demo", in: Data(count: CredentialsConfigFile.maximumBytes + 1))
            == .malformed("it is larger than \(CredentialsConfigFile.maximumBytes) bytes"))

        let folder = FileManager.default.temporaryDirectory.appending(path: "offstage-credentials-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = CredentialsConfigFile(stateFolder: folder)
        #expect(file.url.lastPathComponent == "credentials.json")
        #expect(file.section(for: "demo") == .missingFile)
        try Data(#"{"version": 1, "providers": {"demo": {"account": "a"}}}"#.utf8).write(to: file.url)
        #expect(file.section(for: "demo") == .section(Data(#"{"account":"a"}"#.utf8)))
    }

    // MARK: Lock

    @Test("the session dictionary reads as locked when the screen is locked or the session is off the console")
    func lockDecision() {
        #expect(!SessionScreenLock.isLocked(session: [:]))
        #expect(!SessionScreenLock.isLocked(session: ["kCGSSessionOnConsoleKey": true]))
        #expect(SessionScreenLock.isLocked(session: ["CGSSessionScreenIsLocked": true, "kCGSSessionOnConsoleKey": true]))
        #expect(!SessionScreenLock.isLocked(session: ["CGSSessionScreenIsLocked": false]))
        #expect(SessionScreenLock.isLocked(session: ["kCGSSessionOnConsoleKey": false]))
        // The live check reads the session without asking anything; while tests run the screen is unlocked.
        _ = SessionScreenLock().isScreenLocked()
    }

    // MARK: Errors and states

    @Test("errors read as their instructions, and the locked text is the measured one")
    func errorTexts() throws {
        #expect(CredentialError.locked.description == "the Mac is locked; try again after unlocking")
        #expect(CredentialError.approvalRequired("approve the app in the manager").description == "approve the app in the manager")
        #expect(CredentialError.timedOut("did not answer within 15 s").description == "did not answer within 15 s")
        let origin = try #require(CredentialOrigin(scheme: "https", host: "example.com", port: nil))
        #expect(CredentialError.originMismatch(origin: origin, itemWebsites: ["https://other.test"]).description
            == "the item is not for https://example.com (its websites: https://other.test); nothing was filled")
        #expect(CredentialProviderState.locked.name == "locked")
        #expect(CredentialProviderState.locked.detail == CredentialError.lockedMessage)
        #expect(CredentialProviderState.ready.detail == nil)
        #expect(CredentialProviderState.notConfigured("x").name == "not_configured")
        #expect(CredentialProviderState.needsApproval("y").name == "needs_approval")
        #expect(CredentialProviderState.unavailable("z").detail == "z")
    }

    @Test("a one-time code's remaining time follows the epoch-aligned period")
    func oneTimeCodeRemaining() {
        let code = OneTimeCode(code: SecretValue("123456"), period: .seconds(30))
        #expect(code.remaining(at: Date(timeIntervalSince1970: 60)) == .seconds(30))
        #expect(code.remaining(at: Date(timeIntervalSince1970: 85)) == .seconds(5))
        #expect(code.remaining(at: Date(timeIntervalSince1970: 89.5)) == .milliseconds(500))
    }

    @Test("the system clock moves forward and its sleep returns at the deadline")
    func systemClock() async throws {
        let clock = SystemCredentialClock()
        let start = clock.now()
        try await clock.sleep(until: start + .milliseconds(20))
        #expect(clock.now() - start >= .milliseconds(20))
    }
}
