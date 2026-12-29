import Credentials
import Foundation
import HostShell
import RelayWire
import Testing

@testable import Offstage

/// A provider with a name and a state, and nothing behind it: these tests switch between providers, they never call one.
private final class StandInProvider: CredentialProvider {
    let name: String
    let stateValue: CredentialProviderState

    init(_ name: String, state: CredentialProviderState) {
        self.name = name
        stateValue = state
    }

    func state() -> CredentialProviderState { stateValue }
    func candidates(for origin: CredentialOrigin) async throws(CredentialError) -> [CredentialCandidate] { [] }
    func resolve(_ request: SecretRequest) async throws(CredentialError) -> SecretValue { throw .notFound("stand-in") }
    func oneTimeCode(for item: CredentialItemID, boundTo origin: CredentialOrigin) async throws(CredentialError) -> OneTimeCode {
        throw .notFound("stand-in")
    }
}

/// `dev-credential-provider` (ofs-57v.3), wired as `AppController` wires it: a `SelectableCredentialProvider` behind the
/// status and select hooks. The providers are stand-ins, so nothing here reads creds.json or reaches 1Password.
@MainActor
@Suite("Dev credential provider command")
struct DevCredentialProviderCommandTests {
    private static func selectable(withFixture: Bool) -> SelectableCredentialProvider {
        SelectableCredentialProvider(default: StandInProvider("1password", state: .needsApproval("no approval yet in this run")),
                                     alternatives: withFixture ? [StandInProvider("fixture", state: .ready)] : [])
    }

    /// The hooks exactly as `AppController` builds them, plus a count of select calls.
    private static func commands(hooksAreEnabled: Bool, credentials: SelectableCredentialProvider,
                                 selections: Counter = Counter()) -> AppHostCommands {
        AppHostCommands(
            shell: HostShell(stateDirectory: StateDirectory(root: URL(fileURLWithPath: "/nonexistent-offstage-test")), version: "test"),
            version: "test", hooksAreEnabled: { hooksAreEnabled },
            credentials: AppHostCommands.CredentialHooks(
                status: {
                    let provider = credentials.selected
                    let state = provider.state()
                    return CredentialStatus(provider: provider.name, state: state.name, detail: state.detail)
                },
                selfTest: { "{}" },
                available: credentials.availableNames,
                select: { name throws(CredentialSelectionError) in
                    selections.increment()
                    return try credentials.select(name)
                }))
    }

    final class Counter: @unchecked Sendable {
        private let lock = NSLock()
        private var count = 0
        func increment() { lock.withLock { count += 1 } }
        var value: Int { lock.withLock { count } }
    }

    @Test("the hook fails closed when the build is not Apple Development signed, and switches nothing")
    func refusedWithoutDevHooks() {
        let credentials = Self.selectable(withFixture: true)
        let selections = Counter()
        let target = Self.commands(hooksAreEnabled: false, credentials: credentials, selections: selections)
        #expect(target.answer(command: "dev-credential-provider=fixture") == #"{"error":"dev hooks are disabled in this build"}"#)
        #expect(selections.value == 0)
        #expect(credentials.name == "1password")
    }

    @Test("in a dev build it switches to the fixture provider and back; status follows the switch")
    func switches() {
        let credentials = Self.selectable(withFixture: true)
        let target = Self.commands(hooksAreEnabled: true, credentials: credentials)
        #expect(target.answer(command: "dev-credential-provider=fixture")
                == #"{"available":["1password","fixture"],"previous":"1password","provider":"fixture","state":"ready"}"#)
        // What `offstage-mcp status --json` carries as app.credentials (the same closure feeds it).
        #expect(credentials.name == "fixture")
        #expect(credentials.state() == .ready)
        #expect(target.answer(command: "dev-credential-provider=fixture")
                == #"{"available":["1password","fixture"],"previous":"fixture","provider":"fixture","state":"ready"}"#)
        #expect(target.answer(command: "dev-credential-provider=1password")
                == #"{"available":["1password","fixture"],"detail":"no approval yet in this run","previous":"fixture","provider":"1password","state":"needs_approval"}"#)
        #expect(credentials.name == "1password")
    }

    @Test("in a build without the fixture provider, fixture answers that the build has none; 1password still answers")
    func buildWithoutFixture() {
        let credentials = Self.selectable(withFixture: false)
        let target = Self.commands(hooksAreEnabled: true, credentials: credentials)
        let answer = target.answer(command: "dev-credential-provider=fixture")
        #expect(answer == #"{"error":"this build has no fixture provider: only dev builds carry it (scripts/swiftpm.zsh build enables the DevFixtureProvider trait; the Homebrew formula's build does not)"}"#)
        #expect(credentials.name == "1password")
        #expect(target.answer(command: "dev-credential-provider=1password")
                == #"{"available":["1password"],"detail":"no approval yet in this run","previous":"1password","provider":"1password","state":"needs_approval"}"#)
    }

    @Test("an unknown or empty name is refused with the names the hook takes, and selects nothing")
    func unknownName() {
        let selections = Counter()
        let dev = Self.commands(hooksAreEnabled: true, credentials: Self.selectable(withFixture: true), selections: selections)
        #expect(dev.answer(command: "dev-credential-provider=bitwarden") == #"{"error":"dev-credential-provider takes one of 1password, fixture"}"#)
        #expect(dev.answer(command: "dev-credential-provider=") == #"{"error":"dev-credential-provider takes one of 1password, fixture"}"#)
        let formula = Self.commands(hooksAreEnabled: true, credentials: Self.selectable(withFixture: false), selections: selections)
        #expect(formula.answer(command: "dev-credential-provider=bitwarden") == #"{"error":"dev-credential-provider takes one of 1password, fixture"}"#)
        #expect(selections.value == 0)
    }

    @Test("an app with no credential provider refuses the hook with the reason")
    func noProvider() {
        let target = AppHostCommands(
            shell: HostShell(stateDirectory: StateDirectory(root: URL(fileURLWithPath: "/nonexistent-offstage-test")), version: "test"),
            version: "test", hooksAreEnabled: { true })
        #expect(target.answer(command: "dev-credential-provider=fixture")?.contains("this build has no fixture provider") == true)
    }

    @Test("this build carries the fixture provider exactly when it was compiled with the DevFixtureProvider trait")
    func buildConfiguration() {
        #if DevFixtureProvider
        #expect(DevCredentialProviders.buildHasFixture)
        #else
        #expect(!DevCredentialProviders.buildHasFixture)
        #endif
        #expect(DevCredentialProviders.alternatives().map(\.name) == (DevCredentialProviders.buildHasFixture ? ["fixture"] : []))
        #expect(DevCredentialProviders.fixtureName == "fixture")
    }
}
