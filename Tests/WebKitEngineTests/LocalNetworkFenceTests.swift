import AppKit
import Foundation
import MCP
import MCPTools
import Network
import OffstageEngine
import Synchronization
import Testing
import WebKit
@_spi(Check) @testable import WebKitEngine

/// The local network fence in hidden product tabs (ofs-1r4; `LocalNetworkRules`, `LocalNetworkPolicy`).
///
/// No test here may reach a real local address or resolve a `.local` name: on this Mac either raises the Local Network
/// prompt, which must never appear unattended. So the engine runs with a test's targets
/// (`LocalNetworkRules.Targets.testing`): `localhost` counts as local, and loopback neither counts as an allowed target nor
/// exempts its pages. A fixture page on `http://127.0.0.1:<port>` then stands in for a public page, a request to
/// `http://localhost:<port>` for one to a device on the LAN (a refused request would have stayed on this Mac anyway), and
/// the fixture server's log shows which requests arrived. The product's own list is on every view as well and leaves
/// loopback alone (checked with the product targets). Loopback listeners (`LoopbackSink`) count what no fixture log shows:
/// the TCP connection a preconnect opens and the datagrams a WebTransport session sends. WebRTC is checked by configuration
/// only: no test gathers candidates, which could register a multicast DNS name. No window is made and no system event is
/// posted.
@MainActor
@Suite("Local network fence", .serialized, .registryIsolated, .timeLimit(.hangBackstop))
struct LocalNetworkFenceTests {
    init() { _ = NSApplication.shared }

    static let testTargets = LocalNetworkRules.Targets.testing(extra: [.init(name: "test: localhost", host: "localhost")])

    /// The page every test loads: its helpers report what became of each kind of request.
    static let page = #"""
        <!doctype html><title>Local network fence</title><body>
        <form id=post method=post><input name=x value=1></form>
        <script>
        window.__lan = {
          // no-cors: a cross-origin answer still resolves (status 0), so an error means the request was refused.
          fetch: (url) => fetch(url, {cache: 'no-store', mode: 'no-cors'}).then(r => 'status ' + r.status, e => 'error ' + e.name),
          xhr: (url) => new Promise(done => {
            const request = new XMLHttpRequest();
            request.open('GET', url);
            request.onload = () => done('status ' + request.status);
            request.onerror = () => done('error');
            request.send();
          }),
          image: (url) => new Promise(done => {
            const image = new Image();
            image.onload = () => done('load');
            image.onerror = () => done('error');
            image.src = url;
            document.body.append(image);
          }),
          frame: (url) => new Promise(done => {
            const frame = document.createElement('iframe');
            frame.onload = () => done('load');
            frame.src = url;
            document.body.append(frame);
            setTimeout(() => done('no load event'), 2000);
          }),
          socket: (url) => new Promise(done => {
            let socket;
            try { socket = new WebSocket(url); } catch (e) { return done('threw ' + e.name); }
            socket.onopen = () => { done('open'); socket.close(); };
            socket.onerror = () => done('error');
            setTimeout(() => done('timeout'), 3000);
          }),
          post: (url) => { const form = document.getElementById('post'); form.action = url; form.submit(); return 'submitted'; },
          beacon: (url) => navigator.sendBeacon(url, 'x') ? 'queued' : 'not queued',
          worker: (url, transport) => new Promise(done => {
            const code = transport
              ? "onmessage = (e) => { try { const t = new WebTransport(e.data); postMessage('opened'); setTimeout(() => t.close(), 2500); } catch (x) { postMessage('threw ' + x.name); } };"
              : "onmessage = (e) => fetch(e.data, {cache: 'no-store', mode: 'no-cors'})"
                + ".then(r => postMessage('status ' + r.status), x => postMessage('error ' + x.name));";
            const worker = new Worker(URL.createObjectURL(new Blob([code], {type: 'text/javascript'})));
            worker.onmessage = (e) => done(e.data);
            worker.onerror = () => done('worker error');
            worker.postMessage(url);
            setTimeout(() => done('timeout'), 4000);
          }),
          sharedWorker: (url) => new Promise(done => {
            if (typeof SharedWorker !== 'function') return done('absent');
            const code = "onconnect = (c) => { const port = c.ports[0]; port.onmessage = (e) => fetch(e.data, {cache: 'no-store', mode: 'no-cors'})"
              + ".then(r => port.postMessage('status ' + r.status), x => port.postMessage('error ' + x.name)); };";
            const worker = new SharedWorker(URL.createObjectURL(new Blob([code], {type: 'text/javascript'})));
            worker.port.onmessage = (e) => done(e.data);
            worker.onerror = () => done('worker error');
            worker.port.postMessage(url);
            setTimeout(() => done('timeout'), 4000);
          }),
          serviceWorker: async (url) => {
            if (!('serviceWorker' in navigator)) return 'absent';
            await navigator.serviceWorker.register('/lan-sw.js', {scope: '/'});
            const ready = await navigator.serviceWorker.ready;
            return await new Promise(done => {
              navigator.serviceWorker.addEventListener('message', (e) => done(e.data), {once: true});
              ready.active.postMessage(url);
              setTimeout(() => done('timeout'), 4000);
            });
          },
          eventSource: (url) => new Promise(done => {
            const source = new EventSource(url);
            source.onopen = () => { done('open'); source.close(); };
            source.onerror = () => { done('error'); source.close(); };
            setTimeout(() => { done('timeout'); source.close(); }, 3000);
          }),
          preconnect: (url) => {
            const link = document.createElement('link');
            link.rel = 'preconnect';
            link.href = url;
            document.head.append(link);
            return 'added';
          },
          transport: async (url) => {
            if (typeof WebTransport !== 'function') return 'absent';
            let transport;
            try { transport = new WebTransport(url); } catch (e) { return 'threw ' + e.name; }
            const answer = await Promise.race([transport.ready.then(() => 'ready', (e) => 'rejected ' + (e && e.name)),
                                               new Promise(d => setTimeout(() => d('pending'), 2500))]);
            try { transport.close(); } catch (e) {}
            return answer;
          },
          // A peer connection's configuration as WebKit keeps it. Nothing is gathered: no offer, no description, so no
          // candidate, socket or name registration comes of it.
          rtc: (urls, make) => {
            if (typeof RTCPeerConnection !== 'function') return 'absent';
            const connection = (make || ((config) => new RTCPeerConnection(config)))({iceServers: urls.map((u) => ({urls: u, username: 'u', credential: 'c'})), iceTransportPolicy: 'all'});
            const configuration = connection.getConfiguration();
            connection.close();
            return JSON.stringify({policy: configuration.iceTransportPolicy, urls: configuration.iceServers.flatMap((s) => [].concat(s.urls))});
          },
        };
        </script>
        """#

    /// The service worker the page registers (`/lan-sw.js`): it fetches the address each message names and answers how it went.
    static let serviceWorker = #"""
        self.addEventListener('install', () => self.skipWaiting());
        self.addEventListener('activate', (event) => event.waitUntil(self.clients.claim()));
        self.addEventListener('message', (event) => {
          event.waitUntil(fetch(event.data, {cache: 'no-store', mode: 'no-cors'})
            .then((r) => 'status ' + r.status, (e) => 'error ' + e.name)
            .then((answer) => event.source.postMessage(answer)));
        });
        """#

    /// A scratch folder with the service worker script; the page itself is inline (`FixtureServer.inlinePages`).
    static func fixtureDirectory() throws -> URL {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("offstage-lan-fence-\(getpid())", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try Data(serviceWorker.utf8).write(to: folder.appendingPathComponent("lan-sw.js"))
        return folder
    }

    final class Rig {
        let engine: WebKitEngine
        let session: SessionID
        let tab: TabID
        let server: FixtureServer
        let sockets: WebSocketServer

        @MainActor
        static func make(targets: LocalNetworkRules.Targets = LocalNetworkFenceTests.testTargets) async throws -> Rig {
            FixtureServer.inlinePages.withLock { $0["lan-page"] = LocalNetworkFenceTests.page }
            let engine = WebKitEngine()
            engine.localNetwork = targets
            let session = try await engine.createSession(SessionOptions(storage: .ephemeral))
            let tab = try await engine.openTab(in: session)
            return Rig(engine: engine, session: session, tab: tab, server: try await FixtureServer.start(serving: try fixtureDirectory()),
                       sockets: try await WebSocketServer.start())
        }

        private init(engine: WebKitEngine, session: SessionID, tab: TabID, server: FixtureServer, sockets: WebSocketServer) {
            self.engine = engine
            self.session = session
            self.tab = tab
            self.server = server
            self.sockets = sockets
        }

        func stop() {
            server.stop()
            sockets.stop()
        }

        /// The fixture page on 127.0.0.1 (public under the test's targets) or on localhost (local under them).
        func page(onLocal: Bool = false, route: String = "page") -> URL {
            URL(string: "http://\(onLocal ? "localhost" : "127.0.0.1"):\(server.port)/lan-page?route=\(route)")!
        }

        /// A target on the server: `/delay/0` answers `ok` at once.
        func target(_ route: String, local: Bool) -> String {
            "http://\(local ? "localhost" : "127.0.0.1"):\(server.port)/delay/0?route=\(route)"
        }

        func socketURL(local: Bool) -> String {
            "ws://\(local ? "localhost" : "127.0.0.1"):\(sockets.port)/socket"
        }

        @MainActor
        func load(_ url: URL) async throws {
            _ = try await engine.navigate(tab, to: .url(url), timeout: .seconds(15))
        }

        @MainActor
        func view(_ tab: TabID? = nil) throws -> WKWebView { try engine.webView(of: tab ?? self.tab) }

        @MainActor
        func webKitTab(_ tab: TabID? = nil) throws -> WebKitTab { try engine.tab(tab ?? self.tab) }

        /// Runs `window.__lan.<call>` in the page's own world, as the page's own script would, and returns its answer.
        @MainActor
        func call(_ call: String, in tab: TabID? = nil) async throws -> String {
            let result = try await view(tab).callAsyncJavaScript("return await window.__lan.\(call)", arguments: [:], in: nil,
                                                                  contentWorld: .page)
            return result.map { "\($0)" } ?? "null"
        }

        /// The page's own script sets `location.href` to `address`, then the test waits for what follows.
        @MainActor
        func pageNavigates(to address: String) async throws {
            _ = try await view().callAsyncJavaScript("location.href = address", arguments: ["address": address], in: nil, contentWorld: .page)
            try await Task.sleep(for: .milliseconds(1500))
        }

        /// `window.open(address)` from the check's script call (a user gesture, as in PopupTabTests); whether it gave a window.
        @MainActor
        func openWindow(_ address: URL) async throws -> Bool {
            let opened = try await engine.evaluate("return window.open(address) !== null", arguments: ["address": .string(address.absoluteString)],
                                                   in: tab, timeout: .seconds(10))
            return opened == .bool(true)
        }

        /// Whether a request with `route` reached the server.
        func reached(_ route: String) -> Bool {
            server.served.contains { URLComponents(string: $0.target)?.queryItems?.contains { $0.name == "route" && $0.value == route } == true }
        }

        /// JSON text for a string argument.
        static func quoted(_ text: String) -> String {
            String(decoding: (try? JSONEncoder().encode(text)) ?? Data("\"\"".utf8), as: UTF8.self)
        }
    }

    // MARK: Loads the rule list refuses

    @Test("a public page's fetch, XHR, image, frame and WebSocket to a local address are refused and never arrive; its loopback ones work",
          .runLimit(.minutes(1)))
    func subresources() async throws {
        let rig = try await Rig.make()
        defer { rig.stop() }
        try await rig.load(rig.page())

        // Loopback first, so a refusal below is not a server that was not there.
        #expect(try await rig.call("fetch(\(Rig.quoted(rig.target("loop-fetch", local: false))))") == "status 200")
        #expect(try await rig.call("xhr(\(Rig.quoted(rig.target("loop-xhr", local: false))))") == "status 200")
        _ = try await rig.call("image(\(Rig.quoted(rig.target("loop-image", local: false))))")
        _ = try await rig.call("frame(\(Rig.quoted(rig.target("loop-frame", local: false))))")
        #expect(try await rig.call("socket(\(Rig.quoted(rig.socketURL(local: false))))") == "open")
        #expect(rig.sockets.acceptedCount == 1)
        for route in ["loop-fetch", "loop-xhr", "loop-image", "loop-frame"] { #expect(rig.reached(route), "\(route) did not arrive") }

        let fetched = try await rig.call("fetch(\(Rig.quoted(rig.target("lan-fetch", local: true))))")
        #expect(fetched.hasPrefix("error"), "\(fetched)")
        #expect(try await rig.call("xhr(\(Rig.quoted(rig.target("lan-xhr", local: true))))") == "error")
        #expect(try await rig.call("image(\(Rig.quoted(rig.target("lan-image", local: true))))") == "error")
        _ = try await rig.call("frame(\(Rig.quoted(rig.target("lan-frame", local: true))))")
        let socket = try await rig.call("socket(\(Rig.quoted(rig.socketURL(local: true))))")
        #expect(socket != "open", "\(socket)")
        try await Task.sleep(for: .milliseconds(500))
        for route in ["lan-fetch", "lan-xhr", "lan-image", "lan-frame"] { #expect(!rig.reached(route), "\(route) reached the server") }
        #expect(rig.sockets.acceptedCount == 1, "the local WebSocket reached its server")
        let tab = try rig.webKitTab()
        print("LOCAL-NETWORK-RECORD subresources: socket=\(socket) refusals=\(tab.localNetworkRefusals.map(\.rawValue)) "
            + "blockedLoadsReported=\(tab.localNetworkBlockedLoads)")
        // The frame's document load also meets the navigation policy, which refuses it before the list does.
        #expect(tab.localNetworkRefusals.contains(.frame))
    }

    // MARK: Routes beyond fetch

    @Test("a public page's beacon, EventSource and preconnects, and its workers' fetches, to a local address are refused; its loopback ones go out",
          .runLimit(.minutes(1)))
    func otherRoutes() async throws {
        let rig = try await Rig.make()
        defer { rig.stop() }
        let preconnectLoop = try await LoopbackSink.start(udp: false)
        let preconnectLocal = try await LoopbackSink.start(udp: false)
        let headerLoop = try await LoopbackSink.start(udp: false)
        let headerLocal = try await LoopbackSink.start(udp: false)
        defer { [preconnectLoop, preconnectLocal, headerLoop, headerLocal].forEach { $0.stop() } }
        // A preconnect in a Link header, on the public page's own response.
        for (sink, local) in [(headerLoop, false), (headerLocal, true)] {
            let link = "<http://\(local ? "localhost" : "127.0.0.1"):\(sink.port)>; rel=preconnect"
            try await rig.load(URL(string: rig.page(route: "header-\(local)").absoluteString + "&link="
                + (link.addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? ""))!)
        }
        var answers: [String: String] = [:]
        for call in ["beacon", "worker", "sharedWorker", "serviceWorker"] {
            answers["loop-\(call)"] = try await rig.call("\(call)(\(Rig.quoted(rig.target("loop-\(call)", local: false))))")
            answers["lan-\(call)"] = try await rig.call("\(call)(\(Rig.quoted(rig.target("lan-\(call)", local: true))))")
        }
        let events = { (local: Bool, route: String) in "http://\(local ? "localhost" : "127.0.0.1"):\(rig.server.port)/events?route=\(route)" }
        answers["loop-events"] = try await rig.call("eventSource(\(Rig.quoted(events(false, "loop-events"))))")
        answers["lan-events"] = try await rig.call("eventSource(\(Rig.quoted(events(true, "lan-events"))))")
        _ = try await rig.call("preconnect(\(Rig.quoted("http://127.0.0.1:\(preconnectLoop.port)")))")
        _ = try await rig.call("preconnect(\(Rig.quoted("http://localhost:\(preconnectLocal.port)")))")
        try await Task.sleep(for: .milliseconds(1500))
        print("LOCAL-NETWORK-RECORD other routes: \(answers.sorted { $0.key < $1.key }) preconnect=\(preconnectLoop.count)/\(preconnectLocal.count) "
            + "header=\(headerLoop.count)/\(headerLocal.count)")

        #expect(answers["loop-beacon"] == "queued")
        #expect(answers["lan-beacon"] == "not queued")
        for call in ["worker", "sharedWorker", "serviceWorker"] {
            #expect(answers["loop-\(call)"] == "status 200", "\(call): \(answers["loop-\(call)"] ?? "")")
            #expect(answers["lan-\(call)"]?.hasPrefix("error") == true, "\(call): \(answers["lan-\(call)"] ?? "")")
        }
        #expect(answers["loop-events"] == "open")
        #expect(answers["lan-events"] == "error")
        for route in ["beacon", "worker", "sharedWorker", "serviceWorker", "events"] {
            #expect(rig.reached("loop-\(route)"), "loop-\(route) did not arrive")
            #expect(!rig.reached("lan-\(route)"), "lan-\(route) reached the server")
        }
        #expect(preconnectLoop.count >= 1 && headerLoop.count >= 1, "a loopback preconnect did not connect")
        #expect(preconnectLocal.count == 0 && headerLocal.count == 0, "a local preconnect connected")
    }

    @Test("a public page's WebRTC is relay-only without local ICE servers, however it makes one; its WebTransport to a local address is refused",
          .runLimit(.minutes(1)))
    func pageGuard() async throws {
        let rig = try await Rig.make()
        defer { rig.stop() }
        try await rig.load(rig.page())
        // Only configurations: nothing is gathered, so nothing is sent (`rtc` in the page).
        let servers = "['stun:localhost:3478', 'turn:localhost?transport=tcp', 'stun:127.0.0.1:3478']"
        let kept = #"{"policy":"relay","urls":["stun:127.0.0.1:3478"]}"#
        #expect(try await rig.call("rtc(\(servers))") == kept)
        // A new frame's own constructor, the prototype's constructor, and setConfiguration.
        #expect(try await rig.call("rtc(\(servers), (c) => { const f = document.createElement('iframe'); document.body.append(f); "
            + "return new f.contentWindow.RTCPeerConnection(c); })") == kept)
        #expect(try await rig.call("rtc(\(servers), (c) => { const p = new RTCPeerConnection(); const q = new p.constructor(c); p.close(); "
            + "return q; })") == kept)
        #expect(try await rig.call("rtc(\(servers), (c) => { const p = new RTCPeerConnection(); p.setConfiguration(c); return p; })") == kept)
        #expect(try await rig.call("rtc([], (c) => { class Mine extends RTCPeerConnection {} return new Mine(c); })")
            == #"{"policy":"relay","urls":[]}"#)

        let transportLoop = try await LoopbackSink.start(udp: true)
        let transportLocal = try await LoopbackSink.start(udp: true)
        let transportWorker = try await LoopbackSink.start(udp: true)
        defer { [transportLoop, transportLocal, transportWorker].forEach { $0.stop() } }
        let loop = try await rig.call("transport(\(Rig.quoted("https://127.0.0.1:\(transportLoop.port)/")))")
        let local = try await rig.call("transport(\(Rig.quoted("https://localhost:\(transportLocal.port)/")))")
        // A worker's WebTransport is out of the page guard's reach (a documented limit): recorded, not asserted.
        let worker = try await rig.call("worker(\(Rig.quoted("https://localhost:\(transportWorker.port)/")), true)")
        try await Task.sleep(for: .milliseconds(1500))
        print("LOCAL-NETWORK-RECORD page guard: transport loop=\(loop) (\(transportLoop.count) datagrams) local=\(local) "
            + "(\(transportLocal.count)) worker=\(worker) (\(transportWorker.count))")
        #expect(loop != "absent", "this WebKit has no WebTransport")
        #expect(transportLoop.count >= 1, "the loopback session sent nothing, so the refusal below proves nothing")
        #expect(local == "threw SecurityError")
        #expect(transportLocal.count == 0)
    }

    // MARK: Navigations the policy refuses

    @Test("a public page's navigation, form post and new window to a local address are refused; the tab stays on its page",
          .runLimit(.minutes(1)))
    func pageNavigations() async throws {
        let rig = try await Rig.make()
        defer { rig.stop() }
        let publicPage = rig.page()
        try await rig.load(publicPage)
        _ = try await rig.engine.takePageNotices(in: rig.session)

        // A new window (the check's script call is a user gesture, as in PopupTabTests): refused before any tab exists. WebKit
        // checks a window.open address against the rule lists before it asks the UI delegate (whose check is the backstop),
        // so window.open answers null.
        #expect(try await rig.openWindow(rig.page(onLocal: true, route: "lan-popup")) == false)
        try await Task.sleep(for: .milliseconds(1500))
        #expect(!rig.reached("lan-popup"))
        #expect(try await rig.engine.tabs(in: rig.session).count == 1, "a popup tab opened")

        try await rig.pageNavigates(to: rig.page(onLocal: true, route: "lan-nav").absoluteString)
        #expect(!rig.reached("lan-nav"))
        #expect(try rig.view().url == publicPage)

        _ = try await rig.call("post(\(Rig.quoted(rig.target("lan-post", local: true))))")
        try await Task.sleep(for: .milliseconds(1500))
        #expect(!rig.reached("lan-post"))
        #expect(rig.server.served.allSatisfy { $0.method != "POST" }, "a form post reached the server")

        // A redirect of the page's own navigation is asked again, and refused at the local hop.
        let redirect = "/redirect?status=302&to=" + (rig.page(onLocal: true, route: "lan-redirect").absoluteString
            .addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? "")
        try await rig.pageNavigates(to: redirect)
        #expect(rig.server.served.contains { $0.path == "/redirect" }, "the public hop did not arrive")
        #expect(!rig.reached("lan-redirect"))

        let refusals = try rig.webKitTab().localNetworkRefusals
        print("LOCAL-NETWORK-RECORD navigations: refusals=\(refusals.map(\.rawValue))")
        #expect(refusals.filter { $0 == .navigation }.count >= 3, "\(refusals)")

        // One notice for the tab (ofs-4h1): the script's navigation and the redirect hop it started are a script, the post a
        // form, every refusal counted; the window.open the rule list refused first queued nothing.
        let notices = try await rig.engine.takePageNotices(in: rig.session)
        #expect(Self.refusals(in: notices) == [LocalNavigationRefusal(tab: rig.tab, kinds: [.script, .form], count: refusals.count)],
                "\(notices.events)")
    }

    @Test("a public page's link clicks to a local address queue one notice with the count, by link, and reach no server; the click tool's reply carries it (ofs-4h1)",
          .runLimit(.minutes(1)))
    func refusalNotice() async throws {
        let rig = try await Rig.make()
        defer { rig.stop() }
        try await rig.load(rig.page())
        _ = try await rig.engine.takePageNotices(in: rig.session)

        // The page's own script clicks two links: one notice, counted twice.
        for route in ["lan-link-1", "lan-link-2"] {
            let address = rig.page(onLocal: true, route: route).absoluteString
            _ = try await rig.view().callAsyncJavaScript(
                "const a = document.createElement('a'); a.href = address; document.body.append(a); a.click()",
                arguments: ["address": address], in: nil, contentWorld: .page)
            try await Task.sleep(for: .milliseconds(1000))
            #expect(!rig.reached(route))
        }
        let notices = try await rig.engine.takePageNotices(in: rig.session)
        #expect(Self.refusals(in: notices) == [LocalNavigationRefusal(tab: rig.tab, kinds: [.link], count: 2)], "\(notices.events)")
        #expect(try await rig.engine.takePageNotices(in: rig.session).events.isEmpty, "the notice was reported twice")

        // The agent's click through the click tool: the refusal is in that call's own reply, and the way forward is navigate.
        let tool = ClickTool(engine: rig.engine, tabs: FenceTestTab(target: TabTarget(session: rig.session, tab: rig.tab)))
        let caller = CallerIdentity(claudeSessionID: "local-network-fence-tests", projectDirectory: nil, connectionID: 1)
        func click(_ name: String, to address: String) async throws -> ToolReply {
            _ = try await rig.view().callAsyncJavaScript(
                "const a = document.createElement('a'); a.href = address; a.textContent = name; document.body.append(a)",
                arguments: ["address": address, "name": name], in: nil, contentWorld: .page)
            return try await tool.run(ToolCall(tool: .click, arguments: ["text": .string(name)], caller: caller))
        }
        let clicked = try await click("FxLocalConsole", to: rig.page(onLocal: true, route: "lan-tool-link").absoluteString)
        #expect(!clicked.isError, "\(clicked)")
        #expect(clicked.notices.map(\.line) == ["The page on this tab tried to open a local-network address once (by a link), and "
            + "Offstage refused: a public page may not open local addresses on its own. If you mean to go there, use navigate with "
            + "that address."], "\(clicked.notices)")
        #expect(!rig.reached("lan-tool-link"))

        // A link to a public address that redirects to a local one: refused at the local hop, which WebKit asks about with
        // the link's own navigation type, so the notice says a link.
        let redirect = "/redirect?status=302&to=" + (rig.page(onLocal: true, route: "lan-tool-redirect").absoluteString
            .addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? "")
        let redirected = try await click("FxRedirectingConsole", to: redirect)
        print("LOCAL-NETWORK-RECORD redirect hop after a link: \(redirected.notices.map(\.line))")
        #expect(rig.server.served.contains { $0.path == "/redirect" }, "the public hop did not arrive")
        #expect(!rig.reached("lan-tool-redirect"))
        #expect(redirected.notices.count == 1 && redirected.notices.first?.line.contains("once (by a link)") == true, "\(redirected.notices)")
        #expect(try await rig.engine.takePageNotices(in: rig.session).events.isEmpty, "a reply's notice was reported again")
        #expect(try rig.view().url == rig.page())
    }

    /// The local navigation refusals among `notices`.
    static func refusals(in notices: PageNotices) -> [LocalNavigationRefusal] {
        notices.events.compactMap { event -> LocalNavigationRefusal? in
            if case .localNavigationRefused(let refusal) = event { refusal } else { nil }
        }
    }

    @Test("without the rule list, the navigation policy alone refuses a public page's frame and new window to a local address",
          .runLimit(.minutes(1)))
    func policyBackstop() async throws {
        let rig = try await Rig.make()
        defer { rig.stop() }
        let list = try #require(LocalNetworkRules.compiledList(for: Self.testTargets))
        try rig.view().configuration.userContentController.remove(list)
        try await rig.load(rig.page())

        _ = try await rig.call("frame(\(Rig.quoted(rig.target("backstop-frame", local: true))))")
        #expect(try await rig.openWindow(rig.page(onLocal: true, route: "backstop-popup")) == false)
        try await Task.sleep(for: .milliseconds(1500))
        #expect(!rig.reached("backstop-frame") && !rig.reached("backstop-popup"))
        #expect(try await rig.engine.tabs(in: rig.session).count == 1, "a popup tab opened")
        let refusals = try rig.webKitTab().localNetworkRefusals
        #expect(refusals.contains(.frame) && refusals.contains(.newWindow), "\(refusals)")
        // The list's loads are not the policy's: a fetch now goes out, which is why the list is on every view.
        _ = try await rig.call("fetch(\(Rig.quoted(rig.target("backstop-fetch", local: true))))")
        #expect(rig.reached("backstop-fetch"))
    }

    // MARK: What stays as it was

    @Test("the agent's own navigate to a local address works, and that page reaches local addresses as before",
          .runLimit(.minutes(1)))
    func agentNavigation() async throws {
        let rig = try await Rig.make()
        defer { rig.stop() }
        try await rig.load(rig.page())
        try await rig.load(rig.page(onLocal: true, route: "own-nav"))
        #expect(rig.reached("own-nav"))
        #expect(try rig.view().url?.host == "localhost")

        // A local page is exempt: its fetch, frame and WebSocket to local addresses go out.
        #expect(try await rig.call("fetch(\(Rig.quoted(rig.target("exempt-fetch", local: true))))") == "status 200")
        _ = try await rig.call("frame(\(Rig.quoted(rig.target("exempt-frame", local: true))))")
        #expect(try await rig.call("socket(\(Rig.quoted(rig.socketURL(local: true))))") == "open")
        #expect(rig.reached("exempt-fetch") && rig.reached("exempt-frame"))
        // Its WebRTC and WebTransport are left alone too (the page guard).
        #expect(try await rig.call("rtc(['stun:localhost:3478', 'stun:127.0.0.1:3478'])")
            == #"{"policy":"all","urls":["stun:localhost:3478","stun:127.0.0.1:3478"]}"#)
        let transportSink = try await LoopbackSink.start(udp: true)
        defer { transportSink.stop() }
        let transport = try await rig.call("transport(\(Rig.quoted("https://localhost:\(transportSink.port)/")))")
        #expect(transport != "threw SecurityError" && transportSink.count >= 1, "\(transport), \(transportSink.count) datagrams")
        // And its own navigation to another local address.
        try await rig.pageNavigates(to: rig.page(onLocal: true, route: "exempt-nav").absoluteString)
        #expect(rig.reached("exempt-nav"))

        // Back on a public page: the agent's back to the local entry, then a page's own history.back() from a public page.
        try await rig.load(rig.page(route: "public-again"))
        _ = try await rig.engine.navigate(rig.tab, to: .back, timeout: .seconds(15))
        #expect(try rig.view().url?.host == "localhost")
        try await rig.load(rig.page(route: "public-third"))
        _ = try await rig.view().callAsyncJavaScript("history.back()", arguments: [:], in: nil, contentWorld: .page)
        try await Task.sleep(for: .milliseconds(1500))
        #expect(try rig.view().url?.host == "localhost", "a history move to an entry that was allowed is a history move")

        // A public server's redirect of the agent's own navigation is followed (a documented limit).
        let redirect = URL(string: "http://127.0.0.1:\(rig.server.port)/redirect?status=302&to="
            + (rig.page(onLocal: true, route: "own-redirect").absoluteString.addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? ""))!
        try await rig.load(redirect)
        #expect(rig.reached("own-redirect"))
        #expect(try rig.webKitTab().localNetworkRefusals.isEmpty)
    }

    @Test("a local page's popups to a local address open: window.open, and a target=_blank rel=noopener link", .runLimit(.minutes(1)))
    func localPagePopups() async throws {
        let rig = try await Rig.make()
        defer { rig.stop() }
        try await rig.load(rig.page(onLocal: true, route: "opener"))
        #expect(try await rig.openWindow(rig.page(onLocal: true, route: "local-popup-open")))
        // The check's script call is a user gesture, so the link's click opens its window as a person's click would.
        _ = try await rig.engine.evaluate("""
            const link = document.createElement('a');
            link.href = address;
            link.target = '_blank';
            link.rel = 'noopener';
            document.body.append(link);
            link.click();
            return null
            """, arguments: ["address": .string(rig.page(onLocal: true, route: "local-popup-link").absoluteString)], in: rig.tab,
            timeout: .seconds(10))
        let deadline = ContinuousClock.now + .seconds(10)
        while !(rig.reached("local-popup-open") && rig.reached("local-popup-link")), ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(100))
        }
        #expect(rig.reached("local-popup-open"), "window.open's page did not arrive")
        #expect(rig.reached("local-popup-link"), "the noopener link's page did not arrive")
        let tabs = try await rig.engine.tabs(in: rig.session)
        #expect(tabs.count == 3, "\(tabs.count) tabs")
        for info in tabs {
            let tab = try rig.webKitTab(info.tab)
            #expect(tab.localNetworkRefusals.isEmpty, "\(tab.localNetworkRefusals)")
            #expect(try rig.view(info.tab).url?.host == "localhost")
            #expect(try rig.view(info.tab).window == nil)
        }
    }

    @Test("with the product's targets, loopback pages reach 127.0.0.1 and localhost by fetch, frame, WebSocket and navigation",
          .runLimit(.minutes(1)))
    func productLeavesLoopbackAlone() async throws {
        let rig = try await Rig.make(targets: .product)
        defer { rig.stop() }
        try await rig.load(rig.page())
        #expect(try await rig.call("fetch(\(Rig.quoted(rig.target("product-fetch-name", local: true))))") == "status 0", "cross-origin, no-cors")
        #expect(try await rig.call("fetch(\(Rig.quoted(rig.target("product-fetch-address", local: false))))") == "status 200")
        _ = try await rig.call("frame(\(Rig.quoted(rig.target("product-frame", local: true))))")
        #expect(try await rig.call("socket(\(Rig.quoted(rig.socketURL(local: true))))") == "open")
        #expect(try await rig.call("rtc(['stun:localhost:3478', 'stun:127.0.0.1:3478'])")
            == #"{"policy":"all","urls":["stun:localhost:3478","stun:127.0.0.1:3478"]}"#)
        try await rig.pageNavigates(to: rig.page(onLocal: true, route: "product-nav").absoluteString)
        for route in ["product-fetch-name", "product-fetch-address", "product-frame", "product-nav"] {
            #expect(rig.reached(route), "\(route) did not arrive")
        }
        #expect(try rig.webKitTab().localNetworkRefusals.isEmpty)
    }

    // MARK: WebKit's own matching, with no network at all

    /// Serves every load of the `offstagelan:` scheme in the process (a page at `/page`, a 1x1 GIF otherwise) and records
    /// each address it was asked for. Nothing reaches the network or a resolver: a scheme handler's loads never leave the app.
    @MainActor
    final class SchemeRecorder: NSObject, WKURLSchemeHandler {
        static let scheme = "offstagelan"
        private(set) var requested: [String] = []
        private static let gif = Data(base64Encoded: "R0lGODlhAQABAIAAAAAAAP///yH5BAEAAAAALAAAAAABAAEAAAIBRAA7")!
        static let page = #"""
            <!doctype html><title>scheme page</title><script>
            window.__load = (urls) => Promise.all(urls.map((url) => new Promise((done) => {
              const image = new Image();
              image.onload = () => done('load');
              image.onerror = () => done('error');
              image.src = url;
            })));
            </script>
            """#

        func webView(_ webView: WKWebView, start task: any WKURLSchemeTask) {
            guard let url = task.request.url else { return task.didFailWithError(URLError(.badURL)) }
            requested.append(url.absoluteString)
            let isPage = url.path == "/page"
            let body = isPage ? Data(Self.page.utf8) : Self.gif
            task.didReceive(URLResponse(url: url, mimeType: isPage ? "text/html" : "image/gif", expectedContentLength: body.count,
                                        textEncodingName: isPage ? "utf-8" : nil))
            task.didReceive(body)
            task.didFinish()
        }

        func webView(_ webView: WKWebView, stop task: any WKURLSchemeTask) {}
    }

    /// `text` with its scheme replaced by the recorder's, when its host is an IP literal; nil for a name, which this test
    /// leaves to the string checks so that not even a lookup of one could happen.
    static func onScheme(_ text: String) -> String? {
        guard let colon = text.range(of: "://") else { return nil }
        let rewritten = SchemeRecorder.scheme + text[colon.lowerBound...]
        guard let host = URL(string: rewritten)?.host(percentEncoded: false) else { return nil }
        let isLiteral = host.contains(":") || host.allSatisfy { $0.isNumber || $0 == "." }
        return isLiteral ? rewritten : nil
    }

    @Test("WebKit's matching of the product list agrees with the string checks for every IP sample, through a scheme handler",
          .runLimit(.minutes(1)))
    func webKitMatchesIPSamples() async throws {
        _ = try await LocalNetworkRules.list(for: .product).get()
        let recorder = SchemeRecorder()
        let view = try WebViewFactory.makeWebView(dataStore: .nonPersistent(), startsMuted: true,
                                                  prepare: { $0.setURLSchemeHandler(recorder, forURLScheme: SchemeRecorder.scheme) })
        #expect(LocalNetworkRules.isInstalled(on: view.configuration.userContentController))
        // Each address is marked with its own query (`n`), which no url-filter reads, so the handler's record is matched by mark.
        func marked(_ urls: [String], _ prefix: String) -> [String] {
            urls.enumerated().map { "\($0.element)\($0.element.contains("?") ? "&" : "?")n=\(prefix)\($0.offset)" }
        }
        let local = marked(LocalNetworkRulesTests.samples.values.flatMap { $0 }.compactMap(Self.onScheme), "L")
        let others = marked((LocalNetworkRulesTests.notLocal + LocalNetworkRulesTests.loopback + ["http://10.0.0.1:x@8.8.8.8/"])
            .compactMap(Self.onScheme), "O")
        #expect(local.count >= 30 && others.count >= 18, "local \(local.count), others \(others.count)")
        func mark(_ url: String) -> String? { URLComponents(string: url)?.queryItems?.first { $0.name == "n" }?.value }
        var arrived: Set<String> { Set(recorder.requested.compactMap(mark)) }

        func load(_ urls: [String], onPage page: String) async throws -> [String] {
            let navigation = view.load(URLRequest(url: URL(string: page)!))
            #expect(navigation != nil)
            let deadline = ContinuousClock.now + .seconds(5)
            while view.isLoading || view.url?.absoluteString != page, ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(20))
            }
            let result = try await view.callAsyncJavaScript("return await window.__load(urls)", arguments: ["urls": urls], in: nil,
                                                             contentWorld: .page)
            return result as? [String] ?? []
        }

        // A public page: every local sample is refused before the handler hears of it; the rest arrive.
        let publicPage = "\(SchemeRecorder.scheme)://public.example/page"
        let refused = try await load(local, onPage: publicPage)
        #expect(refused == Array(repeating: "error", count: local.count), "\(zip(local, refused).filter { $0.1 != "error" })")
        #expect(arrived.isDisjoint(with: local.compactMap(mark)), "reached: \(recorder.requested.filter { $0.contains("n=L") })")
        let allowed = try await load(others, onPage: publicPage)
        #expect(allowed == Array(repeating: "load", count: others.count), "\(zip(others, allowed).filter { $0.1 != "load" })")
        #expect(Set(others.compactMap(mark)).isSubset(of: arrived), "missing: \(Set(others.compactMap(mark)).subtracting(arrived).sorted())")

        // A local page (the agent navigated there) is exempt: the same local samples arrive.
        let localPage = "\(SchemeRecorder.scheme)://192.168.1.1/page"
        #expect(try await load(local, onPage: localPage) == Array(repeating: "load", count: local.count))
        #expect(Set(local.compactMap(mark)).isSubset(of: arrived))
        #expect(view.window == nil)
    }

    @Test("the product's page guard: a public page's WebRTC is relay-only without local ICE servers; a local page's is left alone",
          .runLimit(.minutes(1)))
    func productPageGuard() async throws {
        let recorder = SchemeRecorder()
        let view = try WebViewFactory.makeWebView(dataStore: .nonPersistent(), startsMuted: true,
                                                  prepare: { $0.setURLSchemeHandler(recorder, forURLScheme: SchemeRecorder.scheme) })
        // Configurations only: nothing is gathered, so no server is ever contacted (the pages come from the scheme handler).
        let local = ["stun:192.168.1.1", "stun:10.0.0.1:3478", "turn:172.16.0.1?transport=tcp", "stun:100.64.0.1", "stun:[fd00::1]:3478",
                     "stun:[fe80::1]", "stun:[::ffff:c0a8:101]", "stun:0xc0a80101", "stun:printer.local", "turn:router:3478",
                     "stun:nas.home.arpa", "turns:169.254.1.1:5349"]
        let others = ["stun:stun.example.com:3478", "turn:192.0.2.1", "stun:[2001:db8::1]", "stun:127.0.0.1", "stun:localhost:3478"]
        func configuration(_ urls: [String], onPage page: String) async throws -> String {
            _ = view.load(URLRequest(url: URL(string: page)!))
            let deadline = ContinuousClock.now + .seconds(5)
            while view.isLoading || view.url?.absoluteString != page, ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(20))
            }
            let result = try await view.callAsyncJavaScript("""
                const connection = new RTCPeerConnection({iceServers: urls.map((u) => ({urls: u, username: 'u', credential: 'c'})),
                                                          iceTransportPolicy: 'all'});
                const configuration = connection.getConfiguration();
                connection.close();
                return JSON.stringify({policy: configuration.iceTransportPolicy, urls: configuration.iceServers.flatMap((s) => [].concat(s.urls))});
                """, arguments: ["urls": urls], in: nil, contentWorld: .page)
            return result as? String ?? ""
        }
        func expected(_ policy: String, _ urls: [String]) -> String {
            let list = urls.map { Rig.quoted($0) }.joined(separator: ",")
            return #"{"policy":""# + policy + #"","urls":["# + list + "]}"
        }
        #expect(try await configuration(local + others, onPage: "\(SchemeRecorder.scheme)://public.example/page") == expected("relay", others))
        #expect(try await configuration(others, onPage: "\(SchemeRecorder.scheme)://192.168.1.1/page") == expected("all", others))
        #expect(view.window == nil)
    }

    // MARK: Installation

    @Test("the product list and page guard are on every view the factory makes: tabs, popups, replacement views and direct ones", .runLimit(.minutes(1)))
    func installedEverywhere() async throws {
        let rig = try await Rig.make(targets: .product)
        defer { rig.stop() }
        #expect(LocalNetworkRules.compiledList(for: .product) != nil, "the engine compiled the list before its first view")
        let tabView = try rig.view()
        #expect(LocalNetworkRules.isInstalled(on: tabView.configuration.userContentController))

        try await rig.load(rig.page())
        let events = try await rig.engine.events(for: rig.session)
        #expect(try await rig.openWindow(rig.page(route: "popup")))
        var popup: TabID?
        for await event in events {
            if case .tabOpened(let opened, _) = event { popup = opened; break }
        }
        let popupView = try rig.view(try #require(popup))
        #expect(popupView.configuration.userContentController !== tabView.configuration.userContentController)
        #expect(LocalNetworkRules.isInstalled(on: popupView.configuration.userContentController))

        let session = try rig.engine.session(rig.session)
        let replacement = try WebViewFactory.makeReplacementWebView(replacing: tabView, startsMuted: true, hosting: .hidden,
                                                                    domPasteGate: session.domPasteGate)
        #expect(LocalNetworkRules.isInstalled(on: replacement.configuration.userContentController))
        #expect(replacement.window == nil)

        let direct = try WebViewFactory.makeWebView(dataStore: .nonPersistent(), startsMuted: true)
        #expect(LocalNetworkRules.isInstalled(on: direct.configuration.userContentController))
        #expect(tabView.window == nil && popupView.window == nil && direct.window == nil)

        // The page guard goes with the list, once per controller, in the page world and every frame.
        for view in [tabView, popupView, replacement, direct] {
            let guards = view.configuration.userContentController.userScripts.filter { $0.source == LocalNetworkPageGuard.productSource }
            #expect(guards.count == 1, "\(guards.count) page guards")
            #expect(guards.first?.injectionTime == .atDocumentStart && guards.first?.isForMainFrameOnly == false)
        }
    }
}

/// A loopback listener that only counts what reaches it: TCP connections (a preconnect opens one and sends nothing), or UDP
/// datagrams (a WebTransport session's first QUIC packet), on 127.0.0.1 and, for UDP, on ::1 at the same port, since WebKit may
/// try `localhost` on either. It never answers.
final class LoopbackSink: Sendable {
    private let listeners: [NWListener]
    private let arrivals = Mutex(0)
    let port: UInt16

    /// Connections (TCP) or first datagrams from a new sender (UDP) so far.
    var count: Int { arrivals.withLock { $0 } }

    static func start(udp: Bool) async throws -> LoopbackSink {
        for _ in 0..<8 {
            let first = try await listen(udp: udp, host: .ipv4(.loopback), port: .any)
            guard let port = first.port else { first.cancel(); continue }
            guard udp else { return LoopbackSink(listeners: [first], port: port.rawValue) }
            guard let second = try? await listen(udp: true, host: .ipv6(.loopback), port: port) else { first.cancel(); continue }
            return LoopbackSink(listeners: [first, second], port: port.rawValue)
        }
        throw URLError(.cannotConnectToHost)
    }

    private static func listen(udp: Bool, host: NWEndpoint.Host, port: NWEndpoint.Port) async throws -> NWListener {
        let parameters: NWParameters = udp ? .udp : .tcp
        parameters.requiredLocalEndpoint = .hostPort(host: host, port: port)
        // Without it the ::1 socket cannot take the port its 127.0.0.1 twin holds (EADDRINUSE).
        parameters.allowLocalEndpointReuse = udp
        let listener = try NWListener(using: parameters)
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
            let resumed = Mutex(false)
            listener.stateUpdateHandler = { state in
                let result: Result<Void, any Error>? = switch state {
                case .ready: .success(())
                case .failed(let error), .waiting(let error): .failure(error)
                default: nil
                }
                guard let result, resumed.withLock({ already in defer { already = true }; return !already }) else { return }
                if case .failure = result { listener.cancel() }
                continuation.resume(with: result)
            }
            listener.newConnectionHandler = { $0.cancel() }
            listener.start(queue: .global())
        }
        return listener
    }

    private init(listeners: [NWListener], port: UInt16) {
        self.listeners = listeners
        self.port = port
        for listener in listeners {
            listener.newConnectionHandler = { [weak self] connection in
                self?.arrivals.withLock { $0 += 1 }
                connection.cancel()
            }
        }
    }

    func stop() { listeners.forEach { $0.cancel() } }
}

/// The fence tests' only tab, whatever a tool call names.
private struct FenceTestTab: TabResolving {
    let target: TabTarget
    func resolveTab(for caller: CallerIdentity, requested: String?) async throws(EngineError) -> TabTarget { target }
}
