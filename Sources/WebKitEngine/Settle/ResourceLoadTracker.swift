import Credentials
import Foundation
import OffstageEngine
import SPIGuard
import WebKit

/// One request as a tab saw it, from the guarded resource-load observer: what settle counts, and what the
/// requests tool (ofs-xqd.3) lists. No bodies. The full URL and the request's headers (no cookie; ofs-5uz.35) are kept in
/// memory for that tool, whose replies pass the response contract's redaction and never show a secret header's value;
/// anything written to a log uses `loggableURL`, which drops the query, fragment and credentials, and never a header.
struct RequestRecord: Sendable, Equatable {
    /// How a request stopped being open.
    enum End: String, Sendable, Equatable {
        case finished
        case failed
        /// WebKit reported it canceled. Rare: WebKit reports nothing at all for a load the page aborts
        /// (`AbortController`, `XMLHttpRequest.abort()`), or for one a frame drops as it navigates or is removed.
        case canceled
        /// The main frame committed a new document while the request, from the old page, was open. Its
        /// completion, if one still comes, fills in the status.
        case mainFrameCommitted
        /// The committed document's own load was still open, with no end reported, when the main frame
        /// stopped loading (a `window.stop()`, for one).
        case mainFrameLoadEnded
        /// The page's web content process ended.
        case processEnded
    }

    let id: UInt64
    let kind: ResourceLoadKind
    let method: String
    let url: URL
    let start: ContinuousClock.Instant
    var end: ContinuousClock.Instant?
    var ended: End?
    var statusCode: Int?
    var isFromCache: Bool
    /// An `EventSource`: it stays open as long as the page wants, so it never counts toward settle.
    let isEventStream: Bool
    /// The document that issued it, and whether that was the main frame's (nil: unknown, when
    /// `network.resource-load-documents` is unavailable).
    var documentID: UUID? = nil
    var isMainFrame: Bool? = nil
    /// Open when the main frame committed, and kept open through the commit because the committed document sent it:
    /// its own load, or a load it sent before the commit reached the app (see `ResourceLoadTracker`).
    var keptAcrossCommit = false
    /// The requests tool's number for it: 1, 2, ... in the tab, in the order records are made (0 until numbered).
    var sequence = 0
    /// The tab's number for `documentID` (`ResourceLoadTracker.documentNumber`).
    var documentNumber: Int? = nil
    /// The `Accept` header it was sent with.
    var accept: String? = nil
    /// The headers it was sent with (`RequestHeaders.kept`): memory only, never logged. Nil when none are held: a record made
    /// from a completion with no start, or one whose headers the tracker dropped (`headersDropped`).
    var headers: [RequestHeader]? = nil
    /// More headers came than `RequestHeaders`' limits keep.
    var headersCut = false
    /// Dropped by `ResourceLoadTracker.dropHeaders`: the main frame went to another site, or the tab closed.
    var headersDropped = false
    /// Server redirects followed (`network.resource-load-redirects`), and the last one's status and target.
    var redirectCount = 0
    var lastRedirectStatus: Int? = nil
    var redirectedTo: URL? = nil
    /// Offstage's own page-route fetch sent it (`ResourceLoadTracker.expectOwnFetch`).
    var sentByOffstage = false
    /// A fill lock blocked the tab's page when it was sent (`ResourceLoadTracker.fillLockHeld`).
    var sentWhileFillLocked = false

    /// Whether the request counts toward the in-flight number.
    var counts: Bool { !isEventStream }

    /// The address without query, fragment or credentials, for logs.
    var loggableURL: String { Self.loggable(url) }

    static func loggable(_ url: URL) -> String {
        guard var components = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return url.scheme ?? "?" }
        components.query = nil
        components.fragment = nil
        components.user = nil
        components.password = nil
        return components.string ?? url.scheme ?? "?"
    }
}

/// A tab's requests in flight, from the guarded resource-load observer (`network.resource-loads`), for the
/// settle wait's network signal (ofs-vhe.14) and later the requests tool (ofs-xqd.3).
///
/// WebKit reports the main document, subframe documents and every subresource (XHR, fetch, beacons, scripts,
/// images...), each once by its load id however many redirects it follows (each redirect is reported apart, with
/// `network.resource-load-redirects`, and only sets the main-frame document's method; a main-frame redirect to another
/// site moves to a new process, which reports the redirected request as a load of its own); a disk-cache hit can arrive as a
/// completion with no start. It does not report WebSocket connections at all, and it reports an `EventSource` as
/// kind `other` with `Accept: text/event-stream`, which never counts here. It reports nothing when a load is
/// canceled: not for a page's own abort, not for a frame that navigates or is removed, not for the page leaving
/// (measured on macOS 27.3). So a main-frame commit ends the old page's open requests, a web content process end
/// ends them all, and an aborted request stays open, holding the network signal, until one of those or the settle
/// wait's optional long-request limit.
///
/// A commit reaches the app from the web content process, load reports from the network process, so a load the
/// new document sends at once could be reported before the commit that made it. So a commit spares the loads of the
/// document it commits, using which document issued each load (`network.resource-load-documents`). WebKit gives a
/// main-frame document load the id of the document it will become, the id that document's own loads then carry
/// (measured on macOS 27.3), so the latest main-frame document load names the committed document. A commit spares
/// that load, which can still be downloading, and every open load with its document id; the rest are the old
/// page's and end. The spared document load ends at its completion or, if none comes, when the main frame stops
/// loading (`mainFrameStoppedLoading()`). Without that feature, or when no main-frame document load came before the
/// commit (a back-forward cache restore), a commit ends every open request.
///
/// For the polling memory (ofs-5uz.29) it also keeps when each counted request it saw finish began and ended
/// (`completions`), and when the current document began, so a settle wait can tell a page that keeps sending short requests
/// from one whose data is slow (`churn(since:)`).
///
/// Bounded: at most `maximumOpenRecords` open requests keep a record (later ones are still counted, by id), and
/// the newest `maximumFinished` finished ones and `maximumCompletions` completions are kept.
///
/// For the requests tool (ofs-xqd.3) each record gets a number in the tab (`RequestRecord.sequence`), its document a
/// number too, and the tool's mark is a number (`mark`); `requestLog(at:)` gives every record held. The tracker also
/// notes which requests Offstage's own page-route fetch sent (`expectOwnFetch`) and which went out while a fill lock
/// blocked the page (`fillLockHeld`).
///
/// Each record keeps the headers its request was sent with (ofs-5uz.35), in memory only, for the tool's GET re-fetch. They
/// go with the record (the bounds above), and sooner: when the main frame commits a document of another site (scheme and
/// registrable domain, `site(of:)`) every record but the new document's drops them, and when the tab closes every record
/// does (`dropHeaders`). A session's end closes its tabs.
@MainActor
final class ResourceLoadTracker {
    static let maximumOpenRecords = 2048
    static let maximumFinished = 256
    static let maximumCountChanges = 512
    static let maximumCompletions = 512

    /// Nil while the observer is installed; otherwise why there is no network signal for this tab.
    private(set) var unavailableReason: String?
    /// Requests open now, by load id.
    private(set) var open: [UInt64: RequestRecord] = [:]
    /// Counted requests open past `maximumOpenRecords`: counted by id, no record.
    private var overflowOpen: Set<UInt64> = []
    /// Finished requests, oldest first.
    private(set) var finished: [RequestRecord] = []
    private(set) var droppedFinished = 0
    /// The last time a counted request ended (or the tracker began): when the in-flight count last fell.
    private(set) var lastCountedEnd: ContinuousClock.Instant
    /// In-flight count changes, oldest first (at most `maximumCountChanges`; older ones are dropped).
    private(set) var countChanges: [(at: ContinuousClock.Instant, count: Int)] = []
    /// Counted requests whose end WebKit reported, oldest first: when each began and ended (at most `maximumCompletions`;
    /// older ones are dropped). Requests the tracker ended itself (a commit, a process end, the main frame done loading) and
    /// requests past the record bound, which have no start, are not among them.
    private(set) var completions: [(start: ContinuousClock.Instant, end: ContinuousClock.Instant)] = []
    /// When the current document began: the last main-frame commit or process end; nil before the first.
    private(set) var documentBegan: ContinuousClock.Instant?
    /// Called after every change to the open set.
    var onChange: (@MainActor () -> Void)?
    /// Called for every request reported sent, before it is counted: the read-only switch's backstop (ofs-5uz.32), which
    /// reports a write that went out despite the switch.
    var onSent: (@MainActor (ResourceLoadEvent) -> Void)?
    /// The latest main-frame document load sent since the last commit, and the document it becomes: what the next
    /// commit normally commits. `method` is the one its last request was sent with (see `lastCommittedDocumentMethod`).
    private var pendingMainDocument: (id: UInt64, document: UUID?, method: String)?
    /// The HTTP method of the request that produced the document the last commit committed: the main-frame document load's
    /// method after its server redirects (`network.resource-load-redirects`), so a POST answered 301, 302 or 303 reads GET
    /// and one answered 307 or 308 still reads POST. Without that feature it is the load's original method, so any POST
    /// that redirected on the same site reads POST. A redirect to another site needs no callback: WebKit moves the load to a
    /// new process and reports the redirected request as a main-frame document load of its own, with the method after the
    /// redirect (measured). A redirect is applied only while its load is pending, so one reported after the commit leaves
    /// POST (refused, the safe side). Nil when that commit had no document load the tracker saw (a page-cache restore, or
    /// no observer). The hosting switch keeps form submissions out of a restore with it (ofs-3jg.3, ofs-3jg.21): WebKit keeps
    /// a history item's form data only when the request that produced its document was a POST, and a restore sends it again
    /// (measured in `HostingSwitchTests`: a 303's target restored as one GET; a 307's or 308's as a second POST).
    private(set) var lastCommittedDocumentMethod: String?
    /// The committed document's own load, kept open through the commit, until it ends.
    private var committedDocumentLoad: UInt64?
    /// The requests tool's mark (ofs-xqd.3): the requests numbered after it are "since the mark". Nil until one is set.
    private(set) var mark: Int?
    /// The last number given to a record.
    private(set) var latestSequence = 0
    /// The document the main frame shows now: the one the last commit committed, when a document load named it.
    private(set) var currentDocumentID: UUID?
    /// Asked as each request is reported sent: whether a fill lock blocks the tab's page now. The session sets it.
    var fillLockHeld: (@MainActor () -> Bool)?
    /// The tab's numbers for WebKit's document ids, in the order first seen.
    private var documentNumbers: [UUID: Int] = [:]
    private var lastDocumentNumber = 0
    /// Offstage's own page-route fetches in flight, by token: `"<METHOD> <address>"`.
    private var ownFetches: [UUID: String] = [:]
    /// The site of the document the main frame committed last (`site(of:)`), once one committed: a commit of another site
    /// drops the older records' headers.
    private var committedSite: String?
    private var hasCommitted = false
    /// Whether a frame's document load (any frame but the main one, or one whose frame the observer does not name) was a
    /// POST since the tracker was attached to its current view. A history item keeps its frames' form data, and a restored
    /// `interactionState` sent a frame's form again (measured in `HostingSwitchTests`), so the hosting switch never
    /// replaces a view that saw one (ofs-3jg.3). A frame's POST counts by its original method, whatever its redirects did.
    private(set) var sawFrameDocumentPost = false

    private var observer: ResourceLoadObserver?
    private let now: @MainActor () -> ContinuousClock.Instant

    init(now: @escaping @MainActor () -> ContinuousClock.Instant = { .now }) {
        self.now = now
        lastCountedEnd = now()
    }

    /// Installs the observer on `webView`, before its first load. When the feature is unavailable the tracker
    /// records why and counts nothing; the settle wait then skips the network signal with that reason.
    func attach(to webView: WKWebView) {
        sawFrameDocumentPost = false
        let observer = ResourceLoadObserver(features: SPIFeatures.of(webView)) { [weak self] event in self?.handle(event) }
        do {
            try SPIWebView(webView).setResourceLoadObserver(observer)
            self.observer = observer
            unavailableReason = nil
        } catch {
            unavailableReason = "the resource-load observer is unavailable (\(error.description))"
        }
    }

    func detach(from webView: WKWebView) {
        guard observer != nil else { return }
        try? SPIWebView(webView).setResourceLoadObserver(nil)
        observer = nil
    }

    var isObserving: Bool { unavailableReason == nil && observer != nil }

    /// Whether the tracker tells main-frame document loads apart, so `lastCommittedDocumentMethod` means something.
    var seesMainFrameDocuments: Bool { isObserving && readsDocuments }

    /// Whether loads say which document and frame issued them (`network.resource-load-documents`), so a commit
    /// can spare the new document's loads.
    var readsDocuments: Bool { observer?.readsDocuments ?? false }

    /// Whether server redirects are reported (`network.resource-load-redirects`), so `lastCommittedDocumentMethod` is the
    /// method after them.
    var readsRedirects: Bool { observer?.readsRedirects ?? false }

    /// Counted requests open now.
    var inFlight: Int { open.values.filter(\.counts).count + overflowOpen.count }

    // MARK: Events

    func handle(_ event: ResourceLoadEvent) {
        let at = now()
        switch event.phase {
        case .sent:
            onSent?(event)
            // A load id WebKit already reported is the same load (a redirect, or a repeated report): counted once.
            guard open[event.loadIdentifier] == nil, !overflowOpen.contains(event.loadIdentifier) else { return }
            var record = RequestRecord(id: event.loadIdentifier, kind: event.kind, method: event.method, url: event.url, start: at,
                                       isFromCache: event.isFromCache, isEventStream: event.isEventStream,
                                       documentID: event.documentID, isMainFrame: event.isMainFrame)
            record.accept = event.accept
            let kept = RequestHeaders.kept(event.requestHeaders.map { ($0.name, $0.value) })
            record.headers = kept.headers
            record.headersCut = kept.cut
            if event.kind == .document, event.isMainFrame == true {
                pendingMainDocument = (event.loadIdentifier, event.documentID, event.method)
            } else if event.kind == .document, event.method.uppercased() == "POST" {
                sawFrameDocumentPost = true
            }
            if open.count < Self.maximumOpenRecords {
                open[record.id] = numbered(record)
            } else if record.counts {
                overflowOpen.insert(record.id)
            } else {
                return
            }
            if record.counts { noteCount(at: at) }
        case .redirected(let statusCode, let method):
            // The record notes it for the requests tool. Only the main-frame document's method matters, for what its history
            // item keeps. Nothing counted changes.
            if open[event.loadIdentifier] != nil {
                open[event.loadIdentifier]?.redirectCount += 1
                open[event.loadIdentifier]?.lastRedirectStatus = statusCode
                open[event.loadIdentifier]?.redirectedTo = event.redirectedTo
            }
            if let pending = pendingMainDocument, pending.id == event.loadIdentifier {
                pendingMainDocument = (pending.id, pending.document, method)
            }
            return
        case .completed(let statusCode, let errorDescription, let wasCanceled):
            let end: RequestRecord.End = wasCanceled ? .canceled : (errorDescription == nil ? .finished : .failed)
            if event.loadIdentifier == committedDocumentLoad { committedDocumentLoad = nil }
            if var record = open.removeValue(forKey: event.loadIdentifier) {
                record.end = at
                record.ended = end
                record.statusCode = statusCode
                record.isFromCache = record.isFromCache || event.isFromCache
                keep(record)
                if record.counts {
                    noteCompletion(start: record.start, end: at)
                    countedRequestEnded(at: at)
                }
            } else if overflowOpen.remove(event.loadIdentifier) != nil {
                countedRequestEnded(at: at)
            } else if let index = finished.lastIndex(where: { $0.id == event.loadIdentifier }) {
                // Closed early by a commit or a process end; its completion fills in what happened. No count change.
                finished[index].statusCode = statusCode
                finished[index].end = at
                finished[index].ended = end
            } else {
                // A completion with no start: a disk-cache hit. Never open, so no count change.
                keep(numbered(RequestRecord(id: event.loadIdentifier, kind: event.kind, method: event.method, url: event.url, start: at,
                                            end: at, ended: end, statusCode: statusCode, isFromCache: true, isEventStream: false)))
            }
        }
        onChange?()
    }

    /// The main frame committed a new document, at `url` when known: the old page's open requests end; the committed
    /// document's own load and its early loads stay open (see the type's notes). A document of another site than the last
    /// one drops the headers of every record but those.
    func mainFrameCommitted(url: URL? = nil) {
        var spared: Set<UInt64> = []
        documentBegan = now()
        committedDocumentLoad = nil
        lastCommittedDocumentMethod = pendingMainDocument?.method
        currentDocumentID = pendingMainDocument?.document
        if let pending = pendingMainDocument {
            if open[pending.id] != nil {
                spared.insert(pending.id)
                committedDocumentLoad = pending.id
            }
            if let document = pending.document {
                for record in open.values where record.documentID == document { spared.insert(record.id) }
            }
        }
        let site = Self.site(of: url)
        if hasCommitted, site != committedSite {
            // The committed document's own records keep theirs, open or already finished (a small page's load can end
            // before its commit reaches the app): its document load, and its loads when the observer names documents.
            let load = pendingMainDocument?.id, document = pendingMainDocument?.document
            dropHeaders { record in record.id == load || (document != nil && record.documentID == document) }
        }
        hasCommitted = true
        committedSite = site
        pendingMainDocument = nil
        closeAll(as: .mainFrameCommitted, sparing: spared)
    }

    /// Drops the headers every record holds, but those `spared` keeps (ofs-5uz.35): the main frame went to another site, or
    /// the tab is closing.
    func dropHeaders(sparing spared: (RequestRecord) -> Bool = { _ in false }) {
        func drop(_ record: inout RequestRecord) {
            guard record.headers != nil, !spared(record) else { return }
            record.headers = nil
            record.headersDropped = true
        }
        for index in finished.indices { drop(&finished[index]) }
        for id in open.keys { drop(&open[id]!) }
    }

    /// A document's site, for dropping headers: its scheme and registrable domain (its host when it has none, such as an IP
    /// address or `localhost`), lowercased; nil for an address with no host (`about:blank`, `data:`).
    static func site(of url: URL?) -> String? {
        guard let url, let scheme = url.scheme?.lowercased(), let host = url.host(percentEncoded: false)?.lowercased(), !host.isEmpty else {
            return nil
        }
        return scheme + "://" + (PublicSuffixList.bundled.registrableDomain(of: host) ?? host)
    }

    /// The main frame stopped loading: the committed document's own load has ended, whether or not WebKit said so.
    func mainFrameStoppedLoading() {
        guard let id = committedDocumentLoad else { return }
        committedDocumentLoad = nil
        guard var record = open.removeValue(forKey: id) else { return }
        let at = now()
        record.end = at
        record.ended = .mainFrameLoadEnded
        keep(record)
        if record.counts { countedRequestEnded(at: at) }
        onChange?()
    }

    /// The web content process ended: every open request ends.
    func processEnded() {
        pendingMainDocument = nil
        committedDocumentLoad = nil
        currentDocumentID = nil
        documentBegan = now()
        closeAll(as: .processEnded)
    }

    // MARK: The request log (ofs-xqd.3)

    /// Every record held, oldest first by number, as the requests tool reads it at `instant`.
    func requestLog(at instant: ContinuousClock.Instant) -> [LoggedRequest] {
        (finished + open.values).sorted { $0.sequence < $1.sequence }.map { record in
            LoggedRequest(id: record.sequence, method: record.method, url: record.url,
                          type: RequestType(record.kind, eventStream: record.isEventStream), status: record.statusCode,
                          state: RequestState(record.ended), startedAgo: instant - record.start, duration: record.end.map { $0 - record.start },
                          fromCache: record.isFromCache, document: record.documentNumber, isMainFrame: record.isMainFrame,
                          redirects: record.redirectCount == 0 ? nil
                              : RequestRedirects(count: record.redirectCount, lastStatus: record.lastRedirectStatus, location: record.redirectedTo),
                          accept: record.accept, headers: record.headers, headersCut: record.headersCut,
                          headersDropped: record.headersDropped, sentByOffstage: record.sentByOffstage,
                          sentWhileFillLocked: record.sentWhileFillLocked)
        }
    }

    /// The tab's number for the document the main frame shows now, when known.
    var currentDocumentNumber: Int? { currentDocumentID.flatMap { documentNumbers[$0] } }

    /// Sets the mark after the newest record, and returns its number (0 when there is none).
    @discardableResult
    func setMark() -> Int {
        mark = latestSequence
        return latestSequence
    }

    /// Offstage's page-route fetch is about to send `method` to `url` from the page: the next fetch load reported with that
    /// method and address is marked as Offstage's (`RequestRecord.sentByOffstage`). Returns the token `endOwnFetch` takes
    /// once the call has ended. A page's own request to the same address at the same moment could take the mark instead.
    func expectOwnFetch(method: String, url: URL) -> UUID {
        let token = UUID()
        ownFetches[token] = Self.ownFetchKey(method: method, url: url)
        return token
    }

    func endOwnFetch(_ token: UUID) {
        ownFetches.removeValue(forKey: token)
    }

    private static func ownFetchKey(method: String, url: URL) -> String { method.uppercased() + " " + url.absoluteString }

    /// The record numbered, its document numbered, and marked as Offstage's own or as sent under a fill lock.
    private func numbered(_ record: RequestRecord) -> RequestRecord {
        var record = record
        latestSequence += 1
        record.sequence = latestSequence
        record.documentNumber = record.documentID.map(documentNumber(for:))
        record.sentWhileFillLocked = fillLockHeld?() ?? false
        if record.kind == .fetch, !ownFetches.isEmpty {
            let key = Self.ownFetchKey(method: record.method, url: record.url)
            if let token = ownFetches.first(where: { $0.value == key })?.key {
                ownFetches.removeValue(forKey: token)
                record.sentByOffstage = true
            }
        }
        return record
    }

    /// Past this many document numbers, those no held record or current document uses are forgotten.
    static let maximumDocumentNumbers = 1024

    private func documentNumber(for document: UUID) -> Int {
        if let number = documentNumbers[document] { return number }
        if documentNumbers.count >= Self.maximumDocumentNumbers {
            var used = Set((finished + open.values).compactMap(\.documentID))
            if let current = currentDocumentID { used.insert(current) }
            if let pending = pendingMainDocument?.document { used.insert(pending) }
            documentNumbers = documentNumbers.filter { used.contains($0.key) }
        }
        lastDocumentNumber += 1
        documentNumbers[document] = lastDocumentNumber
        return lastDocumentNumber
    }

    // MARK: Churn (ofs-5uz.29)

    /// How requests came and went from `instant` to now on the current document: the counted requests whose end WebKit
    /// reported since the later of `instant` and the document's start, and the longest any of them lasted or any counted
    /// request open now has been open. A counted request past the record bound has no start, so it counts as open since
    /// that later moment. Read from the newest `maximumCompletions` completions, which a page sending more than that many
    /// requests in one wait outruns: the count is then a floor, and the longest is of the newest.
    func churn(since instant: ContinuousClock.Instant) -> RequestChurn {
        let from = max(instant, documentBegan ?? instant)
        let at = now()
        var finished = 0
        var longest: Duration = .zero
        for completion in completions.reversed() {
            guard completion.end >= from else { break }
            finished += 1
            longest = max(longest, completion.end - completion.start)
        }
        for record in open.values where record.counts { longest = max(longest, at - record.start) }
        if !overflowOpen.isEmpty { longest = max(longest, at - from) }
        return RequestChurn(finished: finished, longest: longest)
    }

    private func noteCompletion(start: ContinuousClock.Instant, end: ContinuousClock.Instant) {
        completions.append((start, end))
        if completions.count > Self.maximumCompletions { completions.removeFirst(completions.count - Self.maximumCompletions) }
    }

    private func closeAll(as end: RequestRecord.End, sparing spared: Set<UInt64> = []) {
        for id in spared { open[id]?.keptAcrossCommit = true }
        let closing = open.values.filter { !spared.contains($0.id) }
        guard !closing.isEmpty || !overflowOpen.isEmpty else {
            if !spared.isEmpty { onChange?() }
            return
        }
        let at = now()
        let before = inFlight
        for var record in closing.sorted(by: { $0.start < $1.start }) {
            open.removeValue(forKey: record.id)
            record.end = at
            record.ended = end
            keep(record)
        }
        // Requests past the record bound have no document to tell them apart: they end with the old page.
        overflowOpen.removeAll()
        if inFlight < before { countedRequestEnded(at: at) }
        onChange?()
    }

    private func countedRequestEnded(at instant: ContinuousClock.Instant) {
        lastCountedEnd = instant
        noteCount(at: instant)
    }

    private func noteCount(at instant: ContinuousClock.Instant) {
        countChanges.append((instant, inFlight))
        if countChanges.count > Self.maximumCountChanges { countChanges.removeFirst(countChanges.count - Self.maximumCountChanges) }
    }

    private func keep(_ record: RequestRecord) {
        finished.append(record)
        if finished.count > Self.maximumFinished {
            droppedFinished += finished.count - Self.maximumFinished
            finished.removeFirst(finished.count - Self.maximumFinished)
        }
    }
}

extension RequestType {
    /// The requests tool's name for what WebKit reported; an event stream, which WebKit reports as `other`, is its own type.
    init(_ kind: ResourceLoadKind, eventStream: Bool) {
        if eventStream {
            self = .eventSource
            return
        }
        switch kind {
        case .applicationManifest: self = .manifest
        case .beacon: self = .beacon
        case .cspReport: self = .cspReport
        case .document: self = .document
        case .image: self = .image
        case .fetch: self = .fetch
        case .font: self = .font
        case .media: self = .media
        case .object: self = .object
        case .ping: self = .ping
        case .script: self = .script
        case .stylesheet: self = .stylesheet
        case .xmlHTTPRequest: self = .xhr
        case .xslt: self = .xslt
        case .other: self = .other
        }
    }
}

extension RequestState {
    init(_ end: RequestRecord.End?) {
        switch end {
        case nil: self = .open
        case .finished?: self = .finished
        case .failed?: self = .failed
        case .canceled?: self = .canceled
        case .mainFrameCommitted?: self = .pageLeft
        case .mainFrameLoadEnded?: self = .loadStopped
        case .processEnded?: self = .processEnded
        }
    }
}
