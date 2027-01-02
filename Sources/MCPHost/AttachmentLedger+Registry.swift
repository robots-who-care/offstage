import Foundation
import MCPTools
import OffstageEngine

/// The operations `SessionRegistry` performs on the ledger once the engine has answered. All
/// are synchronous and take the ledger's lock once, so a snapshot never shows half an update.
extension AttachmentLedger {
    /// The record of one Claude session, if it has ever attached.
    func record(for claudeSessionID: String) -> SessionRecord? {
        state.withLock { $0.sessions[claudeSessionID] }
    }

    /// Notes the engine session just created for a Claude session on `profile`. Returns false for an unknown
    /// session, and when the session's profile changed while the browser was being created (a reattach with
    /// another profile), so the caller drops that browser instead of serving the old profile.
    @discardableResult
    func setEngineSession(_ session: SessionID, profile: ResolvedProfile, isPersistent: Bool, for claudeSessionID: String) -> Bool {
        state.withLock { state in
            guard var record = state.sessions[claudeSessionID], record.engineSessionID == nil,
                  record.profileChoice?.resolution.profile?.identity == profile.identity else { return false }
            record.engineSessionID = session
            record.profile = profile.name
            record.isPersistent = isPersistent
            // A new browser: whatever idle tier 3 released is open again (ofs-3jg.10).
            record.storeReleased = false
            state.sessions[claudeSessionID] = record
            return true
        }
    }

    /// Appends a tab the agent opened in `session`, marked as the agent's, and makes it the current
    /// one (`SessionRecord.addAgentTab`). False when the session is unknown or its browser is no
    /// longer `session` (closed by a profile change).
    @discardableResult
    func addTab(_ tab: TabID, in session: SessionID, for claudeSessionID: String) -> Bool {
        state.withLock { state in
            guard var record = state.sessions[claudeSessionID], record.engineSessionID == session else { return false }
            record.addAgentTab(tab)
            state.sessions[claudeSessionID] = record
            return true
        }
    }

    /// Records the engine's tabs the ledger has not heard of (popups whose event is still in
    /// flight). Never removes: closes arrive as events or through the registry.
    func addMissingTabs(_ summaries: [TabSummary], for claudeSessionID: String) {
        _ = updateRecord(claudeSessionID) { record in
            for summary in summaries {
                record.addTabIfMissing(TabRecord(tab: summary.tab, url: summary.url, title: summary.title))
            }
        }
    }

    /// Makes `tab` the one calls act on by default. False when the session does not own it.
    @discardableResult
    func setCurrentTab(_ tab: TabID, for claudeSessionID: String) -> Bool {
        state.withLock { state in
            guard var record = state.sessions[claudeSessionID], record.tabs.contains(where: { $0.tab == tab }) else { return false }
            record.currentTab = tab
            state.sessions[claudeSessionID] = record
            return true
        }
    }

    /// Records a tab's URL and title where the ledger has none yet. Events that arrive later win,
    /// so a stale summary never overwrites newer state.
    func fillBlanks(of summary: TabSummary, for claudeSessionID: String) {
        _ = updateRecord(claudeSessionID) { record in
            guard let index = record.tabs.firstIndex(where: { $0.tab == summary.tab }) else { return }
            record.tabs[index].url = record.tabs[index].url ?? summary.url
            record.tabs[index].title = record.tabs[index].title ?? summary.title
        }
    }

    /// Applies one engine event to whichever session owns its tab. Events for tabs the ledger
    /// does not know (already closed, or racing `addTab`) are ignored.
    func apply(_ event: EngineEvent, in engineSession: SessionID) {
        state.withLock { state in
            guard let key = state.sessions.first(where: { $0.value.engineSessionID == engineSession })?.key else { return }
            state.sessions[key]?.apply(event)
        }
    }

    /// Moves `keepUntil` later. An earlier date is ignored. Returns the date now in force.
    @discardableResult
    func extendKeep(until date: Date, for claudeSessionID: String) -> Date? {
        state.withLock { state in
            guard var record = state.sessions[claudeSessionID] else { return nil }
            record.keepUntil = max(record.keepUntil ?? .distantPast, date)
            record.extendedUntil = max(record.extendedUntil ?? .distantPast, date)
            state.sessions[claudeSessionID] = record
            return record.keepUntil
        }
    }

    /// Gives every detached session the keep time in force now: its detach time plus the keep time, or the latest extension
    /// when that is later. The Settings window's keep time changed, and a session already detached follows it, shorter or
    /// longer. Returns how many sessions' dates changed.
    @discardableResult
    func reapplyRetention() -> Int {
        state.withLock { state in
            let retention = detachedRetention()
            var changed = 0
            for (id, var record) in state.sessions where record.state == .detached {
                guard let detachedAt = record.lastDetachedAt else { continue }
                let keepUntil = max(record.extendedUntil ?? .distantPast, detachedAt.addingTimeInterval(retention))
                guard keepUntil != record.keepUntil else { continue }
                record.keepUntil = keepUntil
                state.sessions[id] = record
                changed += 1
            }
            return changed
        }
    }

    /// What `assignName` did.
    enum NameAssignment: Equatable, Sendable {
        /// The name is now the session's; `previous` is the name it replaced, nil when it had none.
        case assigned(previous: String?)
        /// The session already had exactly this name.
        case unchanged
        /// Another session holds the name ignoring case; `current` is the name the session keeps.
        case inUse(current: String?)
        case unknownSession
    }

    /// Gives the session `name` unless another session, attached or detached, holds it ignoring
    /// case. The check and the assignment run under one hold of the lock, so two sessions naming
    /// themselves at once cannot both get the same name. A different-case spelling of the
    /// session's own name is not a clash: it replaces the spelling.
    func assignName(_ name: SessionName, to claudeSessionID: String) -> NameAssignment {
        state.withLock { state in
            guard var record = state.sessions[claudeSessionID] else { return .unknownSession }
            let key = name.comparisonKey
            let taken = state.sessions.contains { id, other in
                id != claudeSessionID && other.sessionName.map(SessionName.comparisonKey(of:)) == key
            }
            if taken { return .inUse(current: record.sessionName) }
            let previous = record.sessionName
            if previous == name.text { return .unchanged }
            record.sessionName = name.text
            state.sessions[claudeSessionID] = record
            return .assigned(previous: previous)
        }
    }

    /// Detached sessions whose `keepUntil` has passed, oldest first.
    func expiredSessionIDs(at moment: Date) -> [String] {
        state.withLock { state in
            state.sessions.values
                .filter { $0.state == .detached && ($0.keepUntil ?? .distantFuture) <= moment }
                .sorted { $0.firstAttachedAt < $1.firstAttachedAt }
                .map(\.claudeSessionID)
        }
    }

    /// The spill keys still in use (`SessionRegistry.activeSpillKeys`): every session record's id and every live
    /// connection's own key (`connection-<n>`), under one hold of the lock.
    func spillKeys() -> Set<String> {
        state.withLock { state in
            Set(state.sessions.keys).union(state.liveConnections.map {
                ResponseContract.spillKey(claudeSessionID: nil, connectionID: $0)
            })
        }
    }

    /// Forgets a session for good and returns what it was.
    func remove(_ claudeSessionID: String) -> SessionRecord? {
        let removed = state.withLock { state in
            state.sessionByConnection = state.sessionByConnection.filter { $0.value != claudeSessionID }
            return state.sessions.removeValue(forKey: claudeSessionID)
        }
        changes.fire()
        return removed
    }

    /// Remembers that the person ended the session from the menu, so its next call can say so (ofs-ml8.9).
    func markEndedByPerson(_ claudeSessionID: String) {
        state.withLock { _ = $0.endedByPerson.insert(claudeSessionID) }
    }

    /// Whether the session has no record because the person ended it from the menu, and it has not attached again.
    func wasEndedByPerson(_ claudeSessionID: String) -> Bool {
        state.withLock { $0.sessions[claudeSessionID] == nil && $0.endedByPerson.contains(claudeSessionID) }
    }

    private func updateRecord(_ claudeSessionID: String, _ change: (inout SessionRecord) -> Void) -> Bool {
        state.withLock { state in
            guard var record = state.sessions[claudeSessionID] else { return false }
            change(&record)
            state.sessions[claudeSessionID] = record
            return true
        }
    }
}

extension AttachmentLedger.SessionRecord {
    mutating func apply(_ event: EngineEvent) {
        switch event {
        case .navigationCommitted(let tab, let url), .navigationFinished(let tab, let url):
            updateTab(tab) { $0.url = url ?? $0.url }
        case .urlChanged(let tab, let url):
            updateTab(tab) { $0.url = url ?? $0.url }
        case .redirected(let tab, _, let destination):
            updateTab(tab) { $0.url = destination }
        case .titleChanged(let tab, let title):
            updateTab(tab) { $0.title = title }
        case .tabClosed(let tab):
            removeTab(tab)
        case .tabOpened(let tab, let opener):
            addTabIfMissing(AttachmentLedger.TabRecord(tab: tab, url: nil, title: nil, openedBy: opener))
            updateTab(tab) { $0.openedBy = $0.openedBy ?? opener }
        case .navigationFailed, .dialogOpened, .dialogClosed, .permissionRefused:
            break
        }
    }

    mutating func addTabIfMissing(_ record: AttachmentLedger.TabRecord) {
        guard !tabs.contains(where: { $0.tab == record.tab }) else { return }
        tabs.append(record)
    }

    /// Forgets a tab. If it was the current one, the current tab becomes the tab that opened it
    /// (a closed OAuth popup hands control back to its page), else the newest remaining.
    mutating func removeTab(_ tab: TabID) {
        let opener = tabs.first { $0.tab == tab }?.openedBy
        tabs.removeAll { $0.tab == tab }
        guard currentTab == tab || currentTab == nil else { return }
        currentTab = tabs.contains { $0.tab == opener } ? opener : tabs.last?.tab
    }

    private mutating func updateTab(_ tab: TabID, _ change: (inout AttachmentLedger.TabRecord) -> Void) {
        guard let index = tabs.firstIndex(where: { $0.tab == tab }) else { return }
        change(&tabs[index])
    }
}
