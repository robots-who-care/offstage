import Credentials
import Foundation

/// `dev-credentials-probe` (ofs-57v.2's sitting): asks the app's credential provider for the items matching one origin,
/// and optionally reads the first match's password, so a person can watch the password manager's approval prompt, the
/// re-prompt after a lapse or a screen lock, and the call times, from the real signed app.
///
/// The answer carries counts, states and times only: no item id, title, username, website, account or value, and not a
/// value's length; an account that did not answer while others did is given by its position. An error carries its kind
/// always and its text only for kinds whose text is the provider's instruction to the person (`notFound`,
/// `originMismatch`, `invalidRequest` and `failed` may name items or carry the password manager's own words, so they
/// give the kind alone). Where the provider has a scrubbed detail for an error (`CredentialProvider.scrubbedDetail(of:)`:
/// the password manager's error code or type and the step that failed, ofs-cel), the answer carries it too
/// (`error_detail`, and `detail` on an unanswered account), so a `failed` error stays diagnosable without its text.
struct CredentialProbe: Sendable {
    /// What the command asks for: `{"origin": "https://example.com", "resolve": true}` (`resolve` optional, false).
    struct Request: Decodable, Equatable, Sendable {
        var origin: String
        var resolve: Bool?
    }

    /// The command's answer, snake_case on the wire.
    struct Answer: Encodable, Equatable, Sendable {
        var provider: String
        var origin: String
        var stateBefore: String
        var stateAfter: String
        var candidates: Int?
        var withUsername: Int?
        var withOneTimeCode: Int?
        var candidatesMs: Int?
        /// Present only when the request asked to resolve: whether the first match's password came back.
        var resolved: Bool?
        var resolveMs: Int?
        /// `candidates` or `resolve`, when that step failed.
        var failedStep: String?
        var errorKind: String?
        var error: String?
        /// The provider's scrubbed detail for the error, when it has one.
        var errorDetail: String?
        /// The accounts that did not answer the candidate search while others did (ofs-o8t), by position and error kind
        /// only; absent when every account answered.
        var accountsUnanswered: [UnansweredAccountAnswer]?

        enum CodingKeys: String, CodingKey {
            case provider, origin, candidates, resolved, error
            case stateBefore = "state_before", stateAfter = "state_after", withUsername = "with_username"
            case withOneTimeCode = "with_one_time_code", candidatesMs = "candidates_ms", resolveMs = "resolve_ms"
            case failedStep = "failed_step", errorKind = "error_kind", errorDetail = "error_detail"
            case accountsUnanswered = "accounts_unanswered"
        }
    }

    /// An account that did not answer, as the answer gives it: its position in the person's list, the error's kind and
    /// the provider's scrubbed detail when it has one, never its name or the error's text.
    struct UnansweredAccountAnswer: Encodable, Equatable, Sendable {
        var position: Int
        var errorKind: String
        var detail: String?

        enum CodingKeys: String, CodingKey {
            case position, detail
            case errorKind = "error_kind"
        }
    }

    let provider: any CredentialProvider

    /// The origin of an `http` or `https` URL with a host; nil for anything else.
    static func origin(of text: String) -> CredentialOrigin? {
        guard text.count <= 2048, let url = URL(string: text), let scheme = url.scheme?.lowercased(),
              scheme == "https" || scheme == "http" else { return nil }
        return CredentialOrigin(url: url)
    }

    func run(origin: CredentialOrigin, resolve: Bool) async -> Answer {
        let clock = ContinuousClock()
        var answer = Answer(provider: provider.name, origin: origin.description, stateBefore: provider.state().name, stateAfter: "")
        let found: [CredentialCandidate]
        let listStart = clock.now
        do throws(CredentialError) {
            let search = try await provider.searchCandidates(for: origin)
            found = search.candidates
            if !search.unanswered.isEmpty {
                answer.accountsUnanswered = search.unanswered.map {
                    UnansweredAccountAnswer(position: $0.position, errorKind: $0.error.kind, detail: provider.scrubbedDetail(of: $0.error))
                }
            }
        } catch {
            answer.candidatesMs = Self.milliseconds(clock.now - listStart)
            record(error, step: "candidates", in: &answer)
            answer.stateAfter = provider.state().name
            return answer
        }
        answer.candidatesMs = Self.milliseconds(clock.now - listStart)
        answer.candidates = found.count
        answer.withUsername = found.count { $0.username != nil }
        answer.withOneTimeCode = found.count { $0.hasOneTimeCode == true }
        if resolve, let first = found.first {
            let readStart = clock.now
            do throws(CredentialError) {
                _ = try await provider.resolve(SecretRequest(item: first.id, field: .password, origin: origin))
                answer.resolved = true
            } catch {
                answer.resolved = false
                record(error, step: "resolve", in: &answer)
            }
            answer.resolveMs = Self.milliseconds(clock.now - readStart)
        }
        answer.stateAfter = provider.state().name
        return answer
    }

    private func record(_ error: CredentialError, step: String, in answer: inout Answer) {
        answer.failedStep = step
        let sayable = switch error {
        case .notConfigured, .locked, .approvalRequired, .timedOut, .unavailable, .rateLimited, .canceled: true
        case .notFound, .originMismatch, .invalidRequest, .failed: false
        }
        answer.errorKind = error.kind
        answer.error = sayable ? error.description : nil
        answer.errorDetail = provider.scrubbedDetail(of: error)
    }

    private static func milliseconds(_ duration: Duration) -> Int {
        let (seconds, attoseconds) = duration.components
        return Int(seconds) * 1000 + Int(attoseconds / 1_000_000_000_000_000)
    }
}
