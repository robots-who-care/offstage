import Foundation
import OffstageEngine

// Idle tier 3, Unload Now and the relaunch restore in the ledger (ofs-3jg.10, ofs-3jg.11, ofs-3jg.19; docs/architecture.md,
// "Idle tier 3, Unload Now and the relaunch restore"). While a session's store is released its record has no browser
// (`engineSessionID` nil) and keeps listing every tab, with what the restore needs in `idleUnload`, as at tier 2; the next
// call makes a new browser on the profile's store and reopens the tabs in it with the same ids.

extension AttachmentLedger {
    /// One idle tier 3 of a session (or the person's Unload Now, or a session brought back from its record after a relaunch):
    /// when, why, and what became of its pages, its store and the network process.
    struct TierThreePass: Codable, Equatable, Sendable {
        enum Cause: String, Codable, Sendable {
            /// The session's idle clock reached tier 3.
            case idle
            /// The person chose Unload Now in the session's submenu (or the dev hook did).
            case unloadNow = "unload_now"
            /// The app quit or stopped, and this launch brought the session back from its record on disk.
            case relaunch
        }

        var at: Date
        var cause: Cause
        /// How long the session had been idle; 0 for Unload Now and a relaunch.
        var idleSeconds: Double
        /// Whether the store was released; false when a tab stayed loaded or a call began (`problem` says which).
        var storeReleased: Bool
        /// The tabs this pass released first, as tier 2 releases them, by id.
        var releasedNow: [TabID] = []
        var kept: [KeptTab] = []
        /// Whether another session of the same profile keeps the store object open.
        var storeShared = false
        var networkProcess: NetworkProcessOutcome? = nil
        var elapsedMilliseconds: Double = 0
        /// Whether the session's store kept logins on disk (a profile's persistent store): the note then says persistent
        /// cookies and site storage came back and session-only cookies did not; otherwise that none came back.
        var keptLogins = true
        var problem: String? = nil
    }

    /// Notes a tier 3 in `session` (`SessionStoreReleasing.releaseStoreWhenIdle`). When the store was released the record
    /// drops its browser: `storeReleased` is set, `idleUnload` keeps the tabs to reopen (with the pass, for the restore's
    /// note), and a session with nothing to reopen gets the note at once, since no restore will give it. False when the
    /// session is gone or its browser is no longer `session`.
    @discardableResult
    func noteStoreRelease(_ pass: TierThreePass, note: String?, in session: SessionID, for claudeSessionID: String) -> Bool {
        let noted = state.withLock { state -> Bool in
            guard var record = state.sessions[claudeSessionID], record.engineSessionID == session else { return false }
            record.lastTierThree = pass
            if pass.storeReleased {
                record.engineSessionID = nil
                record.isPersistent = false
                record.storeReleased = true
                if record.idleUnload != nil {
                    record.idleUnload?.storeRelease = pass
                } else if let note {
                    record.leadingNotices.append(note)
                }
            }
            state.sessions[claudeSessionID] = record
            return true
        }
        if noted { changes.fire() }
        return noted
    }

    /// Adds sessions brought back from their records after a relaunch (ofs-3jg.19), detached, with no browser, each keeping
    /// its tabs to reopen and its name. A session the ledger already knows is left alone. Returns the ids added.
    @discardableResult
    func addRestoredSessions(_ records: [SessionRecord]) -> [String] {
        let added = state.withLock { state -> [String] in
            var added: [String] = []
            for record in records where state.sessions[record.claudeSessionID] == nil {
                state.sessions[record.claudeSessionID] = record
                added.append(record.claudeSessionID)
            }
            return added
        }
        if !added.isEmpty { changes.fire() }
        return added
    }
}

extension AttachmentLedger.SessionRecord {
    /// Whether the session's store was released and no browser has been made since: tier 3, Unload Now or a relaunch.
    var isStoreReleased: Bool { storeReleased && engineSessionID == nil }

    /// The session attached again with another profile while tier 3 or a relaunch held its tabs with no browser: those tabs
    /// were the old profile's, so they go, and the next reply says so once, as when a browser closes for a profile change.
    /// The new profile's read-only default and saved-logins setting were taken already (`adopt`, `takeNewProfileDefaults`).
    mutating func dropStoreReleasedTabs(from previous: String, to choice: AttachmentLedger.ProfileChoice) {
        guard isStoreReleased || idleUnload != nil || !tabs.isEmpty else { return }
        let closed = AttachmentLedger.ProfileSwitch(
            claudeSessionID: claudeSessionID, engineSession: SessionID(""), from: previous, to: choice.resolution.profile?.name,
            tabCount: tabs.count)
        tabs = []
        currentTab = nil
        idleUnload = nil
        storeReleased = false
        leadingNotices = []
        notices.append(Self.switchNotice(closed, source: choice.resolution.source))
    }
}
