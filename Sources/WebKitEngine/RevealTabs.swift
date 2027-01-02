import Foundation
import OffstageEngine
import WebKit

/// One tab of a revealed session, as the person's session window lists it (ofs-0rs): the page's address and title, the tab
/// whose page opened it (a popup), and its view, which the window finds on the lent stage to bring it to the front itself.
public struct RevealTabFacts: Sendable, Equatable {
    public let tab: TabID
    /// The address of the document on screen (`WebKitTab.committedURL`): never one a navigation has not committed yet.
    public let url: URL?
    public let title: String?
    public let openedBy: TabID?
    /// The tab's web view (`ObjectIdentifier`), on the stage while the session is revealed and the tab is live.
    public let view: ObjectIdentifier
}

extension WebKitEngine {
    /// The session's tabs in the engine's order, for the session window's Tabs list; empty for an unknown session. A pure
    /// read of what the engine keeps: nothing is asked of the pages.
    public func revealTabs(in session: SessionID) -> [RevealTabFacts] {
        guard let session = try? self.session(session) else { return [] }
        return session.tabs.map { tab in
            let summary = tab.summary
            return RevealTabFacts(tab: tab.id, url: tab.committedURL, title: summary.title, openedBy: tab.openedBy,
                                  view: ObjectIdentifier(tab.webView))
        }
    }
}
