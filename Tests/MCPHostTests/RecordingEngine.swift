import Foundation
import OffstageEngine

/// A `BrowserEngine` with no browser that counts what the registry asks of it and lets a test
/// inject page events. (`StubEngine` lives in the EngineSeamTests target, which this target
/// cannot import; this one also reports creations and options, which the registry tests assert.)
actor RecordingEngine: BrowserEngine, SessionDiagnosing, SessionHostingControl, SessionInputRouteControl {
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
