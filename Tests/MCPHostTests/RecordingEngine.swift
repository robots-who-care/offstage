import Foundation
import OffstageEngine

/// A `BrowserEngine` with no browser that counts what the registry asks of it and lets a test
/// inject page events. (`StubEngine` lives in the EngineSeamTests target, which this target
/// cannot import; this one also reports creations and options, which the registry tests assert.)
actor RecordingEngine: BrowserEngine, SessionDiagnosing, SessionHostingControl, SessionInputRouteControl, SessionStoreReleasing, SessionCrashRecovering {
    // MARK: Crash recovery (ofs-3jg.13)

    /// Tabs whose page process ended on its own and that the next recovery reloads, with the outcome it reports for each.
    private var crashedTabs: [TabID: RestoredTab.Outcome] = [:]
    private(set) var recoveryAsks = 0
    /// Set to stop the next recovery that reloads a tab, after it took the tabs' marks (as the real engine clears them before
    /// its loads), until `resumeRecovery`: for tests that race a call with it.
    private var pausesRecovery = false
    private var pausedRecovery: CheckedContinuation<Void, Never>?
    private var recoveryPauseWatchers: [CheckedContinuation<Void, Never>] = []

    func crash(_ tab: TabID, recoversAs outcome: RestoredTab.Outcome = .history) { crashedTabs[tab] = outcome }

    func pauseRecoveries() { pausesRecovery = true }

    /// Returns once a recovery is stopped at the pause `pauseRecoveries` set.
    func recoveryPaused() async {
        if pausedRecovery != nil { return }
        await withCheckedContinuation { recoveryPauseWatchers.append($0) }
    }

    /// Lets the stopped recovery go on; later recoveries do not stop.
    func resumeRecovery() {
        pausesRecovery = false
        pausedRecovery?.resume()
        pausedRecovery = nil
    }

    func recoverCrashedTabs(in session: SessionID) async throws(EngineError) -> CrashRecovery {
        recoveryAsks += 1
        let own = Set(try await self.tabs(in: session).map(\.tab))
        let tabs = crashedTabs.filter { own.contains($0.key) }.sorted { $0.key.rawValue < $1.key.rawValue }
        for (tab, _) in tabs { crashedTabs[tab] = nil }
        if pausesRecovery, !tabs.isEmpty {
            await withCheckedContinuation { continuation in
                pausedRecovery = continuation
                for watcher in recoveryPauseWatchers { watcher.resume() }
                recoveryPauseWatchers = []
            }
        }
        return CrashRecovery(tabs: tabs.map { RecoveredTab(tab: $0.key, outcome: $0.value, url: nil,
                                                           problem: $0.value == .failed ? "its page did not load (a network or load error)" : nil) },
                             elapsedMilliseconds: 3)
    }

    // MARK: Idle tier 2 (ofs-3jg.8, ofs-3jg.11)

    /// The sessions idle tier 2 released, in order, and the tabs each restore reopened.
    private(set) var releases: [SessionID] = []
    private(set) var restores: [[TabID]] = []
    /// The tabs restores were told a secret may be in the history of (`ReleasedTab.historyHoldsSecret`).
    private(set) var restoredWithSecret: Set<TabID> = []
    /// Tabs a release leaves loaded, with the reason; tabs a secret went into; tabs whose restore load fails.
    private var keptAtRelease: [TabID: String] = [:]
    private var secretTabs: Set<TabID> = []
    private var failingRestores: Set<TabID> = []
    /// Held before a restore reopens anything.
    private var restoreDelay: Duration = .zero

    /// Where a release stops until the test lets it go on (`pauseReleases`), for tests that race a call with it: before it
    /// asks `stillIdle`, or after, before the views go (a call that comes then finds it running, as when the real engine has
    /// released the views and ends their processes).
    enum ReleasePause: Sendable { case beforeIdleCheck, afterIdleCheck }
    private var releasePause: ReleasePause?
    private var pausedRelease: CheckedContinuation<Void, Never>?
    private var pauseWatchers: [CheckedContinuation<Void, Never>] = []

    func keepAtRelease(_ tab: TabID, because reason: String) { keptAtRelease[tab] = reason }
    func stopKeeping(_ tab: TabID) { keptAtRelease[tab] = nil }
    /// A secret went into the tab. As in the real engine the mark belongs to the open tab: a restore opens a new one, whose
    /// count starts at zero, and this engine (unlike WebKit's) does not take the restore's mark back, so a registry test sees
    /// what the ledger alone keeps.
    func markSecret(_ tab: TabID) { secretTabs.insert(tab) }
    func failRestore(of tab: TabID) { failingRestores.insert(tab) }
    func setRestoreDelay(_ delay: Duration) { restoreDelay = delay }

    /// The next release stops at `point` until `resumeRelease`.
    func pauseReleases(at point: ReleasePause) { releasePause = point }

    /// Returns once a release is stopped at the point `pauseReleases` set.
    func releasePaused() async {
        if pausedRelease != nil { return }
        await withCheckedContinuation { pauseWatchers.append($0) }
    }

    /// Lets the stopped release go on; later releases do not stop.
    func resumeRelease() {
        releasePause = nil
        pausedRelease?.resume()
        pausedRelease = nil
    }

    private func pause(at point: ReleasePause) async {
        guard releasePause == point else { return }
        await withCheckedContinuation { continuation in
            pausedRelease = continuation
            for watcher in pauseWatchers { watcher.resume() }
            pauseWatchers = []
        }
    }

    func releaseViewsWhenIdle(_ session: SessionID, stillIdle: @escaping @Sendable () -> Bool) async throws(EngineError) -> IdleRelease? {
        guard tabsBySession[session] != nil else { throw .unknownSession(session) }
        await pause(at: .beforeIdleCheck)
        guard stillIdle() else { return nil }
        await pause(at: .afterIdleCheck)
        guard let tabs = tabsBySession[session] else { return nil }
        releases.append(session)
        var released: [ReleasedTab] = []
        var kept: [KeptTab] = []
        for (index, tab) in tabs.enumerated() {
            if let reason = keptAtRelease[tab] {
                kept.append(KeptTab(tab: tab, reason: reason))
                continue
            }
            released.append(ReleasedTab(tab: tab, index: index, url: URL(string: "https://example.test/\(tab.rawValue)"),
                                        title: "Title \(tab.rawValue)", history: Data("history-\(tab.rawValue)".utf8),
                                        historyHoldsSecret: secretTabs.contains(tab)))
        }
        tabsBySession[session] = tabs.filter { keptAtRelease[$0] != nil }
        return IdleRelease(released: released, kept: kept, releasedProcesses: released.map { _ in 0 }, elapsedMilliseconds: 1)
    }

    /// The sessions whose store idle tier 3 released (ofs-3jg.10), in order; the engine forgets each.
    private(set) var storeReleases: [SessionID] = []
    /// Set to make the next store releases report another session on the same store.
    private var sharedStore = false
    /// Set to make the last idle check of a store release answer false, as a call beginning during the cookie flush would.
    private var callDuringStoreFlush = false

    func shareStore(_ shared: Bool) { sharedStore = shared }
    func beginCallDuringStoreFlush() { callDuringStoreFlush = true }

    func releaseStoreWhenIdle(_ session: SessionID, stillIdle: @escaping @Sendable () -> Bool) async throws(EngineError) -> StoreRelease? {
        guard let open = tabsBySession[session] else { throw .unknownSession(session) }
        var released: [ReleasedTab] = []
        var kept: [KeptTab] = []
        if !open.isEmpty {
            guard let pass = try await releaseViewsWhenIdle(session, stillIdle: stillIdle) else { return nil }
            released = pass.released
            kept = pass.kept
        } else if !stillIdle() {
            return nil
        }
        if !kept.isEmpty {
            return StoreRelease(released: released, kept: kept, storeReleased: false, elapsedMilliseconds: 3,
                                problem: "a tab had to stay loaded, so the session's store stays with them")
        }
        if callDuringStoreFlush || !stillIdle() {
            callDuringStoreFlush = false
            return StoreRelease(released: released, kept: [], storeReleased: false, elapsedMilliseconds: 3,
                                problem: "the session stopped being idle before its store was released")
        }
        storeReleases.append(session)
        tabsBySession[session] = nil
        continuations.removeValue(forKey: session)?.finish()
        return StoreRelease(released: released, kept: [], storeReleased: true, storeShared: sharedStore,
                            networkProcess: sharedStore ? .keptForOtherSessions : .ended, elapsedMilliseconds: 3)
    }

    func restoreReleasedTabs(_ tabs: [ReleasedTab], in session: SessionID) async throws(EngineError) -> TabRestore {
        guard tabsBySession[session] != nil else { throw .unknownSession(session) }
        try? await Task.sleep(for: restoreDelay)
        restores.append(tabs.map(\.tab))
        var restored: [RestoredTab] = []
        for tab in tabs.sorted(by: { $0.index < $1.index }) {
            var open = tabsBySession[session] ?? []
            open.insert(tab.tab, at: min(tab.index, open.count))
            tabsBySession[session] = open
            secretTabs.remove(tab.tab)
            if tab.historyHoldsSecret { restoredWithSecret.insert(tab.tab) }
            restored.append(failingRestores.contains(tab.tab)
                ? RestoredTab(tab: tab.tab, outcome: .failed, url: nil, problem: "its page did not load (a network or load error)")
                : RestoredTab(tab: tab.tab, outcome: tab.history == nil ? .address : .history, url: tab.url))
        }
        return TabRestore(tabs: restored, elapsedMilliseconds: 2)
    }

    private var hostingModes: [SessionID: HostingMode] = [:]
    /// The input route pins the registry set, by session (ofs-5uz.3).
    private(set) var inputPins: [SessionID: InputRoutePin] = [:]

    func pinInputRoute(_ route: ActionRoute?, treatingAsMissing missing: [String], faults: [InputFault],
                       for session: SessionID) async throws(EngineError) -> InputRoutePin {
        guard tabsBySession[session] != nil else { throw .unknownSession(session) }
        let pin = InputRoutePin(route: route, missing: missing, faults: faults)
        inputPins[session] = pin.isDefault ? nil : pin
        return pin
    }

    func inputRoutePin(of session: SessionID) async throws(EngineError) -> InputRoutePin {
        inputPins[session] ?? InputRoutePin(route: nil, missing: [])
    }

    func setHostingMode(_ mode: HostingMode, for session: SessionID) async throws(EngineError) { hostingModes[session] = mode }

    func hostingMode(of session: SessionID) async throws(EngineError) -> HostingMode { hostingModes[session] ?? .hidden }

    /// Per-tab hosting switches the registry asked for, in order: "mode:tab" (ofs-3jg.3).
    private(set) var tabSwitches: [String] = []
    private var liveTabs: Set<TabID> = []

    func switchHosting(_ mode: HostingMode, ofTab tab: TabID) async throws(EngineError) -> [HostingSwitchReport] {
        guard let session = tabsBySession.first(where: { $0.value.contains(tab) })?.key else { throw .unknownTab(tab) }
        tabSwitches.append("\(mode.rawValue):\(tab.rawValue)")
        let from: HostingMode = liveTabs.contains(tab) ? .live : .hidden
        if mode == .live { liveTabs.insert(tab) } else { liveTabs.remove(tab) }
        hostingModes[session] = liveTabs.isEmpty ? .hidden : .live
        return [HostingSwitchReport(tab: tab, from: from, to: mode, method: from == mode ? .unchanged : .inPlace, willSuspend: mode == .hidden,
                                    elapsedMilliseconds: 0)]
    }

    func switchHosting(_ mode: HostingMode, ofSession session: SessionID, liveTab: TabID?) async throws(EngineError) -> [HostingSwitchReport] {
        let tabs = tabsBySession[session] ?? []
        sessionSwitches.append("\(mode.rawValue):\(liveTab?.rawValue ?? "-")")
        if let sessionSwitchRefusal { throw sessionSwitchRefusal }
        hostingModes[session] = mode
        switch mode {
        case .hidden:
            let moved = tabs.filter { liveTabs.contains($0) }
            liveTabs.subtract(tabs)
            return moved.map { HostingSwitchReport(tab: $0, from: .live, to: .hidden, method: .replaced, willSuspend: true, elapsedMilliseconds: 0) }
        case .live:
            guard let target = liveTab ?? tabs.last else { return [] }
            liveTabs.subtract(tabs)
            liveTabs.insert(target)
            return [HostingSwitchReport(tab: target, from: .hidden, to: .live, method: .inPlace, willSuspend: false, elapsedMilliseconds: 0)]
        }
    }

    /// Session-level switches the registry asked for, in order: "mode:liveTab" ("-" for none).
    private(set) var sessionSwitches: [String] = []
    /// What the session-level switch throws instead of switching, as the real one refuses (a revealed session, a live page's
    /// running call); nil switches.
    private var sessionSwitchRefusal: EngineError?

    func refuseSessionSwitches(with refusal: EngineError?) { sessionSwitchRefusal = refusal }

    func hostingMode(ofTab tab: TabID) async throws(EngineError) -> HostingMode { liveTabs.contains(tab) ? .live : .hidden }

    private(set) var createdOptions: [SessionOptions] = []
    private(set) var unloaded: [SessionID] = []
    private var tabsBySession: [SessionID: [TabID]] = [:]
    private var continuations: [SessionID: AsyncStream<EngineEvent>.Continuation] = [:]
    private var counter = 0
    /// Held open by tests that need two callers to race inside `createSession`.
    var creationDelay: Duration = .zero

    /// What `diagnostics(of:)` answers; nil makes it throw, as an engine with a problem would.
    var canned: EngineSessionDiagnostics?

    func setDiagnostics(_ diagnostics: EngineSessionDiagnostics?) { canned = diagnostics }

    func setCreationDelay(_ delay: Duration) { creationDelay = delay }

    func createSession(_ options: SessionOptions) async throws(EngineError) -> SessionID {
        createdOptions.append(options)
        try? await Task.sleep(for: creationDelay)
        counter += 1
        let session = SessionID("engine-session-\(counter)")
        tabsBySession[session] = []
        return session
    }

    func openTab(in session: SessionID) async throws(EngineError) -> TabID {
        guard tabsBySession[session] != nil else { throw .unknownSession(session) }
        counter += 1
        let tab = TabID("engine-tab-\(counter)")
        tabsBySession[session]?.append(tab)
        return tab
    }

    func closeTab(_ tab: TabID) async throws(EngineError) {
        for session in tabsBySession.keys { tabsBySession[session]?.removeAll { $0 == tab } }
    }

    func tabs(in session: SessionID) async throws(EngineError) -> [TabSummary] {
        (tabsBySession[session] ?? []).map { TabSummary(tab: $0, url: nil, title: nil) }
    }

    func navigate(_ tab: TabID, to target: NavigationTarget, timeout: Duration) async throws(EngineError) -> NavigationOutcome {
        throw .invalidRequest("not used")
    }

    func read(_ tab: TabID, as mode: ReadMode, timeout: Duration) async throws(EngineError) -> PageContent {
        throw .invalidRequest("not used")
    }

    func perform(_ action: PageAction, in tab: TabID, timeout: Duration) async throws(EngineError) -> ActionOutcome {
        throw .invalidRequest("not used")
    }

    func evaluate(_ script: String, arguments: [String: ScriptValue], world: ScriptWorld, in tab: TabID,
                  timeout: Duration) async throws(EngineError) -> ScriptValue {
        throw .invalidRequest("not used")
    }

    func exportState(of session: SessionID) async throws(EngineError) -> SessionState {
        SessionState(cookies: [], tabURLs: [])
    }

    func importState(_ state: SessionState, into session: SessionID, timeout: Duration) async throws(EngineError) {}

    func unload(_ session: SessionID, depth: UnloadDepth) async throws(EngineError) {
        unloaded.append(session)
        continuations.removeValue(forKey: session)?.finish()
    }

    func flushPersistentState(timeout: Duration) async -> PersistentStateFlush {
        PersistentStateFlush(method: .nothingToWrite, stores: 0, elapsed: .zero)
    }

    func events(for session: SessionID) async throws(EngineError) -> AsyncStream<EngineEvent> {
        let (stream, continuation) = AsyncStream<EngineEvent>.makeStream()
        continuations[session] = continuation
        return stream
    }

    func diagnostics(of session: SessionID) async throws(EngineError) -> EngineSessionDiagnostics {
        guard let canned else { throw .invalidRequest("no diagnostics") }
        return canned
    }

    /// Delivers a page event as the engine would.
    func emit(_ event: EngineEvent, in session: SessionID) {
        continuations[session]?.yield(event)
    }

    /// A tab the page opened by itself (a popup). `announce: false` withholds the event, as when
    /// it has not reached the registry yet.
    func openPopup(in session: SessionID, openedBy opener: TabID, announce: Bool = true) -> TabID {
        counter += 1
        let tab = TabID("engine-popup-\(counter)")
        tabsBySession[session]?.append(tab)
        if announce { emit(.tabOpened(tab, openedBy: opener), in: session) }
        return tab
    }
}
