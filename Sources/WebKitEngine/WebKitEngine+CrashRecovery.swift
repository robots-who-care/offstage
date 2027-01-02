import Foundation
import OffstageEngine
import WebKit

extension WebKitEngine: SessionCrashRecovering {
    public func recoverCrashedTabs(in session: SessionID) async throws(EngineError) -> CrashRecovery {
        let target = try self.session(session)
        return try await target.recoverCrashedTabs()
    }
}

extension WebKitSession {
    /// Reloads every tab whose page process ended on its own (`WebKitTab.noteProcessEndedOnItsOwn`), as a restore reopens a
    /// released tab: the same view and tab id on the same store, its history state set (the current page loads again) or,
    /// without one or when WebKit starts no load from it, its address. The loads run side by side and are followed with the
    /// restore's waits. Page calls on the tabs being reloaded wait until the loads end (`HostingSwitchState.startMoving`), so
    /// a call running alongside, from another caller or from a path that did not ask for the recovery, never reaches a page
    /// that is still loading again or cuts its load short. A revealed session is left to the person: its pages are in their
    /// window, which Offstage does not load a page in under them (it stays blank until they use the window's Reload, whose
    /// commit clears the mark, or hand the page back, after which the next call recovers it).
    func recoverCrashedTabs() async throws(EngineError) -> CrashRecovery {
        let none = CrashRecovery(tabs: [], elapsedMilliseconds: 0)
        guard !isRevealed, tabs.contains(where: { $0.crash != nil }) else { return none }
        return try await hostingSwitches.serialized { () async throws(EngineError) -> CrashRecovery in
            // Checked again in turn: the person's reveal may have run while this waited, and another call may have
            // recovered the tabs.
            if self.isRevealed { return none }
            let crashed = self.tabs.enumerated().filter { $0.element.crash != nil && !$0.element.isClosed }
            guard !crashed.isEmpty else { return none }
            let started = ContinuousClock.now
            let moving = crashed.map(\.element.id)
            self.hostingSwitches.startMoving(moving)
            defer { self.hostingSwitches.finishMoving(moving) }
            let call = self.clipboard.beginCall()
            defer { self.clipboard.endCall(call) }
            var results: [TabID: RecoveredTab] = [:]
            var loads: [(tab: WebKitTab, load: NavigationTracker.NextLoad, fromHistory: Bool, record: ReleasedTab)] = []
            for (index, tab) in crashed {
                guard let crash = tab.crash else { continue }
                tab.crash = nil
                let record = ReleasedTab(tab: tab.id, index: index, url: crash.url, title: nil, history: crash.history,
                                         historyHoldsSecret: false)
                if crash.hadUncommittedLoad, crash.url == nil {
                    // The tab's first load had not committed: there is no page to load again.
                    results[tab.id] = RecoveredTab(tab: tab.id, outcome: .blank, url: nil)
                } else if let history = crash.history {
                    let load = tab.watchRestoreLoad()
                    tab.isRestoringView = true
                    tab.webView.interactionState = history as NSData
                    // A history state read while a load had not committed carries that load, and setting it loads its
                    // address again (seen on macOS 27.3: a server that never answered was asked again). Going to the
                    // restored current entry instead loads the committed page and keeps back and forward.
                    if crash.hadUncommittedLoad, let item = tab.webView.backForwardList.currentItem { tab.webView.go(to: item) }
                    loads.append((tab, load, true, record))
                } else if let url = crash.url {
                    let load = tab.watchRestoreLoad()
                    tab.isRestoringView = true
                    tab.webView.load(URLRequest(url: url))
                    loads.append((tab, load, false, record))
                } else {
                    results[tab.id] = RecoveredTab(tab: tab.id, outcome: .blank, url: nil)
                }
            }
            let followers = loads.map { entry in
                Task { @MainActor in
                    await self.followRestore(entry.tab, load: entry.load, fromHistory: entry.fromHistory, record: entry.record)
                }
            }
            for follower in followers {
                let outcome = await follower.value
                results[outcome.tab] = RecoveredTab(tab: outcome.tab, outcome: outcome.outcome, url: outcome.url, problem: outcome.problem)
            }
            // A tab closed meanwhile is gone, not short of its page: it is left out.
            let recovery = CrashRecovery(tabs: crashed.filter { !$0.element.isClosed }.compactMap { results[$0.element.id] },
                                         elapsedMilliseconds: Self.milliseconds(since: started))
            PageCrashLog.logger.notice("""
                session \(self.id.rawValue, privacy: .public): reloaded \(recovery.tabs.count, privacy: .public) crashed tab(s) in \
                \(Int(recovery.elapsedMilliseconds), privacy: .public) ms
                """)
            return recovery
        }
    }
}
