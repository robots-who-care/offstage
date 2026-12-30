import Foundation
import Synchronization
import Testing
@testable import Credentials

/// A provider with scripted answers: a value for `resolve` and a code for `oneTimeCode`, or an error, and candidates whose
/// usernames are hints. Nothing here reaches a password manager.
private final class ScriptedProvider: CredentialProvider {
    let name = "scripted"
    let resolved: Result<String, CredentialError>
    let code: Result<String, CredentialError>

    init(resolved: Result<String, CredentialError> = .success("fx-Registered-Password-55"),
         code: Result<String, CredentialError> = .success("306118")) {
        self.resolved = resolved
        self.code = code
    }

    func state() -> CredentialProviderState { .needsApproval("approve it") }

    func candidates(for origin: CredentialOrigin) async throws(CredentialError) -> [CredentialCandidate] {
        [CredentialCandidate(id: CredentialItemID(rawValue: "scripted/1"), title: "Item", websites: [], username: "fx-hint-user", hasOneTimeCode: true)]
    }

    func resolve(_ request: SecretRequest) async throws(CredentialError) -> SecretValue {
        SecretValue(try resolved.get())
    }

    func oneTimeCode(for item: CredentialItemID, boundTo origin: CredentialOrigin) async throws(CredentialError) -> OneTimeCode {
        OneTimeCode(code: SecretValue(try code.get()), period: .seconds(30))
    }
}

/// `RegisteringCredentialProvider` (ofs-57v.6): every password and one-time code the wrapped provider resolves reaches the
/// registrar before the caller gets it, a password for the life of the process and a code for its retention; nothing else
/// does, a resolved username included. Values are compared, never printed.
@Suite("Registering credential provider")
struct RegisteringCredentialProviderTests {
    let origin = CredentialOrigin(scheme: "http", host: "127.0.0.1", port: 18461)!

    /// The registrations a provider made, as (value, retention).
    final class Registrations: Sendable {
        private let entries = Mutex<[(String, ResolvedSecretRetention)]>([])
        func add(_ value: SecretValue, _ retention: ResolvedSecretRetention) { entries.withLock { $0.append((value.revealedString(), retention)) } }
        var all: [(String, ResolvedSecretRetention)] { entries.withLock { $0 } }
    }

    @Test("a resolved password is registered for the process before the caller gets it, a code for two periods and 30 s; a username is not")
    func registersEveryResolvedValue() async throws {
        let registrations = Registrations()
        let provider = RegisteringCredentialProvider(ScriptedProvider()) { registrations.add($0, $1) }
        let username = try await provider.resolve(SecretRequest(item: CredentialItemID(rawValue: "scripted/1"), field: .username, origin: origin))
        #expect(!username.isEmpty && registrations.all.isEmpty, "a resolved username passes through unregistered")
        let value = try await provider.resolve(SecretRequest(item: CredentialItemID(rawValue: "scripted/1"), field: .password, origin: origin))
        let registered = try #require(registrations.all.last)
        let same = registered.0 == value.revealedString()
        #expect(same, "the password the caller got (\(value.count) bytes) is the value registered")
        #expect(registered.1 == .process)
        let code = try await provider.oneTimeCode(for: CredentialItemID(rawValue: "scripted/1"), boundTo: origin)
        let last = try #require(registrations.all.last)
        #expect(last.0 == code.code.revealedString())
        #expect(last.1 == .duration(.seconds(90)) && last.1.duration == .seconds(90))
        #expect(ResolvedSecretRetention.process.duration == nil)
        #expect(RegisteringCredentialProvider.oneTimeCodeRetention(period: .seconds(60)) == .seconds(150))
        #expect(registrations.all.count == 2)
    }

    @Test("candidates, name and state pass through untouched and register nothing; neither do errors or empty values")
    func registersNothingElse() async throws {
        let registrations = Registrations()
        let provider = RegisteringCredentialProvider(ScriptedProvider()) { registrations.add($0, $1) }
        #expect(provider.name == "scripted" && provider.state() == .needsApproval("approve it"))
        #expect(try await provider.candidates(for: origin).map(\.username) == ["fx-hint-user"])
        #expect(registrations.all.isEmpty, "a candidate's username is a hint, not a resolved value")

        let failing = RegisteringCredentialProvider(ScriptedProvider(resolved: .failure(.originMismatch(origin: origin, itemWebsites: [])),
                                                                     code: .failure(.notFound("no code")))) { registrations.add($0, $1) }
        await #expect(throws: CredentialError.originMismatch(origin: origin, itemWebsites: [])) {
            _ = try await failing.resolve(SecretRequest(item: CredentialItemID(rawValue: "scripted/1"), field: .password, origin: origin))
        }
        await #expect(throws: CredentialError.notFound("no code")) {
            _ = try await failing.oneTimeCode(for: CredentialItemID(rawValue: "scripted/1"), boundTo: origin)
        }
        let empty = RegisteringCredentialProvider(ScriptedProvider(resolved: .success(""), code: .success(""))) { registrations.add($0, $1) }
        #expect(try await empty.resolve(SecretRequest(item: CredentialItemID(rawValue: "scripted/1"), field: .username, origin: origin)).isEmpty)
        #expect(try await empty.oneTimeCode(for: CredentialItemID(rawValue: "scripted/1"), boundTo: origin).code.isEmpty)
        #expect(registrations.all.isEmpty)
    }

    @Test("over a selectable provider, it registers whatever the selected one resolves, before and after a switch")
    func followsTheSelection() async throws {
        let registrations = Registrations()
        let selectable = SelectableCredentialProvider(default: ScriptedProvider(resolved: .success("fx-First-Provider-1")),
                                                      alternatives: [Named("fixture", ScriptedProvider(resolved: .success("fx-Second-Provider-2")))])
        let provider = RegisteringCredentialProvider(selectable) { registrations.add($0, $1) }
        let request = SecretRequest(item: CredentialItemID(rawValue: "scripted/1"), field: .password, origin: origin)
        _ = try await provider.resolve(request)
        try selectable.select("fixture")
        #expect(provider.name == "fixture")
        _ = try await provider.resolve(request)
        #expect(registrations.all.map(\.0) == ["fx-First-Provider-1", "fx-Second-Provider-2"])
    }

    /// A provider under another name.
    private final class Named: CredentialProvider {
        let name: String
        let base: ScriptedProvider
        init(_ name: String, _ base: ScriptedProvider) {
            self.name = name
            self.base = base
        }
        func state() -> CredentialProviderState { .ready }
        func candidates(for origin: CredentialOrigin) async throws(CredentialError) -> [CredentialCandidate] { try await base.candidates(for: origin) }
        func resolve(_ request: SecretRequest) async throws(CredentialError) -> SecretValue { try await base.resolve(request) }
        func oneTimeCode(for item: CredentialItemID, boundTo origin: CredentialOrigin) async throws(CredentialError) -> OneTimeCode {
            try await base.oneTimeCode(for: item, boundTo: origin)
        }
    }
}
