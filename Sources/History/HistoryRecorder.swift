import Foundation
import OffstageEngine

/// One page visit in a session's history.
public struct HistoryEntry: Sendable, Equatable {
    public enum Kind: Sendable, Equatable {
        /// A navigation finished on this URL.
        case visit
        /// The engine reported a redirect from `from` to this entry's URL.
        case redirect(from: URL)
        /// A navigation failed with this message.
        case failure(String)
    }

    public let tab: TabID
    public let url: URL?
    /// The latest title seen for this tab when the entry was made or after.
    public var title: String?
    public let kind: Kind

    public init(tab: TabID, url: URL?, title: String?, kind: Kind) {
        self.tab = tab
        self.url = url
        self.title = title
        self.kind = kind
    }
}

/// Builds a session's history from the engine's events alone.
///
/// History sits above the engine seam: it reads `EngineEvent`s and never imports WebKit, so it
/// works unchanged with any `BrowserEngine`. Persistence, URL redaction and reports build on
/// these entries later (the history feature in docs/feature-priorities.md).
public actor HistoryRecorder {
    public private(set) var entries: [HistoryEntry] = []

    public init() {}

    /// Consumes the session's events until the stream ends (the session is unloaded).
    public func record(from engine: some BrowserEngine, session: SessionID) async throws(EngineError) {
        let events = try await engine.events(for: session)
        for await event in events {
            apply(event)
        }
    }

    /// Folds one event into the entries.
    public func apply(_ event: EngineEvent) {
        switch event {
        case .navigationFinished(let tab, let url):
            entries.append(HistoryEntry(tab: tab, url: url, title: nil, kind: .visit))
        case .navigationFailed(let tab, let url, let message):
            entries.append(HistoryEntry(tab: tab, url: url, title: nil, kind: .failure(message)))
        case .redirected(let tab, let from, let to):
            entries.append(HistoryEntry(tab: tab, url: to, title: nil, kind: .redirect(from: from)))
        case .titleChanged(let tab, let title):
            guard let index = entries.lastIndex(where: { $0.tab == tab }) else { return }
            entries[index].title = title
        case .navigationCommitted, .urlChanged, .tabClosed, .tabOpened:
            break
        case .dialogOpened, .dialogClosed, .permissionRefused:
            break  // page policies (ofs-vhe.17) reach the agent through the tool replies; history keeps visits

        }
    }
}
