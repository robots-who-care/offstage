/// How long a value a provider resolved is kept from every reply (ofs-57v.6): what `RegisteringCredentialProvider` tells
/// its registrar.
public enum ResolvedSecretRetention: Equatable, Sendable {
    /// For the life of the app process: a password.
    case process
    /// For this long from the moment it was resolved: a one-time code, which no server takes once its period and the
    /// server's tolerance for a clock a step behind have passed.
    case duration(Duration)

    /// The duration, or nil for the life of the process.
    public var duration: Duration? {
        switch self {
        case .process: nil
        case .duration(let duration): duration
        }
    }
}

/// A provider that hands every secret it resolves to a registrar before the caller gets it (ofs-57v.6): the password
/// `resolve` returns, and the code `oneTimeCode` returns. The app wraps its own provider in one
/// (`AppCredentials`) whose registrar adds the value to the process-wide redaction set, so every caller of that provider
/// (the secret fill, `sign_in` and `fill_totp` with ofs-57v.8 and .9, the dev credentials probe) passes through the same
/// registration, and a value is in the set before any page holds it.
///
/// - A value is registered as soon as the provider returns it, also when the caller has stopped waiting (a time limit, a
///   canceled call): such a value reaches no page, and registering it costs nothing.
/// - An empty value is not registered: it is no secret, and a fill refuses it as not found.
/// - A username is not registered: the agent already sees it in a
///   candidate list, a page that says who is signed in stays readable, and a short or common one ("admin") would turn
///   unrelated text into the placeholder for the rest of the process. The call that fills it hides it in its own reply
///   (`sign_in`, ofs-57v.8, through the call's own redaction).
/// - Candidates, and a search's unanswered accounts, are passed through untouched.
/// - `name` and `state()` are the wrapped provider's, so status shows which provider answers.
public final class RegisteringCredentialProvider: CredentialProvider {
    /// The provider that resolves.
    public let base: any CredentialProvider
    private let register: @Sendable (SecretValue, ResolvedSecretRetention) -> Void

    /// `register` is called with every non-empty password and one-time code `base` resolves, before the value is returned;
    /// it must not keep the `SecretValue` beyond what it registers.
    public init(_ base: any CredentialProvider, registeringWith register: @escaping @Sendable (SecretValue, ResolvedSecretRetention) -> Void) {
        self.base = base
        self.register = register
    }

    /// How long a one-time code with this period is kept: two periods (the rest of its own, at most one, and the step a
    /// server may still accept from a client whose clock is behind) plus 30 s of margin. 90 s for the usual 30 s period.
    public static func oneTimeCodeRetention(period: Duration) -> Duration {
        period * 2 + .seconds(30)
    }

    public var name: String { base.name }

    public func state() -> CredentialProviderState { base.state() }

    public func candidates(for origin: CredentialOrigin) async throws(CredentialError) -> [CredentialCandidate] {
        try await base.candidates(for: origin)
    }

    public func searchCandidates(for origin: CredentialOrigin) async throws(CredentialError) -> CandidateSearch {
        try await base.searchCandidates(for: origin)
    }

    public func resolve(_ request: SecretRequest) async throws(CredentialError) -> SecretValue {
        let value = try await base.resolve(request)
        if request.field == .password, !value.isEmpty { register(value, .process) }
        return value
    }

    public func oneTimeCode(for item: CredentialItemID, boundTo origin: CredentialOrigin) async throws(CredentialError) -> OneTimeCode {
        let code = try await base.oneTimeCode(for: item, boundTo: origin)
        if !code.code.isEmpty { register(code.code, .duration(Self.oneTimeCodeRetention(period: code.period))) }
        return code
    }

    public func scrubbedDetail(of error: CredentialError) -> String? { base.scrubbedDetail(of: error) }
}
