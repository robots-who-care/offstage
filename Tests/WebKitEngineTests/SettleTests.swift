import AppKit
import Foundation
import OffstageEngine
import SPIGuard
import Testing
import WebKit
@_spi(Check) @testable import WebKitEngine

/// The settle signals and wait (ofs-vhe.14) in real hidden tabs, on loopback fixture servers only: the in-flight count
/// against the fixture server's own open requests (overlapping, and across a navigation), DOM quiet in a hidden page
/// and its frames, the stubbed observer, a page that never settles, a busy page, a held dialog, long-lived
/// connections, subframes, navigation and a crash.
///
/// Every test ends with the page-policy checks: no visible window, no panel or modal window, the app never active,
/// no beep. Serialized: the stub test swaps the SPI registry, and the log test captures the process-wide settle log.
@MainActor
@Suite("Settle signals in hidden tabs", .serialized, .registryIsolated, .timeLimit(.hangBackstop))
struct SettleTests {
    init() {
        _ = NSApplication.shared
        AppKitPatches.suppressAlertBeeps()
    }

    private static let window: Duration = .milliseconds(500)

    @MainActor
    private struct Rig {
        let engine: WebKitEngine
        let session: SessionID
        let tab: TabID
        let view: WKWebView
        let server: FixtureServer
        var signals: SettleSignals { try! engine.settleSignals(of: tab) }
    }

    private func rig(server given: FixtureServer? = nil) async throws -> Rig {
        let engine = WebKitEngine()
        let server: FixtureServer
        if let given { server = given } else { server = try await FixtureServer.start() }
        let session = try await engine.createSession(SessionOptions(storage: .ephemeral))
        let tab = try await engine.openTab(in: session)
        return Rig(engine: engine, session: session, tab: tab, view: try engine.webView(of: tab), server: server)
    }

    private func finish(_ rig: Rig, closing: Bool = true) async {
        if closing { try? await rig.engine.closeTab(rig.tab) }
        rig.server.stop()
        #expect(NSApp.windows.allSatisfy { !$0.isVisible }, "a window of the test process was visible")
        #expect(!NSApp.windows.contains { $0 is NSPanel }, "a panel was created")
        #expect(NSApp.modalWindow == nil, "a modal window was running")
        #expect(!NSApp.isActive)
        #expect(BeepAttribution.suppressedBeepCount(for: rig.view) == 0, "the page beeped")
        #expect(TimerThrottlingLeases.activeCount(for: rig.view.configuration.preferences) == 0, "a timer-throttling lease outlived its wait")
    }

    private func load(_ page: String, in rig: Rig) async throws {
        _ = try await rig.engine.navigate(rig.tab, to: .url(rig.server.url(page)), timeout: .seconds(15))
    }

    private func inline(_ name: String, _ html: String) {
        FixtureServer.inlinePages.withLock { $0[name] = html }
    }

    /// Clicks the element from the agent world: the page's own click handler runs.
    private func click(_ id: String, in rig: Rig) async throws {
        _ = try await rig.engine.evaluate("document.getElementById(id).click(); return true", arguments: ["id": .string(id)],
                                          in: rig.tab, timeout: .seconds(5))
    }

    private func number(_ script: String, in rig: Rig) async throws -> Double? {
        guard case .number(let value) = try await rig.engine.evaluate(script, arguments: [:], in: rig.tab, timeout: .seconds(5)) else { return nil }
        return value
    }

    /// A page-world value as JSON (the fixture's `__fixture` state lives there).
    private func pageJSON(_ view: WKWebView, _ expression: String) async -> String? {
        try? await awaitCallback("page value", timeout: .seconds(2)) { (done: @escaping @Sendable (String?) -> Void) in
            view.callAsyncJavaScript("return JSON.stringify(\(expression))", arguments: [:], in: nil, in: .page) { result in
                done((try? result.get()) as? String)
            }
        }
    }

    private func waitUntil(_ timeout: Duration = .seconds(5), _ condition: () -> Bool) async throws {
        let deadline = ContinuousClock.now + timeout
        while !condition(), ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(20)) }
    }

    /// The in-flight count in force at `instant`, from the tracker's history.
    private func count(at instant: ContinuousClock.Instant, in changes: [(at: ContinuousClock.Instant, count: Int)]) -> Int {
        changes.last { $0.at <= instant }?.count ?? 0
    }

    /// A record's address as the server logged it: path and query.
    private func target(of url: URL) -> String { url.path + (url.query.map { "?" + $0 } ?? "") }

    /// The bead's reliability rule (ofs-1t4.4), graced as settle_check.py does: for every request the server held open,
    /// the count must not change to 0 between `grace` after the server took it and `grace` before the server ended it
    /// (answered it, or saw the client give it up). `fromEngineStart` checks from the later of that and the tracker's
    /// own start for the request: the engine learns of a start through the network process, after the server, and in
    /// the full suite other tests can hold the main actor for longer than the grace. Returns the violations.
    private func zeroWhileOpen(_ served: [FixtureServer.ServedRequest], _ records: [RequestRecord],
                               _ changes: [(at: ContinuousClock.Instant, count: Int)], grace: Duration,
                               fromEngineStart: Bool) -> [String] {
        var byTarget: [String: [RequestRecord]] = Dictionary(grouping: records.sorted { $0.start < $1.start }) { target(of: $0.url) }
        var violations: [String] = []
        for request in served.sorted(by: { $0.arrived < $1.arrived }) {
            let record = byTarget[request.target]?.isEmpty == false ? byTarget[request.target]!.removeFirst() : nil
            guard let end = request.ended else {
                violations.append("\(request.target) was still open on the server")
                continue
            }
            var from = request.arrived + grace
            if fromEngineStart, let record { from = max(from, record.start) }
            let until = end - grace
            guard from < until else { continue }
            if count(at: from, in: changes) == 0 && (!fromEngineStart || record != nil) {
                violations.append("\(request.target): 0 at \(from - request.arrived) into it (it ended at \(end - request.arrived))")
            } else if let zero = changes.first(where: { $0.count == 0 && $0.at > from && $0.at < until }) {
                violations.append("\(request.target): 0 at \(zero.at - request.arrived) into it (it ended at \(end - request.arrived))")
            }
        }
        return violations
    }

    // MARK: Network

    /// Every check is ordered by cause, so load cannot break it (ofs-faf.40; the one failure seen was never captured): the
    /// server stamps an answer before writing it (`FixtureServer.ServedRequest.answered`), so the tracker cannot see a
    /// request end before that stamp, and the wait returns at least the window after the tracker saw the last end; the
    /// tracker learns of a start after the server took the request, by however long the main thread takes to hear of
    /// it, so "never 0 while the server holds a request" is checked from the later of the server's arrival and the
    /// tracker's own start, as `overlapThenNavigation` does. The check it replaces read the count at the middle of the
    /// server's interval, which a main thread held for more than half of the 400 ms request (200 ms) would fail with a
    /// correct tracker, as would an answer stamp made late on a busy server thread. A wait that settles before the last
    /// answer plus the window, a count that falls to 0 while a request is open, or a request the tracker ends before the
    /// server answered still fails. Each run prints its timeline (`SETTLE-RECORD delayedXHR`).
    @Test("delayed-XHR fixture: network idle comes only after the last request plus the quiet window, and the count never reads 0 while the server holds a request open",
          .runLimit(.minutes(1)))
    func delayedXHR() async throws {
        let rig = try await rig()
        try await load("xhr.html", in: rig)
        let clicked = ContinuousClock.now
        try await click("go", in: rig)
        let outcome = try await rig.engine.waitForSettle(in: rig.tab, SettleRequest(signals: [.network], quietWindow: Self.window, cap: .seconds(10)))
        let returned = ContinuousClock.now
        let changes = rig.signals.requests.countChanges
        let records = rig.signals.requests.finished.filter { $0.url.path == "/api/delay" }
        let delays = rig.server.served.filter { $0.path == "/api/delay" }
        // The page's own handlers run after the network process reported the ends; polled, not raced.
        var done = await pageJSON(rig.view, "__fixture.get('xhr_done')")
        let doneBy = ContinuousClock.now + .seconds(10)
        while done != "2", ContinuousClock.now < doneBy {
            try await Task.sleep(for: .milliseconds(50))
            done = await pageJSON(rig.view, "__fixture.get('xhr_done')")
        }
        await finish(rig)

        let timeline = Self.timeline(from: clicked, served: delays, records: records, changes: changes, returned: returned, outcome: outcome)
        print("SETTLE-RECORD delayedXHR: \(timeline)")
        #expect(outcome.isSettled && outcome.met == [.network] && outcome.inFlight == 0, "\(timeline)")
        try #require(delays.count == 2, "the fixture made \(delays.count) requests: \(timeline)")
        #expect(delays.allSatisfy { $0.answered != nil }, "the wait returned while the server still held a request open: \(timeline)")
        if let lastAnswer = delays.compactMap(\.answered).max() {
            #expect(returned - lastAnswer >= Self.window, "settled \(returned - lastAnswer) after the last answer: \(timeline)")
        }
        #expect(outcome.metAt[.network]! >= Self.window)
        // The tracker saw both, as XHRs, each ending only after the server began its answer.
        #expect(records.count == 2 && records.allSatisfy { $0.kind == .xmlHTTPRequest && $0.ended == .finished && $0.statusCode == 200 }, "\(timeline)")
        for record in records {
            guard let answered = delays.first(where: { $0.target == target(of: record.url) })?.answered, let end = record.end else { continue }
            #expect(end >= answered, "the tracker ended \(target(of: record.url)) before the server answered it: \(timeline)")
        }
        let violations = zeroWhileOpen(delays, records, changes, grace: .zero, fromEngineStart: true)
        #expect(violations.isEmpty, "the count read 0 while the server held a request open: \(violations); \(timeline)")
        #expect(done == "2", "the page's handlers saw \(done ?? "nothing")")
    }

    /// A settle test's timeline in milliseconds from `origin`: the server's arrivals and answers (or abandonments), the
    /// tracker's starts and ends, the count's changes, and when the wait returned with what, for a failure message that
    /// explains itself.
    private static func timeline(from origin: ContinuousClock.Instant, served: [FixtureServer.ServedRequest], records: [RequestRecord],
                                 changes: [(at: ContinuousClock.Instant, count: Int)], returned: ContinuousClock.Instant,
                                 outcome: SettleOutcome) -> String {
        func ms(_ instant: ContinuousClock.Instant?) -> String {
            guard let instant else { return "-" }
            return String(MainActorLag.milliseconds(instant - origin))
        }
        let server = served.map { "\($0.target) \(ms($0.arrived))..\($0.answered.map { "answered " + ms($0) } ?? $0.abandoned.map { "abandoned " + ms($0) } ?? "open")" }
        let tracker = records.sorted { $0.start < $1.start }.map { record in
            "\(record.url.path)\(record.url.query.map { "?" + $0 } ?? "") \(ms(record.start))..\(ms(record.end)) \(record.ended?.rawValue ?? "open")"
        }
        let counts = changes.filter { $0.at >= origin - .seconds(1) }.map { "\($0.count)@\(ms($0.at))" }
        return "ms from the click: server [\(server.joined(separator: "; "))] tracker [\(tracker.joined(separator: "; "))] "
            + "count [\(counts.joined(separator: " "))] returned \(ms(returned)): reason \(String(describing: outcome.reason)), elapsed \(outcome.elapsed), "
            + "met \(outcome.met.sorted()), metAt \(outcome.metAt), inFlight \(String(describing: outcome.inFlight))"
    }

    /// The old page's request (`tag=left`) is held by the server, never answered (ofs-faf.35): it ends only when the
    /// client gives it up. It used to be answered after 3 s, so the test depended on the next page committing within 3 s
    /// of it; under full-suite load (a main thread held 3.5 s, which the navigation's policy decisions wait for) the
    /// commit came later and the old page got its answer, a test race, not a product one. Now it asserts, with no clock:
    /// the server never answered it and saw the client close it (polled to a deadline: the server notices on its own
    /// thread), and the tracker ended it at the main-frame commit, as the old page's. A page whose request survived the
    /// commit would leave it open on the server (nothing answers it), and a tracker that kept it would hold the network
    /// signal; both still fail. The old bound on when the close came (within 2.5 s of the request) is gone on purpose:
    /// the close is stamped on the server's thread and the commit on the main thread of another process, so any bound
    /// between them is one load can break. A close only at teardown still fails, since the server's log is read before
    /// `finish`; a close late but before the 10 s poll ends passes here, and only the tracker's `.mainFrameCommitted`
    /// end and `after.isSettled` speak for the commit.
    @Test("overlapping requests, then a navigation that leaves one open: the count never reads 0 while the server holds a request, within 50 ms; the old page's request ends when WebKit drops its connection",
          .runLimit(.minutes(1)))
    func overlapThenNavigation() async throws {
        let rig = try await rig()
        rig.server.hold(targetsContaining: "tag=left")
        try await load("settle-overlap.html", in: rig)
        try await click("go", in: rig)
        let overlap = try await rig.engine.waitForSettle(in: rig.tab, SettleRequest(signals: [.network], quietWindow: Self.window, cap: .seconds(15)))
        let overlapReturned = ContinuousClock.now
        #expect(overlap.isSettled && overlap.inFlight == 0, "\(overlap)")
        // The count rose to 3 at most and fell to 0 only once, at the end of the 2.5 s request.
        #expect(overlap.networkChanges.map(\.count).max() == 3 && overlap.networkChanges.dropFirst().filter { $0.count == 0 }.count == 1,
                "\(overlap.networkChanges.map(\.count))")

        let left = ContinuousClock.now
        try await click("leave", in: rig)
        try await waitUntil(.seconds(20)) { rig.server.served.contains { $0.target.contains("tag=early") } }
        let after = try await rig.engine.waitForSettle(in: rig.tab, SettleRequest(signals: [.network], quietWindow: Self.window, cap: .seconds(15)))
        #expect(after.isSettled && after.inFlight == 0, "\(after)")
        try await waitUntil(.seconds(10)) { rig.server.served.contains { $0.target.contains("tag=left") && $0.ended != nil } }
        let tracker = rig.signals.requests
        let changes = tracker.countChanges
        let records = tracker.finished + Array(tracker.open.values)
        let served = rig.server.served
        await finish(rig)

        let delays = served.filter { $0.path == "/api/delay" }
        print("SETTLE-RECORD overlapThenNavigation: after the leave click, " + Self.timeline(from: left, served: delays, records: records, changes: changes,
                                                                                          returned: .now, outcome: after))
        try #require(delays.count == 6, "\(delays.map(\.target))")
        let lastOverlapAnswer = delays.filter { !$0.target.contains("left") && !$0.target.contains("early") }.compactMap(\.answered).max()!
        #expect(overlapReturned - lastOverlapAnswer >= Self.window, "settled \(overlapReturned - lastOverlapAnswer) after the last answer")
        // The page that left gave its request up: WebKit dropped the connection when the next page committed (the server
        // never answers it), and the tracker ended it at that commit, as the old page's.
        let leftRequest = try #require(delays.first { $0.target.contains("left") })
        #expect(leftRequest.answered == nil && leftRequest.abandoned != nil, "\(leftRequest)")
        #expect(records.first { target(of: $0.url).contains("left") }?.ended == .mainFrameCommitted)
        let early = try #require(records.first { target(of: $0.url).contains("early") })
        #expect(early.ended == .finished && early.documentID != nil && early.documentID == records.first { $0.url.query == "early=1" && $0.kind == .document }?.documentID,
                "the early request and its document disagree: \(early)")

        let violations = zeroWhileOpen(served, records, changes, grace: .milliseconds(50), fromEngineStart: true)
        #expect(violations.isEmpty, "\(violations)")
        // The same rule from the server's arrival stamp alone, as settle_check.py applies it at a sitting: reported, not
        // asserted, because in the full suite another test can hold the main actor past the grace.
        let strict = zeroWhileOpen(served, records, changes, grace: .zero, fromEngineStart: false)
        let graced = zeroWhileOpen(served, records, changes, grace: .milliseconds(50), fromEngineStart: false)
        if !strict.isEmpty || !graced.isEmpty { print("overlapThenNavigation: from the server's stamps, strict \(strict); 50 ms grace \(graced)") }
    }

    @Test("a long poll holds the network signal to the cap, which says why; a long-request limit lets it settle", .runLimit(.minutes(1)))
    func longPoll() async throws {
        let rig = try await rig()
        inline("settle-poll.html", "<!doctype html><title>poll</title><body><script>const x = new XMLHttpRequest(); x.open('GET', '/hold'); x.send();</script></body>")
        try await load("settle-poll.html", in: rig)
        try await waitUntil { rig.server.served.contains { $0.path == "/hold" } }

        let capped = try await rig.engine.waitForSettle(in: rig.tab, SettleRequest(quietWindow: Self.window, cap: .seconds(2)))
        #expect(capped.reason == .cap && capped.unmet == [.network] && capped.inFlight == 1, "\(capped)")
        // Upper bounds are loose: in the full suite other tests keep the main actor busy.
        #expect(capped.elapsed >= .seconds(2) && capped.elapsed < .seconds(8), "elapsed \(capped.elapsed)")
        let poll = capped.openRequests.first { $0.kind == "xhr" }
        #expect(poll?.excludedAs == nil && poll?.isLong == false && (poll?.age ?? .zero) >= .seconds(2), "\(capped.openRequests)")

        let limited = try await rig.engine.waitForSettle(in: rig.tab, SettleRequest(quietWindow: Self.window, cap: .seconds(15), longRequestLimit: .seconds(1)))
        #expect(limited.isSettled && limited.inFlight == 1 && limited.openRequests.contains { $0.kind == "xhr" && $0.isLong }, "\(limited)")
        #expect(limited.elapsed >= Self.window && limited.elapsed < .seconds(10), "elapsed \(limited.elapsed)")
        await finish(rig)
    }

    @Test("WebKit reports no end for a fetch the page aborts: it stays counted until the page navigates (a known limit)", .runLimit(.minutes(1)))
    func abortedFetchStaysOpen() async throws {
        let rig = try await rig()
        inline("settle-abort.html", """
            <!doctype html><title>abort</title><body><script>
            const controller = new AbortController();
            fetch('/hold', { signal: controller.signal }).catch(() => { document.title = 'aborted'; });
            setTimeout(() => controller.abort(), 100);
            </script></body>
            """)
        try await load("settle-abort.html", in: rig)
        try await waitUntil { rig.view.title == "aborted" }
        try #require(rig.view.title == "aborted")
        let capped = try await rig.engine.waitForSettle(in: rig.tab, SettleRequest(signals: [.network], quietWindow: Self.window, cap: .seconds(1)))
        #expect(capped.reason == .cap && capped.inFlight == 1 && capped.openRequests.map(\.kind) == ["fetch"], "\(capped)")

        _ = try await rig.engine.navigate(rig.tab, to: .url(rig.server.url("nav-target.html")), timeout: .seconds(10))
        let after = try await rig.engine.waitForSettle(in: rig.tab, SettleRequest(signals: [.network], quietWindow: Self.window, cap: .seconds(5)))
        #expect(after.isSettled && after.inFlight == 0, "\(after)")
        #expect(rig.signals.requests.finished.contains { $0.url.path == "/hold" && $0.ended == .mainFrameCommitted })
        await finish(rig)
    }

    @Test("a navigation ends the old page's open requests, so the count starts again from the new page", .runLimit(.minutes(1)))
    func navigationResets() async throws {
        let rig = try await rig()
        inline("settle-held.html", "<!doctype html><title>held</title><body><script>const x = new XMLHttpRequest(); x.open('GET', '/hold'); x.send();</script></body>")
        try await load("settle-held.html", in: rig)
        try await waitUntil { rig.signals.requests.inFlight == 1 }
        #expect(rig.signals.requests.inFlight == 1)

        _ = try await rig.engine.navigate(rig.tab, to: .url(rig.server.url("nav-target.html")), timeout: .seconds(10))
        let outcome = try await rig.engine.waitForSettle(in: rig.tab, SettleRequest(quietWindow: Self.window, cap: .seconds(5)))
        #expect(outcome.isSettled && outcome.inFlight == 0, "\(outcome)")
        let held = rig.signals.requests.finished.filter { $0.url.path == "/hold" }
        #expect(held.count == 1 && held.first?.ended == .mainFrameCommitted)
        await finish(rig)
    }

    @Test("a web content process crash ends every open request", .runLimit(.minutes(1)))
    func crashEndsAll() async throws {
        let rig = try await rig()
        inline("settle-crash.html", "<!doctype html><title>crash</title><body><script>const x = new XMLHttpRequest(); x.open('GET', '/hold'); x.send();</script></body>")
        try await load("settle-crash.html", in: rig)
        try await waitUntil { rig.signals.requests.inFlight == 1 }
        try #require(rig.signals.requests.inFlight == 1)
        // SIGKILL to this tab's own web content process, as PagePolicyTests does.
        let pid = try SPIWebView(rig.view).webContentProcessIdentifier()
        try #require(pid > 0 && pid != getpid())
        #expect(kill(pid, SIGKILL) == 0)
        try await waitUntil(.seconds(10)) { rig.signals.requests.inFlight == 0 }
        #expect(rig.signals.requests.inFlight == 0)
        #expect(rig.signals.requests.finished.contains { $0.url.path == "/hold" && $0.ended == .processEnded })
        await finish(rig)
    }

    @Test("a server redirect chain is one request, counted once", .runLimit(.minutes(1)))
    func redirectCountedOnce() async throws {
        let engine = WebKitEngine()
        let loopback = try await LoopbackServer.start()
        let fixtures = try await FixtureServer.start()
        let session = try await engine.createSession(SessionOptions(storage: .ephemeral))
        let tab = try await engine.openTab(in: session)
        let signals = try engine.settleSignals(of: tab)
        _ = try await engine.navigate(tab, to: .url(loopback.url("/hop/3")), timeout: .seconds(10))
        let documents = signals.requests.finished.filter { $0.kind == .document }
        #expect(documents.count == 1 && documents.first?.url.path == "/hop/3", "\(documents.map(\.loggableURL))")
        #expect(signals.requests.countChanges.map(\.count).max() == 1)
        loopback.stop()
        await finish(Rig(engine: engine, session: session, tab: tab, view: try engine.webView(of: tab), server: fixtures))
    }

    @Test("requests from a cross-origin subframe are counted", .runLimit(.minutes(1)))
    func subframeRequests() async throws {
        let (first, second) = try await FixtureServer.startPair()
        defer { second.stop() }
        let rig = try await rig(server: first)
        inline("settle-child.html", "<!doctype html><title>child</title><body><script>fetch('/delay/800?child=1')</script></body>")
        inline("settle-parent.html", "<!doctype html><title>parent</title><body><iframe src='http://localhost:\(second.port)/settle-child.html'></iframe></body>")
        try await load("settle-parent.html", in: rig)
        let outcome = try await rig.engine.waitForSettle(in: rig.tab, SettleRequest(signals: [.network], quietWindow: Self.window, cap: .seconds(10)))
        let returned = ContinuousClock.now
        let child = second.served.first { $0.path == "/delay/800" }
        try #require(child?.answered != nil, "the frame made no request")
        #expect(outcome.isSettled)
        #expect(returned - child!.answered! >= Self.window, "settled \(returned - child!.answered!) after the frame's request ended")
        let records = rig.signals.requests.finished
        #expect(records.contains { $0.url.path == "/delay/800" && $0.kind == .fetch && $0.url.host == "localhost" })
        #expect(records.contains { $0.url.path == "/settle-child.html" && $0.kind == .document })
        await finish(rig)
    }

    @Test("an open WebSocket and an event stream do not hold the network signal", .runLimit(.minutes(1)))
    func longLivedConnections() async throws {
        let rig = try await rig()
        let sockets = try await WebSocketServer.start()
        defer { sockets.stop() }
        inline("settle-streams.html", """
            <!doctype html><title>streams</title><body><script>
            const socket = new WebSocket('\(sockets.url)'); socket.onopen = () => socket.send('hello');
            const stream = new EventSource('/events'); stream.onmessage = () => { document.title = 'streaming'; };
            </script></body>
            """)
        try await load("settle-streams.html", in: rig)
        try await waitUntil { sockets.acceptedCount > 0 && rig.view.title == "streaming" }
        try #require(sockets.acceptedCount > 0 && rig.view.title == "streaming", "the socket or the stream never opened")
        let outcome = try await rig.engine.waitForSettle(in: rig.tab, SettleRequest(quietWindow: Self.window, cap: .seconds(5)))
        #expect(outcome.isSettled && outcome.inFlight == 0, "\(outcome)")
        #expect(outcome.openRequests.contains { $0.kind == "other" && $0.excludedAs == .eventStream }, "\(outcome.openRequests)")
        // The resource-load delegate never reports the WebSocket.
        #expect(!rig.signals.requests.finished.contains { $0.url.scheme == "ws" } && !rig.signals.requests.open.values.contains { $0.url.scheme == "ws" })
        await finish(rig)
    }

    // MARK: DOM quiet

    /// Wraps the agent world's `offstageDOMQuiet.read` in a spy that calls the real one and keeps, for each of the
    /// wait's reads, the page's `performance.now()` just after it and the `sinceMs` it answered (`__quietReads`). The
    /// version is the real one's, so `DOMQuietScript.readExpression` uses the spy and installs nothing.
    private static let quietReadSpy = """
        const real = globalThis.offstageDOMQuiet;
        if (!real) return 0;
        const reads = [];
        const read = () => { const reading = real.read(); reads.push([performance.now(), reading.sinceMs]); return reading; };
        Object.defineProperty(globalThis, 'offstageDOMQuiet', { value: Object.freeze({ version: real.version, read }), configurable: true, enumerable: false, writable: false });
        Object.defineProperty(globalThis, '__quietReads', { value: reads, configurable: true });
        return real.version;
        """

    private static func numbers(_ value: ScriptValue) -> [Double] {
        guard case .array(let items) = value else { return [] }
        return items.compactMap { if case .number(let number) = $0 { number } else { nil } }
    }

    /// What it asserts, on the page's own clock (ofs-faf.37): the read the wait settled on had seen the page's fifth and
    /// last change and found the DOM quiet for the window since, so it came at least the window after that change. The
    /// page stamps each change with `performance.now()`; the spy (`quietReadSpy`) stamps each of the wait's reads on the
    /// same clock, and the wait returns right after the read it settles on, so that read is the last. `sinceMs` counts
    /// from the DOM-quiet script's MutationObserver callback, a microtask after the change's own stamp, and the spy
    /// stamps after the real read returns, so `read time - sinceMs` is at or after the stamp of the newest change that
    /// read had seen, and about 300 ms before the fifth change's stamp if it had not seen it. Load moves the page's
    /// timers and the host's reads, never their order on that clock, and a wait that settles before the last change plus
    /// the window still fails: so did the product itself, which judged a fresh read against the host's now, until a
    /// read had to show the window by itself (`readingShowsQuietByItself`). The bound it replaces, `metAt[.dom] >= 1200 ms + window`, was counted from the
    /// wait's start; the click makes the first change before the wait starts, so the bound held only while the host's
    /// gap from the click's return to the wait's start stayed under the page timers' lateness, and a main actor busy
    /// for a few hundred milliseconds there failed it with a correct settle (all five changes seen, quiet for the window;
    /// reproduced by delaying the wait's start). The fixture's premise is changes less than the window apart: a page
    /// timer late enough to leave a gap of the window makes an earlier settle correct, so such a try is printed and the
    /// page loaded again, up to three tries.
    @Test("DOM quiet on a hidden page: changes 300 ms apart hold it until the last change plus the window", .runLimit(.minutes(1)))
    func domQuietAfterBurst() async throws {
        let rig = try await rig()
        inline("settle-burst.html", """
            <!doctype html><title>burst</title><body><button id="go">go</button><div id="log"></div><script>
            go.onclick = () => { let n = 0; const times = []; const tick = () => { const p = document.createElement('p'); p.textContent = 'change ' + (++n);
              times.push(performance.now()); log.append(p); document.body.dataset.n = n; document.body.dataset.times = times.join(','); if (n < 5) setTimeout(tick, 300); }; tick(); };
            </script></body>
            """)
        let window = Double(MainActorLag.milliseconds(Self.window))
        for attempt in 1...3 {
            try await load("settle-burst.html", in: rig)
            guard case .string("hidden") = try await rig.engine.evaluate("return document.visibilityState", arguments: [:], in: rig.tab, timeout: .seconds(5)) else {
                Issue.record("the page is not hidden")
                return
            }
            guard case .number(let version) = try await rig.engine.evaluate(Self.quietReadSpy, arguments: [:], in: rig.tab, timeout: .seconds(5)),
                  Int(version) == DOMQuietScript.version else {
                Issue.record("no DOM-quiet script to wrap")
                return
            }
            try await click("go", in: rig)
            let outcome = try await rig.engine.waitForSettle(in: rig.tab, SettleRequest(signals: [.dom], quietWindow: Self.window, cap: .seconds(10)))
            guard case .array(let readValues) = try await rig.engine.evaluate("return __quietReads", arguments: [:], in: rig.tab, timeout: .seconds(5)) else {
                Issue.record("the spy kept no reads")
                return
            }
            let reads = readValues.map(Self.numbers)
            // The page makes its five changes whatever the wait decided: wait for them before judging the wait.
            var times: [Double] = []
            let changesBy = ContinuousClock.now + .seconds(10)
            repeat {
                times = Self.numbers(try await rig.engine.evaluate("return (document.body.dataset.times || '').split(',').filter(Boolean).map(Number)",
                                                                  arguments: [:], in: rig.tab, timeout: .seconds(5)))
                if times.count < 5 { try await Task.sleep(for: .milliseconds(50)) }
            } while times.count < 5 && ContinuousClock.now < changesBy
            let gaps = zip(times.dropFirst(), times).map { $0 - $1 }
            let last = reads.last ?? []
            print("SETTLE-RECORD domQuietAfterBurst try \(attempt): change gaps \(gaps.map { Int($0.rounded()) }) ms; settled on a read "
                  + "\(last.count == 2 && times.count == 5 ? String(Int((last[0] - times[4]).rounded())) : "?") ms after the last change, quiet "
                  + "\(last.count == 2 ? String(Int(last[1].rounded())) : "?") ms; \(reads.count) reads; metAt \(String(describing: outcome.metAt[.dom])), "
                  + "elapsed \(outcome.elapsed)")
            #expect(outcome.isSettled && outcome.met == [.dom] && outcome.timersUnthrottled, "\(outcome)")
            #expect(outcome.framesRead == 1 && outcome.framesOmitted == 0)
            #expect((outcome.sinceLastMutation ?? .zero) >= Self.window)
            try #require(times.count == 5 && last.count == 2, "changes \(times), last read \(last)")
            if gaps.contains(where: { $0 >= window }) {
                // A page timer ran late enough to leave the DOM quiet for a window: an earlier settle was right. Load again.
                if attempt < 3 { continue }
                Issue.record("the page's timers left a gap of the window on every try: \(gaps)")
                break
            }
            #expect(last[0] - last[1] >= times[4], "the read the wait settled on had not seen the last change: read at \(last[0]), quiet \(last[1]) ms, changes \(times)")
            #expect(last[1] >= window, "the read the wait settled on found the DOM quiet for only \(last[1]) ms")
            break
        }
        await finish(rig)
    }

    /// The rule behind the wait's DOM decision (ofs-faf.37), on readings made by hand: a reading shows quiet only by what
    /// its frames reported on their own clocks, never by time that passed on this side after it. The wait used to judge
    /// a fresh reading against now, so a main thread held between the read's answer and the check counted as quiet: a
    /// 400 ms main-queue job placed there (a temporary change, since reverted) made `domQuietAfterBurst` settle 0.91 s
    /// in, after the second of five changes, on a read that had seen 203 ms of quiet. The first case is that reading.
    @Test("a DOM reading shows quiet only by its frames' own clocks, never by time that passed after it", .runLimit(.minutes(1)))
    func readingShowsQuietByItself() {
        let start = ContinuousClock.now
        let window = Self.window
        func reading(began: Duration, quiet: [Duration]) -> DOMQuietReading {
            let arrived = start + began + .milliseconds(5)
            return DOMQuietReading(began: start + began, at: arrived, lastChange: arrived - quiet.min()!, leastQuiet: quiet.min()!,
                                   framesRead: quiet.count, framesOmitted: 0, failure: nil)
        }
        // 203 ms of quiet, judged 400 ms after it came back: quiet for 608 ms by the old rule, not quiet by the page's word.
        let stale = reading(began: .milliseconds(600), quiet: [.milliseconds(203)])
        let judgedAt = stale.at + .milliseconds(400)
        #expect(judgedAt - stale.lastChange! >= window, "the case no longer reproduces the old rule's mistake")
        #expect(!stale.showsQuiet(for: window, countingFrom: start))
        #expect(reading(began: .milliseconds(600), quiet: [.milliseconds(520)]).showsQuiet(for: window, countingFrom: start))
        // Every frame must show it: the main frame quiet for 2 s, a subframe for 300 ms.
        #expect(!reading(began: .milliseconds(600), quiet: [.seconds(2), .milliseconds(300)]).showsQuiet(for: window, countingFrom: start))
        // Quiet counted from the start: a read that began 100 ms in says nothing about the 400 ms after it, however
        // quiet the page was before; quiet before the start counts only when asked (a snapshot).
        let early = reading(began: .milliseconds(100), quiet: [.seconds(2)])
        #expect(!early.showsQuiet(for: window, countingFrom: start))
        #expect(early.showsQuiet(for: window, countingFrom: nil))
        // A read that could not read the main frame shows nothing.
        let failed = DOMQuietReading(began: start + .seconds(1), at: start + .seconds(1), lastChange: nil, leastQuiet: nil, framesRead: 0,
                                     framesOmitted: 0, failure: .timedOut(operation: "DOM-quiet read"))
        #expect(!failed.showsQuiet(for: window, countingFrom: nil))
    }

    @Test("DOM quiet reads every frame: a cross-origin frame that keeps changing holds it", .runLimit(.minutes(1)))
    func domQuietInSubframe() async throws {
        let (first, second) = try await FixtureServer.startPair()
        defer { second.stop() }
        let rig = try await rig(server: first)
        inline("settle-busy-child.html", """
            <!doctype html><title>busy child</title><body><div id="d"></div><script>
            let n = 0; const tick = () => { d.textContent = String(++n); if (n < 8) setTimeout(tick, 200); }; setTimeout(tick, 200);
            </script></body>
            """)
        inline("settle-quiet-parent.html", "<!doctype html><title>quiet parent</title><body><p>static</p><iframe src='http://localhost:\(second.port)/settle-busy-child.html'></iframe></body>")
        let loadStarted = ContinuousClock.now
        try await load("settle-quiet-parent.html", in: rig)
        let waitStarted = ContinuousClock.now
        let outcome = try await rig.engine.waitForSettle(in: rig.tab, SettleRequest(signals: [.dom], quietWindow: Self.window, cap: .seconds(10)))
        #expect(outcome.isSettled && outcome.framesRead == 2 && outcome.framesOmitted == 0, "\(outcome)")
        // Eight changes 200 ms apart, the first 200 ms after the frame's script ran: the frame was busy for about 1.6 s.
        // The elapsed time counts from the wait's start, which can come long after the frame's script ran (the load
        // returns, and the test resumes behind other suites' main-actor work), so the bound counts from before the load
        // began: the frame cannot have started earlier.
        let sinceLoadStarted = loadStarted.duration(to: waitStarted) + outcome.elapsed
        #expect(sinceLoadStarted >= .milliseconds(1400) + Self.window, "settled after \(outcome.elapsed), \(sinceLoadStarted) after the load began")
        await finish(rig)
    }

    @Test("a page that never goes quiet returns not settled at the cap, with the DOM named", .runLimit(.minutes(1)))
    func neverQuiet() async throws {
        let rig = try await rig()
        inline("settle-ticker.html", "<!doctype html><title>ticker</title><body><div id='d'></div><script>let n = 0; setInterval(() => { d.textContent = String(++n); }, 100);</script></body>")
        try await load("settle-ticker.html", in: rig)
        let outcome = try await rig.engine.waitForSettle(in: rig.tab, SettleRequest(quietWindow: Self.window, cap: .seconds(3)))
        #expect(outcome.reason == .cap && outcome.unmet == [.dom] && outcome.timersUnthrottled, "\(outcome)")
        #expect(outcome.elapsed >= .seconds(3) && outcome.elapsed < .seconds(7), "elapsed \(outcome.elapsed)")
        #expect((outcome.sinceLastMutation ?? .seconds(9)) < Self.window)
        #expect(outcome.met == [.navigation, .network])
        await finish(rig)
    }

    @Test("hidden-page timers run about once a second: with throttling left on, a 100 ms ticker looks quiet between ticks",
          .runLimit(.minutes(1)))
    func throttledTimersLookQuiet() async throws {
        let rig = try await rig()
        inline("settle-ticker2.html", "<!doctype html><title>ticker</title><body><div id='d'></div><script>let n = 0; setInterval(() => { d.textContent = String(++n); }, 100);</script></body>")
        try await load("settle-ticker2.html", in: rig)
        try await Task.sleep(for: .seconds(1))
        let throttled = try await rig.engine.waitForSettle(in: rig.tab, SettleRequest(signals: [.dom], quietWindow: Self.window, cap: .seconds(4),
                                                                                       unthrottlesTimers: false))
        #expect(throttled.isSettled && !throttled.timersUnthrottled, "throttled: \(throttled)")
        let unthrottled = try await rig.engine.waitForSettle(in: rig.tab, SettleRequest(signals: [.dom], quietWindow: Self.window, cap: .seconds(2)))
        #expect(unthrottled.reason == .cap && unthrottled.timersUnthrottled, "unthrottled: \(unthrottled)")
        // The lease restored WebKit's default.
        #expect(SPIConfiguration.isHiddenPageTimerThrottlingEnabled(in: rig.view.configuration.preferences) == true)
        await finish(rig)
    }

    @Test("content a page renders 1.5 s after a click with no request: a 500 ms window settles before it, a 2 s window after it",
          .runLimit(.minutes(1)))
    func delayedContent() async throws {
        let rig = try await rig()
        try await load("delayed.html", in: rig)
        // Up to three tries: in the full suite another test can hold the main actor past the page's 1.5 s, and then
        // the wait sees the content like any later read would. One try that returns in time shows the limit.
        var tries: [(outcome: SettleOutcome, latePresent: Double?)] = []
        for attempt in 0..<3 {
            if attempt > 0 {
                print("delayedContent: try \(attempt + 1) of 3; the last wait took \(tries.last!.outcome.elapsed), past the page's 1.2 s")
                _ = try await rig.engine.navigate(rig.tab, to: .reload, timeout: .seconds(10))
            }
            try await click("reveal", in: rig)
            let short = try await rig.engine.waitForSettle(in: rig.tab, SettleRequest(quietWindow: Self.window, cap: .seconds(10)))
            tries.append((short, try await number("return document.getElementById('late') ? 1 : 0", in: rig)))
            if short.elapsed < .milliseconds(1200) { break }
        }
        let inTime = tries.first { $0.outcome.elapsed < .milliseconds(1200) }
        #expect(inTime?.outcome.isSettled == true, "\(tries.map(\.outcome))")
        #expect(inTime?.latePresent == 0, "the content was already there")

        // The 2 s window settles no sooner than 2 s after the content, which the page renders 1.5 s after its click
        // handler ran: 3.5 s after the click was sent, at least. Counted from the wait's start, as it was, the bound is
        // short by the click's return (3.498 s in a full run, ofs-w0s).
        _ = try await rig.engine.navigate(rig.tab, to: .reload, timeout: .seconds(10))
        let clickSent = ContinuousClock.now
        try await click("reveal", in: rig)
        let long = try await rig.engine.waitForSettle(in: rig.tab, SettleRequest(quietWindow: .seconds(2), cap: .seconds(10)))
        let sinceClick = ContinuousClock.now - clickSent
        let lateAfterLong = try await number("return document.getElementById('late') ? 1 : 0", in: rig)
        #expect(long.isSettled && sinceClick >= .milliseconds(3500) && long.elapsed >= .seconds(2), "\(sinceClick) since the click, \(long)")
        #expect(lateAfterLong == 1, "the content was not there yet")
        await finish(rig)
    }

    // MARK: Ends

    @Test("with the resource-load observer stubbed, settle runs on navigation and DOM, and logs the skip once", .runLimit(.minutes(1)))
    func observerStubbed() async throws {
        let server = try await FixtureServer.start()
        // Stubbed in this test's own engine alone, while its tab is made.
        let features = RegistrySwap.ownFeatures()
        let engine = WebKitEngine(spiFeatures: features)
        let session = try await engine.createSession(SessionOptions(storage: .ephemeral))
        RegistrySwap.stub(disabling: .resourceLoads, in: features)
        #expect(!features.isUsable(.resourceLoads))
        let tab = try await engine.openTab(in: session)
        RegistrySwap.restore(features)
        let rig = Rig(engine: engine, session: session, tab: tab, view: try engine.webView(of: tab), server: server)
        final class Lines { var all: [String] = [] }
        let logged = Lines()
        // The settle log is process-wide, but no other test's tab runs without the observer, so its skip lines are this test's.
        let previousSink = SettleLog.sink
        SettleLog.reset()
        SettleLog.sink = { logged.all.append($0) }
        defer { SettleLog.sink = previousSink }

        try await load("xhr.html", in: rig)
        try await click("go", in: rig)
        let first = try await engine.waitForSettle(in: tab, SettleRequest(quietWindow: Self.window, cap: .seconds(10)))
        let second = try await engine.waitForSettle(in: tab, SettleRequest(quietWindow: Self.window, cap: .seconds(10)))
        for outcome in [first, second] {
            #expect(outcome.isSettled && outcome.met == [.navigation, .dom] && outcome.inFlight == nil, "\(outcome)")
            #expect(outcome.skipped[.network]?.contains("resource-load observer is unavailable") == true, "\(outcome.skipped)")
        }
        let skips = logged.all.filter { $0.contains("without the network signal") }
        #expect(skips.count == 1, "logged: \(logged.all)")
        await finish(rig)
    }

    @Test("with the document information stubbed, loads carry none and a commit ends every open request, as before", .runLimit(.minutes(1)))
    func documentsStubbed() async throws {
        let server = try await FixtureServer.start()
        // Stubbed in this test's own engine alone, while its tab is made.
        let features = RegistrySwap.ownFeatures()
        let engine = WebKitEngine(spiFeatures: features)
        let session = try await engine.createSession(SessionOptions(storage: .ephemeral))
        RegistrySwap.stub(disabling: .resourceLoadDocuments, in: features)
        #expect(!features.isUsable(.resourceLoadDocuments) && features.isUsable(.resourceLoads))
        let tab = try await engine.openTab(in: session)
        RegistrySwap.restore(features)
        let rig = Rig(engine: engine, session: session, tab: tab, view: try engine.webView(of: tab), server: server)
        #expect(rig.signals.requests.isObserving && !rig.signals.requests.readsDocuments)
        inline("settle-held2.html", "<!doctype html><title>held</title><body><script>const x = new XMLHttpRequest(); x.open('GET', '/hold'); x.send();</script></body>")
        try await load("settle-held2.html", in: rig)
        try await waitUntil { rig.signals.requests.inFlight == 1 }
        _ = try await engine.navigate(tab, to: .url(server.url("nav-target.html")), timeout: .seconds(10))
        let outcome = try await engine.waitForSettle(in: tab, SettleRequest(signals: [.network], quietWindow: Self.window, cap: .seconds(5)))
        #expect(outcome.isSettled && outcome.inFlight == 0, "\(outcome)")
        let records = rig.signals.requests.finished
        #expect(records.allSatisfy { $0.documentID == nil && $0.isMainFrame == nil && !$0.keptAcrossCommit })
        #expect(records.first { $0.url.path == "/hold" }?.ended == .mainFrameCommitted)
        await finish(rig)
    }

    @Test("a dialog held when the wait starts, or opened during it, ends the wait at once and names it", .runLimit(.minutes(1)))
    func heldDialog() async throws {
        let rig = try await rig()
        try await load("page-policies.html", in: rig)
        // Opened during the wait: raise() opens a confirm on the page's next turn.
        let started = ContinuousClock.now
        let running = Task { @MainActor in try await rig.engine.waitForSettle(in: rig.tab, SettleRequest(quietWindow: .seconds(5), cap: .seconds(20))) }
        try await Task.sleep(for: .milliseconds(300))
        rig.view.callAsyncJavaScript("raise('confirm', 'fx-settle', null); return true", arguments: [:], in: nil, in: .page, completionHandler: nil)
        let during = try await running.value
        guard case .heldDialog(let dialog) = during.reason else {
            Issue.record("not ended by the dialog: \(during)")
            return
        }
        #expect(dialog.kind == .confirm && dialog.message == "fx-settle" && dialog.tab == rig.tab)
        #expect(ContinuousClock.now - started < .seconds(3))

        // Held when the wait starts: it returns at once.
        let before = ContinuousClock.now
        let atStart = try await rig.engine.waitForSettle(in: rig.tab, .decided)
        #expect(atStart.reason == .heldDialog(dialog) && ContinuousClock.now - before < .seconds(1), "\(atStart)")
        await finish(rig)
    }

    @Test("closing the tab ends the wait at once", .runLimit(.minutes(1)))
    func tabClosed() async throws {
        let rig = try await rig()
        inline("settle-close.html", "<!doctype html><title>close</title><body><script>const x = new XMLHttpRequest(); x.open('GET', '/hold'); x.send();</script></body>")
        try await load("settle-close.html", in: rig)
        let running = Task { @MainActor in try await rig.engine.waitForSettle(in: rig.tab, SettleRequest(cap: .seconds(20))) }
        try await Task.sleep(for: .milliseconds(300))
        let closed = ContinuousClock.now
        try await rig.engine.closeTab(rig.tab)
        let outcome = try await running.value
        #expect(outcome.reason == .tabClosed, "\(outcome)")
        #expect(ContinuousClock.now - closed < .seconds(2))
        await finish(rig, closing: false)
    }

    @Test("a page busy in a long script: DOM reads time out and the outcome says so; closing the tab during a read ends the wait at once",
          .runLimit(.minutes(1)))
    func busyPageReads() async throws {
        let rig = try await rig()
        inline("settle-busy.html", "<!doctype html><title>busy</title><body><div id='d'></div></body>")
        try await load("settle-busy.html", in: rig)
        // The page's main thread busy from its next turn (a hidden page's timer can take a second to fire) for up to 30 s:
        // from then on a DOM read waits for its 2 s timeout. The page tells the server just before its loop starts, so the
        // test knows the page is busy, and when it began. It used to run 8 s and be found busy by a 300 ms evaluate timing
        // out; in a full run other tests held the main actor for seconds, so that evaluate could time out before the loop
        // began, or the loop could end during the wait, which then met DOM quiet (ofs-w0s: SettleTests.swift:729-730, a
        // 12 s wait for a 3 s cap with one read and no failure, passing alone). Every 250 ms the loop asks the server again,
        // synchronously (the page stays busy: a synchronous request runs no other task), and ends once the server is gone
        // (`finish` stops it), so a page left busy does not spin its process on after the test.
        let busyScript = """
            setTimeout(() => {
              const ask = (what) => { const x = new XMLHttpRequest(); x.open('GET', '/delay/0?busy=' + what, false); x.send(); };
              ask('start');
              const t = performance.now();
              let last = t;
              while (performance.now() - t < 30000) {
                if (performance.now() - last < 250) continue;
                last = performance.now();
                try { ask('tick'); } catch (error) { break; }
              }
            }, 100);
            return true
            """
        _ = try await rig.engine.evaluate(busyScript, arguments: [:], in: rig.tab, timeout: .seconds(5))
        let busySince = { rig.server.served.first { $0.target.contains("busy=start") }?.arrived }
        let deadline = ContinuousClock.now + .seconds(20)
        while busySince() == nil, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(20)) }
        let busyStart = try #require(busySince(), "the page's busy loop never began")
        let capped = try await rig.engine.waitForSettle(in: rig.tab, SettleRequest(signals: [.dom], quietWindow: Self.window, cap: .seconds(3)))
        // The loop runs 30 s; a wait that ended past that could have read a free page, which is not this test's case.
        try #require(ContinuousClock.now - busyStart < .seconds(29), "the wait ended \(ContinuousClock.now - busyStart) after the page went busy")
        #expect(capped.reason == .cap && capped.unmet == [.dom], "\(capped)")
        #expect(capped.domReadFailures >= 1 && capped.lastDOMReadFailure == .timedOut && capped.sinceLastMutation == nil, "\(capped)")

        // Still busy: the next wait's first read hangs, and the close ends the wait without waiting it out. The time to
        // return is counted less the main actor's lag over it (`MainActorLag`): the return is a main-actor job.
        let running = Task { @MainActor in try await rig.engine.waitForSettle(in: rig.tab, SettleRequest(signals: [.dom], cap: .seconds(20))) }
        try await Task.sleep(for: .milliseconds(500))
        let closed = ContinuousClock.now
        let lag = MainActorLag()
        try await rig.engine.closeTab(rig.tab)
        let outcome = try await running.value
        let delay = ContinuousClock.now - closed
        let held = lag.stop().total
        #expect(outcome.reason == .tabClosed, "\(outcome)")
        #expect(delay - held < .seconds(1), "returned \(delay) after the close, \(held) of it the main actor's lag")
        #expect(ContinuousClock.now - busyStart < .seconds(29), "the page was still busy at the close")
        await finish(rig, closing: false)
    }

    @Test("a snapshot reads the signals without waiting", .runLimit(.minutes(1)))
    func snapshot() async throws {
        let rig = try await rig()
        inline("settle-still.html", "<!doctype html><title>still</title><body><p>nothing moves</p></body>")
        try await load("settle-still.html", in: rig)
        try await Task.sleep(for: .seconds(1))
        let quiet = try await rig.engine.waitForSettle(in: rig.tab, .snapshot())
        #expect(quiet.isSettled && quiet.elapsed < .milliseconds(1500), "\(quiet)")

        inline("settle-ticker3.html", "<!doctype html><title>ticker</title><body><div id='d'></div><script>let n = 0; setInterval(() => { d.textContent = String(++n); }, 50);</script></body>")
        try await load("settle-ticker3.html", in: rig)
        try await Task.sleep(for: .milliseconds(2500))
        let busy = try await rig.engine.waitForSettle(in: rig.tab, .snapshot(signals: [.dom], quietWindow: .seconds(2)))
        #expect(busy.reason == .cap && busy.unmet == [.dom] && busy.elapsed < .milliseconds(1500), "\(busy)")
        await finish(rig)
    }

    @Test("the DOM-quiet script's version matches its Swift side, and it is installed in the agent world only", .runLimit(.minutes(1)))
    func scriptWorld() async throws {
        let rig = try await rig()
        inline("settle-world.html", "<!doctype html><title>world</title><body></body>")
        try await load("settle-world.html", in: rig)
        guard case .number(let version) = try await rig.engine.evaluate("return offstageDOMQuiet.version", arguments: [:], in: rig.tab, timeout: .seconds(5)) else {
            Issue.record("no DOM-quiet script in the agent world")
            return
        }
        #expect(Int(version) == DOMQuietScript.version)
        #expect(await pageJSON(rig.view, "typeof offstageDOMQuiet") == "\"undefined\"")
        #expect(DOMQuietScript.source.contains("const VERSION = \(DOMQuietScript.version);"))
        await finish(rig)
    }
}
