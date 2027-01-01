import Foundation

// The requests tool's engine types (ofs-xqd.3; docs/architecture.md, "The requests tool").

/// What a request fetched, as WebKit classified it. `api` is not a type: it is the tool's filter for `fetch` and `xhr`.
public enum RequestType: String, Sendable, Equatable, CaseIterable {
    case document, script, stylesheet, image, font, media, fetch, xhr
    /// An `EventSource` stream: it stays open as long as the page wants.
    case eventSource = "eventsource"
    case beacon, ping, manifest
    case cspReport = "csp-report"
    case object, xslt, other
}

/// Where a request stands.
public enum RequestState: String, Sendable, Equatable {
    case open
    case finished
    case failed
    case canceled
    /// The main frame committed a new document while it was open, and no end came since.
    case pageLeft = "page-left"
    /// The committed document's own load had no end reported when the main frame stopped loading.
    case loadStopped = "load-stopped"
    /// The page's web content process ended while it was open.
    case processEnded = "process-ended"
}

/// The server redirects one request followed (`network.resource-load-redirects`; none are known without it).
public struct RequestRedirects: Sendable, Equatable {
    public var count: Int
    /// The last redirect's status and where it led. Chosen by the server: untrusted.
    public var lastStatus: Int?
    public var location: URL?

    public init(count: Int, lastStatus: Int? = nil, location: URL? = nil) {
        self.count = count
        self.lastStatus = lastStatus
        self.location = location
    }
}

/// One request a tab's pages made, as the engine recorded it: its headers as sent (no cookie), no bodies. Its address is
/// the full one, query included, so a reply must pass it through redaction (the response contract does) and never log it;
/// a secret header's value is never shown (`RequestHeader`).
public struct LoggedRequest: Sendable, Equatable {
    /// Counts up from 1 in the tab, over every request it recorded, so a gap shows what the bounds dropped.
    public var id: Int
    public var method: String
    /// The address the request was sent to, before any redirect. Untrusted.
    public var url: URL
    public var type: RequestType
    /// The final HTTP status, once known.
    public var status: Int?
    public var state: RequestState
    /// How long before the log was read the request started.
    public var startedAgo: Duration
    /// How long it took; nil while it is open.
    public var duration: Duration?
    public var fromCache: Bool
    /// The document that sent it, numbered from 1 in the tab in the order the engine first saw each (a frame's document
    /// has its own number), and whether that document was the main frame's. Nil when the engine cannot tell.
    public var document: Int?
    public var isMainFrame: Bool?
    public var redirects: RequestRedirects?
    /// The `Accept` header it was sent with, which a GET re-fetch sends again when `headers` is nil.
    public var accept: String?
    /// The headers it was sent with, in memory only (ofs-5uz.35; `RequestHeaders`): no `Cookie`, a secret one's value never
    /// shown. Nil when none are held: WebKit reported none (a disk-cache hit), or the tab dropped them (`headersDropped`).
    public var headers: [RequestHeader]?
    /// More headers came than `RequestHeaders`' limits keep; the rest are not held.
    public var headersCut: Bool
    /// The tab dropped its headers: its main frame went to another site, or the tab closed.
    public var headersDropped: Bool
    /// Offstage's own fetch sent it from the page (the fetch tool, or this tool's re-fetch), not the page's script.
    public var sentByOffstage: Bool
    /// It was sent while a secret filled on the tab's page, or a page that can reach it, was not yet submitted.
    public var sentWhileFillLocked: Bool

    public init(id: Int, method: String, url: URL, type: RequestType, status: Int? = nil, state: RequestState = .finished,
                startedAgo: Duration = .zero, duration: Duration? = nil, fromCache: Bool = false, document: Int? = nil,
                isMainFrame: Bool? = nil, redirects: RequestRedirects? = nil, accept: String? = nil, headers: [RequestHeader]? = nil,
                headersCut: Bool = false, headersDropped: Bool = false, sentByOffstage: Bool = false, sentWhileFillLocked: Bool = false) {
        self.id = id
        self.method = method
        self.url = url
        self.type = type
        self.status = status
        self.state = state
        self.startedAgo = startedAgo
        self.duration = duration
        self.fromCache = fromCache
        self.document = document
        self.isMainFrame = isMainFrame
        self.redirects = redirects
        self.accept = accept
        self.headers = headers
        self.headersCut = headersCut
        self.headersDropped = headersDropped
        self.sentByOffstage = sentByOffstage
        self.sentWhileFillLocked = sentWhileFillLocked
    }
}

/// Every request a tab still holds (`BrowserEngine.requestLog`), and its mark.
public struct RequestLog: Sendable, Equatable {
    /// Oldest first, by id: the open ones and the newest `maximumFinished` finished ones.
    public var requests: [LoggedRequest]
    /// The id the tab's mark sits after: requests with a higher id are "since the mark". Nil when no mark is set.
    public var mark: Int?
    /// The highest id given out so far (0 before the first request). With `requests`, it tells how many were dropped.
    public var latestID: Int
    /// The document the main frame shows now, when the engine can tell.
    public var currentDocument: Int?
    /// The tab's page when the log was read.
    public var url: String?
    public var title: String?

    /// The most open requests a tab keeps a record of, and the most finished ones it keeps.
    public static let maximumOpen = 2048
    public static let maximumFinished = 256

    public init(requests: [LoggedRequest], mark: Int? = nil, latestID: Int? = nil, currentDocument: Int? = nil, url: String? = nil,
                title: String? = nil) {
        self.requests = requests
        self.mark = mark
        self.latestID = latestID ?? requests.map(\.id).max() ?? 0
        self.currentDocument = currentDocument
        self.url = url
        self.title = title
    }

    /// The requests after `mark` (every one held when there is none).
    public var sinceMark: [LoggedRequest] { requests.filter { $0.id > (mark ?? 0) } }

    /// Requests after `id` that the bounds dropped before this read.
    public func dropped(after id: Int) -> Int {
        max(0, latestID - id - requests.filter { $0.id > id }.count)
    }
}
