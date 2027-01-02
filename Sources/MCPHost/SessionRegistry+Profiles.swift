import MCPTools
import OffstageEngine

/// Profile selection at call time (ofs-5mq.1). The profile was chosen when the helper attached; here a session with
/// no profile is refused before any tool runs, and a session whose browser was closed by a profile change hears it
/// once.
extension SessionRegistry: SessionCallGate {
    public nonisolated func admit(_ caller: CallerIdentity) async throws {
        if let claudeSessionID = caller.claudeSessionID, ledger.wasEndedByPerson(claudeSessionID) {
            throw SessionRefusal(message: Self.endedByPersonMessage)
        }
        if let problem = ledger.profileProblem(of: caller) { throw SessionRefusal(message: problem.message) }
        // The profile's read-only default (ofs-5uz.32) applies before the session's first call runs.
        if let claudeSessionID = caller.claudeSessionID { applyReadOnlyDefault(claudeSessionID) }
    }

    /// What a call from a session the person ended is told (ofs-ml8.9): Offstage's own words, outside the untrusted block.
    public static let endedByPersonMessage = """
        The person using this Mac ended this session from Offstage's menu. Its browser is closed and its pages and tabs are \
        gone. Reconnect Offstage with /mcp, or start a new Claude Code session, to browse again.
        """

    /// The session's pending lines, the sharing notice, and once the line that an offer of a moved folder's saved logins
    /// waits in the menu (ofs-bkw).
    public nonisolated func takeNotices(for caller: CallerIdentity) async -> [String] {
        guard let claudeSessionID = caller.claudeSessionID else { return [] }
        return ledger.takeNotices(for: claudeSessionID) + savedLoginsOfferNotices(for: claudeSessionID)
    }

    /// The restore's note of what it could not bring back (ofs-3jg.11), once, at the head of the reply.
    public nonisolated func takeLeadingNotices(for caller: CallerIdentity) async -> [String] {
        guard let claudeSessionID = caller.claudeSessionID else { return [] }
        return ledger.takeLeadingNotices(for: claudeSessionID)
    }
}
