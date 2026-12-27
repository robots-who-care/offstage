import Foundation
import OffstageEngine

/// A `BrowserEngine` with no browser: proves the protocol needs nothing from WebKit, and gives
/// the tool and history layers something to run against.
actor StubEngine: BrowserEngine {
    private var sessionTabs: [SessionID: [TabID]] = [:]
    private var urls: [TabID: URL] = [:]
    private var listeners: [SessionID: AsyncStream<EngineEvent>.Continuation] = [:]
    private var nextNumber = 0

    func createSession(_ options: SessionOptions) async throws(EngineError) -> SessionID {
        let session = SessionID("session-\(makeNumber())")
        sessionTabs[session] = []
        return session
    }

    func openTab(in session: SessionID) async throws(EngineError) -> TabID {
        guard sessionTabs[session] != nil else { throw .unknownSession(session) }
        let tab = TabID("tab-\(makeNumber())")
        sessionTabs[session]?.append(tab)
        return tab
    }

    func closeTab(_ tab: TabID) async throws(EngineError) {
        let session = try owner(of: tab)
        sessionTabs[session]?.removeAll { $0 == tab }
        listeners[session]?.yield(.tabClosed(tab))
    }

    func tabs(in session: SessionID) async throws(EngineError) -> [TabSummary] {
        guard let tabs = sessionTabs[session] else { throw .unknownSession(session) }
        return tabs.map { TabSummary(tab: $0, url: urls[$0], title: nil) }
    }

    func navigate(_ tab: TabID, to target: NavigationTarget, timeout: Duration) async throws(EngineError) -> NavigationOutcome {
        guard case .url(let url) = target else { throw .invalidRequest("the stub only loads URLs") }
        let session = try owner(of: tab)
        urls[tab] = url
        listeners[session]?.yield(.navigationCommitted(tab, url: url))
        listeners[session]?.yield(.navigationFinished(tab, url: url))
        listeners[session]?.yield(.titleChanged(tab, title: "Stub \(url.host() ?? "page")"))
        return NavigationOutcome(url: url, title: "Stub \(url.host() ?? "page")")
    }

    func read(_ tab: TabID, as mode: ReadMode, timeout: Duration) async throws(EngineError) -> PageContent {
        _ = try owner(of: tab)
        return PageContent(url: urls[tab], title: nil, body: "stub text")
    }

    func perform(_ action: PageAction, in tab: TabID, timeout: Duration) async throws(EngineError) -> ActionOutcome {
        _ = try owner(of: tab)
        throw .capabilityUnavailable("the stub has no input")
    }

    func evaluate(_ script: String, arguments: [String: ScriptValue], world: ScriptWorld, in tab: TabID,
                  timeout: Duration) async throws(EngineError) -> ScriptValue {
        _ = try owner(of: tab)
        return .object(["script": .string(script), "arguments": .number(Double(arguments.count))])
    }

    func exportState(of session: SessionID) async throws(EngineError) -> SessionState {
        guard let tabs = sessionTabs[session] else { throw .unknownSession(session) }
        return SessionState(cookies: [], tabURLs: tabs.compactMap { urls[$0] })
    }

    func importState(_ state: SessionState, into session: SessionID, timeout: Duration) async throws(EngineError) {
        for url in state.tabURLs {
            _ = try await navigate(try await openTab(in: session), to: .url(url), timeout: timeout)
        }
    }

    func unload(_ session: SessionID, depth: UnloadDepth) async throws(EngineError) {
        guard let tabs = sessionTabs[session] else { throw .unknownSession(session) }
        for tab in tabs { try await closeTab(tab) }
        listeners[session]?.finish()
        listeners[session] = nil
    }

    func flushPersistentState(timeout: Duration) async -> PersistentStateFlush {
        PersistentStateFlush(method: .nothingToWrite, stores: 0, elapsed: .zero)
    }

    func events(for session: SessionID) async throws(EngineError) -> AsyncStream<EngineEvent> {
        guard sessionTabs[session] != nil else { throw .unknownSession(session) }
        let (stream, continuation) = AsyncStream<EngineEvent>.makeStream()
        listeners[session] = continuation
        return stream
    }

    private func owner(of tab: TabID) throws(EngineError) -> SessionID {
        guard let session = sessionTabs.first(where: { $0.value.contains(tab) })?.key else { throw .unknownTab(tab) }
        return session
    }

    private func makeNumber() -> Int {
        nextNumber += 1
        return nextNumber
    }
}
