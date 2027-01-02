import Foundation
import MCPTools
import OffstageEngine
import RelayWire

// Idle tier 2, the loaded-session cap and the restore (ofs-3jg.8, ofs-3jg.11; docs/architecture.md, "Idle tier 2 and
// restore").
//
// - Tier 2 releases every view of the session the engine can release safely (`SessionIdleUnloading`), records its tabs on
//   disk (`SessionRecordsFile`) and keeps what each restore needs in the ledger. The session stays listed, with the same tab
//   ids; its store stays open in the engine, so its logins and session-only cookies survive.
// - At most `IdleUnloadBook.cap` sessions keep pages loaded: when one more loads (its first browser, or a restore), the least
//   recently used idle session (the earliest start of its idle period, nothing holding its clock) goes to tier 2 first.
// - The session's next call restores its tabs first (`engineSession(for:)` and `tabs list` come here), then runs; its reply
//   starts with Offstage's note of what the restore could not bring back. A call that arrives while the release runs waits
//   for it, then restores.

extension SessionRegistry {
    // MARK: Records on disk

    /// Keeps the session records in `file` from now on, and prunes the records of sessions this launch does not know
    /// (`SessionRecordsFile.pruneUnknown`). Only the app's launch calls it.
    public nonisolated func keepSessionRecords(in file: SessionRecordsFile) {
        idleUnloads.useRecords(file)
        // Sessions recorded within their keep time come back unloaded (ofs-3jg.19, `SessionRegistry+IdleStore.swift`).
        restoreSessionsFromRecords(file)
        let dropped = pruneUnknownSessionRecords()
        if dropped > 0 { idle?.log("idle: pruned \(dropped) session record(s) of sessions that ended before this launch") }
    }

    /// Drops the records of sessions the app does not know once their keep time passed, or, with none, a day after they were
    /// recorded (`SessionRecordsFile.pruneUnknown`): at launch, and at each keep-time pass (`sweepExpiredSessions`), so a
    /// record from before a launch goes on time however long the app runs. Returns how many it dropped.
    @discardableResult
    nonisolated func pruneUnknownSessionRecords() -> Int {
        guard let records = idleUnloads.records else { return 0 }
        let known = Set(ledger.snapshot().sessions.map(\.claudeSessionID))
        return records.pruneUnknown(known: known, now: ledger.now())
    }

    /// Writes the session's record at `tier`, with the history state of each tab idle tier 2 holds released. A session tier 2
    /// holds unloaded is recorded at tier 2 at least: the loaded-session cap can release it before its tier 1 comes.
    nonisolated func recordSession(_ claudeSessionID: String, tier: Int) {
        guard let records = idleUnloads.records, let record = ledger.record(for: claudeSessionID) else { return }
        let tier = record.isIdleUnloaded ? max(tier, 2) : tier
        records.put(SessionRecordsFile.Stored(record, tier: tier, released: record.idleUnload?.released ?? [], at: ledger.now()))
    }

    // MARK: Tier 2

    /// Tier 2 (ofs-3jg.8) from the idle clock.
    func idleTierTwo(claudeSessionID: String, idleFor: Duration, stillIdle: @escaping @Sendable () -> Bool) async {
        await releaseViews(of: claudeSessionID, cause: .idle, idleFor: idleFor, stillIdle: stillIdle)
    }

    /// Records the session's tabs and releases its views (`SessionIdleUnloading.releaseViewsWhenIdle`), for the clock's tier 2
    /// or the loaded-session cap. A tab the engine cannot release safely stays loaded, with its reason. `stillIdle` is asked
    /// here and by the engine right before the first view goes: false changes nothing. Returns whether any view was released.
    @discardableResult
    func releaseViews(of claudeSessionID: String, cause: AttachmentLedger.TierTwoPass.Cause, idleFor: Duration,
                      stillIdle: @escaping @Sendable () -> Bool) async -> Bool {
        let seconds = Int(IdleTimeouts.seconds(idleFor).rounded())
        let label = cause == .idle ? "idle: tier 2 after \(seconds) s" : "idle: tier 2 for the loaded-session cap after \(seconds) s idle"
        guard let record = ledger.record(for: claudeSessionID), let session = record.engineSessionID, record.hasLoadedPages else {
            idle?.log("\(label): \(browserLabel(of: claudeSessionID)) has no page loaded, so there is nothing to release")
            return false
        }
        guard let unloading = engine as? any SessionIdleUnloading else {
            idle?.log("\(label): browser \(session.rawValue) stays loaded: this browser engine cannot release its views")
            return false
        }
        guard idleReleases[claudeSessionID] == nil, idleRestores[claudeSessionID] == nil else { return false }
        guard stillIdle() else {
            idle?.log("\(label) skipped for browser \(session.rawValue): the session stopped being idle (a call began or the "
                + "person acted) before its views were released, so its pages stay loaded")
            return false
        }
        let release = Task { () -> Bool in
            defer { self.idleReleases[claudeSessionID] = nil }
            return await self.runRelease(of: claudeSessionID, in: session, engine: unloading, cause: cause, idleFor: idleFor,
                                         label: label, stillIdle: stillIdle)
        }
        idleReleases[claudeSessionID] = release
        return await release.value
    }

    private func runRelease(of claudeSessionID: String, in session: SessionID, engine unloading: any SessionIdleUnloading,
                            cause: AttachmentLedger.TierTwoPass.Cause, idleFor: Duration, label: String,
                            stillIdle: @escaping @Sendable () -> Bool) async -> Bool {
        let at = ledger.now()
        do {
            guard let release = try await unloading.releaseViewsWhenIdle(session, stillIdle: stillIdle) else {
                idle?.log("\(label) skipped for browser \(session.rawValue): the session stopped being idle (a call began or "
                    + "the person acted) before its views were released, so its pages stay loaded")
                return false
            }
            let pass = AttachmentLedger.TierTwoPass(at: at, cause: cause, idleSeconds: IdleTimeouts.seconds(idleFor),
                                                    released: release.released, kept: release.kept,
                                                    elapsedMilliseconds: release.elapsedMilliseconds)
            guard ledger.noteIdleRelease(pass, in: session, for: claudeSessionID) else {
                // The session ended, or its browser changed, while its views were released: nothing is left to restore.
                idle?.log("\(label): browser \(session.rawValue) went away while its views were released")
                return false
            }
            recordSession(claudeSessionID, tier: 2)
            idle?.log(Self.tierTwoLine(release, browser: session, label: label))
            return !release.released.isEmpty
        } catch {
            let pass = AttachmentLedger.TierTwoPass(at: at, cause: cause, idleSeconds: IdleTimeouts.seconds(idleFor), released: [],
                                                    kept: [], elapsedMilliseconds: 0, problem: error.description)
            ledger.noteIdleRelease(pass, in: session, for: claudeSessionID)
            idle?.log("\(label) left browser \(session.rawValue)'s pages loaded: \(error.description)")
            return false
        }
    }

    /// The log's line for a tier 2 that ran: counts, how long the release took, and each tab left loaded with why. Tab ids
    /// only, never a Claude session, site or title.
    static func tierTwoLine(_ release: IdleRelease, browser: SessionID, label: String) -> String {
        var line = "\(label): browser \(browser.rawValue), \(release.released.count) tab(s) recorded and released in "
            + "\(Int(release.elapsedMilliseconds.rounded())) ms, \(release.kept.count) kept loaded"
        let processes = Set(release.releasedProcesses.filter { $0 > 0 })
        if !processes.isEmpty { line += "; web content process(es) \(processes.sorted().map(String.init).joined(separator: ", ")) released" }
        for kept in release.kept { line += "; tab \(kept.tab.rawValue) kept: \(kept.reason)" }
        return line
    }

    nonisolated func browserLabel(of claudeSessionID: String) -> String {
        ledger.record(for: claudeSessionID)?.engineSessionID.map { "browser \($0.rawValue)" } ?? "a session with no browser"
    }

    // MARK: The loaded-session cap

    /// Before `claudeSessionID` loads pages (its first browser, or a restore): while `cap` other sessions or more have pages
    /// loaded, the least recently used idle one goes to tier 2 first, and the log says why. A session is idle when nothing
    /// holds its clock; the one whose idle period began first goes first. The cap's choice is noted for status once its
    /// release returned, with what came of it: a session whose pages stayed loaded (its release skipped because it stopped
    /// being idle, or every tab kept) is not named as released, and the next idle one is tried. When none is idle, or every
    /// idle one kept its pages, the session loads anyway, over the cap, and the log and status say which.
    func makeRoom(forLoading claudeSessionID: String) async {
        let cap = idleUnloads.cap
        var tried: Set<String> = [claudeSessionID]
        var stayedLoaded = 0
        while true {
            let loaded = ledger.loadedSessionIDs().filter { $0 != claudeSessionID && idleReleases[$0] == nil }
            guard loaded.count >= cap else { return }
            let candidates = loaded.filter { !tried.contains($0) }.compactMap { id in idle?.idleSince(of: id).map { (id, $0) } }
            let count = "\(loaded.count) other session\(loaded.count == 1 ? " has" : "s have") pages loaded (the cap is \(cap))"
            guard let (victim, since) = candidates.min(by: { $0.1 < $1.1 }) else {
                let why = switch stayedLoaded {
                case 0: "none is idle"
                case 1: "the idle one was sent to tier 2 but kept its pages loaded, and no other is idle"
                default: "the \(stayedLoaded) idle ones were sent to tier 2 but kept their pages loaded, and no other is idle"
                }
                let reason = "\(count) and \(why), so \(browserLabel(of: claudeSessionID)) loads over the cap"
                idleUnloads.noteCapRelease(IdleUnloadStatus.CapRelease(at: ledger.now(), released: nil, loading: claudeSessionID,
                                                                       reason: reason))
                idle?.log("idle: loaded-session cap: \(reason)")
                return
            }
            tried.insert(victim)
            guard let idle else { return }
            let idleFor = Duration.milliseconds(Int64((ledger.now().timeIntervalSince(since) * 1000).rounded()))
            let chosen = "\(count) and another is loading, so \(browserLabel(of: victim)), idle "
                + "\(Int(IdleTimeouts.seconds(idleFor).rounded())) s and the least recently used,"
            let released = await releaseViews(of: victim, cause: .loadedSessionCap, idleFor: idleFor,
                                              stillIdle: idle.stillIdleCheck(for: victim, since: since))
            guard released else {
                stayedLoaded += 1
                idle.log("idle: loaded-session cap: \(chosen) was sent to tier 2 first, but its pages stayed loaded (it stopped "
                    + "being idle, or no tab could be released), so the next idle session is tried")
                continue
            }
            let reason = "\(chosen) went to tier 2 first"
            idle.log("idle: loaded-session cap: \(reason)")
            idleUnloads.noteCapRelease(IdleUnloadStatus.CapRelease(at: ledger.now(), released: victim, loading: claudeSessionID,
                                                                   reason: reason))
        }
    }

    // MARK: Restore

    /// Whether the session's next use must restore its tabs first: idle tier 2 released them, or is releasing them now.
    func needsIdleRestore(_ claudeSessionID: String) -> Bool {
        idleReleases[claudeSessionID] != nil || idleRestores[claudeSessionID] != nil
            || ledger.record(for: claudeSessionID)?.isIdleUnloaded == true
    }

    /// Opens the session's released tabs again, before a call uses them: waits for a release still running, then restores
    /// (callers that arrive together share one restore). Each tab comes back hidden with its id and at its place, from its
    /// history state, on the same store; the current tab stays current. The restore's time goes into the app's p50 and p95
    /// and the log, and Offstage's note of what was lost leads the session's next reply. A tab that fails to come back says
    /// so in the note; the others open.
    public func restoreReleasedTabs(ofClaudeSession claudeSessionID: String) async {
        if let releasing = idleReleases[claudeSessionID] { _ = await releasing.value }
        if let restoring = idleRestores[claudeSessionID] {
            await restoring.value
            return
        }
        guard let record = ledger.record(for: claudeSessionID), let unload = record.idleUnload else { return }
        let restore: Task<Void, Never>
        if let session = record.engineSessionID {
            restore = Task {
                defer { self.idleRestores[claudeSessionID] = nil }
                await self.runRestore(of: claudeSessionID, in: session, unload: unload)
            }
        } else if record.isStoreReleased {
            // Tier 3, Unload Now or a relaunch released the store too: a new browser first (ofs-3jg.10, ofs-3jg.19).
            restore = Task {
                defer { self.idleRestores[claudeSessionID] = nil }
                await self.reopenReleasedStore(of: claudeSessionID)
            }
        } else {
            return
        }
        idleRestores[claudeSessionID] = restore
        await restore.value
    }

    /// Restores the released tabs of the session whose tab `tab` is, if idle tier 2 released them or is releasing them now
    /// (`needsIdleRestore`): the person's reveal comes here first, since it shows a tab the engine must have open. A release
    /// still finishing (its views gone, the ledger not yet told) is waited for, then restored, as for a call.
    public func restoreReleasedTabs(holding tab: TabID) async {
        let owner = ledger.snapshot().sessions.first { $0.tabs.contains { $0.tab == tab } }
        guard let owner, needsIdleRestore(owner.claudeSessionID) else { return }
        await restoreReleasedTabs(ofClaudeSession: owner.claudeSessionID)
    }

    func runRestore(of claudeSessionID: String, in session: SessionID, unload: AttachmentLedger.TierTwoPass,
                    started: ContinuousClock.Instant? = nil, makingRoom: Bool = true) async {
        let at = ledger.now()
        guard let unloading = engine as? any SessionIdleUnloading else {
            ledger.dropIdleUnload(for: claudeSessionID)
            return
        }
        if makingRoom { await makeRoom(forLoading: claudeSessionID) }
        let started = started ?? ContinuousClock.now
        let restored: [RestoredTab]
        var problem: String?
        do {
            restored = try await unloading.restoreReleasedTabs(unload.released, in: session).tabs
        } catch {
            problem = error.description
            restored = unload.released.map {
                RestoredTab(tab: $0.tab, outcome: .failed, url: nil, problem: "its browser could not open it again", isOpen: false)
            }
        }
        let milliseconds = Self.milliseconds(since: started)
        let times = idleUnloads.noteRestore(milliseconds: milliseconds)
        let pass = AttachmentLedger.RestorePass(at: at, elapsedMilliseconds: milliseconds, tabs: restored, problem: problem)
        guard ledger.noteIdleRestore(pass, note: Self.restoreNote(restored, unload: unload), in: session, for: claudeSessionID) else {
            return
        }
        recordSession(claudeSessionID, tier: 0)
        let failed = restored.filter { $0.outcome == .failed }.count
        idle?.log("idle: restore of browser \(session.rawValue): \(restored.count - failed) of \(restored.count) tab(s) reopened "
            + "in \(Int(milliseconds.rounded())) ms (over this run: p50 \(Int(times.p50Milliseconds.rounded())) ms, p95 "
            + "\(Int(times.p95Milliseconds.rounded())) ms, \(times.count) restore(s))"
            + (problem.map { "; \($0)" } ?? "")
            + restored.compactMap { tab in tab.problem.map { "; tab \(tab.tab.rawValue): \($0)" } }.joined())
    }

    /// Offstage's note for the first reply after a restore: what came back, what did not, and each tab that came back short.
    /// Its own words only: tab ids, never an address, title or page text.
    static func restoreNote(_ restored: [RestoredTab], unload: AttachmentLedger.TierTwoPass) -> String {
        // After tier 3, Unload Now or a relaunch the store went too (`SessionRegistry+IdleStore.swift`).
        if let storeRelease = unload.storeRelease { return storeRestoreNote(restored, pass: storeRelease) }
        // Tier 3 or Unload Now can release pages and keep the store (a tab had to stay loaded, or a call began during the
        // cookie flush): the pass then has their cause.
        let why = switch unload.cause {
        case .idle, .tierThree: "after \(idleSpan(unload.idleSeconds)) with no call"
        case .unloadNow: unloadNowReason
        case .relaunch: relaunchReason
        case .loadedSessionCap:
            "to make room for another session (at most \(IdleTimeouts.loadedSessionCap) keep their pages loaded by default)"
        }
        let back = restored.filter { $0.isOpen }.count
        var note = "Offstage had unloaded this session's pages \(why) to save memory, and reloaded \(back == 1 ? "its 1 tab" : "its \(back) tabs") "
            + "for this call: same tab ids, same addresses, same logins, with back and forward history. In-page state did not "
            + "come back: script state, a single-page app's in-memory route, text typed into form fields, and edits the page "
            + "had not saved; read the page again before relying on what it showed earlier."
        for tab in restored {
            switch tab.outcome {
            case .history, .blank:
                if let problem = tab.problem { note += " Tab \(tab.tab.rawValue): \(problem)." }
            case .address:
                note += " Tab \(tab.tab.rawValue) reopened at its address without its back and forward history."
            case .failed:
                note += tab.isOpen
                    ? " Tab \(tab.tab.rawValue) is open but its page did not load: \(tab.problem ?? "no reason given")."
                    : " Tab \(tab.tab.rawValue) could not be reopened and is gone: \(tab.problem ?? "no reason given")."
            }
        }
        return note
    }

    static func milliseconds(since start: ContinuousClock.Instant) -> Double {
        let elapsed = ContinuousClock.now - start
        return Double(elapsed.components.seconds) * 1000 + Double(elapsed.components.attoseconds) / 1e15
    }

    // MARK: Status

    /// The app-wide idle tier 2 state for `status --json`.
    nonisolated func idleUnloadStatus() -> IdleUnloadStatus {
        let sessions = ledger.snapshot().sessions
        return IdleUnloadStatus(
            loadedSessionCap: idleUnloads.cap, capSource: idleUnloads.capSource,
            loadedSessions: sessions.count(where: \.hasLoadedPages), unloadedSessions: sessions.count(where: \.isIdleUnloaded),
            restores: idleUnloads.restoreTimes, lastCapRelease: idleUnloads.lastCapRelease,
            recordsProblem: idleUnloads.records?.problem,
            storeReleasedSessions: sessions.count(where: \.isStoreReleased).nonZero,
            sessionsRestoredAtLaunch: idleUnloads.restoredAtLaunch.nonZero, webContentCrashes: WebContentCrashTally.total.nonZero)
    }

    /// The wire form of the session's last tier 2.
    static func tierTwoStatus(_ pass: AttachmentLedger.TierTwoPass) -> SessionIdleStatus.TierTwo {
        SessionIdleStatus.TierTwo(
            at: pass.at, cause: pass.cause.rawValue, idleSeconds: pass.idleSeconds, released: pass.released.map(\.tab.rawValue),
            kept: pass.kept.map { SessionIdleStatus.TierTwo.Kept(tab: $0.tab.rawValue, reason: $0.reason) },
            elapsedMilliseconds: pass.elapsedMilliseconds, problem: pass.problem)
    }

    /// The wire form of the session's last restore.
    static func restoreStatus(_ pass: AttachmentLedger.RestorePass) -> SessionIdleStatus.Restore {
        SessionIdleStatus.Restore(
            at: pass.at, elapsedMilliseconds: pass.elapsedMilliseconds,
            tabs: pass.tabs.map { SessionIdleStatus.Restore.Tab(tab: $0.tab.rawValue, outcome: $0.outcome.rawValue, problem: $0.problem) },
            problem: pass.problem)
    }
}

extension Int {
    /// The value, or nil when it is 0: a count `status --json` leaves out while nothing is counted.
    var nonZero: Int? { self == 0 ? nil : self }
}
