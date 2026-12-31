import Foundation
import OffstageEngine

/// What an agent's request to keep no saved logins did (ofs-5mq.3): `navigate`'s `saved_logins: false`.
public enum SavedLoginsOptOut: Sendable, Equatable {
    /// Taken: the session's browser, which opens with its next page, uses a store that keeps nothing.
    case applied
    /// The session keeps none already: it asked before, its profile is set so, or it is a test session.
    case alreadyOff
    /// Too late: the session's browser is already open on the saved logins of `profile`, and a browser never changes its
    /// store. Nothing changed.
    case browserOpen(profile: String)
}

/// What the tools ask of the session registry about saved logins. There is no way to turn them back on here: a session
/// that keeps none keeps none until it ends.
public protocol SavedLoginsSwitching: Sendable {
    /// Gives the caller's session a store that keeps nothing, when its browser is not open yet.
    func turnOffSavedLogins(for caller: CallerIdentity) async throws(EngineError) -> SavedLoginsOptOut
}

/// Offstage's words about saved logins in replies (ofs-5mq.3).
public enum SavedLoginsText {
    /// The `saved_logins` argument of `navigate`.
    public static let argumentDescription =
        "False opens this session's browser without the profile's saved logins: signed out, and nothing kept after it ends. Set it before the first page."

    /// The refusal of `saved_logins: true`.
    public static let cannotTurnOn =
        "saved_logins only turns saved logins off (false): a session uses its profile's saved logins unless it asks for none "
        + "before its first page, or its profile is set to keep none"

    /// The sentence for the outcome line when the opt-out was taken, or was in force already.
    public static func sentence(for optOut: SavedLoginsOptOut) -> String? {
        switch optOut {
        case .applied:
            "This session keeps no saved logins: its browser starts signed out, and its cookies and site data are gone when the session ends."
        case .alreadyOff:
            "This session already keeps no saved logins."
        case .browserOpen:
            nil
        }
    }

    /// Why a call with `saved_logins: false` loaded no page: the browser was already open on the profile's saved logins.
    public static func tooLate(profile: String) -> String {
        "Offstage did not open the page: this session's browser is already open on the saved logins of profile \"\(profile)\", "
            + "and a browser never changes its store, so saved_logins false cannot apply to it. It applies to a session that "
            + "asks before its first page: in a new Claude Code session (or after /clear), pass saved_logins false on the first navigate."
    }
}
