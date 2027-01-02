import Foundation
import OffstageEngine

extension AttachmentLedger {
    /// Adds one line the session's next reply starts with (ofs-3jg.13: the crash recovery's note). False when the session is
    /// gone or its browser is no longer `session`.
    @discardableResult
    func addLeadingNotice(_ note: String, in session: SessionID, for claudeSessionID: String) -> Bool {
        state.withLock { state -> Bool in
            guard state.sessions[claudeSessionID]?.engineSessionID == session else { return false }
            state.sessions[claudeSessionID]?.leadingNotices.append(note)
            return true
        }
    }
}
