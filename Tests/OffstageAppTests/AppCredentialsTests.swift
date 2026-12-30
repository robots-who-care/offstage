import Credentials
import Foundation
import MCPTools
import Testing

@testable import Offstage

/// A provider that resolves one made-up value and a made-up one-time code, under a name; nothing behind it.
private final class ResolvingStandIn: CredentialProvider {
    let name: String
    let value: String

    init(_ name: String, value: String) {
        self.name = name
        self.value = value
    }

    func state() -> CredentialProviderState { .ready }
    func candidates(for origin: CredentialOrigin) async throws(CredentialError) -> [CredentialCandidate] { [] }
    func resolve(_ request: SecretRequest) async throws(CredentialError) -> SecretValue { SecretValue(value) }
    func oneTimeCode(for item: CredentialItemID, boundTo origin: CredentialOrigin) async throws(CredentialError) -> OneTimeCode {
        OneTimeCode(code: SecretValue("\(value.count)0417"), period: .seconds(30))
    }
}

/// `AppCredentials` (ofs-57v.6): the provider every resolving caller in the app gets registers what the selected provider
/// resolves in the redaction set, before and after the dev hook switches the selection. Stand-ins only: nothing reads
/// creds.json or reaches 1Password.
@Suite("App credentials")
struct AppCredentialsTests {
    let request = SecretRequest(item: CredentialItemID(rawValue: "stand-in/1"), field: .password,
                                origin: CredentialOrigin(scheme: "http", host: "127.0.0.1", port: 18461)!)

    @Test("what the selected provider resolves is redacted from then on, the selection switched or not")
    func registersThroughTheSelection() async throws {
        let redaction = RedactionSet()
        let credentials = AppCredentials(default: ResolvingStandIn("1password", value: "fx-App-Default-Value-4"),
                                         alternatives: [ResolvingStandIn("fixture", value: "fx-App-Fixture-Value-9")], redaction: redaction)
        #expect(credentials.provider.name == "1password" && credentials.selectable.availableNames == ["1password", "fixture"])
        #expect(redaction.redact("fx-App-Default-Value-4") == "fx-App-Default-Value-4", "nothing is registered before a value is resolved")

        let first = try await credentials.provider.resolve(request)
        #expect(redaction.redact("echo \(first.revealedString())") == "echo [redacted]")
        _ = try credentials.selectable.select("fixture")
        #expect(credentials.provider.name == "fixture", "the registering provider forwards to the selection")
        let second = try await credentials.provider.resolve(request)
        #expect(redaction.redact("echo \(second.revealedString()) and fx-App-Default-Value-4") == "echo [redacted] and [redacted]")
        let code = try await credentials.provider.oneTimeCode(for: request.item, boundTo: request.origin)
        #expect(redaction.redact("code \(code.code.revealedString())") == "code [redacted]")
    }
}
