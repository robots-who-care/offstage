import MCPTools
import OffstageEngine

/// Session names (docs/decisions.md, "Session names"): the agent names its browser session with
/// `navigate`'s `session_name`, and the menubar row shows the name.
///
/// The name lives in the session's ledger record, so the menu, `status --json` and the `tabs`
/// tool all read the same value. It needs no browser: a session is named from its first call,
/// before its engine session exists. It stays while the session is detached and goes with the
/// record when the session is closed or expires, which frees it for another session. A new name
/// calls `sessionNamed`, so the menu shows it at once rather than at its next refresh.
extension SessionRegistry: SessionNaming {
    public func nameSession(_ name: SessionName, for caller: CallerIdentity) async throws(EngineError) -> SessionNameChange {
        let claudeSessionID: String
        do { claudeSessionID = try requireSessionID(of: caller) } catch { throw error.engineError }
        let assignment = ledger.assignName(name, to: claudeSessionID)
        if case .assigned = assignment { sessionNamed() }
        switch assignment {
        case .assigned(previous: nil): return .named(name)
        case .assigned(previous: let old?): return .renamed(from: old, to: name)
        case .unchanged: return .unchanged(name)
        case .inUse(let current): return .inUse(name, current: current)
        case .unknownSession: throw SessionRegistryError.unknownSession(claudeSessionID).engineError
        }
    }

    public func sessionName(for caller: CallerIdentity) async throws(EngineError) -> String? {
        let claudeSessionID: String
        do { claudeSessionID = try requireSessionID(of: caller) } catch { throw error.engineError }
        return ledger.record(for: claudeSessionID)?.sessionName
    }
}
