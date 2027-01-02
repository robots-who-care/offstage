import Foundation
import OffstageEngine
import os
import SPIGuard
import WebKit

// Idle tier 2 and its restore (ofs-3jg.8, ofs-3jg.11; docs/architecture.md, "Idle tier 2 and restore").
//
// - Tier 2 releases every view of the session that can be released safely: the tab closes as a closed tab does (its
//   delegates detached, its waits ended), so the view goes and WebKit ends the page's web content process once its last page
//   is gone. Nothing ends the network process and the session keeps its data store object, so the store's logins and its
//   session-only cookies survive (a released store object, or an ended network process, would drop the session-only ones).
// - The same safety rules as the hosting switch's replacement decide what may be released, since a restore loads each page
//   again from its history state just as a replacement does: a dialog or file chooser held, a fill lock, a call or
//   navigation running, a popup or a page with popups, unsubmitted form input, a history that holds a form POST, and, here,
//   a download running. A tab that fails one is left loaded, with the reason.
// - The checks that read the page await it; the check that needs no await runs again for every tab right before the release,
//   with nothing awaited in between, together with the caller's idle check (a call may have begun meanwhile).
// - A released tab is not reported closed to the session's listeners: for the agent it is still there, and the restore
//   opens it again with the same id, at its place, hidden, from its history state.

extension WebKitSession {
    /// What the session's release did, with the released views (closed, their delegates detached), for the engine to end
    /// their web content processes.
    struct ViewRelease {
        var release: IdleRelease
        var views: [WKWebView]
    }

    /// Idle tier 2 (`SessionIdleUnloading.releaseViewsWhenIdle`): releases the views that can go, in one pass, and returns what
    /// each restore needs, or nil when `stillIdle` said no before anything was released.
    func releaseViewsWhenIdle(stillIdle: @escaping @Sendable () -> Bool) async throws(EngineError) -> ViewRelease? {
        try await hostingSwitches.serialized { () async throws(EngineError) -> ViewRelease? in
            guard stillIdle() else { return nil }
            if isRevealed { throw .invalidRequest(Self.revealedRefusal) }
            let started = ContinuousClock.now
            let candidates = tabs
            // Page calls on these tabs wait until the release is done, then find the tab released (the registry restores it
            // first) or still loaded.
            hostingSwitches.startMoving(candidates.map(\.id))
            defer {
                hostingSwitches.finishMoving(candidates.map(\.id))
                noteHostingState()
            }
            var refusals: [TabID: String] = [:]
            var baselines: [TabID: ReplacementBaseline] = [:]
            for tab in candidates {
                baselines[tab.id] = ReplacementBaseline(tab)
                if let refusal = await releaseRefusal(for: tab) { refusals[tab.id] = refusal }
            }
            // From here to the last release nothing is awaited: what the checks see is what the release acts on.
            guard stillIdle() else { return nil }
            var released: [ReleasedTab] = []
            var kept: [KeptTab] = []
            var processes: [Int] = []
            var views: [WKWebView] = []
            for (index, tab) in candidates.enumerated() {
                if tab.isClosed || self.tab(tab.id) !== tab { continue }
                if let refusal = refusals[tab.id] ?? lastReleaseRefusal(for: tab, checkedAgainst: baselines[tab.id]) {
                    kept.append(KeptTab(tab: tab.id, reason: refusal))
                    continue
                }
                let hasPage = tab.webView.backForwardList.currentItem != nil
                let history = hasPage ? Self.historyData(of: tab.webView) : nil
                if hasPage, history == nil {
                    kept.append(KeptTab(tab: tab.id, reason: "WebKit gave no history state Offstage could keep for the tab"))
                    continue
                }
                released.append(ReleasedTab(tab: tab.id, index: index, url: tab.committedURL ?? tab.webView.url,
                                            title: tab.webView.title.map(LoneSurrogates.repaired), history: history,
                                            historyHoldsSecret: tab.historyMayHoldSecret))
                processes.append(Int(tab.webContentProcessIdentifier ?? 0))
                views.append(tab.webView)
                releaseTab(tab.id)
            }
            if !released.isEmpty { holdsReleasedTabs = true }
            return ViewRelease(release: IdleRelease(released: released, kept: kept, releasedProcesses: processes,
                                                    elapsedMilliseconds: Self.milliseconds(since: started)),
                               views: views)
        }
    }

    /// Why `tab` must stay loaded at tier 2, in Offstage's words, or nil when it may be released: a download running, or
    /// anything that refuses a replacement (`replacementRefusal`), since a restore loads the page again as a replacement does.
    private func releaseRefusal(for tab: WebKitTab) async -> String? {
        if let running = downloadRefusal(for: tab) { return running }
        return await replacementRefusal(for: tab)
    }

    /// The last check before a release, with nothing awaited between it and the release (`lastRefusal`, and downloads).
    private func lastReleaseRefusal(for tab: WebKitTab, checkedAgainst baseline: ReplacementBaseline?) -> String? {
        if let running = downloadRefusal(for: tab) { return running }
        guard let baseline else { return "the tab opened during the release" }
        guard let late = lastRefusal(for: tab, checkedAgainst: baseline) else { return nil }
        return late.replacingOccurrences(of: "the view would have been replaced", with: "the view would have been released")
    }

    private func downloadRefusal(for tab: WebKitTab) -> String? {
        let open = tab.downloads.openDownloads.count
        return open == 0 ? nil : "\(open == 1 ? "a download is" : "\(open) downloads are") running in the tab"
    }

    /// The view's history state as data Offstage can keep: WebKit's `interactionState` is an opaque `NSData`; anything else
    /// is archived, and nil when neither works.
    static func historyData(of view: WKWebView) -> Data? {
        guard let state = view.interactionState else { return nil }
        if let data = state as? Data { return data }
        return try? NSKeyedArchiver.archivedData(withRootObject: state, requiringSecureCoding: true)
    }

    // MARK: Restore (ofs-3jg.11)

    /// How long a restored tab's load may take to begin, then to finish: as the hosting switch's restore.
    static let idleRestoreLoadWait = WebKitTab.LoadWait(startWindow: .seconds(5), timeout: .seconds(30))

    /// Opens the released tabs again (`SessionIdleUnloading.restoreReleasedTabs`): each hidden, with its id and at its place,
    /// its history state set (the current page loads again), then every load followed at once, so the tabs load side by
    /// side. A history state WebKit does not take (no load begins) falls back to the recorded address.
    func restoreReleasedTabs(_ released: [ReleasedTab]) async throws(EngineError) -> TabRestore {
        try await hostingSwitches.serialized { () async throws(EngineError) -> TabRestore in
            let started = ContinuousClock.now
            // The loads are the session's call into its pages, for the clipboard's check of who may write.
            let call = clipboard.beginCall()
            defer { clipboard.endCall(call) }
            var results: [TabID: RestoredTab] = [:]
            var loads: [(tab: WebKitTab, load: NavigationTracker.NextLoad, fromHistory: Bool, record: ReleasedTab)] = []
            for record in released.sorted(by: { $0.index < $1.index }) {
                if let open = tab(record.tab) {
                    results[record.tab] = RestoredTab(tab: record.tab, outcome: .history, url: open.webView.url,
                                                      problem: "the tab was open already")
                    continue
                }
                let tab: WebKitTab
                do throws(EngineError) {
                    tab = try openTab(hosting: .hidden, id: record.tab, at: record.index)
                } catch {
                    results[record.tab] = RestoredTab(tab: record.tab, outcome: .failed, url: nil,
                                                      problem: "its tab could not be opened again (\(Self.kind(of: error)))",
                                                      isOpen: false)
                    continue
                }
                // The history state comes back with whatever a secret left in it, so the mark comes back too: the next
                // release keeps this tab's history off disk as the first did.
                tab.restoredFromSecretHistory = record.historyHoldsSecret
                if let history = record.history {
                    let load = tab.watchRestoreLoad()
                    // The restore's commit is Offstage's own: going live on demand ignores it (ofs-57v.15).
                    tab.isRestoringView = true
                    tab.webView.interactionState = history as NSData
                    loads.append((tab, load, true, record))
                } else if let url = record.url {
                    let load = tab.watchRestoreLoad()
                    tab.isRestoringView = true
                    tab.webView.load(URLRequest(url: url))
                    loads.append((tab, load, false, record))
                } else {
                    results[record.tab] = RestoredTab(tab: record.tab, outcome: .blank, url: nil)
                }
            }
            // Every load is under way; follow them together.
            let followers = loads.map { entry in
                Task { @MainActor in
                    await self.followRestore(entry.tab, load: entry.load, fromHistory: entry.fromHistory, record: entry.record)
                }
            }
            for follower in followers {
                let outcome = await follower.value
                results[outcome.tab] = outcome
            }
            holdsReleasedTabs = false
            noteHostingState()
            return TabRestore(tabs: released.compactMap { results[$0.tab] }, elapsedMilliseconds: Self.milliseconds(since: started))
        }
    }

    /// Follows one restored tab's load. A history state that starts no load is not WebKit's to restore: the tab loads its
    /// recorded address instead, with no back or forward.
    func followRestore(_ tab: WebKitTab, load: NavigationTracker.NextLoad, fromHistory: Bool,
                               record: ReleasedTab) async -> RestoredTab {
        var fromHistory = fromHistory
        var problem: String?
        var next = await raceAgainstDialogs(on: tab) { await tab.followLoad(load, wait: Self.idleRestoreLoadWait) }
        if fromHistory, case .noLoad = next, !tab.isClosed, let url = record.url {
            fromHistory = false
            problem = "WebKit did not take its history state, so it opened at its address, with no back or forward"
            let retry = tab.watchRestoreLoad()
            tab.webView.load(URLRequest(url: url))
            next = await raceAgainstDialogs(on: tab) { await tab.followLoad(retry, wait: Self.idleRestoreLoadWait) }
        }
        tab.isRestoringView = false
        let outcome: RestoredTab.Outcome = fromHistory ? .history : .address
        switch next {
        case .loaded(let navigation):
            return RestoredTab(tab: tab.id, outcome: outcome, url: tab.webView.url, problem: problem,
                               isStillLoading: navigation.isStillLoading)
        case .noLoad:
            return RestoredTab(tab: tab.id, outcome: .failed, url: tab.webView.url, problem: problem ?? "its page started no load")
        case .loadFailed(let error):
            return RestoredTab(tab: tab.id, outcome: .failed, url: tab.webView.url,
                               problem: [problem, "its page did not load (\(Self.kind(of: error)))"].compactMap(\.self)
                                   .joined(separator: "; "))
        case .heldDialog(let dialog):
            // The page is there; it paused on a dialog as it loaded, which the agent answers as any other.
            return RestoredTab(tab: tab.id, outcome: outcome, url: tab.webView.url,
                               problem: [problem, "its page holds a \(dialog.kind.rawValue) it raised as it loaded"]
                                   .compactMap(\.self).joined(separator: "; "))
        }
    }
}

extension WebKitSession {
    /// What went wrong, in Offstage's words and with no page text (an error's own description can carry an address): a
    /// restore's problem goes into Offstage's note in a reply, outside any untrusted block.
    static func kind(of error: EngineError) -> String {
        switch error {
        case .timedOut: "it took too long"
        case .httpStatus(let code, _, _): "the server answered HTTP \(code)"
        // The page's process ended during the load (`NavigationTracker.endForProcessEnd`, ofs-3jg.13).
        case .navigationFailed(let message) where message == PageCrashLog.inFlightMessage:
            "its process ended as it loaded (a crash, or the system reclaiming its memory)"
        case .navigationFailed: "a network or load error"
        case .downloadBlocked: "the address served a download"
        case .capabilityUnavailable: "a capability the browser needs is missing"
        case .unknownSession, .unknownTab: "the browser session is gone"
        default: "an engine error"
        }
    }
}

extension WebKitEngine: SessionIdleUnloading {
    /// Idle tier 2 (ofs-3jg.8). The released views' web content processes are ended at once, as a hard unload ends them
    /// (`endWebContentProcesses`: web content only, never the network process, and never a process a page outside the
    /// released ones shares); without the SPI, WebKit ends each once its last page is gone. Measured on macOS 27.3 in
    /// `IdleTierTwoTests` (each prints its time): the plain release alone let the process go 15 ms after the release began,
    /// with the ending 7 ms; the ending stays for a process WebKit would keep (a worker in it). After the release, a
    /// persistent store's cookies are written at once, as an unload writes them: the released pages changed them last, and
    /// nothing changes them until the restore.
    public func releaseViewsWhenIdle(_ session: SessionID,
                                     stillIdle: @escaping @Sendable () -> Bool) async throws(EngineError) -> IdleRelease? {
        let target = try self.session(session)
        guard let released = try await target.releaseViewsWhenIdle(stillIdle: stillIdle) else { return nil }
        let release = released.release
        if !release.released.isEmpty {
            var ending = "the pages were released and WebKit ends their processes"
            if endsProcessesAtIdleRelease {
                let report = endWebContentProcesses(of: released.views)
                lastIdleReleaseEnding = report
                ending = report.summary
            }
            if target.tabs.isEmpty { target.cookieChanges?.cancelPending() }
            _ = await flushCookies(of: target, timeout: CookieWriteWindow.unloadFlushTimeout)
            IdleReleaseLog.logger.notice("""
                idle release of session \(session.rawValue, privacy: .public): \(release.released.count, privacy: .public) \
                tab(s) released, \(release.kept.count, privacy: .public) kept, in \(Int(release.elapsedMilliseconds), privacy: .public) ms; \
                \(ending, privacy: .public)
                """)
        }
        return release
    }

    public func restoreReleasedTabs(_ tabs: [ReleasedTab], in session: SessionID) async throws(EngineError) -> TabRestore {
        try await self.session(session).restoreReleasedTabs(tabs)
    }
}

enum IdleReleaseLog {
    static let logger = Logger(subsystem: Bundle.main.bundleIdentifier ?? "WebKitEngine", category: "idle")
}
