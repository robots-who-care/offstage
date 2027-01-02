import Foundation
import OffstageEngine

/// How long a detached session is kept, asked for by the agent on the person's request: `navigate`'s `keep_days`.
/// Detached sessions (their Claude session closed, crashed or cleared) end after the keep time in Settings, 24 hours by
/// default; this moves the end of one session later, never earlier. The days count from the request, not from the
/// disconnect.
public enum SessionKeep {
    /// The most days a request can ask for.
    public static let maxDays = 30

    /// The argument's description: one sentence, for when the person asks for it.
    static let argumentDescription =
        "Only when the person asks to keep this session longer: the days from now, up to \(maxDays), to keep it if Claude Code disconnects."

    /// The days a call asked for, and whether the cap cut them.
    struct Request: Equatable {
        var days: Int
        var wasCapped: Bool
    }

    /// Reads `keep_days`: nil when absent, a refusal for anything under one day, the cap for anything over it.
    static func request(from arguments: ToolArguments) throws(EngineError) -> Request? {
        guard let days = try arguments.wholeNumber("keep_days") else { return nil }
        guard days >= 1 else { throw .invalidRequest("keep_days must be a whole number of days from 1 to \(maxDays)") }
        return Request(days: min(days, maxDays), wasCapped: days > maxDays)
    }

    /// The sentence for the end of the tool's outcome line: the keep asked for, or, when an earlier request already keeps
    /// the session later, that date.
    static func sentence(for change: SessionKeepChange, capped: Bool) -> String {
        let until = change.until.formatted(.iso8601)
        let kept: String
        if change.alreadyKeptLater {
            kept = "This browser session is already kept until \(until) if Claude Code disconnects."
        } else {
            let days = change.days == 1 ? "1 day" : "\(change.days) days"
            kept = "This browser session will be kept for \(days) from now (until \(until)) if Claude Code disconnects."
        }
        return kept + (capped ? " The longest keep is \(maxDays) days." : "")
    }

    /// The sentence for a keep the registry could not apply.
    static func notAppliedSentence(for error: Error) -> String {
        "The keep_days was not applied (\(error))."
    }
}

/// What a keep changed: the date the session is now kept until after a disconnect (never earlier than before), the days
/// asked for, and whether an earlier request already kept it past the date this one asked for (nothing changed then).
public struct SessionKeepChange: Sendable, Equatable {
    public var until: Date
    public var days: Int
    public var alreadyKeptLater: Bool

    public init(until: Date, days: Int, alreadyKeptLater: Bool = false) {
        self.until = until
        self.days = days
        self.alreadyKeptLater = alreadyKeptLater
    }
}

/// Extends the caller's session. The session registry is the real implementation; the tools see only this.
public protocol SessionKeeping: Sendable {
    /// Keeps the caller's session `days` from now, unless it is kept later already.
    func keepSession(forDays days: Int, for caller: CallerIdentity) async throws(EngineError) -> SessionKeepChange
}
