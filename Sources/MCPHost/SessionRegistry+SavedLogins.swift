import Foundation
import MCPTools
import OffstageEngine

extension AttachmentLedger {
    /// Records why the session's new browser keeps no saved logins (ofs-5mq.3), or clears it (nil) for one on its
    /// profile's store. The agent's own opt-out is never cleared: it holds for the session's life.
    func noteSavedLoginsOff(_ reason: SavedLoginsOff?, for claudeSessionID: String) {
        state.withLock { state in
            guard var record = state.sessions[claudeSessionID], record.savedLoginsOff != .agent else { return }
            record.savedLoginsOff = reason
            state.sessions[claudeSessionID] = record
        }
    }

    /// Takes the agent's opt-out for a session with no browser yet. Returns false for an unknown session.
    func turnOffSavedLogins(for claudeSessionID: String) -> Bool {
        state.withLock { state in
            guard var record = state.sessions[claudeSessionID] else { return false }
            record.savedLoginsOff = .agent
            state.sessions[claudeSessionID] = record
            return true
        }
    }
}

/// The saved-logins opt-out at the host (ofs-5mq.3). An agent asks through `navigate`'s `saved_logins: false`; the
/// registry takes it while the session's browser is not open, and the browser, created next, gets a non-persistent store
/// (`ProfileStorage.choice`). Once the browser is open, its store is decided: on the profile's saved logins the request
/// is refused, since a browser never changes its store.
extension SessionRegistry: SavedLoginsSwitching {
    public func turnOffSavedLogins(for caller: CallerIdentity) async throws(EngineError) -> SavedLoginsOptOut {
        let claudeSessionID: String
        do { claudeSessionID = try requireSessionID(of: caller) } catch { throw error.engineError }
        // A browser being created has its store already: answer from what it got.
        await awaitCreation(of: claudeSessionID)
        guard let record = ledger.record(for: claudeSessionID) else {
            throw SessionRegistryError.unknownSession(claudeSessionID).engineError
        }
        if record.engineSessionID != nil {
            return record.isPersistent ? .browserOpen(profile: record.profile ?? "") : .alreadyOff
        }
        if record.savedLoginsOff == .agent || record.profileChoice?.request.testEphemeral == true { return .alreadyOff }
        guard ledger.turnOffSavedLogins(for: claudeSessionID) else {
            throw SessionRegistryError.unknownSession(claudeSessionID).engineError
        }
        return .applied
    }
}
