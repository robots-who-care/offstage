import Foundation

/// A request the app should have answered (the hello, a command) that ended in a peer-check refusal,
/// read from the XPC error's description, and what to tell the user about it.
///
/// Each side pins the other's code (the team, or on ad hoc builds the code hash), so a running app and
/// an `offstage-mcp` from different builds refuse each other: after an update while Offstage was
/// running, or a session's helper left over from before one. Which side refuses first decides what the
/// helper sees: the app drops the helper's message and the helper gets "Connection interrupted" with no
/// answer (spike 5b); an app that admits the helper but fails the helper's own check gets its answer
/// replaced by "Peer Forbidden".
enum AppRefusal: Equatable, Sendable {
    /// This helper's check refused the app's answer ("Peer Forbidden").
    case appFailedHelperCheck
    /// The app closed the connection without answering ("Connection interrupted"), which is how it refuses
    /// a helper that fails its check, and also what an app that stops mid-request looks like.
    case droppedWithoutAnswer

    /// Nil for any other ending ("Connection invalid" is a service nobody provides, a timeout is a slow app).
    init?(errorDescription: String) {
        if errorDescription.contains("Peer Forbidden") {
            self = .appFailedHelperCheck
        } else if errorDescription.contains("Connection interrupted") {
            self = .droppedWithoutAnswer
        } else {
            return nil
        }
    }

    private static let remedy = "This happens when Offstage is updated while it, or a session using it, is running: "
        + "quit Offstage from its menu bar icon and try again (in Claude Code, reconnect the server with /mcp)."

    /// What to tell the user, after `attempts` such endings in a row.
    func message(attempts: Int = 1) -> String {
        switch self {
        case .appFailedHelperCheck:
            return "The running Offstage and this offstage-mcp are from different builds, so the connection was refused "
                + "and nothing was run. " + Self.remedy
        case .droppedWithoutAnswer:
            let times = attempts > 1 ? " \(attempts) times in a row" : ""
            let likelihood = attempts > 1 ? "The running Offstage and this offstage-mcp are probably from different builds"
                : "If this repeats, the running Offstage and this offstage-mcp are probably from different builds"
            return "Offstage closed the connection without answering\(times), so nothing was run. \(likelihood). " + Self.remedy
        }
    }

    /// The short name the event log and the error's data carry.
    var name: String {
        switch self {
        case .appFailedHelperCheck: "app_failed_helper_check"
        case .droppedWithoutAnswer: "dropped_without_answer"
        }
    }
}
