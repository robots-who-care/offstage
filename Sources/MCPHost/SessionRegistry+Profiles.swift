import MCPTools
import OffstageEngine

/// Profile selection at call time (ofs-5mq.1). The profile was chosen when the helper attached; here a session with
/// no profile is refused before any tool runs, and a session whose browser was closed by a profile change hears it
/// once.
extension SessionRegistry: SessionCallGate {
    public nonisolated func admit(_ caller: CallerIdentity) async throws {
        if let problem = ledger.profileProblem(of: caller) { throw SessionRefusal(message: problem.message) }
    }

    public nonisolated func takeNotices(for caller: CallerIdentity) async -> [String] {
        guard let claudeSessionID = caller.claudeSessionID else { return [] }
        return ledger.takeNotices(for: claudeSessionID)
    }
}
