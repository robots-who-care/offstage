import Foundation
import OffstageEngine

extension AttachmentLedger {
    /// Drops a session's browser but keeps the session (the `close` tool, ofs-3jg.12): the browser session, its tabs and the
    /// idle tier 2 state go, so the session's next call builds a new browser on its profile. Everything that belongs to the
    /// Claude session stays (profile choice, name, read-only state, saved-logins choice, keep time, call counts, and the
    /// peers its replies last named: the record stays, so who shares its profile has not changed). Returns what the record
    /// held, or nil for an unknown session.
    func resetBrowser(of claudeSessionID: String) -> SessionRecord? {
        let before: SessionRecord? = state.withLock { state in
            guard let record = state.sessions[claudeSessionID] else { return nil }
            var reset = record
            reset.engineSessionID = nil
            reset.isPersistent = false
            reset.tabs = []
            reset.currentTab = nil
            reset.idleUnload = nil
            reset.leadingNotices = []
            state.sessions[claudeSessionID] = reset
            return record
        }
        if before != nil { changes.fire() }
        return before
    }
}
