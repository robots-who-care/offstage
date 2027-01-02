import AppKit
import Foundation
import MCP
import MCPTools
import OffstageEngine
import SPIGuard
import Testing
import WebKit
@_spi(Check) @testable import WebKitEngine

/// Network quiet (ofs-78w) on the real engine, in hidden tabs on the loopback fixture server only: the page's own fetch and
/// XMLHttpRequest count (the page-world Proxies and the DOM-quiet script's counter), the wait on it and on WebKit's count,
/// its cap, a page with a long poll and an event stream, a polling page, and the tools that use it: navigate (after its
/// settle), read (before it reads) and wait's `loaded`. The list page (`settle-fetched-list.html`) renders its five networks
/// from a request the server answers 1.5 s after the load event.
///
/// Every test ends with the page-policy checks: no visible window, no panel or modal window, the app never active, no beep,
/// and no timer lease left on the tab.
@MainActor
@Suite("Network quiet in hidden tabs", .serialized, .registryIsolated, .timeLimit(.hangBackstop))
struct NetworkQuietPageTests {
    init() {
        _ = NSApplication.shared
        AppKitPatches.suppressAlertBeeps()
    }

    private struct Rig {
        let engine: WebKitEngine
        let session: SessionID
        let tab: TabID
        let view: WKWebView
        let server: FixtureServer
        let caller = CallerIdentity(claudeSessionID: "network-quiet-tests", projectDirectory: nil, connectionID: 1)

        var tabs: NetworkQuietTestTab { NetworkQuietTestTab(target: TabTarget(session: session, tab: tab)) }

        /// The engine's navigate alone: returns at the load event, with no settle.
        func load(_ page: String) async throws {
            _ = try await engine.navigate(tab, to: .url(server.url(page)), timeout: .seconds(15))
        }

        /// The navigate tool: the load, the settle and the wait for the page's data requests.
        func navigate(_ page: String) async throws -> ToolReply {
            try await NavigateTool(engine: engine, tabs: tabs)
                .run(ToolCall(tool: .navigate, arguments: ["url": .string(server.url(page).absoluteString)], caller: caller))
        }

        /// The read tool, as an agent's next call.
        func read() async throws -> ToolReply {
            try await ReadTool(engine: engine, tabs: tabs).run(ToolCall(tool: .read, arguments: [:], caller: caller))
        }

        func wait(_ arguments: [String: Value]) async throws -> ToolReply {
            try await WaitTool(engine: engine, tabs: tabs).run(ToolCall(tool: .wait, arguments: arguments, caller: caller))
        }

        /// The page's text, read by the engine at once: no wait of any kind.
        func text() async throws -> String {
            try await engine.read(tab, as: .text, timeout: .seconds(10)).body
        }

        func evaluate(_ script: String, world: ScriptWorld = .isolated) async throws -> ScriptValue {
            try await engine.evaluate(script, arguments: [:], world: world, in: tab, timeout: .seconds(10))
        }
    }

    private func rig(withoutRequestCount: Bool = false) async throws -> Rig {
        let server = try await FixtureServer.start()
        let engine: WebKitEngine
        let session: SessionID
        let tab: TabID
        if withoutRequestCount {
            // Stubbed in this test's own engine alone, while its tab is made.
            let features = RegistrySwap.ownFeatures()
            engine = WebKitEngine(spiFeatures: features)
            session = try await engine.createSession(SessionOptions(storage: .ephemeral))
            RegistrySwap.stub(disabling: .resourceLoads, in: features)
            #expect(!features.isUsable(.resourceLoads))
            tab = try await engine.openTab(in: session)
            RegistrySwap.restore(features)
        } else {
            engine = WebKitEngine()
            session = try await engine.createSession(SessionOptions(storage: .ephemeral))
            tab = try await engine.openTab(in: session)
        }
        return Rig(engine: engine, session: session, tab: tab, view: try engine.webView(of: tab), server: server)
    }

    private func finish(_ rig: Rig) async {
        try? await rig.engine.closeTab(rig.tab)
        rig.server.stop()
        #expect(NSApp.windows.allSatisfy { !$0.isVisible }, "a window of the test process was visible")
        #expect(!NSApp.windows.contains { $0 is NSPanel }, "a panel was created")
        #expect(NSApp.modalWindow == nil, "a modal window was running")
        #expect(!NSApp.isActive)
        #expect(BeepAttribution.suppressedBeepCount(for: rig.view) == 0, "the page beeped")
        #expect(TimerThrottlingLeases.activeCount(for: rig.view.configuration.preferences) == 0, "a wait's timer lease outlived it")
    }

    private func inline(_ name: String, _ html: String) {
        FixtureServer.inlinePages.withLock { $0[name] = html }
    }

    private static let listed = "fx-list-item Lab"

    /// The DOM-quiet script's reading of the main frame, in Offstage's world (the page's own request count).
    private func requestReading(_ rig: Rig) async throws -> [String: ScriptValue] {
        let value = try await ReaderScript.call("JSON.stringify(globalThis.offstageDOMQuiet.read().requests)", in: rig.view, frame: nil,
                                                world: WebViewFactory.agentWorld, timeout: .seconds(5))
        guard let json = value as? String, let data = json.data(using: .utf8),
              let object = try JSONSerialization.jsonObject(with: data) as? [String: Any] else { return [:] }
        return object.mapValues { ScriptValue(json: $0) }
    }

    // MARK: The page's own count

    @Test("the page's fetch and XMLHttpRequest are counted in Offstage's world while open and stay the page's own: native names, lengths and source text, the same values, and an unhandled failure still reported",
          .runLimit(.minutes(1)))
    func pageCount() async throws {
        let rig = try await rig()
        inline("nq-count.html", """
            <!doctype html><title>count</title><body><p>fx-count</p><script>
            window.__rejections = [];
            addEventListener('unhandledrejection', (e) => __rejections.push(String(e.reason && e.reason.name)));
            </script></body>
            """)
        try await rig.load("nq-count.html")
        let before = try await requestReading(rig)
        #expect(before["openCount"] == .number(0) && before["started"] == .number(0), "the page half was not heard from: \(before)")

        // One fetch and one XMLHttpRequest held open by the server's delay, started from the page's own world.
        _ = try await rig.evaluate("""
            window.__fetched = fetch('/api/delay?ms=1200&tag=nq-fetch').then((r) => r.json());
            const xhr = new XMLHttpRequest();
            xhr.open('GET', '/api/delay?ms=1200&tag=nq-xhr');
            window.__xhr = new Promise((resolve) => { xhr.onload = () => resolve(JSON.parse(xhr.responseText)); });
            xhr.send();
            return true
            """, world: .page)
        let during = try await requestReading(rig)
        #expect(during["openCount"] == .number(2), "\(during)")
        #expect(during["started"] == .number(2), "\(during)")
        let bodies = try await rig.evaluate("return JSON.stringify(await Promise.all([window.__fetched, window.__xhr]))", world: .page)
        #expect(bodies == .string(#"[{"delayed_ms":1200,"tag":"nq-fetch"},{"delayed_ms":1200,"tag":"nq-xhr"}]"#), "\(bodies)")
        let after = try await requestReading(rig)
        #expect(after["openCount"] == .number(0) && after["ended"] == .number(2), "\(after)")

        let shapes = try await rig.evaluate("""
            const native = (f) => /\\[native code\\]/.test(Function.prototype.toString.call(f));
            const p = XMLHttpRequest.prototype;
            return [fetch.name, fetch.length, native(fetch), p.send.name, p.send.length, native(p.send), p.open.name, p.open.length, native(p.open)].join(',')
            """, world: .page)
        #expect(shapes == .string("fetch,1,true,send,0,true,open,2,true"), "\(shapes)")

        // A fetch that fails, with no handler: the page still sees it as unhandled, and the count ends it.
        _ = try await rig.evaluate("fetch('http://127.0.0.1:1/nq-refused'); return true", world: .page)
        var rejections = ScriptValue.null
        for _ in 0..<50 {
            rejections = try await rig.evaluate("return __rejections.join(',')", world: .page)
            if rejections != .string("") { break }
            try await Task.sleep(for: .milliseconds(100))
        }
        #expect(rejections == .string("TypeError"), "the page's unhandled failure: \(rejections)")
        let failed = try await requestReading(rig)
        #expect(failed["openCount"] == .number(0) && failed["ended"] == .number(3), "\(failed)")
        await finish(rig)
    }

    // MARK: The wait

    @Test("a wait right after the load event of the list page is quiet once the page's request has been answered and 500 ms have passed, by both counts; the list is there",
          .runLimit(.minutes(1)))
    func quietReached() async throws {
        let rig = try await rig()
        try await rig.load("settle-fetched-list.html?ms=1500")
        let outcome = try await rig.engine.waitForNetworkQuiet(in: rig.tab, .standard)
        let answered = rig.server.served.last { $0.target.contains("tag=fx-list") }?.answered
        #expect(outcome.isQuiet && outcome.waited, "\(outcome)")
        #expect(outcome.observed == [.requestCount, .pageRequests], "\(outcome)")
        #expect(outcome.elapsed >= .milliseconds(1_500) && outcome.elapsed < .seconds(4), "took \(outcome.elapsed)")
        #expect(answered != nil, "the page's request was never answered")
        #expect(try await rig.text().contains(Self.listed), "the list was not there after the wait")
        print("NETWORK-QUIET quietReached: quiet after \(outcome.elapsed)")
        await finish(rig)
    }

    @Test("a request the server answers after 8 s holds the wait to its cap, which names it by kind; the page is still usable",
          .runLimit(.minutes(1)))
    func capReached() async throws {
        let rig = try await rig()
        try await rig.load("settle-fetched-list.html?ms=8000")
        var request = NetworkQuietRequest.standard
        request.cap = .seconds(2)
        let started = ContinuousClock.now
        let outcome = try await rig.engine.waitForNetworkQuiet(in: rig.tab, request)
        let took = ContinuousClock.now - started
        #expect(outcome.end == .cap && outcome.openRequests == [.init(kind: "fetch", count: 1)] && outcome.polling == nil, "\(outcome)")
        #expect(took >= .seconds(2) && took < .seconds(4), "took \(took)")
        #expect(try await rig.text().contains("fx-list loading"))
        await finish(rig)
    }

    @Test("a page that keeps a long poll and an event stream open still goes quiet: the long poll stops holding at 4 s, the event stream never holds",
          .runLimit(.minutes(1)))
    func longPollAndEventStream() async throws {
        let rig = try await rig()
        try await rig.load("settle-fetched-list.html?ms=300&longpoll=1&events=/events")
        var request = NetworkQuietRequest.standard
        request.cap = .seconds(8)
        let outcome = try await rig.engine.waitForNetworkQuiet(in: rig.tab, request)
        #expect(outcome.isQuiet, "\(outcome)")
        #expect(outcome.elapsed >= .seconds(3) && outcome.elapsed < .seconds(7), "took \(outcome.elapsed)")
        let polls = try await rig.evaluate("return __fixture.get('longpolls_sent') || 0", world: .page)
        #expect(polls == .number(1), "the long poll was sent again: \(polls)")
        #expect(try await rig.text().contains(Self.listed))
        print("NETWORK-QUIET longPollAndEventStream: quiet after \(outcome.elapsed)")
        await finish(rig)
    }

    @Test("a page that polls every 200 ms: the wait reaches its cap and marks the document, the next wait sets the counts aside at once, and a new document ends it",
          .runLimit(.minutes(1)))
    func pollingPage() async throws {
        let rig = try await rig()
        try await rig.load("settle-polling.html")
        var request = NetworkQuietRequest.standard
        request.cap = .seconds(3)
        let first = try await rig.engine.waitForNetworkQuiet(in: rig.tab, request)
        #expect(first.end == .cap && first.polling == .found, "\(first)")
        let second = try await rig.engine.waitForNetworkQuiet(in: rig.tab, request)
        #expect(second.isQuiet && second.polling == .setAside && second.elapsed < .milliseconds(100), "\(second)")
        try await rig.load("settle-polling.html?again=1")
        let third = try await rig.engine.waitForNetworkQuiet(in: rig.tab, request)
        #expect(third.end == .cap && third.polling == .found, "a new document starts over: \(third)")
        await finish(rig)
    }

    // MARK: The tools

    @Test("navigate then read with no wait call returns the list, by the settle's request count; a static page's wait after the settle costs one read",
          .runLimit(.minutes(1)))
    func navigateThenRead() async throws {
        let rig = try await rig()
        let reply = try await rig.navigate("settle-fetched-list.html")
        #expect(!reply.isError && reply.details.last?.hasPrefix("settled in ") == true, "\(reply.details)")
        let read = try await rig.read()
        #expect(read.page?.body?.contains(Self.listed) == true, "the read right after navigate missed the list: \(read.page?.body ?? "-")")
        #expect(read.details.isEmpty, "the read had nothing left to wait for: \(read.details)")

        // A static page: the settle's own window, then one read of the page's count.
        inline("nq-static.html", "<!doctype html><title>static</title><body><p>fx-static</p></body>")
        let started = ContinuousClock.now
        let settled = try await rig.navigate("nq-static.html")
        let took = ContinuousClock.now - started
        let settle = await SettleAfterAction.wait(in: rig.tab, using: rig.engine)
        let data = try #require(try settle.get().dataRequests)
        #expect(data.isQuiet && !data.waited && data.elapsed < .milliseconds(250), "\(data)")
        #expect(settled.details.last?.hasPrefix("settled in ") == true && settled.details.last?.contains("data requests") == false,
                "\(settled.details)")
        print("NETWORK-QUIET navigateThenRead: a static page's navigate took \(took); the wait after a settle \(data.elapsed)")
        await finish(rig)
    }

    @Test("without WebKit's request count the settle runs on load and DOM quiet, and the wait after it holds for the page's own fetch: navigate says so and the read has the list",
          .runLimit(.minutes(1)))
    func withoutRequestCount() async throws {
        let rig = try await rig(withoutRequestCount: true)
        let reply = try await rig.navigate("settle-fetched-list.html")
        let line = reply.details.last ?? ""
        #expect(line.hasPrefix("settled in ") && line.contains(", on the page's load, DOM quiet and its own fetch and XHR calls: the request count is unavailable, including "),
                "\(reply.details)")
        #expect(line.hasSuffix(" for the page's data requests to finish"), "\(line)")
        #expect(try await rig.text().contains(Self.listed), "the list was not there after navigate")

        // XMLHttpRequest too, and the read's own wait after the engine's navigate alone.
        try await rig.load("settle-fetched-list.html?via=xhr&again=1")
        let read = try await rig.read()
        #expect(read.page?.body?.contains(Self.listed) == true, "\(read.page?.body ?? "-")")
        #expect(read.details.last?.hasPrefix("waited ") == true && read.details.last?.hasSuffix(" for the page's data requests to finish, then read it") == true,
                "\(read.details)")
        await finish(rig)
    }

    @Test("the read right after the engine's navigate alone waits for the list and says so; its request still open at the cap is said",
          .runLimit(.minutes(1)))
    func readWaits() async throws {
        let rig = try await rig()
        try await rig.load("settle-fetched-list.html")
        let read = try await rig.read()
        #expect(read.page?.body?.contains(Self.listed) == true, "\(read.page?.body ?? "-")")
        #expect(read.details.last?.hasPrefix("waited ") == true, "\(read.details)")

        // A request slower than the long-request limit: the read waits until it is 4 s old, then says it left it out.
        try await rig.load("settle-fetched-list.html?ms=9000")
        let started = ContinuousClock.now
        let slow = try await rig.read()
        let took = ContinuousClock.now - started
        #expect(slow.page?.body?.contains("fx-list loading") == true)
        let line = slow.details.last ?? ""
        #expect(line.hasPrefix("waited ") && line.hasSuffix(" for the page's data requests to finish, then read it; 1 fetch open longer than 4 s was not waited for"),
                "\(slow.details)")
        #expect(took >= .seconds(3) && took < .seconds(6), "took \(took)")

        // Requests of 3 s, one after another (too slow and too few for a page that polls): the read's cap, with the one open.
        inline("nq-chain.html", """
            <!doctype html><title>chain</title><body><p>fx-chain</p><script>
            const next = () => fetch('/api/delay?ms=3000&tag=nq-chain').then(() => next());
            addEventListener('load', next);
            </script></body>
            """)
        try await rig.load("nq-chain.html")
        let capped = try await rig.read()
        #expect(capped.details.last == "read as it stood: the page's data requests were still open after 5 s (1 fetch). If something is missing, wait with loaded, then read again.",
                "\(capped.details)")
        await finish(rig)
    }

    @Test("a wait right after the load event gives the page the quiet window to start its data requests: a fetch sent 150 ms after the load is waited for; on a static page, and on one that keeps loading images, the wait runs out the window and says nothing",
          .runLimit(.minutes(1)))
    func graceAfterLoad() async throws {
        let rig = try await rig()
        try await rig.load("settle-fetched-list.html?start=150&ms=600")
        let read = try await rig.read()
        #expect(read.page?.body?.contains(Self.listed) == true, "the read missed a fetch sent after the load: \(read.page?.body ?? "-")")
        #expect(read.details.last?.hasPrefix("waited ") == true, "\(read.details)")

        inline("nq-plain.html", "<!doctype html><title>plain</title><body><p>fx-plain</p></body>")
        try await rig.load("nq-plain.html")
        let started = ContinuousClock.now
        let plain = try await rig.read()
        let took = ContinuousClock.now - started
        #expect(plain.page?.body?.contains("fx-plain") == true && plain.details.isEmpty, "\(plain.details)")
        #expect(took < .milliseconds(900), "took \(took): at most the rest of the window after the page's own load")
        print("NETWORK-QUIET graceAfterLoad: a read right after a static page's load took \(took)")

        // A page that keeps loading images (no data request): they do not hold the wait once it has begun.
        inline("nq-pixels.html", """
            <!doctype html><title>pixels</title><body><p>fx-pixels</p><script>
            let n = 0;
            setInterval(() => { new Image().src = '/api/delay?ms=0&tag=nq-pixel-' + (n += 1); }, 150);
            </script></body>
            """)
        try await rig.load("nq-pixels.html")
        let pixelsStarted = ContinuousClock.now
        let pixels = try await rig.read()
        let pixelsTook = ContinuousClock.now - pixelsStarted
        #expect(pixels.details.isEmpty && pixelsTook < .milliseconds(900), "took \(pixelsTook): \(pixels.details)")
        let images = rig.server.served.filter { $0.target.contains("nq-pixel-") }.count
        #expect(images >= 2, "the page loaded \(images) images during the read")
        await finish(rig)
    }

    @Test("wait with loaded alone, and with text, after the engine's navigate alone: met once the list has arrived",
          .runLimit(.minutes(1)))
    func waitLoaded() async throws {
        let rig = try await rig()
        try await rig.load("settle-fetched-list.html")
        let alone = try await rig.wait(["loaded": true])
        #expect(!alone.isError && alone.outcome.hasPrefix("condition met after ") && alone.outcome.hasSuffix(": the page has finished loading its data"),
                "\(alone)")
        #expect(try await rig.text().contains(Self.listed))

        try await rig.load("settle-fetched-list.html?again=1")
        let both = try await rig.wait(["loaded": true, "text": "FX-LIST-ITEM lab"])
        #expect(!both.isError && both.outcome.hasSuffix(": the page has finished loading its data and the text is on the page"), "\(both)")

        try await rig.load("settle-fetched-list.html?ms=9000&again=2")
        let unmet = try await rig.wait(["loaded": true, "timeoutMs": 1_000])
        #expect(unmet.isError && unmet.outcome == "condition not met after 1 s: the page's data requests were still open (1 fetch)", "\(unmet)")
        await finish(rig)
    }
}

/// The tests' only tab, whatever the call names; these calls name no session.
struct NetworkQuietTestTab: TabResolving, SessionNaming {
    let target: TabTarget
    func resolveTab(for caller: CallerIdentity, requested: String?) async throws(EngineError) -> TabTarget { target }
    func nameSession(_ name: SessionName, for caller: CallerIdentity) async throws(EngineError) -> SessionNameChange {
        throw .invalidRequest("these tests name no session")
    }
    func sessionName(for caller: CallerIdentity) async throws(EngineError) -> String? { nil }
}

private extension ScriptValue {
    /// A JSON value as a script value: numbers, strings, booleans, null, arrays and objects.
    init(json: Any) {
        switch json {
        case let number as NSNumber where CFGetTypeID(number) == CFBooleanGetTypeID(): self = .bool(number.boolValue)
        case let number as NSNumber: self = .number(number.doubleValue)
        case let string as String: self = .string(string)
        case let array as [Any]: self = .array(array.map(ScriptValue.init(json:)))
        case let object as [String: Any]: self = .object(object.mapValues(ScriptValue.init(json:)))
        default: self = .null
        }
    }
}
