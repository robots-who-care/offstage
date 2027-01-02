import Foundation
import MCPTools
import OffstageEngine

/// A session's keep time moved later, by the agent (`navigate`'s `keep_days`, when the person asked) or by the person
/// from the menu. The later date is the record's `extendedUntil` (and `keepUntil`), so a later detach or a changed keep
/// time in Settings never cuts it. The session's record on disk (`session-records.json`) carries it as `keep_until`, so
/// the next launch, which reads the records, keeps the session that long: the record is written at the keep, attached or
/// detached, and again when a session with a keep detaches (its `keep_until` is then the detached session's end).
extension SessionRegistry: SessionKeeping {
    public func keepSession(forDays days: Int, for caller: CallerIdentity) async throws(EngineError) -> SessionKeepChange {
        let claudeSessionID: String
        do { claudeSessionID = try requireSessionID(of: caller) } catch { throw error.engineError }
        let days = min(max(days, 1), SessionKeep.maxDays)
        let asked = ledger.now().addingTimeInterval(TimeInterval(days) * 86_400)
        // The date a disconnect keeps the session to is the extension, not `keepUntil`: an attached session's `keepUntil`
        // may be left from an earlier detach, and its next detach sets it again from the extension and the keep time.
        guard keepSession(claudeSessionID, until: asked) != nil, let extended = ledger.record(for: claudeSessionID)?.extendedUntil else {
            throw SessionRegistryError.unknownSession(claudeSessionID).engineError
        }
        return SessionKeepChange(until: extended, days: days, alreadyKeptLater: extended > asked)
    }

    /// The menu's keep: the session stays until `date` at least. Returns the date now in force, nil for an unknown session.
    @discardableResult
    public nonisolated func keepSession(ofClaudeSession claudeSessionID: String, until date: Date) -> Date? {
        keepSession(claudeSessionID, until: date)
    }

    private nonisolated func keepSession(_ claudeSessionID: String, until date: Date) -> Date? {
        guard let kept = ledger.extendKeep(until: date, for: claudeSessionID) else { return nil }
        rerecordSession(claudeSessionID)
        sessionNamed()
        return kept
    }

    /// The ledger's detach handler: a session with a keep asked for that just went detached has its record on disk written
    /// again, so its `keep_until` is its end as a detached session (the extension, or the detach plus the keep time when
    /// that is later).
    nonisolated func sessionDetached(_ claudeSessionID: String) {
        guard let record = ledger.record(for: claudeSessionID), record.state == .detached, record.extendedUntil != nil else { return }
        rerecordSession(claudeSessionID)
    }

    /// Writes the session's record again at the idle tier it has on disk (0 when it has no record yet: its pages are
    /// loaded), so a keep changes the record's `keep_until` and never the tier it reached.
    nonisolated func rerecordSession(_ claudeSessionID: String) {
        recordSession(claudeSessionID, tier: idleUnloads.records?.tier(of: claudeSessionID) ?? 0)
    }
}
