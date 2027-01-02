import Foundation
import OffstageEngine
import RelayWire

/// What Unload Now did (`SessionRegistry.unloadNow(ofClaudeSession:by:)`).
public enum UnloadNowOutcome: Equatable, Sendable {
    /// The session's pages and its store were released.
    case unloaded
    /// Nothing was released, and why, in Offstage's words.
    case refused(String)
}

// Idle tier 3, Unload Now, the restore after them and the restore after a relaunch (ofs-3jg.10, ofs-3jg.11, ofs-3jg.19;
// docs/architecture.md, "Idle tier 3, Unload Now and the relaunch restore").
//
// - Tier 3 (8 h idle) and the person's Unload Now both come to `releaseStore`: the engine releases the session's pages as tier
//   2 does if any are still loaded, writes its cookies, and lets go of the session and its store object
//   (`SessionStoreReleasing`). The ledger record keeps every tab, with what the restore needs (`idleUnload`), and has no
//   browser (`storeReleased`); the record on disk says tier 3.
// - The next call that needs a page makes a new browser on the profile's store and reopens the tabs in it with the same ids
//   (`restoreReleasedTabs`): what the store keeps on disk comes back (persistent cookies, site storage), session-only cookies
//   do not, and the note that leads the reply says so.
// - At launch, the session records on disk within their keep time come back as detached sessions in that same state
//   (`restoreSessionsFromRecords`): listed in status and the menu's Recent Sessions, and restored, with their names, when the
//   same Claude session calls again. The records are written once more as the app quits (`recordSessionsAtQuit`).
extension SessionRegistry {
    // MARK: Tier 3 and Unload Now

    func idleTierThree(claudeSessionID: String, idleFor: Duration, stillIdle: @escaping @Sendable () -> Bool) async {
        await releaseStore(of: claudeSessionID, cause: .idle, idleFor: idleFor, stillIdle: stillIdle)
    }

    /// Whether Unload Now can act on the session: it has a browser (pages loaded, or released by tier 2 on a store still open)
    /// and the engine can release a store. The menu offers the item only then.
    public nonisolated func canUnloadNow(ofClaudeSession claudeSessionID: String) -> Bool {
        engine is any SessionStoreReleasing && ledger.record(for: claudeSessionID)?.engineSessionID != nil
    }

    /// Unload Now (the person's menu item, or the dev hook): takes the session to idle tier 3 at once. Refused while a call
    /// runs, the person has the session revealed, or a handoff or a question holds its idle clock, as tier 3 itself would be;
    /// `by` names who asked, for the log.
    public func unloadNow(ofClaudeSession claudeSessionID: String, by requester: String) async -> UnloadNowOutcome {
        guard ledger.record(for: claudeSessionID) != nil else { return .refused("the session is gone") }
        guard canUnloadNow(ofClaudeSession: claudeSessionID) else {
            return .refused("the session has no browser loaded, so there is nothing to unload")
        }
        let stillIdle: @Sendable () -> Bool
        if let idle {
            guard let since = idle.idleSince(of: claudeSessionID) else {
                idle.log("idle: Unload Now by \(requester) refused for \(browserLabel(of: claudeSessionID)): a call runs, or the "
                    + "session is revealed, or a handoff or a question waits")
                return .refused("a call is running in the session, the person has it open, or a handoff or a question waits")
            }
            stillIdle = idle.stillIdleCheck(for: claudeSessionID, since: since)
        } else {
            stillIdle = { true }
        }
        idle?.log("idle: Unload Now by \(requester) for \(browserLabel(of: claudeSessionID))")
        guard let pass = await releaseStore(of: claudeSessionID, cause: .unloadNow, idleFor: .zero, stillIdle: stillIdle) else {
            return .refused("the session stopped being idle, or a release or restore of its pages was running")
        }
        return pass.storeReleased ? .unloaded : .refused(pass.problem ?? "its store stayed open")
    }

    /// Releases the session's store (tier 3, or Unload Now), after its pages if tier 2 left any loaded. Nil when nothing was
    /// tried: the session has no browser, the engine cannot release a store, a release or restore of its pages is running, or
    /// it stopped being idle first.
    @discardableResult
    func releaseStore(of claudeSessionID: String, cause: AttachmentLedger.TierThreePass.Cause, idleFor: Duration,
                      stillIdle: @escaping @Sendable () -> Bool) async -> AttachmentLedger.TierThreePass? {
        let label = switch cause {
        case .idle: "idle: tier 3 after \(Int(IdleTimeouts.seconds(idleFor).rounded())) s"
        case .unloadNow: "idle: Unload Now"
        case .relaunch: "idle: relaunch"
        }
        guard let record = ledger.record(for: claudeSessionID), let session = record.engineSessionID else {
            idle?.log("\(label): \(browserLabel(of: claudeSessionID)) has no browser, so there is no store to release")
            return nil
        }
        guard let releasing = engine as? any SessionStoreReleasing else {
            idle?.log("\(label): browser \(session.rawValue) keeps its store: this browser engine cannot release it")
            return nil
        }
        guard idleReleases[claudeSessionID] == nil, idleRestores[claudeSessionID] == nil, creations[claudeSessionID] == nil else {
            idle?.log("\(label) skipped for browser \(session.rawValue): a release or restore of its pages is running")
            return nil
        }
        guard stillIdle() else {
            idle?.log("\(label) skipped for browser \(session.rawValue): the session stopped being idle (a call began or the "
                + "person acted) before its store was released")
            return nil
        }
        let wasPersistent = record.isPersistent
        let release = Task { () -> AttachmentLedger.TierThreePass? in
            defer { self.idleReleases[claudeSessionID] = nil }
            return await self.runStoreRelease(of: claudeSessionID, in: session, engine: releasing, cause: cause, idleFor: idleFor,
                                              label: label, keptLogins: wasPersistent, stillIdle: stillIdle)
        }
        // A call meanwhile waits for it, then restores (`needsIdleRestore`).
        idleReleases[claudeSessionID] = Task { await release.value?.storeReleased == true }
        return await release.value
    }

    private func runStoreRelease(of claudeSessionID: String, in session: SessionID, engine releasing: any SessionStoreReleasing,
                                 cause: AttachmentLedger.TierThreePass.Cause, idleFor: Duration, label: String, keptLogins: Bool,
                                 stillIdle: @escaping @Sendable () -> Bool) async -> AttachmentLedger.TierThreePass? {
        let at = ledger.now()
        let seconds = IdleTimeouts.seconds(idleFor)
        let release: StoreRelease
        do {
            guard let done = try await releasing.releaseStoreWhenIdle(session, stillIdle: stillIdle) else {
                idle?.log("\(label) skipped for browser \(session.rawValue): the session stopped being idle (a call began or "
                    + "the person acted) before its pages were released")
                return nil
            }
            release = done
        } catch {
            let pass = AttachmentLedger.TierThreePass(at: at, cause: cause, idleSeconds: seconds, storeReleased: false,
                                                      keptLogins: keptLogins, problem: error.description)
            ledger.noteStoreRelease(pass, note: nil, in: session, for: claudeSessionID)
            idle?.log("\(label) left browser \(session.rawValue) and its store as they were: \(error.description)")
            return pass
        }
        // The pages this pass released go into the record as tier 2's do, so the restore reopens them.
        if !release.released.isEmpty || !release.kept.isEmpty {
            let tierTwo = AttachmentLedger.TierTwoPass(
                at: at, cause: cause == .idle ? .tierThree : .unloadNow, idleSeconds: seconds, released: release.released,
                kept: release.kept, elapsedMilliseconds: release.elapsedMilliseconds)
            guard ledger.noteIdleRelease(tierTwo, in: session, for: claudeSessionID) else {
                idle?.log("\(label): browser \(session.rawValue) went away while its store was released")
                return nil
            }
        }
        let pass = AttachmentLedger.TierThreePass(
            at: at, cause: cause, idleSeconds: seconds, storeReleased: release.storeReleased,
            releasedNow: release.released.map(\.tab), kept: release.kept, storeShared: release.storeShared,
            networkProcess: release.networkProcess, elapsedMilliseconds: release.elapsedMilliseconds, keptLogins: keptLogins,
            problem: release.problem)
        guard ledger.noteStoreRelease(pass, note: Self.storeReleaseNote(pass), in: session, for: claudeSessionID) else {
            idle?.log("\(label): browser \(session.rawValue) went away while its store was released")
            return nil
        }
        recordSession(claudeSessionID, tier: release.storeReleased ? 3 : 2)
        idle?.log(Self.tierThreeLine(pass, browser: session, label: label))
        return pass
    }

    static func tierThreeLine(_ pass: AttachmentLedger.TierThreePass, browser: SessionID, label: String) -> String {
        var line = "\(label): browser \(browser.rawValue), "
        if pass.storeReleased {
            line += "store released\(pass.storeShared ? " (another session on the profile keeps the store object open)" : "")"
            line += ", network process \(pass.networkProcess?.rawValue ?? "unknown")"
        } else {
            line += "store kept: \(pass.problem ?? "no reason given")"
        }
        line += "; \(pass.releasedNow.count) tab(s) released now, in \(Int(pass.elapsedMilliseconds.rounded())) ms"
        for kept in pass.kept { line += "; tab \(kept.tab.rawValue) kept: \(kept.reason)" }
        return line
    }

    // MARK: Notes

    /// Why the session's pages and browser went, for the note: "after 8 h with no call", "because the person chose Unload Now
    /// in Offstage's menu", "when Offstage quit".
    static func storeReleaseReason(_ pass: AttachmentLedger.TierThreePass) -> String {
        switch pass.cause {
        case .idle: "after \(idleSpan(pass.idleSeconds)) with no call"
        case .unloadNow: unloadNowReason
        case .relaunch: relaunchReason
        }
    }

    static let unloadNowReason = "because the person chose Unload Now in Offstage's menu"
    static let relaunchReason = "when Offstage quit"

    /// How long a session was idle, for a note: "8 h", "30 min", "4 s".
    static func idleSpan(_ seconds: Double) -> String {
        let minutes = Int((seconds / 60).rounded())
        if seconds >= 3600 { return "\(Int((seconds / 3600).rounded())) h" }
        return minutes >= 1 ? "\(minutes) min" : "\(Int(seconds.rounded())) s"
    }

    /// What came back of the session's logins after its store was released, for the note. When another session on the
    /// profile kept the store object open, the restore may get that same object back, session-only cookies and all, unless
    /// that session ended first; the note cannot tell which, so it says they may have come back.
    static func loginsSentence(_ pass: AttachmentLedger.TierThreePass) -> String {
        guard pass.keptLogins else {
            return "Its browser was closed too, and this session keeps no saved logins, so its cookies and site storage are "
                + "gone: sites will ask to sign in again."
        }
        guard !pass.storeShared else {
            return "Its browser was closed too. Logins kept in persistent cookies and site storage came back; session-only "
                + "cookies may have come back as well, since another session on the same profile kept the store open, but not "
                + "if that session ended first: a site may ask to sign in again."
        }
        return "Its browser was closed too, so logins kept in persistent cookies and site storage came back from disk, but "
            + "session-only cookies did not, as after a browser restart: a site may ask to sign in again."
    }

    /// The note for a session whose store was released with no tab to reopen (no restore will say it); nil when the store
    /// stayed or the release was a relaunch's.
    static func storeReleaseNote(_ pass: AttachmentLedger.TierThreePass) -> String? {
        guard pass.storeReleased, pass.cause != .relaunch else { return nil }
        return "Offstage had unloaded this session's pages \(storeReleaseReason(pass)) to save memory; it had no tab open. "
            + loginsSentence(pass)
    }

    /// The restore's note after tier 3, Unload Now or a relaunch: what came back, what did not (in-page state and session-only
    /// cookies), and each tab that came back short. Its own words only: tab ids, never an address, title or page text.
    static func storeRestoreNote(_ restored: [RestoredTab], pass: AttachmentLedger.TierThreePass) -> String {
        let back = restored.filter { $0.isOpen }
        let fromHistory = back.filter { $0.outcome == .history }.count
        let history = fromHistory == back.count ? "with back and forward history"
            : fromHistory == 0 ? "without their back and forward history" : "with back and forward history where noted"
        var note = "Offstage had unloaded this session's pages \(storeReleaseReason(pass)) to save memory, and reloaded "
            + "\(back.count == 1 ? "its 1 tab" : "its \(back.count) tabs") for this call: same tab ids, same addresses, \(history). "
            + loginsSentence(pass) + " In-page state did not come back\(pass.keptLogins && pass.storeShared ? "" : " either"): "
            + "script state, a single-page app's in-memory route, text typed into form fields, and edits the page had not saved; "
            + "read the page again before relying on what it showed earlier."
        for tab in restored {
            switch tab.outcome {
            case .history, .blank:
                if let problem = tab.problem { note += " Tab \(tab.tab.rawValue): \(problem)." }
            case .address:
                if fromHistory > 0 { note += " Tab \(tab.tab.rawValue) reopened at its address without its back and forward history." }
            case .failed:
                note += tab.isOpen
                    ? " Tab \(tab.tab.rawValue) is open but its page did not load: \(tab.problem ?? "no reason given")."
                    : " Tab \(tab.tab.rawValue) could not be reopened and is gone: \(tab.problem ?? "no reason given")."
            }
        }
        return note
    }

    // MARK: Restore after tier 3

    /// Makes the session a new browser on its profile's store and reopens the tabs tier 3 (or a relaunch) released in it. The
    /// restore's time, in the app's p50 and p95, counts the new browser too. Without a profile, or when the browser cannot be
    /// made, nothing is restored: the call that asked makes the browser itself and reports why it could not.
    func reopenReleasedStore(of claudeSessionID: String) async {
        guard let profile = ledger.record(for: claudeSessionID)?.profileChoice?.resolution.profile else { return }
        let started = ContinuousClock.now
        await makeRoom(forLoading: claudeSessionID)
        let creation = creations[claudeSessionID] ?? startCreation(on: profile, claudeSessionID: claudeSessionID)
        let session: SessionID
        do {
            session = try await creation.value
        } catch {
            idle?.log("idle: restore of session \(claudeSessionID) after its store was released could not make a new browser: \(error)")
            return
        }
        guard let unload = ledger.record(for: claudeSessionID)?.idleUnload else { return }
        await runRestore(of: claudeSessionID, in: session, unload: unload, started: started, makingRoom: false)
    }

    // MARK: Relaunch

    /// Writes every known session's record as it stands, as the app quits, so the next launch brings the sessions back with
    /// their tabs at their latest addresses (ofs-3jg.19). A session tier 3 left is recorded at tier 3, one tier 2 holds at tier
    /// 2, and a loaded one at the tier its record had.
    public nonisolated func recordSessionsAtQuit() {
        guard let records = idleUnloads.records else { return }
        let stored = records.all()
        for record in ledger.snapshot().sessions {
            let tier = record.isStoreReleased ? 3 : record.isIdleUnloaded ? 2 : min(stored[record.claudeSessionID]?.tier ?? 0, 1)
            recordSession(record.claudeSessionID, tier: tier)
        }
        idle?.log("idle: \(ledger.snapshot().sessions.count) session record(s) written as the app quits")
    }

    /// At launch: every record on disk of a session the ledger does not know, whose keep time has not passed, comes back as a
    /// detached session with no browser, its tabs to reopen, its name and profile; records past their keep time go. Returns
    /// how many came back.
    ///
    /// The keep time is the record's `keep_until` when it was detached; otherwise (attached when last recorded, as at a quit)
    /// the detached retention from when it was recorded, or the keep the person extended it to if later. A record without its
    /// profile choice (from before the field) comes back without its tabs, since they cannot be tied to a profile.
    @discardableResult
    nonisolated func restoreSessionsFromRecords(_ records: SessionRecordsFile) -> Int {
        let now = ledger.now()
        let retention = ledger.detachedRetention()
        let known = Set(ledger.snapshot().sessions.map(\.claudeSessionID))
        var restored: [AttachmentLedger.SessionRecord] = []
        var expired: [String] = []
        var names = Set(ledger.snapshot().sessions.compactMap { $0.sessionName?.lowercased() })
        // The most recently recorded first, so a name two records share stays with the newer.
        for stored in records.all().values.sorted(by: { $0.recordedAt > $1.recordedAt }) where !known.contains(stored.claudeSessionID) {
            let keepUntil = stored.keepUntil
                ?? max(stored.extendedUntil ?? .distantPast, stored.recordedAt.addingTimeInterval(retention))
            guard keepUntil > now else {
                expired.append(stored.claudeSessionID)
                continue
            }
            var record = stored.restoredRecord(keepUntil: keepUntil, at: now)
            if let name = record.sessionName {
                if names.contains(name.lowercased()) { record.sessionName = nil } else { names.insert(name.lowercased()) }
            }
            restored.append(record)
        }
        for id in expired { records.remove(id) }
        if !expired.isEmpty { idle?.log("idle: pruned \(expired.count) session record(s) of sessions that ended before this launch") }
        let added = ledger.addRestoredSessions(restored)
        idleUnloads.noteRestoredAtLaunch(added.count)
        for id in added { recordSession(id, tier: 3) }
        if !added.isEmpty { idle?.log("idle: \(added.count) session(s) brought back from their records, unloaded") }
        return added.count
    }

    // MARK: Status

    /// The wire form of the session's last tier 3.
    static func tierThreeStatus(_ pass: AttachmentLedger.TierThreePass) -> SessionIdleStatus.TierThree {
        SessionIdleStatus.TierThree(
            at: pass.at, cause: pass.cause.rawValue, idleSeconds: pass.idleSeconds, storeReleased: pass.storeReleased,
            releasedNow: pass.releasedNow.map(\.rawValue),
            kept: pass.kept.map { SessionIdleStatus.TierTwo.Kept(tab: $0.tab.rawValue, reason: $0.reason) },
            storeShared: pass.storeShared ? true : nil, networkProcess: pass.networkProcess?.rawValue,
            elapsedMilliseconds: pass.elapsedMilliseconds, problem: pass.problem)
    }
}

extension SessionRecordsFile.Stored {
    /// The ledger record of a session brought back from this record after a relaunch: detached, kept until `keepUntil`, with
    /// no browser, its tabs to reopen (each from its history state where the record has one, else at its address), its name,
    /// profile choice, read-only switch and saved-logins opt-out.
    func restoredRecord(keepUntil: Date, at now: Date) -> AttachmentLedger.SessionRecord {
        let tabsKept = profileChoice != nil
        let tabRecords: [AttachmentLedger.TabRecord] = tabsKept ? tabs.map { tab in
            AttachmentLedger.TabRecord(tab: TabID(tab.id), url: tab.url.flatMap(URL.init(string:)), title: tab.title,
                                       openedBy: tab.openedBy.map(TabID.init), openedByAgent: tab.openedByAgent ?? true)
        } : []
        var record = AttachmentLedger.SessionRecord(
            claudeSessionID: claudeSessionID, projectDirectory: projectDirectory,
            currentDirectory: currentDirectory ?? projectDirectory ?? "", state: .detached, attachCount: 0, detachCount: 0,
            lastHelperPID: 0, firstAttachedAt: firstAttachedAt ?? recordedAt, lastDetachedAt: detachedAt ?? recordedAt, calls: [:],
            profile: profile, isPersistent: false, engineSessionID: nil, tabs: tabRecords, keepUntil: keepUntil)
        record.extendedUntil = extendedUntil
        record.currentTab = frontTab.map(TabID.init).flatMap { front in tabRecords.contains { $0.tab == front } ? front : nil }
        record.sessionName = sessionName
        record.profileChoice = profileChoice
        record.readOnly = readOnly
        record.readOnlyDefaultApplied = readOnlyDefaultApplied ?? false
        record.savedLoginsOff = savedLoginsOff
        let keptLogins = savedLoginsOff == nil && profileChoice?.request.testEphemeral != true
        let pass = AttachmentLedger.TierThreePass(at: now, cause: .relaunch, idleSeconds: 0, storeReleased: true,
                                                  keptLogins: keptLogins)
        record.storeReleased = true
        record.lastTierThree = pass
        if !tabRecords.isEmpty {
            let released = tabRecords.enumerated().map { index, tab in
                ReleasedTab(tab: tab.tab, index: index, url: tab.url, title: tab.title,
                            history: tabs.first { $0.id == tab.tab.rawValue }?.interactionState, historyHoldsSecret: false)
            }
            var unload = AttachmentLedger.TierTwoPass(at: now, cause: .relaunch, idleSeconds: 0, released: released, kept: [],
                                                      elapsedMilliseconds: 0)
            unload.storeRelease = pass
            record.idleUnload = unload
        }
        return record
    }
}
