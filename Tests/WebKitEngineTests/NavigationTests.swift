import AppKit
import Foundation
import OffstageEngine
import Testing
@_spi(Check) @testable import WebKitEngine

/// Navigation against a real, hidden WKWebView and a loopback server: redirects, HTTP and network
/// errors, history moves, commit-before-finish and URL events. No window is ever created.
@MainActor
@Suite("Navigation waits", .serialized, .registryIsolated, .timeLimit(.hangBackstop))
struct NavigationTests {
    init() { _ = NSApplication.shared }

    /// An engine with one open tab, and a loopback server to navigate it to.
    private func rig() async throws -> (WebKitEngine, LoopbackServer, SessionID, TabID) {
        let engine = WebKitEngine()
        let session = try await engine.createSession(SessionOptions(storage: .ephemeral))
        let tab = try await engine.openTab(in: session)
        return (engine, try await LoopbackServer.start(), session, tab)
    }

    @Test("a redirect chain reports its final URL, status and every hop")
    func redirectChain() async throws {
        let (engine, server, session, tab) = try await rig()
        defer { server.stop() }
        let events = try await engine.events(for: session)

        let outcome = try await engine.navigate(tab, to: .url(server.url("/hop/3")), timeout: .seconds(15))

        #expect(outcome.url == server.url("/final"))
        #expect(outcome.title == "Final")
        #expect(outcome.statusCode == 200)
        #expect(outcome.redirectedFrom == [server.url("/hop/3"), server.url("/hop/2"), server.url("/hop/1")])
        #expect(!outcome.isStillLoading)
        let redirects = await collect(events, until: { $0 == .navigationFinished(tab, url: server.url("/final")) })
        #expect(redirects.filter { if case .redirected = $0 { true } else { false } }.count == 3)
    }

    @Test("a 404 page is reported as an error naming the status and the address")
    func notFound() async throws {
        let (engine, server, session, tab) = try await rig()
        defer { server.stop() }
        let events = try await engine.events(for: session)

        let error = await #expect(throws: EngineError.self) {
            try await engine.navigate(tab, to: .url(server.url("/missing")), timeout: .seconds(15))
        }
        guard case .httpStatus(let status, let url, let message)? = error else { Issue.record("not an httpStatus: \(String(describing: error))"); return }
        #expect(status == 404)
        #expect(url == server.url("/missing"))
        #expect(message.contains("HTTP 404"))
        #expect(message.contains("/missing"))
        let seen = await collect(events, until: { if case .navigationFailed = $0 { true } else { false } })
        #expect(seen.contains { if case .navigationFailed(_, _, let text) = $0 { text.contains("404") } else { false } })
    }

    /// Loopback only: an address nobody answers, not a made-up name, so no name lookup ever leaves the machine (the test
    /// network rule). It goes through the same failure path a name that does not resolve takes.
    @Test("an address nobody answers is reported as a network error naming it")
    func unreachableAddress() async throws {
        let (engine, server, _, tab) = try await rig()
        defer { server.stop() }
        let closed = try await LoopbackServer.start()
        let address = closed.url("/nobody-answers")
        closed.stop()

        let error = await #expect(throws: EngineError.self) {
            try await engine.navigate(tab, to: .url(address), timeout: .seconds(30))
        }
        guard case .navigationFailed(let message)? = error else { Issue.record("not a navigationFailed: \(String(describing: error))"); return }
        #expect(message.contains("NSURLErrorDomain"))
        #expect(message.contains("127.0.0.1:\(closed.port)"))
    }

    @Test("back, forward and reload move through history and report where they land")
    func historyMoves() async throws {
        let (engine, server, _, tab) = try await rig()
        defer { server.stop() }
        _ = try await engine.navigate(tab, to: .url(server.url("/final")), timeout: .seconds(15))
        _ = try await engine.navigate(tab, to: .url(server.url("/second")), timeout: .seconds(15))

        let back = try await engine.navigate(tab, to: .back, timeout: .seconds(15))
        #expect(back.url == server.url("/final") && back.title == "Final")
        let forward = try await engine.navigate(tab, to: .forward, timeout: .seconds(15))
        #expect(forward.url == server.url("/second") && forward.title == "Second")
        let reload = try await engine.navigate(tab, to: .reload, timeout: .seconds(15))
        #expect(reload.url == server.url("/second") && reload.statusCode == 200)
    }

    @Test("going back with no history is a request error, not a wait")
    func backWithoutHistory() async throws {
        let (engine, server, _, tab) = try await rig()
        defer { server.stop() }
        await #expect(throws: EngineError.invalidRequest("cannot go back from a blank tab")) {
            try await engine.navigate(tab, to: .back, timeout: .seconds(5))
        }
    }

    @Test("a page that committed but is still loading resolves on the timeout as still loading")
    func commitWithoutFinish() async throws {
        let (engine, server, _, tab) = try await rig()
        defer { server.stop() }

        let outcome = try await engine.navigate(tab, to: .url(server.url("/images")), timeout: .seconds(2))

        #expect(outcome.isStillLoading)
        #expect(outcome.url == server.url("/images"))
        #expect(outcome.title == "Images")
    }

    @Test("a server that never answers times out")
    func neverAnswers() async throws {
        let (engine, server, _, tab) = try await rig()
        defer { server.stop() }
        let error = await #expect(throws: EngineError.self) {
            try await engine.navigate(tab, to: .url(server.url("/hang")), timeout: .seconds(1))
        }
        #expect(error == .timedOut(operation: "navigation"))
    }

    @Test("a script that changes the history reports the new URL as an event")
    func urlChangeEvent() async throws {
        let (engine, server, session, tab) = try await rig()
        defer { server.stop() }
        _ = try await engine.navigate(tab, to: .url(server.url("/final")), timeout: .seconds(15))
        let events = try await engine.events(for: session)

        _ = try await engine.evaluate("history.pushState(null, '', '/pushed')", arguments: [:], in: tab, timeout: .seconds(5))

        let seen = await collect(events, until: { $0 == .urlChanged(tab, url: server.url("/pushed")) })
        #expect(seen.contains(.urlChanged(tab, url: server.url("/pushed"))))
    }

    @Test("a fragment-only navigation does not hang the wait")
    func fragmentNavigation() async throws {
        let (engine, server, _, tab) = try await rig()
        defer { server.stop() }
        _ = try await engine.navigate(tab, to: .url(server.url("/final")), timeout: .seconds(15))

        let outcome = try await engine.navigate(tab, to: .url(server.url("/final#part")), timeout: .seconds(5))

        #expect(outcome.url?.fragment == "part")
    }

    // MARK: Shapes that end without a normal finish (ofs-28r)

    /// Runs `body` and returns its result with the seconds it took.
    private func timed<T>(_ body: () async throws -> T) async rethrows -> (T, Double) {
        let start = ContinuousClock.now
        let value = try await body()
        return (value, (ContinuousClock.now - start) / .seconds(1))
    }

    /// A move between `pushState` entries loads nothing, so it must end on the same-document path (the URL reaches the
    /// entry's and no load starts within the grace), not wait for a load (ofs-28r). The check is which path ended the
    /// move, not the clock, so load cannot break it (ofs-faf.32; a 2 s wall bound failed once at 4.9 s under load). Each
    /// move returns before its timeout, not still loading, with no status (the same-document path reports none, a load
    /// reports 200). The document is the one the moves started in: a marker the agent world set before them is still
    /// there. And no load event (commit, finish, failure) reached the tab between the move's start and a title change made
    /// after it returned, while its URL change did. A move that waited for a load either runs to its 10 s timeout and
    /// throws (the bug ofs-28r fixed: WebKit calls no delegate method here), or ends through the navigation tracker,
    /// which only ends on a finish or failure: those events, a new document, and here a 404, since the server knows
    /// no `/spa/one`. Elapsed times are printed, not bounded. The grace's length (`WebKitTab.loadStartGracePeriod`) is
    /// deliberately not checked: a longer grace is a tuning change on the same path, not a wait for a load, and checking
    /// it would bring back the wall-clock bound this replaced.
    @Test("back and forward between pushState entries of one document resolve at once")
    func sameDocumentBackForward() async throws {
        let (engine, server, session, tab) = try await rig()
        defer { server.stop() }
        _ = try await engine.navigate(tab, to: .url(server.url("/spa")), timeout: .seconds(15))
        _ = try await engine.evaluate("window.__spaDocument = 'first'; history.pushState(null, '', '/spa/one')", arguments: [:], in: tab, timeout: .seconds(5))
        _ = try await engine.evaluate("history.pushState(null, '', '/spa/two')", arguments: [:], in: tab, timeout: .seconds(5))
        let events = try await engine.events(for: session)

        // The title each move should find: the document's own, then the one the back step set in it.
        for (target, path, title, marker) in [(NavigationTarget.back, "/spa/one", "Spa", "after back"), (.forward, "/spa/two", "after back", "after forward")] {
            let (moved, seconds) = try await timed { try await engine.navigate(tab, to: target, timeout: .seconds(10)) }
            // Everything the move caused up to its return is reported before this title change: the delegate and KVO
            // callbacks run on the main actor in order.
            _ = try await engine.evaluate("document.title = marker; return true", arguments: ["marker": .string(marker)], in: tab, timeout: .seconds(5))
            let seen = await collect(events, until: { $0 == .titleChanged(tab, title: marker) })
            let document = try await engine.evaluate("return window.__spaDocument ?? null", arguments: [:], in: tab, timeout: .seconds(5))
            print("NAVIGATION-RECORD pushState \(target): \(String(format: "%.3f", seconds)) s, status \(String(describing: moved.statusCode)), events \(seen)")

            #expect(moved.url == server.url(path))
            #expect(moved.title == title)
            #expect(!moved.isStillLoading && moved.statusCode == nil && moved.redirectedFrom.isEmpty, "not the same-document path: \(moved)")
            #expect(document == .string("first"), "\(target) replaced the document")
            let loads = seen.filter { event in
                switch event {
                case .navigationCommitted(tab, _), .navigationFinished(tab, _), .navigationFailed(tab, _, _): true
                default: false
                }
            }
            #expect(loads.isEmpty, "\(target) loaded: \(loads)")
            #expect(seen.contains(.urlChanged(tab, url: server.url(path))), "no URL change to \(path): \(seen)")
        }
    }

    @Test("back across a real load still waits for the load")
    func backAcrossDocumentsStillLoads() async throws {
        let (engine, server, _, tab) = try await rig()
        defer { server.stop() }
        _ = try await engine.navigate(tab, to: .url(server.url("/spa")), timeout: .seconds(15))
        _ = try await engine.evaluate("history.pushState(null, '', '/spa/one')", arguments: [:], in: tab, timeout: .seconds(5))
        _ = try await engine.navigate(tab, to: .url(server.url("/second")), timeout: .seconds(15))

        let back = try await engine.navigate(tab, to: .back, timeout: .seconds(10))

        #expect(back.url == server.url("/spa/one"))
        #expect(back.statusCode == 200 || back.title == "Spa")
    }

    @Test("a 204 No Content answer leaves the page where it was and reports the status")
    func noContent() async throws {
        let (engine, server, session, tab) = try await rig()
        defer { server.stop() }
        _ = try await engine.navigate(tab, to: .url(server.url("/final")), timeout: .seconds(15))
        let events = try await engine.events(for: session)

        let (outcome, seconds) = try await timed { try await engine.navigate(tab, to: .url(server.url("/empty")), timeout: .seconds(10)) }

        #expect(outcome.statusCode == 204)
        #expect(outcome.url == server.url("/final"))
        #expect(outcome.title == "Final")
        #expect(seconds < 2, "the 204 took \(seconds) s")
        let after = try await engine.navigate(tab, to: .url(server.url("/second")), timeout: .seconds(15))
        #expect(after.url == server.url("/second"))
        let seen = await collect(events, until: { $0 == .navigationFinished(tab, url: server.url("/second")) })
        #expect(!seen.contains { if case .navigationFailed = $0 { true } else { false } }, "a 204 is not a failure")
    }

    @Test("an attachment is refused as a blocked download, and the tab stays on its page", arguments: ["/file", "/inline-file"])
    func downloadIsBlocked(path: String) async throws {
        let (engine, server, session, tab) = try await rig()
        defer { server.stop() }
        _ = try await engine.navigate(tab, to: .url(server.url("/final")), timeout: .seconds(15))
        let events = try await engine.events(for: session)

        let (error, seconds) = await timed {
            await #expect(throws: EngineError.self) {
                try await engine.navigate(tab, to: .url(server.url(path)), timeout: .seconds(10))
            }
        }

        guard case .downloadBlocked(let url, _, let mimeType)? = error else { Issue.record("not a downloadBlocked: \(String(describing: error))"); return }
        #expect(url == server.url(path))
        #expect(mimeType == "application/octet-stream")
        #expect(seconds < 2, "the download took \(seconds) s")
        let page = try await engine.tabs(in: session).first { $0.tab == tab }
        #expect(page?.url == server.url("/final"))
        let next = try await engine.navigate(tab, to: .url(server.url("/second")), timeout: .seconds(15))
        #expect(next.title == "Second")
        let seen = await collect(events, until: { $0 == .navigationFinished(tab, url: server.url("/second")) })
        #expect(seen.filter { if case .navigationFailed = $0 { true } else { false } }.count == 1, "one failure event, not two")
    }

    // MARK: Events

    /// Reads events until `isLast` matches one (or the stream ends); returns everything read.
    private func collect(_ events: AsyncStream<EngineEvent>, until isLast: @Sendable (EngineEvent) -> Bool) async -> [EngineEvent] {
        var seen: [EngineEvent] = []
        for await event in events {
            seen.append(event)
            if isLast(event) { break }
        }
        return seen
    }
}
