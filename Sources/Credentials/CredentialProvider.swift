/// The credential-provider interface (ofs-57v.2). The tools (`sign_in`, `fill_totp`) and the fill lock talk only to
/// this protocol, and this module names no password manager: each provider is its own module (the password manager's, and the fixture provider
/// that dev builds alone compile in, ofs-57v.3), so another password manager is a new module with no change to the tools.
/// `SelectableCredentialProvider` lets a build that carries more than one switch between them. scripts/check-boundaries.zsh
/// keeps password managers' names out of this module.
///
/// Every operation is bound by deadlines the provider enforces itself, and fails with a `CredentialError` whose text
/// says what to do; nothing fails silently. Secrets come back as `SecretValue`, whose descriptions are redacted.
public protocol CredentialProvider: Sendable {
    /// A short stable name for status and logs, and the provider's section in `credentials.json`.
    var name: String { get }

    /// The approval state, read without asking the password manager anything: no client is created, nothing is
    /// shown, and it returns at once. Safe to call from any thread, the main thread included.
    func state() -> CredentialProviderState

    /// The items whose websites match `origin` (the target frame's security origin), with non-secret details only.
    /// An empty list means no item matches. A provider with several accounts returns the candidates of the accounts that
    /// answered; `searchCandidates(for:)` also says which did not.
    func candidates(for origin: CredentialOrigin) async throws(CredentialError) -> [CredentialCandidate]

    /// The candidates, as `candidates(for:)`, with the accounts that did not answer and why (a sign-in lists what
    /// answered and names the rest). Throws only when no account answers. The default, for a provider without accounts,
    /// is `candidates(for:)` with nothing unanswered; a provider that wraps another forwards it.
    func searchCandidates(for origin: CredentialOrigin) async throws(CredentialError) -> CandidateSearch

    /// One field of an item, for a fill into a frame whose origin is `request.origin`. Refused with
    /// `CredentialError.originMismatch` unless the item matches that origin when it is read, so a fill stays bound to
    /// the frame it was asked for.
    func resolve(_ request: SecretRequest) async throws(CredentialError) -> SecretValue

    /// The current one-time code of an item, bound to the frame's origin the same way.
    func oneTimeCode(for item: CredentialItemID, boundTo origin: CredentialOrigin) async throws(CredentialError) -> OneTimeCode

    /// What this provider can say about an error it threw recently beyond the error's text, in words safe for any log or
    /// answer: the password manager's error code or type and the step that failed, never an item, vault, account,
    /// website or value. For `failed` errors, whose text is the password manager's own and may name an item, so a
    /// failure stays diagnosable where the text must be withheld. Nil when the provider has nothing (the default).
    func scrubbedDetail(of error: CredentialError) -> String?
}

extension CredentialProvider {
    public func searchCandidates(for origin: CredentialOrigin) async throws(CredentialError) -> CandidateSearch {
        CandidateSearch(candidates: try await candidates(for: origin))
    }

    public func scrubbedDetail(of error: CredentialError) -> String? { nil }
}

/// What a provider can do right now, as `CredentialProvider.state()` reports it (and `offstage-mcp status --json`).
public enum CredentialProviderState: Equatable, Sendable {
    /// The person has not set the provider up; the text says what to set and where.
    case notConfigured(String)
    /// Approved and in use: the next call is not expected to ask the person anything.
    case ready
    /// The next call will ask the person to approve in the password manager (no approval yet in this run, an
    /// approval that lapsed or was revoked, or one being waited for); the text says which.
    case needsApproval(String)
    /// The Mac's screen is locked: every call fails at once with `CredentialError.locked`.
    case locked
    /// The provider cannot be used; the text says why (not installed, malformed configuration, a stale bridge...).
    case unavailable(String)

    /// The state's name in status output: `not_configured`, `ready`, `needs_approval`, `locked`, `unavailable`.
    public var name: String {
        switch self {
        case .notConfigured: "not_configured"
        case .ready: "ready"
        case .needsApproval: "needs_approval"
        case .locked: "locked"
        case .unavailable: "unavailable"
        }
    }

    /// The state's explanation, when it has one.
    public var detail: String? {
        switch self {
        case .notConfigured(let text), .needsApproval(let text), .unavailable(let text): text
        case .ready: nil
        case .locked: CredentialError.lockedMessage
        }
    }
}

/// Why a credential operation failed. Every case reads as a sentence that says what happened or what to do, and none
/// ever carries a secret value.
public enum CredentialError: Error, Equatable, Sendable, CustomStringConvertible {
    /// The provider is not set up; the text says what to set and where.
    case notConfigured(String)
    /// The Mac's screen is locked. Nothing was asked of the password manager (spike 4: a read started on a locked
    /// screen never returned).
    case locked
    /// The password manager wanted the person's approval and did not get it in time, or was refused. The text is the
    /// provider's instruction to the person (which app to approve, and where).
    case approvalRequired(String)
    /// A call did not answer within its deadline. The caller got this at the deadline; the call's late result, if any,
    /// is dropped.
    case timedOut(String)
    /// The provider cannot be used now; the text says why.
    case unavailable(String)
    /// No such item, or the item has no such field.
    case notFound(String)
    /// The item is not for the frame's origin, so nothing was filled from it.
    case originMismatch(origin: CredentialOrigin, itemWebsites: [String])
    /// The request is invalid (an item id this provider did not issue, an unsupported field).
    case invalidRequest(String)
    /// The password manager refused the call for too many requests.
    case rateLimited(String)
    /// The caller's task was canceled; the call's result, if it comes, is dropped.
    case canceled
    /// Anything else, in the provider's words.
    case failed(String)

    /// The text of `locked` (ofs-1t4.11).
    public static let lockedMessage = "the Mac is locked; try again after unlocking"

    /// The case's name, for logs and counts that must not carry the text: `not_configured`, `locked`,
    /// `approval_required`, `timed_out`, `unavailable`, `not_found`, `origin_mismatch`, `invalid_request`,
    /// `rate_limited`, `canceled`, `failed`.
    public var kind: String {
        switch self {
        case .notConfigured: "not_configured"
        case .locked: "locked"
        case .approvalRequired: "approval_required"
        case .timedOut: "timed_out"
        case .unavailable: "unavailable"
        case .notFound: "not_found"
        case .originMismatch: "origin_mismatch"
        case .invalidRequest: "invalid_request"
        case .rateLimited: "rate_limited"
        case .canceled: "canceled"
        case .failed: "failed"
        }
    }

    public var description: String {
        switch self {
        case .notConfigured(let text), .approvalRequired(let text), .timedOut(let text), .unavailable(let text),
             .notFound(let text), .invalidRequest(let text), .rateLimited(let text), .failed(let text):
            text
        case .locked:
            Self.lockedMessage
        case .originMismatch(let origin, let websites):
            "the item is not for \(origin) (its websites: \(websites.isEmpty ? "none" : websites.joined(separator: ", "))); nothing was filled"
        case .canceled:
            "the credential call was canceled"
        }
    }
}
