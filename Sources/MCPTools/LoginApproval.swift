import Credentials
import Foundation

/// The person's approval before a saved login's first fill in each Claude session (ofs-ml8.8), shared by `sign_in` and
/// `fill_totp`.
///
/// One password manager approval covers every session, so Offstage asks the person itself: the first time a session fills
/// a login, the call waits for the person's answer in the status menu, under the session's row. The question names the
/// frame's origin and the login's title, never a username or a secret, and it is asked before the provider reads any
/// secret, so a denial reads none. Allow for This Session covers that login in that Claude session until the session ends
/// (not the project folder, not another session); both tools share it, so the login's one-time code does not ask again.
/// Choosing among candidates does not ask; filling does.
///
/// The title comes from the provider's candidates for the frame's origin, which hold no secret. A login given by id that
/// is not among them is refused before anything is asked or read: the provider would refuse it for this frame anyway, and
/// a question about a login Offstage cannot name would mean nothing to the person.
struct LoginApproval: Sendable {
    /// What the call is about to do with the login, for the question's second line.
    enum Purpose: Sendable {
        case signIn
        case oneTimeCode

        var detail: String {
            switch self {
            case .signIn: "An agent wants to sign in with it. It never sees the password."
            case .oneTimeCode: "An agent wants to type its one-time code. It never sees the code."
            }
        }

        /// What the refusals say was not done.
        var nothing: String {
            switch self {
            case .signIn: "nothing was filled"
            case .oneTimeCode: "nothing was typed"
            }
        }

        var tool: String {
            switch self {
            case .signIn: "sign_in"
            case .oneTimeCode: "fill_totp"
            }
        }
    }

    /// What the call does next.
    enum Decision: Sendable {
        /// Fill. `line` says the person was asked just now and allowed it (nil when an earlier allow covered it).
        case fill(line: String?)
        /// End the call with this reply; the provider read no secret.
        case refuse(ToolReply)
        /// The candidate search for the login's title failed; the tool reports the provider's error as it does for its own
        /// search.
        case searchFailed(CredentialError)
    }

    /// The longest title and origin the question shows, in characters.
    static let titleLimit = 60
    static let originLimit = 80
    /// The answers a login's first fill offers, in the menu's order; its notification offers the same (ofs-ab4).
    static let choices: [ApprovalChoice] = [.allowForSession, .deny]

    let approver: any PersonApproving

    /// What an allow for the session covers for a login.
    static func subject(for item: CredentialItemID) -> String { "login:" + item.rawValue }

    /// The Claude session a call's approvals belong to; a caller with none (only tests and stand-ins come without one) is
    /// its connection. Only registry sessions end (`endSession`), so an allow keyed to a connection stays in memory until
    /// the app quits.
    static func session(of caller: CallerIdentity) -> String {
        caller.claudeSessionID ?? "connection-\(caller.connectionID)"
    }

    /// Asks the person unless the session already allows `item`. `candidate` is the login the call chose from the search,
    /// nil when the agent gave the id; then the candidates for `origin` are searched for its title. `details` are the
    /// reply's lines so far.
    func decide(item: CredentialItemID, candidate: CredentialCandidate?, origin: CredentialOrigin, caller: CallerIdentity, purpose: Purpose, provider: any CredentialProvider, searchTimeout: Duration,
                details: [String]) async -> Decision {
        let session = Self.session(of: caller)
        let subject = Self.subject(for: item)
        if approver.isAllowed(subject, in: session) { return .fill(line: nil) }

        var details = details
        let title: String
        if let candidate {
            title = candidate.title
        } else {
            let search: CandidateSearch
            switch await SignInTool.search(provider, origin: origin, timeout: searchTimeout) {
            case .success(let found): search = found
            case .failure(let error): return .searchFailed(error)
            }
            guard let found = search.candidates.first(where: { $0.id == item }) else {
                details += search.unanswered.map(SignInTool.unansweredLine)
                details.append("frame_origin: \(origin)")
                let frame = purpose == .signIn ? "the sign-in form's frame" : "the code field's frame"
                var outcome = "origin_mismatch: the login \"\(SignInTool.quoted(item.rawValue))\" is not one of the saved logins for \(origin), \(frame)"
                if !search.unanswered.isEmpty { outcome += ", in the accounts that answered" }
                outcome += "; \(purpose.nothing). Call \(purpose.tool) without item to list the logins for this page."
                return .refuse(ToolReply(outcome: outcome, isError: true, details: details))
            }
            title = found.title
        }

        let request = ApprovalRequest(session: session, subject: subject, prompt: Self.prompt(title: title, origin: origin),
                                      detail: purpose.detail, choices: Self.choices, itemTitle: title, site: origin.host)
        let outcome = await approver.ask(request)
        let login = "the saved login \"\(SignInTool.quoted(title))\" on \(origin)"
        switch outcome {
        case .allowed(let choice):
            switch choice {
            case .allowForSession?: return .fill(line: "approval: the person allowed this login for this Claude session")
            case .allowOnce?: return .fill(line: "approval: the person allowed this fill once")
            case .deny?, nil: return .fill(line: nil)
            }
        case .denied:
            return .refuse(ToolReply(outcome: "denied: the person denied the use of \(login) in this session; \(purpose.nothing). "
                + "Do not try this login again unless the person asks you to.", isError: true, details: details))
        case .timedOut(let limit):
            return .refuse(ToolReply(outcome: "approval_timed_out: the person did not answer Offstage's request to use \(login) within "
                + "\(Self.spoken(limit)); \(purpose.nothing). Ask them to choose Allow for This Session under this session in Offstage's "
                + "menu bar menu, then call \(purpose.tool) again.", isError: true, details: details))
        case .paused:
            return .refuse(ToolReply(outcome: "paused: the person paused agents from Offstage's menu bar icon while this call "
                + "waited for their approval of \(login); \(purpose.nothing). " + SessionPause.nextStep, isError: true, details: details))
        case .sessionEnded:
            return .refuse(ToolReply(outcome: "session_ended: this Offstage session ended while the call waited for the person's approval; "
                + "\(purpose.nothing).", isError: true, details: details))
        case .canceled:
            return .refuse(ToolReply(outcome: "canceled: the call was canceled while it waited for the person's approval; \(purpose.nothing).",
                                     isError: true, details: details))
        }
    }

    /// The question: `Use the login "GitHub" on https://github.com?`.
    static func prompt(title: String, origin: CredentialOrigin) -> String {
        "Use the login \u{201C}\(ApprovalText.shown(title, limit: titleLimit))\u{201D} on \(ApprovalText.shown(origin.description, limit: originLimit))?"
    }

    /// "2 minutes", "90 seconds", "1 minute".
    static func spoken(_ duration: Duration) -> String {
        let seconds = Int(PersonApprovals.seconds(duration).rounded())
        if seconds >= 60, seconds % 60 == 0 { return seconds == 60 ? "1 minute" : "\(seconds / 60) minutes" }
        return seconds == 1 ? "1 second" : "\(seconds) seconds"
    }
}

/// Text for the status menu that came from elsewhere (a login's title from the password manager): one line a person can
/// read as it is.
public enum ApprovalText {
    /// `text` on one line: every kind of white space becomes a space and runs of it one, control and format characters
    /// (the bidirectional overrides and isolates, zero-width characters) are removed, the ends are trimmed, and past `limit`
    /// characters it is cut and ends with an ellipsis. Nothing left reads `(untitled)`.
    public static func shown(_ text: String, limit: Int) -> String {
        var scalars = String.UnicodeScalarView()
        var lastWasSpace = true
        for scalar in text.unicodeScalars {
            if scalar.properties.isWhitespace || scalar.properties.generalCategory == .lineSeparator
                || scalar.properties.generalCategory == .paragraphSeparator {
                if !lastWasSpace { scalars.append(" ") }
                lastWasSpace = true
                continue
            }
            switch scalar.properties.generalCategory {
            case .control, .format, .surrogate, .privateUse, .unassigned: continue
            default: break
            }
            scalars.append(scalar)
            lastWasSpace = false
        }
        var line = String(scalars).trimmingCharacters(in: .whitespaces)
        if line.isEmpty { return "(untitled)" }
        if line.count > limit {
            line = String(line.prefix(max(1, limit - 1))).trimmingCharacters(in: .whitespaces) + "\u{2026}"
        }
        return line
    }
}
