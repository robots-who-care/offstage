import Foundation

/// What `offstage-mcp session-event` tells the app when a Claude Code `SessionStart` hook fires.
///
/// `/clear` gives Claude a new session id but leaves the helper running, and nothing on the MCP
/// wire carries the new id. The hook does, and the app joins it to the live helper through the
/// Claude process: the hook is a descendant of Claude, and the helper's parent is Claude.
public struct SessionStartEvent: Codable, Equatable, Sendable {
    /// The session id Claude Code now uses (`session_id` in the hook payload).
    public var sessionID: String
    /// Why the session started: `startup`, `resume`, `clear` or `fork`.
    public var source: String
    public var currentDirectory: String?
    public var transcriptPath: String?
    /// The hook process's ancestors, nearest first (its parent, then that process's parent, and
    /// so on). The hook usually runs under `sh -c`, so Claude is not always the direct parent.
    public var ancestorPIDs: [Int]

    public init(sessionID: String, source: String, currentDirectory: String?, transcriptPath: String?, ancestorPIDs: [Int]) {
        self.sessionID = sessionID
        self.source = source
        self.currentDirectory = currentDirectory
        self.transcriptPath = transcriptPath
        self.ancestorPIDs = ancestorPIDs
    }

    private enum CodingKeys: String, CodingKey {
        case sessionID = "session_id"
        case source
        case currentDirectory = "cwd"
        case transcriptPath = "transcript_path"
        case ancestorPIDs = "ancestor_pids"
    }
}

/// What the app did with a `SessionStartEvent`.
public enum SessionEventOutcome: String, Codable, Sendable {
    /// A live helper was moved from its old session (detached) to the new one.
    case rebound
    /// A live helper already used this session id (startup, resume), so nothing changed.
    case unchanged
    /// No live helper has any of the hook's ancestors as its parent. Logged and ignored.
    case unmatched
}

/// The app's reply to a `SessionStartEvent`.
public struct SessionEventAcknowledgement: Codable, Equatable, Sendable {
    public var outcome: SessionEventOutcome
    /// The session the matched helper had before; nil when unmatched or the helper had none.
    public var previousSessionID: String?
    public var sessionID: String

    public init(outcome: SessionEventOutcome, previousSessionID: String?, sessionID: String) {
        self.outcome = outcome
        self.previousSessionID = previousSessionID
        self.sessionID = sessionID
    }

    private enum CodingKeys: String, CodingKey {
        case outcome
        case previousSessionID = "previous_session"
        case sessionID = "session"
    }
}
