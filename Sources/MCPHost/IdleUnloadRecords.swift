import Foundation
import OffstageEngine

// Idle tier 2 and its restore in the ledger (ofs-3jg.8, ofs-3jg.11; docs/architecture.md, "Idle tier 2 and restore"). The
// ledger stays the one store of a session's state: while its views are released, its record keeps listing every tab (same
// ids, the last URL and title) and holds what the restore needs, so the agent's tab ids never change.

extension AttachmentLedger {
    /// One idle tier 2 of a session: when, why, what it released (with what each restore needs) and what it left loaded.
    struct TierTwoPass: Codable, Equatable, Sendable {
        enum Cause: String, Codable, Sendable {
            /// The session's idle clock reached tier 2.
            case idle
            /// Another session loaded while the loaded-session cap was reached, and this one was the least recently used idle
            /// session (`SessionRegistry+IdleUnload.swift`).
            case loadedSessionCap = "loaded_session_cap"
            /// Idle tier 3 released pages tier 2 had left loaded, or the person's Unload Now released a loaded session's pages
            /// (ofs-3jg.10, `SessionRegistry+IdleStore.swift`).
            case tierThree = "tier3"
            case unloadNow = "unload_now"
            /// A relaunch brought the session back from its record on disk (ofs-3jg.19).
            case relaunch
        }

        var at: Date
        var cause: Cause
        /// How long the session had been idle when its views were released.
        var idleSeconds: Double
        var released: [ReleasedTab]
        var kept: [KeptTab]
        var elapsedMilliseconds: Double
        /// Why nothing was released, in Offstage's words; nil when the release ran.
        var problem: String?
        /// Set once idle tier 3, Unload Now or a relaunch released the session's store too (ofs-3jg.10): the restore then
        /// makes a new browser, and its note lists the session-only cookies among what was lost.
        var storeRelease: TierThreePass? = nil

        /// The pass without the released tabs' history states, for `lastTierTwo`: status never needs them.
        var withoutHistory: TierTwoPass {
            var pass = self
            pass.released = released.map { tab in
                var tab = tab
                tab.history = nil
                return tab
            }
            return pass
        }
    }

    /// One restore of a session's released tabs.
    struct RestorePass: Codable, Equatable, Sendable {
        var at: Date
        var elapsedMilliseconds: Double
        var tabs: [RestoredTab]
        /// Why the restore did not run, in Offstage's words; nil when it ran.
        var problem: String?
    }

    /// Notes idle tier 2's release of the session's views in `session`: the pass is kept for the restore (`idleUnload`, tabs
    /// with their history) and for status (`lastTierTwo`, without it). Records each released tab's last URL and title from
    /// the release, and marks for good a tab whose history may hold a secret (`TabRecord.historyHoldsSecret`). False when the
    /// session is gone or its browser is no longer `session`.
    ///
    /// A later pass in the same unload (a tab kept before could go this time) adds its tabs to the first pass's, each
    /// numbered by its place in the session's whole tab list: the engine numbered them among the tabs still loaded, which
    /// would put them back in the wrong places. Status then lists every tab the unload holds released, and what stays
    /// loaded, even when the later pass released nothing.
    @discardableResult
    func noteIdleRelease(_ pass: TierTwoPass, in session: SessionID, for claudeSessionID: String) -> Bool {
        let noted = state.withLock { state -> Bool in
            guard var record = state.sessions[claudeSessionID], record.engineSessionID == session else { return false }
            if !pass.released.isEmpty {
                for released in pass.released {
                    guard let index = record.tabs.firstIndex(where: { $0.tab == released.tab }) else { continue }
                    record.tabs[index].url = released.url ?? record.tabs[index].url
                    record.tabs[index].title = released.title ?? record.tabs[index].title
                    if released.historyHoldsSecret { record.tabs[index].historyHoldsSecret = true }
                }
                var unload = record.idleUnload ?? pass
                if record.idleUnload != nil {
                    unload.released += pass.released.filter { tab in !unload.released.contains { $0.tab == tab.tab } }
                    unload.released = Self.placed(unload.released, among: record.tabs)
                    unload.kept = pass.kept
                }
                // A tab marked before keeps its mark in what the restore gets, whatever this pass said: the engine hands
                // it to the reopened tab.
                let marked = Set(record.tabs.filter(\.historyHoldsSecret).map(\.tab))
                for index in unload.released.indices where marked.contains(unload.released[index].tab) {
                    unload.released[index].historyHoldsSecret = true
                }
                record.idleUnload = unload
            } else if pass.problem == nil, record.idleUnload != nil {
                record.idleUnload?.kept = pass.kept
            }
            var last = pass.withoutHistory
            if let unload = record.idleUnload {
                last.released = unload.withoutHistory.released
                last.kept = unload.kept
            }
            record.lastTierTwo = last
            state.sessions[claudeSessionID] = record
            return true
        }
        if noted { changes.fire() }
        return noted
    }

    /// `released` in the order of `tabs`, each numbered by its place there, as a restore puts it back; a tab `tabs` no longer
    /// lists keeps its number.
    private static func placed(_ released: [ReleasedTab], among tabs: [TabRecord]) -> [ReleasedTab] {
        released.map { tab in
            var tab = tab
            if let place = tabs.firstIndex(where: { $0.tab == tab.tab }) { tab.index = place }
            return tab
        }.sorted { $0.index < $1.index }
    }

    /// Notes a restore of the session's released tabs: the unload ends, tabs the restore could not open at all leave the
    /// record (the engine has no such tab), and the note of what was lost leads the next reply. False when the session is
    /// gone or its browser is no longer `session`.
    @discardableResult
    func noteIdleRestore(_ pass: RestorePass, note: String?, in session: SessionID, for claudeSessionID: String) -> Bool {
        let noted = state.withLock { state -> Bool in
            guard var record = state.sessions[claudeSessionID], record.engineSessionID == session else { return false }
            let lost = Set(pass.tabs.filter { !$0.isOpen }.map(\.tab))
            record.tabs.removeAll { lost.contains($0.tab) }
            if let current = record.currentTab, lost.contains(current) { record.currentTab = nil }
            for restored in pass.tabs where !lost.contains(restored.tab) {
                guard let index = record.tabs.firstIndex(where: { $0.tab == restored.tab }), let url = restored.url else { continue }
                record.tabs[index].url = url
            }
            record.idleUnload = nil
            record.lastRestore = pass
            if let note { record.leadingNotices.append(note) }
            state.sessions[claudeSessionID] = record
            return true
        }
        if noted { changes.fire() }
        return noted
    }

    /// Ends the session's unload without a restore (its browser went away): nothing is left to open again.
    func dropIdleUnload(for claudeSessionID: String) {
        state.withLock { state in state.sessions[claudeSessionID]?.idleUnload = nil }
    }

    /// Takes the lines the session's next reply starts with (the restore's note), each once.
    func takeLeadingNotices(for claudeSessionID: String) -> [String] {
        state.withLock { state in
            guard let notices = state.sessions[claudeSessionID]?.leadingNotices, !notices.isEmpty else { return [] }
            state.sessions[claudeSessionID]?.leadingNotices = []
            return notices
        }
    }

    /// The sessions with pages loaded: a browser with a tab, and not unloaded by tier 2 unless a tab stayed loaded. The
    /// loaded-session cap counts them.
    func loadedSessionIDs() -> [String] {
        state.withLock { state in
            state.sessions.values.filter(\.hasLoadedPages).map(\.claudeSessionID).sorted()
        }
    }
}

extension AttachmentLedger.SessionRecord {
    /// Whether the session has pages loaded, as the loaded-session cap counts: its browser has a tab, and idle tier 2 did not
    /// release them all.
    var hasLoadedPages: Bool {
        guard engineSessionID != nil, !tabs.isEmpty else { return false }
        guard let unload = idleUnload else { return true }
        return tabs.contains { tab in !unload.released.contains { $0.tab == tab.tab } }
    }

    /// Whether idle tier 2 released the session's views and no restore has opened them again.
    var isIdleUnloaded: Bool { idleUnload != nil }
}
