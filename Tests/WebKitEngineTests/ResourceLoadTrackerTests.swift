import Foundation
import OffstageEngine
import SPIGuard
import Testing
@testable import WebKitEngine

/// The tracker behind the network settle signal (ofs-vhe.14), fed events directly: what counts, what ends a request,
/// and the bounds. No web view.
@MainActor
@Suite("Resource-load tracker", .registryIsolated, .timeLimit(.hangBackstop))
struct ResourceLoadTrackerTests {
    /// A clock the test moves by hand.
    final class Clock {
        var now = ContinuousClock.now
        func advance(_ duration: Duration) { now += duration }
    }

    private let url = URL(string: "http://127.0.0.1:9/api/thing?token=secret#frag")!

    private func sent(_ id: UInt64, _ kind: ResourceLoadKind = .xmlHTTPRequest, eventStream: Bool = false, document: UUID? = nil,
                      mainFrame: Bool? = nil) -> ResourceLoadEvent {
        ResourceLoadEvent(loadIdentifier: id, url: url, method: "GET", isFromCache: false, kind: kind, isEventStream: eventStream,
                          documentID: document, isMainFrame: mainFrame, phase: .sent)
    }

    private func completed(_ id: UInt64, status: Int? = 200, error: String? = nil, canceled: Bool = false, cache: Bool = false) -> ResourceLoadEvent {
        ResourceLoadEvent(loadIdentifier: id, url: url, method: "GET", isFromCache: cache, kind: .xmlHTTPRequest,
                          phase: .completed(statusCode: status, errorDescription: error, wasCanceled: canceled))
    }

    @Test("a request counts from its start to its end; a repeated start (a redirect) counts once")
    func countsOnce() {
        let clock = Clock()
        let tracker = ResourceLoadTracker(now: { clock.now })
        var changes = 0
        tracker.onChange = { changes += 1 }
        tracker.handle(sent(1))
        tracker.handle(sent(1))
        #expect(tracker.inFlight == 1)
        tracker.handle(sent(2, .fetch))
        #expect(tracker.inFlight == 2)
        clock.advance(.milliseconds(300))
        tracker.handle(completed(1))
        #expect(tracker.inFlight == 1 && tracker.lastCountedEnd == clock.now)
        tracker.handle(completed(2, status: nil, error: "offline"))
        #expect(tracker.inFlight == 0)
        #expect(tracker.finished.map(\.ended) == [.finished, .failed])
        #expect(tracker.finished.first?.statusCode == 200 && tracker.finished.first?.end == tracker.finished.first.map { $0.start + .milliseconds(300) })
        #expect(tracker.countChanges.map(\.count) == [1, 2, 1, 0])
        #expect(changes == 4, "a repeated start is not a change")
    }

    @Test("form POSTs for the hosting switch (ofs-3jg.3, ofs-3jg.21): a commit takes the method of the main-frame document's last request, after its redirects (GET after a 301, 302 or 303; POST kept after 307 or 308); a frame's document POST is remembered whatever its redirects, a frame's GET or a fetch POST is not")
    func documentMethods() {
        let tracker = ResourceLoadTracker()
        func document(_ id: UInt64, _ method: String, mainFrame: Bool?, kind: ResourceLoadKind = .document) -> ResourceLoadEvent {
            ResourceLoadEvent(loadIdentifier: id, url: url, method: method, isFromCache: false, kind: kind, documentID: UUID(),
                              isMainFrame: mainFrame, phase: .sent)
        }
        func redirect(_ id: UInt64, _ status: Int, to method: String, kind: ResourceLoadKind = .document) -> ResourceLoadEvent {
            ResourceLoadEvent(loadIdentifier: id, url: url, method: "POST", isFromCache: false, kind: kind,
                              phase: .redirected(statusCode: status, method: method))
        }
        tracker.handle(document(1, "POST", mainFrame: true))
        tracker.handle(document(1, "GET", mainFrame: true))  // a repeated start of the same load changes nothing
        tracker.mainFrameCommitted()
        #expect(tracker.lastCommittedDocumentMethod == "POST")
        tracker.handle(document(2, "GET", mainFrame: true))
        tracker.mainFrameCommitted()
        #expect(tracker.lastCommittedDocumentMethod == "GET")

        // Post, redirect, get: the page came from the GET.
        tracker.handle(document(3, "POST", mainFrame: true))
        let open = tracker.inFlight
        let changes = tracker.countChanges.count
        tracker.handle(redirect(3, 303, to: "GET"))
        #expect(tracker.inFlight == open && tracker.countChanges.count == changes && tracker.open[3]?.method == "POST",
                "a redirect is the same request, and its record keeps the original method")
        tracker.mainFrameCommitted()
        #expect(tracker.lastCommittedDocumentMethod == "GET")
        // 307 and 308 keep the POST, and a later redirect's method is the one that counts.
        for status in [307, 308] {
            tracker.handle(document(UInt64(status), "POST", mainFrame: true))
            tracker.handle(redirect(UInt64(status), status, to: "POST"))
            tracker.mainFrameCommitted()
            #expect(tracker.lastCommittedDocumentMethod == "POST", "\(status)")
        }
        tracker.handle(document(9, "POST", mainFrame: true))
        tracker.handle(redirect(9, 302, to: "GET"))
        tracker.handle(redirect(9, 307, to: "GET"))
        tracker.mainFrameCommitted()
        #expect(tracker.lastCommittedDocumentMethod == "GET")
        // Another load's redirect (a subresource, or a load from before) leaves the pending document's method alone.
        tracker.handle(document(10, "POST", mainFrame: true))
        tracker.handle(redirect(11, 303, to: "GET", kind: .fetch))
        tracker.handle(redirect(3, 303, to: "GET"))
        tracker.mainFrameCommitted()
        #expect(tracker.lastCommittedDocumentMethod == "POST")

        tracker.handle(document(12, "GET", mainFrame: false))
        tracker.handle(document(13, "POST", mainFrame: nil, kind: .fetch))
        #expect(!tracker.sawFrameDocumentPost, "a frame's GET and a fetch POST are not form submissions")
        tracker.handle(document(14, "post", mainFrame: false))
        tracker.handle(redirect(14, 303, to: "GET"))
        #expect(tracker.sawFrameDocumentPost, "a frame's POST counts, whatever its redirects")
        #expect(tracker.lastCommittedDocumentMethod == "POST", "a frame's load is not the main frame's")
    }

    @Test("the redirect callback is offered to WebKit only with network.resource-load-redirects; without it the tracker keeps each load's original method")
    func redirectCallbackWithheld() throws {
        let redirectCallback = NSSelectorFromString(try #require(SPIFeature.resourceLoadRedirects.delegateCallbacks.first))
        let sendCallback = NSSelectorFromString(try #require(SPIFeature.resourceLoads.delegateCallbacks.first))
        let usable = SPIRegistry.isUsable(.resourceLoadRedirects)
        let observer = ResourceLoadObserver { _ in }
        #expect(observer.readsRedirects == usable && observer.responds(to: redirectCallback) == usable)
        print("RESOURCE-LOAD-RECORD network.resource-load-redirects usable=\(usable)")
        // Stubbed in a view of this test's own, which the observer reads as a tab's observer reads its web view's.
        let features = RegistrySwap.ownFeatures()
        RegistrySwap.stub(disabling: .resourceLoadRedirects, in: features)
        let withheld = ResourceLoadObserver(features: features) { _ in }
        #expect(!withheld.readsRedirects && !withheld.responds(to: redirectCallback), "the redirect callback is withheld")
        #expect(withheld.responds(to: sendCallback) && features.isUsable(.resourceLoads), "the other callbacks are still offered")
    }

    @Test("an event stream is kept but never counted")
    func eventStreamExcluded() {
        let tracker = ResourceLoadTracker()
        tracker.handle(sent(7, .other, eventStream: true))
        #expect(tracker.inFlight == 0 && tracker.open[7]?.counts == false)
        #expect(tracker.countChanges.isEmpty)
    }

    @Test("a completion with no start (a disk-cache hit) is recorded and changes no count; a cancellation ends a request")
    func cacheAndCancel() {
        let tracker = ResourceLoadTracker()
        tracker.handle(completed(3, cache: true))
        #expect(tracker.inFlight == 0 && tracker.countChanges.isEmpty)
        #expect(tracker.finished.last?.isFromCache == true && tracker.finished.last?.ended == .finished)
        tracker.handle(sent(4))
        tracker.handle(completed(4, status: nil, error: "canceled", canceled: true))
        #expect(tracker.inFlight == 0 && tracker.finished.last?.ended == .canceled)
    }

    @Test("a main-frame commit and a process end close every open request; a later completion fills in the record")
    func resets() {
        let tracker = ResourceLoadTracker()
        tracker.handle(sent(1))
        tracker.handle(sent(2, .other, eventStream: true))
        tracker.mainFrameCommitted()
        #expect(tracker.inFlight == 0 && tracker.open.isEmpty)
        #expect(tracker.finished.map(\.ended) == [.mainFrameCommitted, .mainFrameCommitted])
        let changesAfterReset = tracker.countChanges.count
        tracker.handle(completed(1, status: 200))
        #expect(tracker.finished.count == 2 && tracker.finished.first { $0.id == 1 }?.ended == .finished)
        #expect(tracker.countChanges.count == changesAfterReset, "a late completion changed the count")
        tracker.handle(sent(5))
        tracker.processEnded()
        #expect(tracker.inFlight == 0 && tracker.finished.last?.ended == .processEnded)
    }

    @Test("a commit ends the old page's requests and spares the committed document's: its own load and a load it sent before the commit arrived")
    func commitSparesNewDocument() {
        let clock = Clock()
        let tracker = ResourceLoadTracker(now: { clock.now })
        let old = UUID(), oldFrame = UUID(), new = UUID()
        tracker.handle(sent(1, document: old, mainFrame: true))
        tracker.handle(sent(2, document: oldFrame, mainFrame: false))
        // The next page's document load carries the id of the document it becomes; then, before the commit reaches
        // the app, that document's first fetch and one more from the old page.
        tracker.handle(sent(3, .document, document: new, mainFrame: true))
        tracker.handle(sent(4, .fetch, document: new, mainFrame: true))
        tracker.handle(sent(5, .beacon, document: old, mainFrame: true))
        #expect(tracker.inFlight == 5)
        clock.advance(.milliseconds(10))
        tracker.mainFrameCommitted()
        #expect(Set(tracker.open.keys) == [3, 4] && tracker.open.values.allSatisfy(\.keptAcrossCommit))
        #expect(tracker.inFlight == 2 && tracker.countChanges.last?.count == 2, "\(tracker.countChanges.map(\.count))")
        #expect(Set(tracker.finished.map(\.id)) == [1, 2, 5] && tracker.finished.allSatisfy { $0.ended == .mainFrameCommitted })
        #expect(tracker.lastCountedEnd == clock.now)
        tracker.handle(completed(3))
        tracker.handle(completed(4))
        #expect(tracker.inFlight == 0 && tracker.finished.suffix(2).allSatisfy { $0.ended == .finished && $0.keptAcrossCommit })
        // Ended: stopping the main frame's load changes nothing now.
        let changes = tracker.countChanges.count
        tracker.mainFrameStoppedLoading()
        #expect(tracker.countChanges.count == changes)
    }

    @Test("the committed document's own load ends when the main frame stops loading, if WebKit never reports its end")
    func committedDocumentEndsWithLoad() {
        let tracker = ResourceLoadTracker()
        let new = UUID()
        tracker.handle(sent(1, document: UUID(), mainFrame: true))
        tracker.handle(sent(2, .document, document: new, mainFrame: true))
        tracker.mainFrameCommitted()
        #expect(Set(tracker.open.keys) == [2] && tracker.inFlight == 1)
        tracker.handle(sent(3, .script, document: new, mainFrame: true))
        tracker.mainFrameStoppedLoading()
        #expect(Set(tracker.open.keys) == [3] && tracker.finished.last?.id == 2 && tracker.finished.last?.ended == .mainFrameLoadEnded)
        // A completion arriving after that fills in the record and changes no count.
        tracker.handle(completed(2))
        #expect(tracker.inFlight == 1 && tracker.finished.last?.ended == .finished)
    }

    @Test("with no document information, or no document load before the commit (a back-forward cache restore), a commit ends every open request")
    func commitWithoutDocumentEndsAll() {
        let unknown = ResourceLoadTracker()
        unknown.handle(sent(1))
        unknown.handle(sent(2, .document))
        unknown.handle(sent(3, .fetch))
        unknown.mainFrameCommitted()
        #expect(unknown.inFlight == 0 && unknown.open.isEmpty)

        let restored = ResourceLoadTracker()
        let page = UUID()
        restored.handle(sent(1, .document, document: page, mainFrame: true))
        restored.mainFrameCommitted()
        restored.handle(completed(1))
        restored.handle(sent(2, .fetch, document: page, mainFrame: true))
        // The back-forward restore commits with no document load: nothing is pending, so everything open ends.
        restored.mainFrameCommitted()
        #expect(restored.inFlight == 0 && restored.finished.last?.ended == .mainFrameCommitted)
        // A process end forgets the pending document load too.
        restored.handle(sent(3, .document, document: UUID(), mainFrame: true))
        restored.processEnded()
        restored.handle(sent(4, .fetch, document: UUID(), mainFrame: true))
        restored.mainFrameCommitted()
        #expect(restored.inFlight == 0)
    }

    @Test("history is bounded; requests past the record bound still count")
    func bounds() {
        let tracker = ResourceLoadTracker()
        for id in 0..<UInt64(ResourceLoadTracker.maximumFinished + 10) {
            tracker.handle(sent(id))
            tracker.handle(completed(id))
        }
        #expect(tracker.finished.count == ResourceLoadTracker.maximumFinished && tracker.droppedFinished == 10)
        #expect(tracker.countChanges.count == ResourceLoadTracker.maximumCountChanges)
        let base: UInt64 = 10_000
        for offset in 0..<UInt64(ResourceLoadTracker.maximumOpenRecords + 3) { tracker.handle(sent(base + offset)) }
        #expect(tracker.open.count == ResourceLoadTracker.maximumOpenRecords)
        #expect(tracker.inFlight == ResourceLoadTracker.maximumOpenRecords + 3)
        tracker.handle(completed(base + UInt64(ResourceLoadTracker.maximumOpenRecords) + 1))
        #expect(tracker.inFlight == ResourceLoadTracker.maximumOpenRecords + 2)
        tracker.mainFrameCommitted()
        #expect(tracker.inFlight == 0)
    }

    @Test("churn (ofs-5uz.29): the counted requests that finished since a moment, on the current document, and the longest any of them lasted or an open one has been open; requests the tracker ended itself, event streams and cache completions are left out")
    func churn() {
        let clock = Clock()
        let tracker = ResourceLoadTracker(now: { clock.now })
        tracker.handle(sent(1))
        clock.advance(.milliseconds(50))
        tracker.handle(completed(1))
        clock.advance(.milliseconds(100))
        let waitStart = clock.now
        #expect(tracker.churn(since: waitStart) == RequestChurn(finished: 0, longest: .zero), "a request that ended before the moment")

        // Four polls, 200 ms apart, 10 ms each.
        for id in UInt64(2)...5 {
            tracker.handle(sent(id))
            clock.advance(.milliseconds(10))
            tracker.handle(completed(id))
            clock.advance(.milliseconds(190))
        }
        #expect(tracker.churn(since: waitStart) == RequestChurn(finished: 4, longest: .milliseconds(10)))

        // An event stream open all along and a cache completion with no start change nothing.
        tracker.handle(sent(6, .other, eventStream: true))
        clock.advance(.seconds(3))
        tracker.handle(completed(7, cache: true))
        #expect(tracker.churn(since: waitStart) == RequestChurn(finished: 4, longest: .milliseconds(10)))

        // A counted request still open counts by its age.
        tracker.handle(sent(8))
        clock.advance(.milliseconds(2_500))
        #expect(tracker.churn(since: waitStart) == RequestChurn(finished: 4, longest: .milliseconds(2_500)))

        // A commit ends the old page's requests, which are not finishes, and churn counts from the new document's start.
        tracker.mainFrameCommitted()
        #expect(tracker.documentBegan == clock.now)
        clock.advance(.milliseconds(100))
        tracker.handle(sent(9))
        clock.advance(.milliseconds(20))
        tracker.handle(completed(9))
        #expect(tracker.churn(since: waitStart) == RequestChurn(finished: 1, longest: .milliseconds(20)))
        tracker.handle(completed(8))
        #expect(tracker.churn(since: waitStart) == RequestChurn(finished: 1, longest: .milliseconds(20)),
                "a late completion of a request the commit ended is not a finish")

        // A process end begins a new document too.
        clock.advance(.milliseconds(100))
        tracker.processEnded()
        #expect(tracker.churn(since: waitStart) == RequestChurn(finished: 0, longest: .zero))

        // Bounded: the newest completions are kept.
        let from = clock.now
        for offset in 0..<UInt64(ResourceLoadTracker.maximumCompletions + 10) {
            tracker.handle(sent(100 + offset))
            clock.advance(.milliseconds(1))
            tracker.handle(completed(100 + offset))
        }
        #expect(tracker.completions.count == ResourceLoadTracker.maximumCompletions)
        #expect(tracker.churn(since: from) == RequestChurn(finished: ResourceLoadTracker.maximumCompletions, longest: .milliseconds(1)))
    }

    @Test("the request log (ofs-xqd.3): records numbered in the tab, documents numbered as first seen, redirects, Accept, Offstage's own fetch and sends under a fill lock noted; numbers and the mark outlive a commit")
    func requestLog() {
        let clock = Clock()
        let tracker = ResourceLoadTracker(now: { clock.now })
        var locked = false
        tracker.fillLockHeld = { locked }
        let page = UUID(), frame = UUID(), next = UUID()
        func event(_ id: UInt64, _ address: String, _ kind: ResourceLoadKind, method: String = "GET", document: UUID?, main: Bool?,
                   accept: String? = nil, phase: ResourceLoadEvent.Phase = .sent, to target: URL? = nil) -> ResourceLoadEvent {
            ResourceLoadEvent(loadIdentifier: id, url: URL(string: "http://127.0.0.1:9\(address)")!, method: method, isFromCache: false,
                              kind: kind, documentID: document, isMainFrame: main, phase: phase, accept: accept, redirectedTo: target)
        }
        #expect(tracker.setMark() == 0 && tracker.mark == 0, "a mark before any request sits at 0")
        tracker.handle(event(10, "/page", .document, document: page, main: true, accept: "text/html"))
        tracker.mainFrameCommitted()
        clock.advance(.milliseconds(100))
        tracker.handle(completed(10))
        tracker.handle(event(11, "/api/items", .fetch, method: "POST", document: page, main: true))
        tracker.handle(event(12, "/redirect?to=/api/me", .xmlHTTPRequest, document: page, main: true, accept: "application/json"))
        tracker.handle(event(12, "/redirect?to=/api/me", .xmlHTTPRequest, document: page, main: true,
                             phase: .redirected(statusCode: 302, method: "GET"), to: URL(string: "http://127.0.0.1:9/api/me")))
        tracker.handle(event(13, "/frame.html", .document, document: frame, main: false))
        tracker.handle(event(14, "/api/frame", .fetch, document: frame, main: false))
        let own = tracker.expectOwnFetch(method: "get", url: URL(string: "http://127.0.0.1:9/api/own")!)
        tracker.handle(event(15, "/api/own", .fetch, document: page, main: true))
        tracker.endOwnFetch(own)
        tracker.handle(event(16, "/api/own", .fetch, document: page, main: true))
        locked = true
        tracker.handle(event(17, "/pixel?p=copy", .beacon, document: page, main: true))
        locked = false
        clock.advance(.milliseconds(40))
        tracker.handle(completed(11, status: 201))
        tracker.handle(completed(12))
        tracker.handle(completed(99, cache: true))

        let log = tracker.requestLog(at: clock.now)
        #expect(log.map(\.id) == Array(1...9) && tracker.latestSequence == 9)
        #expect(log.map(\.type) == [.document, .fetch, .xhr, .document, .fetch, .fetch, .fetch, .beacon, .xhr])
        #expect(log.map(\.document) == [1, 1, 1, 2, 2, 1, 1, 1, nil] && log.map(\.isMainFrame) == [true, true, true, false, false, true, true, true, nil])
        #expect(log.map(\.state) == [.finished, .finished, .finished, .open, .open, .open, .open, .open, .finished])
        #expect(log.map(\.status) == [200, 201, 200, nil, nil, nil, nil, nil, 200])
        #expect(log[0].accept == "text/html" && log[2].accept == "application/json" && log[1].accept == nil)
        #expect(log[2].redirects == RequestRedirects(count: 1, lastStatus: 302, location: URL(string: "http://127.0.0.1:9/api/me")))
        #expect(log.map(\.sentByOffstage) == [false, false, false, false, false, true, false, false, false], "only the expected fetch, once")
        #expect(log.map(\.sentWhileFillLocked) == [false, false, false, false, false, false, false, true, false])
        #expect(log[0].duration == .milliseconds(100) && log[0].startedAgo == .milliseconds(140) && log[1].duration == .milliseconds(40))
        #expect(log[3].duration == nil && log[8].fromCache && log[8].duration == .zero)
        #expect(log[0].url.absoluteString == "http://127.0.0.1:9/page" && log[7].url.query == "p=copy", "full addresses in memory")
        #expect(tracker.currentDocumentNumber == 1)

        #expect(tracker.setMark() == 9 && tracker.mark == 9)
        tracker.handle(event(20, "/next", .document, document: next, main: true))
        tracker.mainFrameCommitted()
        let after = tracker.requestLog(at: clock.now)
        #expect(after.last?.id == 10 && after.last?.document == 3 && tracker.currentDocumentNumber == 3 && tracker.mark == 9)
        #expect(after.filter { $0.state == .pageLeft }.map(\.id) == [4, 5, 6, 7, 8], "the old page's open requests left with it")
        tracker.processEnded()
        #expect(tracker.currentDocumentNumber == nil && tracker.latestSequence == 10)
    }

    @Test("the request log's headers (ofs-5uz.35): kept as sent, no cookie, secret ones marked and never printed; dropped at a change of site but the new document's own, and when the tab closes")
    func requestHeaders() {
        let tracker = ResourceLoadTracker()
        let token = "fx-Tracker-Token-0123456789"
        let a = UUID(), b = UUID()
        func event(_ id: UInt64, _ address: String, _ kind: ResourceLoadKind, document: UUID, headers: [(String, String)]) -> ResourceLoadEvent {
            ResourceLoadEvent(loadIdentifier: id, url: URL(string: address)!, method: "GET", isFromCache: false, kind: kind, documentID: document,
                              isMainFrame: true, phase: .sent, requestHeaders: headers.map { ResourceLoadHeader(name: $0.0, value: $0.1) })
        }
        tracker.handle(event(1, "https://www.a.test/", .document, document: a, headers: [("Accept", "text/html")]))
        tracker.mainFrameCommitted(url: URL(string: "https://www.a.test/"))
        tracker.handle(event(2, "https://api.a.test/items", .fetch, document: a, headers: [
            ("Authorization", "Bearer \(token)"), ("Cookie", "sid=fx-cookie"), ("cookie2", "x"), ("X-Client", "7"),
        ]))
        tracker.handle(completed(2))
        let many = (1...60).map { ("X-H\($0)", "v") }
        tracker.handle(event(3, "https://www.a.test/many", .fetch, document: a, headers: many))

        var log = tracker.requestLog(at: .now)
        #expect(log[0].headers == [RequestHeader(name: "Accept", value: "text/html")])
        #expect(log[1].headers?.map(\.name) == ["Authorization", "X-Client"], "a cookie header was kept")
        #expect(log[1].headers?.first?.isSecret == true && log[1].headers?.last?.isSecret == false)
        #expect(!"\(log)".contains(token), "a description of the log printed a secret value")
        #expect(log[2].headers?.count == RequestHeaders.maximumCount && log[2].headersCut && !log[1].headersCut)

        // Another page of the same site (another host under a.test) keeps them.
        tracker.handle(event(4, "https://shop.a.test/", .document, document: b, headers: [("Accept", "text/html")]))
        tracker.mainFrameCommitted(url: URL(string: "https://shop.a.test/"))
        #expect(tracker.requestLog(at: .now).allSatisfy { $0.headers != nil && !$0.headersDropped })

        // Another site drops every record's but the new document's, whether its load is open or already finished.
        let c = UUID()
        tracker.handle(event(5, "https://b.test/", .document, document: c, headers: [("Accept", "text/html")]))
        tracker.handle(completed(5))
        tracker.handle(event(6, "https://b.test/early", .fetch, document: c, headers: [("X-Early", "1")]))
        tracker.mainFrameCommitted(url: URL(string: "https://b.test/"))
        log = tracker.requestLog(at: .now)
        #expect(log.filter { $0.headers != nil }.map(\.id) == [5, 6], "\(log.map { ($0.id, $0.headers?.count as Any) })")
        #expect(log.filter(\.headersDropped).map(\.id) == [1, 2, 3, 4])

        // A scheme change is another site too; a commit with no address (about:blank) as well.
        #expect(ResourceLoadTracker.site(of: URL(string: "http://b.test/")) != ResourceLoadTracker.site(of: URL(string: "https://b.test/")))
        #expect(ResourceLoadTracker.site(of: URL(string: "https://x.y.b.test:8443/p")) == "https://b.test")
        #expect(ResourceLoadTracker.site(of: URL(string: "http://127.0.0.1:9/")) == "http://127.0.0.1")
        #expect(ResourceLoadTracker.site(of: URL(string: "about:blank")) == nil && ResourceLoadTracker.site(of: nil) == nil)

        // Closing the tab drops the rest.
        tracker.dropHeaders()
        #expect(tracker.requestLog(at: .now).allSatisfy { $0.headers == nil })
    }

    @Test("the request log's document numbers are never reused, and the ones no record holds are forgotten past the bound")
    func documentNumbersBounded() {
        let tracker = ResourceLoadTracker()
        let count = ResourceLoadTracker.maximumDocumentNumbers + 50
        for id in 0..<UInt64(count) {
            tracker.handle(sent(id, .document, document: UUID(), mainFrame: false))
            tracker.handle(completed(id))
        }
        let log = tracker.requestLog(at: .now)
        #expect(log.count == ResourceLoadTracker.maximumFinished)
        #expect(log.compactMap(\.document) == Array((count - ResourceLoadTracker.maximumFinished + 1)...count), "numbered in order, none reused")
        #expect(log.map(\.id) == Array((count - ResourceLoadTracker.maximumFinished + 1)...count))
    }

    @Test("a record's loggable address has no query, fragment or credentials")
    func loggableURL() {
        let record = RequestRecord(id: 1, kind: .fetch, method: "GET", url: URL(string: "https://user:pw@example.test:8443/a/b?code=1#x")!,
                                   start: .now, isFromCache: false, isEventStream: false)
        #expect(record.loggableURL == "https://example.test:8443/a/b")
    }

    @Test("the decided request (ofs-1t4.5): every signal, 500 ms of quiet, a 10 s cap, no long-request limit, timers unthrottled")
    func decidedDefaults() {
        let request = SettleRequest.decided
        #expect(request == SettleRequest())
        #expect(SettleRequest.decidedQuietWindow == .milliseconds(500) && SettleRequest.decidedCap == .seconds(10))
        #expect(SettleWait.maximumReadGap == .seconds(1) && SettleWait.minimumReadTime == .seconds(1), "provisional defaults kept with ofs-1t4.5")
        #expect(request.signals == Set(SettleSignal.allCases))
        #expect(request.quietWindow == .milliseconds(500) && request.cap == .seconds(10))
        #expect(request.longRequestLimit == nil && request.unthrottlesTimers && !request.countsQuietBeforeStart)
        #expect(request.remembersPolling, "the polling memory (ofs-5uz.29) amends the decided settle")
        let snapshot = SettleRequest.snapshot()
        #expect(snapshot.cap == .zero && snapshot.countsQuietBeforeStart && !snapshot.unthrottlesTimers && !snapshot.remembersPolling)
    }
}
