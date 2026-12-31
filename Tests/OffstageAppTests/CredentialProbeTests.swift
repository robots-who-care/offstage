import Credentials
import Foundation
import HostShell
import RelayWire
import Testing

@testable import Offstage

/// A provider that answers from a script: fixed candidates, or an error for the list or the read, and counts its calls.
/// Nothing here reaches a password manager.
private final class ScriptedProvider: CredentialProvider, @unchecked Sendable {
    let name = "stand-in"
    private let lock = NSLock()
    private var current: CredentialProviderState
    private let found: Result<[CredentialCandidate], CredentialError>
    private let read: Result<SecretValue, CredentialError>
    private(set) var requests: [SecretRequest] = []

    init(state: CredentialProviderState = .needsApproval("no approval yet in this run"),
         found: Result<[CredentialCandidate], CredentialError>, read: Result<SecretValue, CredentialError> = .success(SecretValue("value-never-shown-7"))) {
        current = state
        self.found = found
        self.read = read
    }

    func state() -> CredentialProviderState { lock.withLock { current } }
    func candidates(for origin: CredentialOrigin) async throws(CredentialError) -> [CredentialCandidate] {
        lock.withLock { current = .ready }
        return try found.get()
    }
    func resolve(_ request: SecretRequest) async throws(CredentialError) -> SecretValue {
        lock.withLock { requests.append(request) }
        return try read.get()
    }
    func oneTimeCode(for item: CredentialItemID, boundTo origin: CredentialOrigin) async throws(CredentialError) -> OneTimeCode {
        throw .notFound("stand-in")
    }
}

/// A provider with several accounts where one did not answer: its search gives the others' candidates and the account
/// that did not, which a plain candidate list cannot show.
private final class PartlyAnsweringProvider: CredentialProvider, @unchecked Sendable {
    let name = "stand-in"
    let found: [CredentialCandidate]

    init(found: [CredentialCandidate]) { self.found = found }

    func state() -> CredentialProviderState { .needsApproval("account 1 ready; account 2 needs approval: approve Offstage") }
    func searchCandidates(for origin: CredentialOrigin) async throws(CredentialError) -> CandidateSearch {
        CandidateSearch(candidates: found, unanswered: [UnansweredAccount(position: 2, label: "probe-account-work", error: .approvalRequired("approve Offstage"))])
    }
    func candidates(for origin: CredentialOrigin) async throws(CredentialError) -> [CredentialCandidate] {
        try await searchCandidates(for: origin).candidates
    }
    func resolve(_ request: SecretRequest) async throws(CredentialError) -> SecretValue { SecretValue("value-never-shown-8") }
    func oneTimeCode(for item: CredentialItemID, boundTo origin: CredentialOrigin) async throws(CredentialError) -> OneTimeCode {
        throw .notFound("stand-in")
    }
}

/// A provider whose search fails with `failed` (its text names an item) and which has a scrubbed detail for it, as the
/// 1Password provider notes the bridge's description of a failure (ofs-cel). With `partly`, one account answers and the
/// other's failure comes back unanswered instead.
private final class FailingWithDetailProvider: CredentialProvider, @unchecked Sendable {
    let name = "stand-in"
    static let error = CredentialError.failed("1Password failed: Probe Title Alpha could not be listed")
    static let detail = "account 1 failed: bridge=failed step=items-list vault=1/2 sdk_error=*errors.errorString words=busy; account 2 failed: bridge=failed step=vaults-list sdk_error=*errors.errorString"
    let partly: Bool
    let found: [CredentialCandidate]

    init(partly: Bool, found: [CredentialCandidate] = []) {
        self.partly = partly
        self.found = found
    }

    func state() -> CredentialProviderState { .needsApproval("no approval yet in this run") }
    func searchCandidates(for origin: CredentialOrigin) async throws(CredentialError) -> CandidateSearch {
        guard partly else { throw Self.error }
        return CandidateSearch(candidates: found, unanswered: [UnansweredAccount(position: 2, label: "probe-account-work", error: Self.error)])
    }
    func candidates(for origin: CredentialOrigin) async throws(CredentialError) -> [CredentialCandidate] {
        try await searchCandidates(for: origin).candidates
    }
    func resolve(_ request: SecretRequest) async throws(CredentialError) -> SecretValue { SecretValue("value-never-shown-9") }
    func oneTimeCode(for item: CredentialItemID, boundTo origin: CredentialOrigin) async throws(CredentialError) -> OneTimeCode {
        throw .notFound("stand-in")
    }
    func scrubbedDetail(of error: CredentialError) -> String? { error == Self.error ? Self.detail : nil }
}

/// `dev-credentials-probe` (ofs-57v.2's sitting): counts, states and times only, answered off the listener's queue.
@MainActor
@Suite("Dev credentials probe")
struct CredentialProbeTests {
    private static let candidates = [
        CredentialCandidate(id: CredentialItemID(rawValue: "vault-1.item-alpha"), title: "Probe Title Alpha",
                            websites: [CredentialWebsite(url: "https://example.com", autofill: .anywhereOnWebsite)],
                            username: "probe-user-alpha", hasOneTimeCode: true),
        CredentialCandidate(id: CredentialItemID(rawValue: "vault-1.item-beta"), title: "Probe Title Beta",
                            websites: [CredentialWebsite(url: "https://example.com", autofill: .anywhereOnWebsite)],
                            username: nil, hasOneTimeCode: nil),
    ]
    private static let secretWords = ["vault-1", "item-alpha", "item-beta", "Probe Title", "probe-user", "value-never-shown", "probe-account"]

    private static func commands(hooksAreEnabled: Bool = true, provider: (any CredentialProvider)?) -> AppHostCommands {
        AppHostCommands(
            shell: HostShell(stateDirectory: StateDirectory(root: URL(fileURLWithPath: "/nonexistent-offstage-test")), version: "test"),
            version: "test", hooksAreEnabled: { hooksAreEnabled },
            credentials: AppHostCommands.CredentialHooks(status: { nil }, selfTest: { "{}" }, provider: provider))
    }

    private static func answer(_ commands: AppHostCommands, _ command: String) async -> [String: Any]? {
        guard let later = commands.answerLater(command: command) else { return nil }
        let json = await later()
        for word in secretWords { #expect(!json.contains(word), "the answer names \(word): \(json)") }
        return try? JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: Any]
    }

    @Test("an account that did not answer while others did is given by position and error kind, never by name (ofs-o8t)")
    func unansweredAccounts() async throws {
        let target = Self.commands(provider: PartlyAnsweringProvider(found: Self.candidates))
        let answer = try #require(await Self.answer(target, #"dev-credentials-probe={"origin":"https://example.com","resolve":true}"#))
        #expect(answer["candidates"] as? Int == 2)
        #expect(answer["resolved"] as? Bool == true)
        let unanswered = try #require(answer["accounts_unanswered"] as? [[String: Any]])
        #expect(unanswered.count == 1)
        #expect(unanswered.first?["position"] as? Int == 2)
        #expect(unanswered.first?["error_kind"] as? String == "approval_required")
        #expect(answer["error"] == nil && answer["error_kind"] == nil, "a partial answer is not an error")
        let everyone = try #require(await Self.answer(Self.commands(provider: ScriptedProvider(found: .success(Self.candidates))),
                                                      #"dev-credentials-probe={"origin":"https://example.com"}"#))
        #expect(everyone["accounts_unanswered"] == nil, "absent when every account answered")
    }

    @Test("a failed error keeps its text withheld but carries the provider's scrubbed detail, for the error and an unanswered account (ofs-cel)")
    func failedDetail() async throws {
        let failed = try #require(await Self.answer(Self.commands(provider: FailingWithDetailProvider(partly: false)),
                                                    #"dev-credentials-probe={"origin":"https://example.com"}"#))
        #expect(failed["failed_step"] as? String == "candidates" && failed["error_kind"] as? String == "failed")
        #expect(failed["error"] == nil, "the text may name an item")
        #expect(failed["error_detail"] as? String == FailingWithDetailProvider.detail)
        let partly = try #require(await Self.answer(Self.commands(provider: FailingWithDetailProvider(partly: true, found: Self.candidates)),
                                                    #"dev-credentials-probe={"origin":"https://example.com"}"#))
        #expect(partly["candidates"] as? Int == 2 && partly["error_detail"] == nil)
        let unanswered = try #require(partly["accounts_unanswered"] as? [[String: Any]])
        #expect(unanswered.first?["position"] as? Int == 2 && unanswered.first?["error_kind"] as? String == "failed")
        #expect(unanswered.first?["detail"] as? String == FailingWithDetailProvider.detail)
        // A provider with no detail adds none.
        let plain = try #require(await Self.answer(Self.commands(provider: ScriptedProvider(found: .failure(.failed("Probe Title Beta: no")))),
                                                   #"dev-credentials-probe={"origin":"https://example.com"}"#))
        #expect(plain["error_kind"] as? String == "failed" && plain["error_detail"] == nil && plain["error"] == nil)
    }

    @Test("it lists one origin's items and reads the first password, answering counts, states and times only")
    func countsOnly() async throws {
        let provider = ScriptedProvider(found: .success(Self.candidates))
        let target = Self.commands(provider: provider)
        let answer = try #require(await Self.answer(target, #"dev-credentials-probe={"origin":"https://Example.com/login","resolve":true}"#))
        #expect(answer["provider"] as? String == "stand-in")
        #expect(answer["origin"] as? String == "https://example.com")
        #expect(answer["state_before"] as? String == "needs_approval")
        #expect(answer["state_after"] as? String == "ready")
        #expect(answer["candidates"] as? Int == 2)
        #expect(answer["with_username"] as? Int == 1)
        #expect(answer["with_one_time_code"] as? Int == 1)
        #expect((answer["candidates_ms"] as? Int ?? -1) >= 0)
        #expect(answer["resolved"] as? Bool == true)
        #expect((answer["resolve_ms"] as? Int ?? -1) >= 0)
        #expect(answer["error_kind"] == nil && answer["error"] == nil && answer["failed_step"] == nil)
        #expect(provider.requests == [SecretRequest(item: CredentialItemID(rawValue: "vault-1.item-alpha"), field: .password,
                                                    origin: try #require(CredentialOrigin(scheme: "https", host: "example.com", port: nil)))])
    }

    @Test("without resolve, or with no match, nothing is read")
    func noReadUnlessAsked() async throws {
        let listed = ScriptedProvider(found: .success(Self.candidates))
        let answer = try #require(await Self.answer(Self.commands(provider: listed), #"dev-credentials-probe={"origin":"https://example.com"}"#))
        #expect(answer["candidates"] as? Int == 2 && answer["resolved"] == nil && answer["resolve_ms"] == nil)
        #expect(listed.requests.isEmpty)
        let empty = ScriptedProvider(found: .success([]))
        let none = try #require(await Self.answer(Self.commands(provider: empty), #"dev-credentials-probe={"origin":"https://example.com","resolve":true}"#))
        #expect(none["candidates"] as? Int == 0 && none["resolved"] == nil)
        #expect(empty.requests.isEmpty)
    }

    @Test("an error gives its kind always, and its text only when the text is the provider's instruction to the person")
    func errorsSayOnlyWhatIsSafe() async throws {
        let sayable: [(CredentialError, String)] = [
            (.approvalRequired("approve Offstage in 1Password"), "approval_required"), (.locked, "locked"),
            (.timedOut("1Password did not answer within 30 s"), "timed_out"), (.notConfigured("set the account"), "not_configured"),
            (.unavailable("1Password is not running"), "unavailable"), (.rateLimited("too many requests"), "rate_limited"), (.canceled, "canceled"),
        ]
        for (error, kind) in sayable {
            let answer = try #require(await Self.answer(Self.commands(provider: ScriptedProvider(found: .failure(error))),
                                                        #"dev-credentials-probe={"origin":"https://example.com","resolve":true}"#))
            #expect(answer["failed_step"] as? String == "candidates" && answer["error_kind"] as? String == kind)
            #expect(answer["error"] as? String == error.description)
            #expect(answer["candidates"] == nil && answer["resolved"] == nil)
        }
        let origin = try #require(CredentialOrigin(scheme: "https", host: "example.com", port: nil))
        let silent: [(CredentialError, String)] = [
            (.notFound("item-alpha has no password"), "not_found"), (.failed("Probe Title Alpha: SDK said no"), "failed"),
            (.invalidRequest("vault-1.item-beta is not ours"), "invalid_request"),
            (.originMismatch(origin: origin, itemWebsites: ["https://probe-user-alpha.example"]), "origin_mismatch"),
        ]
        for (error, kind) in silent {
            let answer = try #require(await Self.answer(Self.commands(provider: ScriptedProvider(found: .success(Self.candidates), read: .failure(error))),
                                                        #"dev-credentials-probe={"origin":"https://example.com","resolve":true}"#))
            #expect(answer["failed_step"] as? String == "resolve" && answer["error_kind"] as? String == kind)
            #expect(answer["error"] == nil, "\(kind) must not carry its text")
            #expect(answer["candidates"] as? Int == 2 && answer["resolved"] as? Bool == false)
        }
    }

    @Test("refused at once, asking the provider nothing: hooks disabled, no provider, or a request without an http(s) origin")
    func refusals() async throws {
        let provider = ScriptedProvider(found: .success(Self.candidates))
        let disabled = try #require(Self.commands(hooksAreEnabled: false, provider: provider)
            .answerLater(command: #"dev-credentials-probe={"origin":"https://example.com"}"#))
        #expect(await disabled() == #"{"error":"dev hooks are disabled in this build"}"#)
        let missing = try #require(Self.commands(provider: nil).answerLater(command: #"dev-credentials-probe={"origin":"https://example.com"}"#))
        #expect(await missing() == #"{"error":"this app has no credential provider"}"#)
        for argument in ["", "{}", #"{"origin":"example.com"}"#, #"{"origin":"ftp://example.com"}"#, #"{"origin":"file:///etc/hosts"}"#, "not json"] {
            let later = try #require(Self.commands(provider: provider).answerLater(command: "dev-credentials-probe=" + argument))
            #expect(await later().contains("dev-credentials-probe needs"), "\(argument)")
        }
        #expect(provider.state() == .needsApproval("no approval yet in this run"), "the provider was never called")
        #expect(provider.requests.isEmpty)
    }

    @Test("only the probe is answered later; every other command keeps the synchronous path, and the probe has no synchronous answer")
    func onlyTheProbeIsLater() {
        let target = Self.commands(provider: ScriptedProvider(found: .success([])))
        #expect(target.answerLater(command: "counters") == nil)
        #expect(target.answerLater(command: "dev-credential-provider=fixture") == nil)
        #expect(target.answer(command: #"dev-credentials-probe={"origin":"https://example.com"}"#) == nil)
    }
}
