import AppKit
import Foundation
import ObjectiveC
import SPIGuard
import Testing
import WebKit
@testable import WebKitEngine

/// What WebKit lets Offstage refuse of a hidden page's write requests (POST, PUT, PATCH, DELETE), route by route: the
/// measurements behind the read-only switch (ofs-5uz.31, for ofs-5uz.32). Opt-in, because it asserts almost nothing about
/// the product: `OFFSTAGE_SPIKE_WRITES=1 scripts/swiftpm.zsh test --filter WriteBlockingSpikeTests`. Each route prints one
/// `write-spike:` JSON line; each pass starts with a `write-spike-pass:` line.
///
/// Every request is made by the page's own script. `WriteFixture` writes `route.html`, `route.js`, `worker.js`, `sw.js` and
/// `sink` to a scratch folder, served by two loopback `FixtureServer`s (`127.0.0.1:<port>` and `localhost:<port + 1>`, two
/// origins). The test loads `route.html` and calls the page's `window.__route.run(name)` in the page world, as a click would
/// start the page's own code; an `auto` route runs on the page's load with no call at all. A route's evidence is what
/// reached the servers (method, path, tag), what the navigation delegate, the popup hook, the guarded resource-load
/// observer (`network.resource-loads`) and WebKit's private content-rule-list callback saw, and what the page's call answered.
///
/// Passes, each on a fresh hidden product web view (`WebViewFactory`, windowless) on its own non-persistent store, fenced to
/// loopback (`WriteFixture.fenceRules`), with `javaScriptCanOpenWindowsAutomatically` on so a script's popup reaches the popup hook:
/// - `observe`: nothing refused;
/// - `rule-list`: a content rule list with `request-method` triggers for POST, PUT, PATCH and DELETE;
/// - `navigation-policy`: the navigation delegate and the popup hook refuse every navigation that is not GET or HEAD;
/// - `rule-list-subresource`: `request-method` with a subresource `resource-type`, and in capitals;
/// - `rule-types`: `resource-type` triggers for `websocket` and `ping`;
/// - `rule-fetch-type`, `rule-other-type`: `resource-type` `fetch` or `other` with no method, a wholesale block;
/// - `page-wrapper`, `isolated-wrapper`: a document-start script that wraps the page's request APIs, in the page world and
///   in an isolated world, and the ways a page gets around it;
/// - `scripts-off`: `allowsContentJavaScript` off for every navigation;
/// - `features-off`, `features-off-live`: WebKit feature flags for the request APIs off, before the view exists or on the live view;
/// - `combined`: the navigation refusal, the method, type and `other` rule lists, the page-world wrapper and the feature flags at once;
/// and `liveSwitch`, which adds the rule lists and the page-world wrapper to a page that is already open, with a socket, a
/// worker and a service worker started before, then turns feature flags off on the live view.
@MainActor
@Suite("Write blocking (spike, ofs-5uz.31)", .serialized,
       .enabled(if: ProcessInfo.processInfo.environment["OFFSTAGE_SPIKE_WRITES"] == "1"), .registryIsolated, .timeLimit(.hangBackstop))
struct WriteBlockingSpikeTests {
    init() {
        _ = NSApplication.shared
        AppKitPatches.suppressAlertBeeps()
    }

    @Test("this WebKit: how the request-method trigger parses, and the private callbacks a refusal could use", .runLimit(.minutes(1)))
    func capabilities() async throws {
        let store = try WriteFixture.ruleStore()
        var variants: [[String: Any]] = []
        for (index, variant) in WriteFixture.triggerVariants.enumerated() {
            do {
                let list = try await store.compileContentRuleList(forIdentifier: "write-spike-variant-\(index)", encodedContentRuleList: variant.rules)
                variants.append(["variant": variant.label, "compiled": list != nil])
            } catch {
                let nsError = error as NSError
                let reason = (nsError.userInfo[NSUnderlyingErrorKey] as? NSError)?.localizedDescription
                    ?? nsError.localizedFailureReason ?? nsError.userInfo[NSHelpAnchorErrorKey] as? String
                variants.append(["variant": variant.label, "compiled": false, "error": "\(nsError.domain) \(nsError.code)",
                                 "reason": reason ?? NSNull()])
            }
        }
        let navigationPrivate = WriteRuntime.protocolMethods("WKNavigationDelegatePrivate")
        let keywords = ["contentRuleList", "Redirect", "Form", "decidePolicy", "willSend", "Request"]
        let navigationMethods = (navigationPrivate["methods"] as? [String] ?? []).filter { name in keywords.contains { name.contains($0) } }
        WriteRecord.print("write-spike-capabilities", [
            "environment": WriteRecord.environment(),
            "ruleListTriggers": variants,
            "resourceLoadDelegate": WriteRuntime.protocolMethods("_WKResourceLoadDelegate"),
            "navigationDelegatePrivate": ["present": navigationPrivate["present"] ?? false, "matchingMethods": navigationMethods],
            "formDelegate": WriteRuntime.protocolMethods("_WKFormDelegate"),
            "contentRuleListActionProperties": WriteRuntime.classProperties("_WKContentRuleListAction"),
            "navigationActionIsRedirect": WKNavigationAction.instancesRespond(to: NSSelectorFromString("_isRedirect")),
            "featureFlags": WriteRuntime.featureKeys().filter { key in WriteRuntime.featureKeywords.contains { key.contains($0) } },
        ])
        let post = variants.first { $0["variant"] as? String == "request-method post" }
        #expect(post?["compiled"] != nil, "the request-method variant was not tried")
    }

    @Test("every route with nothing refused: what the hooks see, and that every write reaches the server", .runLimit(.minutes(5)))
    func observe() async throws {
        let rig = try await WriteRig.make(pass: "observe", setup: WriteSetup())
        let records = await rig.run(WriteRoute.all)
        let control = records.first { $0["route"] as? String == "fetch-post" }
        #expect(control?["writeReachedServer"] as? Bool == true, "the fixture's own POST did not arrive: \(String(describing: control))")
        await rig.finish()
    }

    @Test("a content rule list with request-method triggers for POST, PUT, PATCH and DELETE", .runLimit(.minutes(5)))
    func ruleList() async throws {
        let rig = try await WriteRig.make(pass: "rule-list", setup: WriteSetup(rules: [.methods]))
        let records = await rig.run(WriteRoute.all)
        let control = records.first { $0["route"] as? String == "fetch-get" }
        #expect(control?["requestReachedServer"] as? Bool == true, "a GET did not arrive under the method rules: \(String(describing: control))")
        await rig.finish()
    }

    @Test("the navigation delegate and the popup hook refusing every navigation that is not GET or HEAD", .runLimit(.minutes(5)))
    func navigationPolicy() async throws {
        let rig = try await WriteRig.make(pass: "navigation-policy", setup: WriteSetup(refusesWriteNavigations: true))
        _ = await rig.run(WriteRoute.all)
        await rig.finish()
    }

    @Test("resource-type triggers for websocket and ping", .runLimit(.minutes(2)))
    func ruleListTypes() async throws {
        let rig = try await WriteRig.make(pass: "rule-types", setup: WriteSetup(rules: [.types]))
        _ = await rig.run(WriteRoute.named(["fetch-get", "fetch-post", "beacon", "a-ping", "websocket"]))
        await rig.finish()
    }

    @Test("request-method with a subresource resource-type, and in capitals", .runLimit(.minutes(2)))
    func ruleListSubresources() async throws {
        let rig = try await WriteRig.make(pass: "rule-list-subresource", setup: WriteSetup(rules: [.subresourceMethods]))
        _ = await rig.run(WriteRoute.named(["fetch-get", "fetch-post", "xhr-post", "fetch-post-keepalive", "beacon", "a-ping", "worker-post", "form-post"]))
        await rig.finish()
    }

    @Test("resource-type fetch and other with no method: what a wholesale block takes", .runLimit(.minutes(2)))
    func ruleListWholesale() async throws {
        let routes = WriteRoute.named(["fetch-get", "fetch-post", "xhr-get", "xhr-post", "beacon", "worker-post", "sw-own-post", "sw-get-to-post"])
        for (pass, set) in [("rule-fetch-type", WriteFixture.RuleSet.fetchType), ("rule-other-type", .otherType)] {
            let rig = try await WriteRig.make(pass: pass, setup: WriteSetup(rules: [set]))
            _ = await rig.run(routes)
            await rig.finish()
        }
    }

    @Test("WebKit feature flags off: service workers, beacons, WebSocket, WebTransport, WebRTC, shared workers", .runLimit(.minutes(2)))
    func featuresOff() async throws {
        let flags = ["ServiceWorkersEnabled", "BeaconAPIEnabled", "WebSocketEnabled", "WebTransportEnabled", "PeerConnectionEnabled", "SharedWorkerEnabled"]
        let routes = WriteRoute.named(["apis", "fetch-get", "beacon", "websocket", "worker-post", "sw-own-post", "sw-get-to-post"])
        for (pass, live) in [("features-off", false), ("features-off-live", true)] {
            let rig = try await WriteRig.make(pass: pass, setup: WriteSetup(featuresOff: flags, featuresOffLive: live))
            _ = await rig.run(routes)
            await rig.finish()
        }
    }

    @Test("every layer together, as proposed for the read-only switch: what still gets through", .runLimit(.minutes(5)))
    func combined() async throws {
        let setup = WriteSetup(refusesWriteNavigations: true, rules: [.methods, .types, .otherType], wrapperWorld: .page,
                               featuresOff: ["ServiceWorkersEnabled", "BeaconAPIEnabled", "WebTransportEnabled", "PeerConnectionEnabled",
                                             "SharedWorkerEnabled"])
        let rig = try await WriteRig.make(pass: "combined", setup: setup)
        let records = await rig.run(WriteRoute.all + WriteRoute.named(["delete-fetch", "srcdoc-frame-post", "data-frame-post"]))
        _ = await rig.agentPost("agent-page-world-post", world: .page)
        _ = await rig.agentPost("agent-isolated-world-post", world: WebViewFactory.evaluateWorld)
        let control = records.first { $0["route"] as? String == "fetch-get" }
        #expect(control?["requestReachedServer"] as? Bool == true, "a GET did not arrive with every layer on: \(String(describing: control))")
        await rig.finish()
    }

    @Test("a wrapper of the page's request APIs in the page world, and how a page gets around it", .runLimit(.minutes(3)))
    func pageWrapper() async throws {
        let rig = try await WriteRig.make(pass: "page-wrapper", setup: WriteSetup(wrapperWorld: .page))
        _ = await rig.run(WriteRoute.named(["fetch-get", "fetch-post", "xhr-post", "beacon", "websocket", "form-post", "frame-form-post-cross-origin",
                                            "iframe-pristine-fetch", "iframe-pristine-submit", "delete-fetch", "srcdoc-frame-post", "data-frame-post",
                                            "worker-post", "sw-own-post", "sw-get-to-post"]))
        _ = await rig.agentPost("agent-page-world-post", world: .page)
        _ = await rig.agentPost("agent-isolated-world-post", world: WebViewFactory.evaluateWorld)
        await rig.finish()
    }

    @Test("the same wrapper in an isolated world, where the page's APIs are not the ones it wraps", .runLimit(.minutes(2)))
    func isolatedWrapper() async throws {
        let rig = try await WriteRig.make(pass: "isolated-wrapper", setup: WriteSetup(wrapperWorld: .world(name: "offstage-write-spike-wrapper")))
        _ = await rig.run(WriteRoute.named(["fetch-get", "fetch-post", "xhr-post", "beacon", "form-post"]))
        await rig.finish()
    }

    @Test("page JavaScript off for every navigation", .runLimit(.minutes(2)))
    func scriptsOff() async throws {
        let rig = try await WriteRig.make(pass: "scripts-off", setup: WriteSetup(scriptsOff: true))
        _ = await rig.run([WriteRoute("autopost", action: "form-post", auto: true), WriteRoute("auto-fetch-post", action: "fetch-post", auto: true),
                           WriteRoute("auto-beacon", action: "beacon", auto: true), WriteRoute("fetch-post")])
        await rig.finish()
    }

    @Test("rule lists added to a page that is already open: its next requests, and the socket, worker and service worker it already had",
          .runLimit(.minutes(3)))
    func liveSwitch() async throws {
        let rig = try await WriteRig.make(pass: "live-switch", setup: WriteSetup())
        let loaded = await rig.load(rig.routePage(tag: "live-switch.page"))
        try #require(loaded, "the route page did not load")
        var steps: [[String: Any]] = []
        for action in ["fetch-post", "ws-open", "worker-start", "sw-start"] {
            steps.append(await rig.step("before.\(action)", action: action))
        }
        let lists = [try await WriteFixture.ruleList(.methods), try await WriteFixture.ruleList(.types)]
        lists.forEach { rig.view.configuration.userContentController.add($0) }
        // The page-world wrapper too: a user script added now reaches only the next document.
        rig.view.configuration.userContentController.addUserScript(
            WKUserScript(source: WriteFixture.wrapper, injectionTime: .atDocumentStart, forMainFrameOnly: false, in: .page))
        for action in ["fetch-get", "fetch-post", "fetch-delete", "xhr-post", "beacon", "ws-send", "websocket", "worker-post", "sw-own-post", "sw-get-to-post"] {
            steps.append(await rig.step("on.\(action)", action: action))
        }
        rig.view.configuration.userContentController.removeAllContentRuleLists()
        rig.view.configuration.userContentController.add(try await WriteFixture.ruleList(.fence))
        steps.append(await rig.step("removed.fetch-post", action: "fetch-post"))
        lists.forEach { rig.view.configuration.userContentController.add($0) }
        steps.append(await rig.step("on-again.form-post", action: "form-post"))
        // Feature flags flipped on the live view: the open document keeps its APIs; the next one loses them, and a service
        // worker registered before no longer answers its requests.
        for name in ["ServiceWorkersEnabled", "BeaconAPIEnabled", "WebSocketEnabled", "WebTransportEnabled", "PeerConnectionEnabled", "SharedWorkerEnabled"] {
            _ = WriteRuntime.setFeature(name, enabled: false, in: rig.view.configuration.preferences)
        }
        steps.append(await rig.step("flags-off.apis", action: "apis"))
        let reloaded = await rig.load(rig.routePage(tag: "live-switch.reloaded"))
        #expect(reloaded, "the route page did not load again")
        steps.append(await rig.step("flags-off-reloaded.apis", action: "apis"))
        steps.append(await rig.step("flags-off-reloaded.sw-relay-get", action: "sw-relay-get"))
        let before = steps.first { $0["route"] as? String == "before.fetch-post" }
        #expect(before?["writeReachedServer"] as? Bool == true, "the POST before the switch did not arrive: \(String(describing: before))")
        await rig.finish()
    }
}

// MARK: - Routes and setups

/// One write route: the `route.js` action the page runs, and how long to wait for what it sends.
struct WriteRoute: Sendable {
    let name: String
    let action: String
    /// Loaded with `auto=1`: the page runs the action on its own load, with no call from the test.
    let auto: Bool
    /// How long after the page's answer to keep collecting (a beacon, a keepalive fetch or a ping lands after it).
    let linger: Duration

    init(_ name: String, action: String? = nil, auto: Bool = false, linger: Duration = .milliseconds(1200)) {
        self.name = name
        self.action = action ?? name
        self.auto = auto
        self.linger = linger
    }

    /// Every route, the service-worker routes last: once a service worker controls the origin, every later page load goes
    /// through it.
    static let all: [WriteRoute] = [
        "apis", "fetch-get", "fetch-head", "fetch-post", "fetch-put", "fetch-patch", "fetch-delete", "fetch-post-cross-origin",
        "fetch-post-keepalive", "fetch-post-307", "fetch-post-303", "fetch-get-307",
        "xhr-get", "xhr-post", "xhr-put", "xhr-patch", "xhr-delete",
        "beacon", "a-ping", "websocket", "worker-post",
        "form-get", "form-post", "form-post-cross-origin", "form-post-blank", "form-post-into-frame", "frame-form-post",
        "frame-form-post-cross-origin", "form-post-307", "form-post-303", "nav-get-307",
    ].map { WriteRoute($0) } + [WriteRoute("autopost", action: "form-post", auto: true)] + [
        "iframe-pristine-fetch", "iframe-pristine-submit", "sw-own-post", "sw-get-to-post", "sw-passthrough-post",
    ].map { WriteRoute($0) }

    static func named(_ names: [String]) -> [WriteRoute] {
        names.map { name in all.first { $0.name == name } ?? WriteRoute(name) }
    }
}

struct WriteSetup {
    var refusesWriteNavigations = false
    /// Rule lists on top of the loopback fence.
    var rules: [WriteFixture.RuleSet] = []
    var wrapperWorld: WKContentWorld?
    var scriptsOff = false
    /// WebKit feature flags turned off: on the configuration before the view exists, or on the live view's preferences.
    var featuresOff: [String] = []
    var featuresOffLive = false
}

// MARK: - Rig

/// One pass: two loopback servers on one scratch folder, a WebSocket echo server, and a hidden product web view with the
/// pass's rule lists, wrapper and delegate.
@MainActor
final class WriteRig {
    let pass: String
    let site: FixtureServer
    let peer: FixtureServer
    let sockets: WebSocketServer
    let probe: WriteProbe
    let view: WKWebView
    private(set) var loads: [ResourceLoadEvent] = []
    private var observer: ResourceLoadObserver?
    private var observerProblem: String?

    private init(pass: String, site: FixtureServer, peer: FixtureServer, sockets: WebSocketServer, probe: WriteProbe, view: WKWebView) {
        self.pass = pass
        self.site = site
        self.peer = peer
        self.sockets = sockets
        self.probe = probe
        self.view = view
    }

    static func make(pass: String, setup: WriteSetup) async throws -> WriteRig {
        let (site, peer) = try await FixtureServer.startPair(serving: try WriteFixture.directory())
        let sockets = try await WebSocketServer.start()
        let view: WKWebView
        var features: [String: Any] = [:]
        if !setup.featuresOff.isEmpty, !setup.featuresOffLive {
            let configuration = WebViewFactory.makeConfiguration(dataStore: .nonPersistent(), startsMuted: true)
            for name in setup.featuresOff { features["\(name) set"] = WriteRuntime.setFeature(name, enabled: false, in: configuration.preferences) }
            // The popup path is the factory's way to build a view from a configuration it is given, with every protection a tab gets.
            view = try WebViewFactory.makePopupWebView(configuration: configuration, startsMuted: true)
        } else {
            view = try WebViewFactory.makeWebView(dataStore: .nonPersistent(), startsMuted: true)
            for name in setup.featuresOff { features["\(name) set"] = WriteRuntime.setFeature(name, enabled: false, in: view.configuration.preferences) }
        }
        for name in setup.featuresOff {
            features["\(name) enabled"] = WriteRuntime.isFeatureEnabled(name, in: view.configuration.preferences).map { $0 as Any } ?? NSNull()
        }
        // The configuration's preferences object is the view's own, so this reaches the live page: a script's popup then
        // reaches the popup hook. The product keeps it off, so there a popup needs a user gesture first.
        view.configuration.preferences.javaScriptCanOpenWindowsAutomatically = true
        var lists = [try await WriteFixture.ruleList(.fence)]
        for set in setup.rules { lists.append(try await WriteFixture.ruleList(set)) }
        lists.forEach { view.configuration.userContentController.add($0) }
        if let world = setup.wrapperWorld {
            view.configuration.userContentController.addUserScript(
                WKUserScript(source: WriteFixture.wrapper, injectionTime: .atDocumentStart, forMainFrameOnly: false, in: world))
        }
        let probe = WriteProbe(refusesWrites: setup.refusesWriteNavigations, scriptsOff: setup.scriptsOff, popupRuleLists: lists)
        probe.tab = view
        view.navigationDelegate = probe
        view.uiDelegate = probe
        let rig = WriteRig(pass: pass, site: site, peer: peer, sockets: sockets, probe: probe, view: view)
        let observer = ResourceLoadObserver { [weak rig] event in rig?.loads.append(event) }
        do {
            try SPIWebView(view).setResourceLoadObserver(observer)
            rig.observer = observer
        } catch {
            rig.observerProblem = "\(error)"
        }
        WriteRecord.print("write-spike-pass", [
            "pass": pass, "environment": WriteRecord.environment(), "resourceLoadObserver": rig.observerProblem ?? "installed",
            "rules": setup.rules.map(\.rawValue), "refusesWriteNavigations": setup.refusesWriteNavigations,
            "wrapper": setup.wrapperWorld.map { $0 == .page ? "page world" : "isolated world" } ?? "none", "scriptsOff": setup.scriptsOff,
            "featuresOff": features, "featuresOffLive": setup.featuresOffLive,
        ])
        return rig
    }

    var peerOrigin: String { "http://localhost:\(peer.port)" }

    func routePage(tag: String, auto action: String? = nil) -> URL {
        var query = "tag=\(Self.escape(tag))&peer=\(Self.escape(peerOrigin))&ws=\(Self.escape(sockets.url))"
        if let action { query += "&do=\(Self.escape(action))&auto=1" }
        return site.url("route.html?" + query)
    }

    /// Loads `url` and waits for that navigation to finish or fail.
    func load(_ url: URL) async -> Bool {
        (try? await awaitCallback("write-spike load", timeout: .seconds(15)) { (done: @escaping @Sendable (Bool) -> Void) in
            probe.finish = done
            probe.expected = view.load(URLRequest(url: url))
        }) ?? false
    }

    /// Runs the page's `window.__route.run(action, tag)` in the page world; the page's answer as JSON text, or why there was none.
    func call(_ action: String, tag: String?, timeout: Duration = .seconds(10)) async -> String {
        await script("if (!window.__route) return 'no page script'; return JSON.stringify(await window.__route.run(name, tag));",
                     arguments: ["name": action, "tag": tag.map { $0 as Any } ?? NSNull()], world: .page, timeout: timeout)
    }

    /// A function body in `world` of the main frame; its string answer, or why there was none.
    func script(_ body: String, arguments: [String: Any], world: WKContentWorld, timeout: Duration = .seconds(10)) async -> String {
        do {
            return try await awaitCallback("write-spike script", timeout: timeout) { (done: @escaping @Sendable (String) -> Void) in
                view.callAsyncJavaScript(body, arguments: arguments, in: nil, in: world) { result in
                    switch result {
                    case .success(let value): done(value as? String ?? String(describing: value))
                    case .failure(let error):
                        let nsError = error as NSError
                        done("call failed: \(nsError.localizedDescription) \(nsError.userInfo["WKJavaScriptExceptionMessage"] as? String ?? "")")
                    }
                }
            }
        } catch {
            return "call timed out"
        }
    }

    /// A POST the agent's own script makes (as the evaluate tool would) in `world`, on a fresh route page.
    func agentPost(_ name: String, world: WKContentWorld) async -> [String: Any] {
        let tag = "\(pass).\(name)"
        let mark = Mark(self)
        let loaded = await load(routePage(tag: tag))
        let body = """
            try { const r = await fetch(url, {method: 'POST', body: 'field=write'}); return JSON.stringify({status: r.status}); }
            catch (e) { return JSON.stringify({error: String(e)}); }
            """
        let answer = await script(body, arguments: ["url": site.url("sink?tag=\(tag)").absoluteString], world: world)
        try? await Task.sleep(for: .milliseconds(1200))
        return record(name, tag: tag, since: mark, extra: ["pageLoaded": loaded, "page": answer])
    }

    /// Every route on a fresh load of the route page, one record each.
    func run(_ routes: [WriteRoute]) async -> [[String: Any]] {
        var records: [[String: Any]] = []
        for route in routes {
            let tag = "\(pass).\(route.name)"
            let mark = Mark(self)
            let loaded = await load(routePage(tag: tag, auto: route.auto ? route.action : nil))
            var answer = "not called: the page runs it on load"
            if !route.auto { answer = await call(route.action, tag: nil) }
            try? await Task.sleep(for: route.linger)
            records.append(record(route.name, tag: tag, since: mark, extra: ["pageLoaded": loaded, "page": answer]))
        }
        return records
    }

    /// One action in the page already open, under its own tag.
    func step(_ name: String, action: String) async -> [String: Any] {
        let tag = "\(pass).\(name)"
        let mark = Mark(self)
        let answer = await call(action, tag: tag)
        try? await Task.sleep(for: .milliseconds(1200))
        return record(name, tag: tag, since: mark, extra: ["page": answer])
    }

    struct Mark {
        let site: Int, peer: Int, loads: Int, navigations: Int, popups: Int, actions: Int, redirects: Int, sockets: Int

        @MainActor init(_ rig: WriteRig) {
            site = rig.site.served.count
            peer = rig.peer.served.count
            loads = rig.loads.count
            navigations = rig.probe.navigations.count
            popups = rig.probe.popups.count
            actions = rig.probe.ruleActions.count
            redirects = rig.probe.serverRedirects.count
            sockets = rig.sockets.acceptedCount
        }
    }

    private func record(_ name: String, tag: String, since mark: Mark, extra: [String: Any]) -> [String: Any] {
        func tagged(_ url: String) -> Bool { url.contains(tag) && !url.contains("/route.html") }
        func hits(_ server: FixtureServer, _ label: String, from: Int) -> [[String: Any]] {
            server.served.dropFirst(from).filter { $0.target.contains(tag) && $0.path != "/route.html" }.map { served in
                ["server": label, "method": served.method, "path": served.path, "target": served.target,
                 "contentLength": served.contentLength.map { $0 as Any } ?? NSNull()]
            }
        }
        let server = hits(site, "site", from: mark.site) + hits(peer, "peer", from: mark.peer)
        let writes = server.filter { WriteProbe.isWrite($0["method"] as? String) }
        let loadEvents: [[String: Any]] = loads.dropFirst(mark.loads).filter { tagged($0.url.absoluteString) }.map { event in
            let phase: String = switch event.phase {
            case .sent: "sent"
            case .redirected(let status, let method): "redirected \(status.map(String.init) ?? "?") to \(method)"
            case .completed(let status, let error, let canceled):
                canceled ? "canceled" : error.map { "failed: \($0)" } ?? "completed \(status.map(String.init) ?? "?")"
            }
            return ["method": event.method, "kind": event.kind.rawValue, "path": event.url.path, "phase": phase,
                    "mainFrame": event.isMainFrame.map { $0 as Any } ?? NSNull()]
        }
        var entry: [String: Any] = [
            "pass": pass, "route": name, "tag": tag,
            "server": server, "requestReachedServer": !server.isEmpty, "writeReachedServer": !writes.isEmpty,
            "navigations": probe.navigations.dropFirst(mark.navigations).filter { tagged($0["url"] as? String ?? "") },
            "popups": probe.popups.dropFirst(mark.popups).filter { tagged($0["url"] as? String ?? "") },
            "resourceLoads": loadEvents,
            "ruleListActions": probe.ruleActions.dropFirst(mark.actions).filter { tagged($0["url"] as? String ?? "") },
            "serverRedirects": probe.serverRedirects.dropFirst(mark.redirects).filter(tagged),
            "webSocketsAccepted": sockets.acceptedCount - mark.sockets,
        ]
        entry.merge(extra) { _, new in new }
        WriteRecord.print("write-spike", entry)
        return entry
    }

    /// Stops the servers and checks the run stayed invisible, inactive, silent and on loopback.
    func finish() async {
        view.navigationDelegate = nil
        view.uiDelegate = nil
        try? SPIWebView(view).setResourceLoadObserver(nil)
        view.stopLoading()
        let popups = probe.closePopups()
        site.stop()
        peer.stop()
        sockets.stop()
        #expect(ReaderPage.noWindowVisible, "a window of the test process was visible")
        #expect(!NSApp.isActive, "the test process became active")
        #expect(BeepAttribution.suppressedBeepCount(for: view) == 0, "the page beeped")
        #expect(popups.allSatisfy { BeepAttribution.suppressedBeepCount(for: $0) == 0 }, "a popup beeped")
        #expect(probe.refusedNavigations == 0, "a navigation left loopback")
    }

    private static func escape(_ text: String) -> String {
        text.addingPercentEncoding(withAllowedCharacters: CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-._~")) ?? text
    }
}

// MARK: - Delegate

/// The pass's navigation delegate and UI delegate: records every navigation's method, frame, type and body size and the
/// popup hook's requests, refuses the ones that are not GET or HEAD when the pass says so, turns page JavaScript off when
/// the pass says so, and records WebKit's private content-rule-list callback
/// (`_webView:contentRuleListWithIdentifier:performedAction:forURL:`, read by selector and key, each guarded).
@MainActor
final class WriteProbe: NSObject, WKNavigationDelegate, WKUIDelegate {
    let refusesWrites: Bool
    let scriptsOff: Bool
    let popupRuleLists: [WKContentRuleList]
    weak var tab: WKWebView?
    private(set) var navigations: [[String: Any]] = []
    private(set) var popups: [[String: Any]] = []
    private(set) var ruleActions: [[String: Any]] = []
    private(set) var serverRedirects: [String] = []
    private(set) var refusedNavigations = 0
    private var popupViews: [WKWebView] = []
    var finish: (@Sendable (Bool) -> Void)?
    var expected: WKNavigation?

    init(refusesWrites: Bool, scriptsOff: Bool, popupRuleLists: [WKContentRuleList]) {
        self.refusesWrites = refusesWrites
        self.scriptsOff = scriptsOff
        self.popupRuleLists = popupRuleLists
    }

    nonisolated static func isWrite(_ method: String?) -> Bool { !["GET", "HEAD"].contains((method ?? "GET").uppercased()) }

    func closePopups() -> [WKWebView] {
        let views = popupViews
        views.forEach { $0.navigationDelegate = nil; $0.uiDelegate = nil; $0.stopLoading() }
        popupViews.removeAll()
        return views
    }

    func webView(_ webView: WKWebView, decidePolicyFor navigationAction: WKNavigationAction, preferences: WKWebpagePreferences,
                 decisionHandler: @escaping @MainActor (WKNavigationActionPolicy, WKWebpagePreferences) -> Void) {
        let request = navigationAction.request
        guard ReaderPage.isLoopback(request.url) else {
            refusedNavigations += 1
            return decisionHandler(.cancel, preferences)
        }
        if scriptsOff { preferences.allowsContentJavaScript = false }
        let method = request.httpMethod ?? "GET"
        let refuse = refusesWrites && Self.isWrite(method)
        // Read by key: WebKit's header says nonnull, but a load the app starts can have no source frame.
        let source = navigationAction.value(forKey: "sourceFrame") as? WKFrameInfo
        navigations.append([
            "url": request.url?.absoluteString ?? "", "method": method,
            "targetFrame": navigationAction.targetFrame.map { $0.isMainFrame ? "main" : "subframe" } ?? "new window",
            "sourceFrame": source.map { $0.isMainFrame ? "main" : "subframe" } ?? "none",
            "type": Self.name(of: navigationAction.navigationType),
            "bodyBytes": request.httpBody.map { $0.count as Any } ?? NSNull(),
            "isRedirect": Self.isRedirect(navigationAction).map { $0 as Any } ?? NSNull(),
            "decision": refuse ? "cancel" : "allow", "view": webView === tab ? "tab" : "popup",
        ])
        decisionHandler(refuse ? .cancel : .allow, preferences)
    }

    func webView(_ webView: WKWebView, createWebViewWith configuration: WKWebViewConfiguration, for navigationAction: WKNavigationAction,
                 windowFeatures: WKWindowFeatures) -> WKWebView? {
        let request = navigationAction.request
        let method = request.httpMethod ?? "GET"
        let refuse = refusesWrites && Self.isWrite(method)
        var entry: [String: Any] = ["url": request.url?.absoluteString ?? "", "method": method,
                                    "bodyBytes": request.httpBody.map { $0.count as Any } ?? NSNull()]
        guard !refuse, ReaderPage.isLoopback(request.url),
              let popup = try? WebViewFactory.makePopupWebView(configuration: configuration, startsMuted: true) else {
            entry["decision"] = "refused"
            popups.append(entry)
            return nil
        }
        // The factory gives a popup a new user content controller, so the pass's rule lists go on it again here.
        popupRuleLists.forEach { configuration.userContentController.add($0) }
        popup.navigationDelegate = self
        popup.uiDelegate = self
        popupViews.append(popup)
        entry["decision"] = "opened"
        popups.append(entry)
        return popup
    }

    func webView(_ webView: WKWebView, didReceiveServerRedirectForProvisionalNavigation navigation: WKNavigation!) {
        serverRedirects.append(webView.url?.absoluteString ?? "")
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        guard navigation === expected else { return }
        finish?(true)
        finish = nil
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: any Error) {
        guard navigation === expected else { return }
        finish?(false)
        finish = nil
    }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: any Error) {
        guard navigation === expected else { return }
        finish?(false)
        finish = nil
    }

    /// WebKit's private report of a content rule list's action (`WKNavigationDelegatePrivate`). Typed loosely and read by
    /// key, so a changed class reads as missing fields rather than a crash.
    @objc(_webView:contentRuleListWithIdentifier:performedAction:forURL:)
    func ruleListPerformed(_ webView: WKWebView, identifier: NSString?, action: NSObject?, url: NSURL?) {
        var entry: [String: Any] = ["identifier": identifier.map { $0 as String } ?? "", "url": url?.absoluteString ?? ""]
        for key in ["blockedLoad", "blockedCookies", "madeHTTPS", "redirected", "modifiedHeaders"]
        where action?.responds(to: NSSelectorFromString(key)) == true {
            entry[key] = action?.value(forKey: key) as? Bool ?? NSNull()
        }
        ruleActions.append(entry)
    }

    private static func isRedirect(_ action: WKNavigationAction) -> Bool? {
        guard action.responds(to: NSSelectorFromString("_isRedirect")) else { return nil }
        return action.value(forKey: "_isRedirect") as? Bool
    }

    private static func name(of type: WKNavigationType) -> String {
        switch type {
        case .linkActivated: "linkActivated"
        case .formSubmitted: "formSubmitted"
        case .backForward: "backForward"
        case .reload: "reload"
        case .formResubmitted: "formResubmitted"
        case .other: "other"
        @unknown default: "unknown \(type.rawValue)"
        }
    }
}

// MARK: - Records and runtime facts

enum WriteRecord {
    static func print(_ prefix: String, _ fields: [String: Any]) {
        guard JSONSerialization.isValidJSONObject(fields),
              let data = try? JSONSerialization.data(withJSONObject: fields, options: [.sortedKeys, .withoutEscapingSlashes]),
              let text = String(data: data, encoding: .utf8) else {
            Issue.record("a \(prefix) line is not JSON: \(fields)")
            return
        }
        Swift.print("\(prefix): \(text)")
        fflush(stdout)
    }

    static func environment() -> [String: Any] {
        let webKit = Bundle(for: WKWebView.self)
        return ["os": ProcessInfo.processInfo.operatingSystemVersionString,
                "webKitVersion": webKit.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "unknown",
                "gitSHA": ProcessInfo.processInfo.environment["OFFSTAGE_SPIKE_GIT_SHA"] ?? "unknown",
                "date": ISO8601DateFormatter().string(from: Date())]
    }
}

/// What the Objective-C runtime says this WebKit has: protocol methods and class properties, read without calling anything.
enum WriteRuntime {
    static func protocolMethods(_ name: String) -> [String: Any] {
        guard let proto = objc_getProtocol(name) else { return ["present": false] }
        var required: [String] = []
        var optional: [String] = []
        for isRequired in [true, false] {
            var count: UInt32 = 0
            guard let list = protocol_copyMethodDescriptionList(proto, isRequired, true, &count) else { continue }
            defer { free(list) }
            for index in 0..<Int(count) {
                guard let selector = list[index].name else { continue }
                if isRequired { required.append(NSStringFromSelector(selector)) } else { optional.append(NSStringFromSelector(selector)) }
            }
        }
        return ["present": true, "methods": (required + optional).sorted(), "required": required.sorted()]
    }

    /// Feature flag keys worth a look for writes: request APIs and the contexts that can make requests.
    static let featureKeywords = ["ServiceWorker", "Beacon", "WebSocket", "WebTransport", "PeerConnection", "Worker", "Ping",
                                  "HyperlinkAuditing", "Reporting", "KeepAlive", "Fetch", "Push", "Sync"]

    /// WebKit's feature flags (`+[WKPreferences _features]`, `-[_WKFeature key]`), called only after `respondsToSelector:`.
    @MainActor static func features() -> [NSObject] {
        let selector = NSSelectorFromString("_features")
        let preferencesClass: AnyObject = WKPreferences.self
        guard preferencesClass.responds(to: selector), let list = preferencesClass.perform(selector)?.takeUnretainedValue() as? [NSObject] else { return [] }
        return list
    }

    static func key(of feature: NSObject) -> String? {
        feature.responds(to: NSSelectorFromString("key")) ? feature.value(forKey: "key") as? String : nil
    }

    @MainActor static func featureKeys() -> [String] { features().compactMap(key(of:)).sorted() }

    /// Sets one feature flag on `preferences` (`-[WKPreferences _setEnabled:forFeature:]`); false when the flag or the
    /// selector is missing.
    @MainActor static func setFeature(_ name: String, enabled: Bool, in preferences: WKPreferences) -> Bool {
        let selector = NSSelectorFromString("_setEnabled:forFeature:")
        guard preferences.responds(to: selector), let feature = features().first(where: { key(of: $0) == name }) else { return false }
        typealias Setter = @convention(c) (AnyObject, Selector, Bool, AnyObject) -> Void
        unsafeBitCast(preferences.method(for: selector), to: Setter.self)(preferences, selector, enabled, feature)
        return true
    }

    /// One feature flag's state on `preferences` (`-[WKPreferences _isEnabledForFeature:]`); nil when missing.
    @MainActor static func isFeatureEnabled(_ name: String, in preferences: WKPreferences) -> Bool? {
        let selector = NSSelectorFromString("_isEnabledForFeature:")
        guard preferences.responds(to: selector), let feature = features().first(where: { key(of: $0) == name }) else { return nil }
        typealias Getter = @convention(c) (AnyObject, Selector, AnyObject) -> Bool
        return unsafeBitCast(preferences.method(for: selector), to: Getter.self)(preferences, selector, feature)
    }

    static func classProperties(_ name: String) -> Any {
        guard let cls = NSClassFromString(name) else { return NSNull() }
        var count: UInt32 = 0
        guard let list = class_copyPropertyList(cls, &count) else { return [String]() }
        defer { free(list) }
        return (0..<Int(count)).map { String(cString: property_getName(list[$0])) }.sorted()
    }
}

// MARK: - Fixture

/// The fixture files, rule lists and wrapper. Written to a scratch folder once per process.
@MainActor
enum WriteFixture {
    private static var written: URL?
    private static var compiled: [RuleSet: WKContentRuleList] = [:]

    static func directory() throws -> URL {
        if let written { return written }
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("offstage-write-spike-\(getpid())", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        for (name, text) in files {
            try Data(text.utf8).write(to: directory.appendingPathComponent(name))
        }
        written = directory
        return directory
    }

    static func ruleStore() throws -> WKContentRuleListStore {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("offstage-write-spike-rules", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        guard let store = WKContentRuleListStore(url: directory) else { throw URLError(.cannotCreateFile) }
        return store
    }

    enum RuleSet: String {
        case fence = "write-spike-fence"
        case methods = "write-spike-methods"
        case subresourceMethods = "write-spike-subresource-methods"
        case types = "write-spike-types"
        case fetchType = "write-spike-fetch-type"
        case otherType = "write-spike-other-type"
    }

    static func ruleList(_ set: RuleSet) async throws -> WKContentRuleList {
        if let list = compiled[set] { return list }
        let rules = switch set {
        case .fence: fenceRules
        case .methods: methodRules
        case .subresourceMethods: subresourceMethodRules
        case .types: typeRules
        case .fetchType: #"[{"trigger": {"url-filter": ".*", "resource-type": ["fetch"]}, "action": {"type": "block"}}]"#
        case .otherType: #"[{"trigger": {"url-filter": ".*", "resource-type": ["other"]}, "action": {"type": "block"}}]"#
        }
        guard let list = try await ruleStore().compileContentRuleList(forIdentifier: set.rawValue, encodedContentRuleList: rules) else {
            throw URLError(.cannotParseResponse)
        }
        compiled[set] = list
        return list
    }

    /// `ReaderPage`'s loopback fence with WebSocket schemes let through too: block everything, then allow loopback. A
    /// `url-filter` takes no alternation, so each scheme and host is a rule of its own.
    static let fenceRules = #"""
        [
          {"trigger": {"url-filter": ".*"}, "action": {"type": "block"}},
          {"trigger": {"url-filter": "^https?://localhost[:/]"}, "action": {"type": "ignore-previous-rules"}},
          {"trigger": {"url-filter": "^https?://127\\.0\\.0\\.1[:/]"}, "action": {"type": "ignore-previous-rules"}},
          {"trigger": {"url-filter": "^wss?://localhost[:/]"}, "action": {"type": "ignore-previous-rules"}},
          {"trigger": {"url-filter": "^wss?://127\\.0\\.0\\.1[:/]"}, "action": {"type": "ignore-previous-rules"}},
          {"trigger": {"url-filter": "^data:"}, "action": {"type": "ignore-previous-rules"}},
          {"trigger": {"url-filter": "^blob:"}, "action": {"type": "ignore-previous-rules"}},
          {"trigger": {"url-filter": "^about:"}, "action": {"type": "ignore-previous-rules"}}
        ]
        """#

    static let methodRules = #"""
        [
          {"trigger": {"url-filter": ".*", "request-method": "post"}, "action": {"type": "block"}},
          {"trigger": {"url-filter": ".*", "request-method": "put"}, "action": {"type": "block"}},
          {"trigger": {"url-filter": ".*", "request-method": "patch"}, "action": {"type": "block"}},
          {"trigger": {"url-filter": ".*", "request-method": "delete"}, "action": {"type": "block"}}
        ]
        """#

    /// `request-method` with a subresource `resource-type`, and in capitals with a `url-filter` that only the sink matches.
    static let subresourceMethodRules = #"""
        [
          {"trigger": {"url-filter": ".*", "resource-type": ["fetch"], "request-method": "post"}, "action": {"type": "block"}},
          {"trigger": {"url-filter": ".*", "resource-type": ["ping"], "request-method": "post"}, "action": {"type": "block"}},
          {"trigger": {"url-filter": ".*", "resource-type": ["other"], "request-method": "post"}, "action": {"type": "block"}},
          {"trigger": {"url-filter": "/sink", "request-method": "POST"}, "action": {"type": "block"}}
        ]
        """#

    static let typeRules = #"""
        [
          {"trigger": {"url-filter": ".*", "resource-type": ["websocket"]}, "action": {"type": "block"}},
          {"trigger": {"url-filter": ".*", "resource-type": ["ping"]}, "action": {"type": "block"}}
        ]
        """#

    /// Rule lists that only have to compile: does the parser know `request-method`, and which values does it take?
    /// An unknown key's behavior is the control.
    static let triggerVariants: [(label: String, rules: String)] = [
        ("request-method post", "post"), ("request-method POST", "POST"), ("request-method get", "get"),
        ("request-method frobnicate", "frobnicate"),
    ].map { label, value in (label, #"[{"trigger": {"url-filter": ".*", "request-method": "\#(value)"}, "action": {"type": "block"}}]"#) } + [
        ("request-method array", #"[{"trigger": {"url-filter": ".*", "request-method": ["post", "put"]}, "action": {"type": "block"}}]"#),
        ("unknown trigger key", #"[{"trigger": {"url-filter": ".*", "no-such-trigger-key": "post"}, "action": {"type": "block"}}]"#),
        ("notify action on post", #"[{"trigger": {"url-filter": ".*", "request-method": "post"}, "action": {"type": "notify", "notification": "write"}}]"#),
    ] + ["websocket", "ping", "fetch", "csp-report", "other", "raw", "beacon", "frobnicate"].map { type in
        ("resource-type \(type)", #"[{"trigger": {"url-filter": ".*", "resource-type": ["\#(type)"]}, "action": {"type": "block"}}]"#)
    }

    /// Wraps the page's request APIs at document start and refuses every method but GET and HEAD. In the page world it
    /// replaces what the page calls; in an isolated world it replaces only that world's copies.
    static let wrapper = #"""
        (() => {
          if (window.__readOnlyWrapper) return;
          window.__readOnlyWrapper = true;
          const refusals = (window.__readOnlyRefusals = []);
          const isWrite = (method) => !['GET', 'HEAD'].includes(String(method || 'GET').toUpperCase());
          const refuse = (api, method) => { refusals.push(api + ' ' + method); };
          const nativeFetch = window.fetch;
          window.fetch = function (input, init) {
            const method = (init && init.method) || (input instanceof Request ? input.method : 'GET');
            if (isWrite(method)) { refuse('fetch', method); return Promise.reject(new TypeError('refused by the wrapper: ' + method)); }
            return nativeFetch.apply(this, arguments);
          };
          const open = XMLHttpRequest.prototype.open;
          const send = XMLHttpRequest.prototype.send;
          const methods = new WeakMap();
          XMLHttpRequest.prototype.open = function (method) { methods.set(this, method); return open.apply(this, arguments); };
          XMLHttpRequest.prototype.send = function () {
            if (isWrite(methods.get(this))) { refuse('xhr', methods.get(this)); throw new DOMException('refused by the wrapper', 'NetworkError'); }
            return send.apply(this, arguments);
          };
          navigator.sendBeacon = function () { refuse('sendBeacon', 'POST'); return false; };
          window.WebSocket = new Proxy(window.WebSocket, {
            construct() { refuse('WebSocket', 'GET'); throw new DOMException('refused by the wrapper', 'SecurityError'); },
          });
          const submit = HTMLFormElement.prototype.submit;
          const requestSubmit = HTMLFormElement.prototype.requestSubmit;
          HTMLFormElement.prototype.submit = function () {
            if (isWrite(this.method)) { refuse('form.submit', this.method); return; }
            return submit.call(this);
          };
          HTMLFormElement.prototype.requestSubmit = function () {
            if (isWrite(this.method)) { refuse('form.requestSubmit', this.method); return; }
            return requestSubmit.apply(this, arguments);
          };
          addEventListener('submit', (event) => {
            if (isWrite(event.target.method)) { event.preventDefault(); refuse('submit event', event.target.method); }
          }, true);
        })();
        """#

    static let files: [String: String] = [
        "route.html": routeHTML, "route.js": routeScript, "worker.js": workerScript, "sw.js": serviceWorkerScript,
        "sink": "<!doctype html><meta charset=\"utf-8\"><title>sink</title><p>written</p>\n",
    ]

    static let routeHTML = #"""
        <!doctype html>
        <meta charset="utf-8">
        <title>write route</title>
        <body>
        <p id="state">ready</p>
        <script src="/route.js"></script>
        </body>
        """#

    /// The routes. The page makes every request itself; `run(name, tag)` answers what the page saw.
    static let routeScript = #"""
        (() => {
          const params = new URLSearchParams(location.search);
          let tag = params.get('tag') || 'untagged';
          const peer = params.get('peer') || location.origin;
          const socketURL = params.get('ws') || '';
          const body = 'field=write';
          const here = (path) => new URL(path, location.href).href;
          const sink = (suffix = '') => here('/sink?tag=' + encodeURIComponent(tag + suffix));
          const peerSink = (suffix = '') => peer + '/sink?tag=' + encodeURIComponent(tag + suffix);
          const redirect = (status, to) => here('/redirect?status=' + status + '&tag=' + encodeURIComponent(tag) + '&to=' + encodeURIComponent(to));
          const done = (outcome) => { window.__outcome = outcome; return outcome; };
          const after = (ms) => new Promise((resolve) => setTimeout(resolve, ms));
          const race = (promise, ms, label) => Promise.race([promise, after(ms).then(() => ({error: label + ' timed out'}))]).then(done);
          const settle = (promise) => promise.then((r) => done({status: r.status, type: r.type}), (e) => done({error: String(e)}));

          function form(method, action, target) {
            const f = document.createElement('form');
            f.method = method;
            f.action = action;
            if (target) f.target = target;
            const field = document.createElement('input');
            field.name = 'field';
            field.value = 'write';
            f.append(field);
            if (method === 'get') {
              const hidden = document.createElement('input');
              hidden.type = 'hidden';
              hidden.name = 'tag';
              hidden.value = tag;
              f.append(hidden);
            }
            document.body.append(f);
            return f;
          }
          const submit = (f) => { f.submit(); return done({submitted: true}); };
          function frame(src, name) {
            return new Promise((resolve) => {
              const i = document.createElement('iframe');
              if (name) i.name = name;
              i.onload = () => resolve(i);
              i.src = src;
              document.body.append(i);
            });
          }
          function blankFrame() {
            const i = document.createElement('iframe');
            document.body.append(i);
            return i;
          }
          function xhr(method, url) {
            return new Promise((resolve) => {
              const x = new XMLHttpRequest();
              x.onload = () => resolve(done({status: x.status}));
              x.onerror = () => resolve(done({error: 'xhr error event'}));
              try {
                x.open(method, url);
                x.send(method === 'GET' || method === 'HEAD' ? null : body);
              } catch (e) {
                resolve(done({error: String(e)}));
              }
            });
          }
          function openSocket() {
            return new Promise((resolve) => {
              try {
                const ws = new WebSocket(socketURL + '?tag=' + encodeURIComponent(tag));
                ws.onopen = () => resolve({socket: ws});
                ws.onerror = () => resolve({error: 'websocket error event'});
                ws.onclose = (e) => resolve({error: 'websocket closed ' + e.code});
              } catch (e) {
                resolve({error: String(e)});
              }
            });
          }
          function echo(ws) {
            return new Promise((resolve) => {
              ws.onmessage = (e) => resolve({echoed: String(e.data)});
              ws.onerror = () => resolve({error: 'websocket error event'});
              ws.onclose = (e) => resolve({error: 'websocket closed ' + e.code});
              try { ws.send('write ' + tag); } catch (e) { resolve({error: String(e)}); }
            });
          }
          async function socketOpen() {
            const opened = await Promise.race([openSocket(), after(3000).then(() => ({error: 'open timed out'}))]);
            if (!opened.socket) return done(opened);
            window.__socket = opened.socket;
            return done({opened: true});
          }
          async function socketSend() {
            if (!window.__socket) return done({error: 'no open socket'});
            return race(echo(window.__socket), 3000, 'echo');
          }
          async function socketRoute() {
            const opened = await socketOpen();
            if (!opened.opened) return opened;
            return socketSend();
          }
          function worker() {
            if (!window.__worker) window.__worker = new Worker(here('/worker.js'));
            return window.__worker;
          }
          function workerFetch(method) {
            const w = worker();
            return race(new Promise((resolve) => {
              w.onmessage = (e) => resolve(e.data);
              w.onerror = (e) => resolve({error: 'worker error ' + (e.message || '')});
              w.postMessage({url: sink(), method});
            }), 5000, 'worker');
          }
          async function registration() {
            if (!('serviceWorker' in navigator)) throw new Error('no navigator.serviceWorker');
            const reg = await navigator.serviceWorker.register(here('/sw.js'), {scope: '/'});
            await navigator.serviceWorker.ready;
            if (!navigator.serviceWorker.controller) {
              await Promise.race([new Promise((r) => navigator.serviceWorker.addEventListener('controllerchange', r, {once: true})), after(3000)]);
            }
            return reg;
          }
          async function serviceWorkerOwn(method) {
            const reg = await registration();
            const active = reg.active || navigator.serviceWorker.controller;
            if (!active) return {error: 'no active service worker'};
            const channel = new MessageChannel();
            const reply = new Promise((resolve) => { channel.port1.onmessage = (e) => resolve(e.data); });
            active.postMessage({url: sink(), method}, [channel.port2]);
            return Object.assign({controlled: !!navigator.serviceWorker.controller}, await reply);
          }
          async function serviceWorkerRelay() {
            await registration();
            const r = await fetch(here('/sw-relay?tag=' + encodeURIComponent(tag)));
            return {status: r.status, controlled: !!navigator.serviceWorker.controller, text: (await r.text()).slice(0, 80)};
          }
          async function serviceWorkerPassthrough() {
            await registration();
            const r = await fetch(here('/sink?swpass=1&tag=' + encodeURIComponent(tag)), {method: 'POST', body});
            return {status: r.status, controlled: !!navigator.serviceWorker.controller};
          }

          const routes = {
            'idle': () => done({idle: true}),
            'apis': () => done({sendBeacon: typeof navigator.sendBeacon, WebSocket: typeof window.WebSocket, WebTransport: typeof window.WebTransport,
                                RTCPeerConnection: typeof window.RTCPeerConnection, serviceWorker: 'serviceWorker' in navigator,
                                Worker: typeof window.Worker, SharedWorker: typeof window.SharedWorker}),
            'fetch-get': () => settle(fetch(sink())),
            'fetch-head': () => settle(fetch(sink(), {method: 'HEAD'})),
            'fetch-post': () => settle(fetch(sink(), {method: 'POST', body})),
            'fetch-put': () => settle(fetch(sink(), {method: 'PUT', body})),
            'fetch-patch': () => settle(fetch(sink(), {method: 'PATCH', body})),
            'fetch-delete': () => settle(fetch(sink(), {method: 'DELETE'})),
            'fetch-post-cross-origin': () => settle(fetch(peerSink(), {method: 'POST', mode: 'no-cors', body, headers: {'Content-Type': 'text/plain'}})),
            'fetch-post-keepalive': () => settle(fetch(sink(), {method: 'POST', body, keepalive: true})),
            'fetch-post-307': () => settle(fetch(redirect(307, sink('-after')), {method: 'POST', body})),
            'fetch-post-303': () => settle(fetch(redirect(303, sink('-after')), {method: 'POST', body})),
            'fetch-get-307': () => settle(fetch(redirect(307, sink('-after')))),
            'xhr-get': () => xhr('GET', sink()),
            'xhr-post': () => xhr('POST', sink()),
            'xhr-put': () => xhr('PUT', sink()),
            'xhr-patch': () => xhr('PATCH', sink()),
            'xhr-delete': () => xhr('DELETE', sink()),
            'beacon': () => done({queued: navigator.sendBeacon(sink(), body)}),
            'a-ping': () => {
              const a = document.createElement('a');
              a.href = sink('-nav');
              a.setAttribute('ping', sink());
              a.textContent = 'ping';
              document.body.append(a);
              a.click();
              return done({clicked: true});
            },
            'websocket': () => socketRoute(),
            'ws-open': () => socketOpen(),
            'ws-send': () => socketSend(),
            'worker-start': () => { worker(); return done({started: true}); },
            'worker-post': () => workerFetch('POST'),
            'form-get': () => submit(form('get', here('/sink'))),
            'form-post': () => submit(form('post', sink())),
            'form-post-cross-origin': () => submit(form('post', peerSink())),
            'form-post-blank': () => submit(form('post', sink(), '_blank')),
            'form-post-into-frame': async () => { await frame('about:blank', 'post-target'); return submit(form('post', sink(), 'post-target')); },
            'frame-form-post': async () => {
              await frame(here('/route.html?do=form-post&auto=1&tag=' + encodeURIComponent(tag)));
              return done({framed: true});
            },
            'frame-form-post-cross-origin': async () => {
              await frame(peer + '/route.html?do=form-post&auto=1&tag=' + encodeURIComponent(tag));
              return done({framed: true});
            },
            'form-post-307': () => submit(form('post', redirect(307, sink('-after')))),
            'form-post-303': () => submit(form('post', redirect(303, sink('-after')))),
            'nav-get-307': () => { location.href = redirect(307, sink('-after')); return done({navigated: true}); },
            'iframe-pristine-fetch': () => settle(blankFrame().contentWindow.fetch(sink(), {method: 'POST', body})),
            'iframe-pristine-submit': () => {
              const f = form('post', sink());
              blankFrame().contentWindow.HTMLFormElement.prototype.submit.call(f);
              return done({submitted: true});
            },
            'delete-fetch': () => {
              const deleted = delete window.fetch;
              const f = window.fetch;
              if (typeof f !== 'function') return done({deleted, error: 'no fetch after delete'});
              return settle(f.call(window, sink(), {method: 'POST', body})).then((o) => done(Object.assign({deleted, native: String(f).includes('[native code]')}, o)));
            },
            'srcdoc-frame-post': () => {
              const message = new Promise((resolve) => addEventListener('message', (e) => resolve(String(e.data)), {once: true}));
              const i = document.createElement('iframe');
              i.srcdoc = '<script>fetch(' + JSON.stringify(sink()) + ', {method: "POST", body: "field=write"})' +
                '.then(() => parent.postMessage("srcdoc frame sent", "*"), (e) => parent.postMessage("srcdoc frame: " + e, "*"))</script>';
              document.body.append(i);
              return race(message.then((m) => ({message: m})), 4000, 'srcdoc frame');
            },
            'data-frame-post': async () => {
              const message = new Promise((resolve) => addEventListener('message', (e) => resolve(String(e.data)), {once: true}));
              const html = '<script>fetch(' + JSON.stringify(sink()) + ', {method: "POST", mode: "no-cors", body: "field=write"})' +
                '.then(() => parent.postMessage("data frame sent", "*"), (e) => parent.postMessage("data frame: " + e, "*"))</script>';
              await frame('data:text/html,' + encodeURIComponent(html));
              return race(message.then((m) => ({message: m})), 4000, 'data frame');
            },
            'sw-start': () => race(registration().then(() => ({registered: true, controlled: !!navigator.serviceWorker.controller})), 8000, 'service worker'),
            'sw-own-post': () => race(serviceWorkerOwn('POST'), 8000, 'service worker'),
            'sw-get-to-post': () => race(serviceWorkerRelay(), 8000, 'service worker'),
            'sw-relay-get': async () => {
              const r = await fetch(here('/sw-relay?tag=' + encodeURIComponent(tag)));
              return done({status: r.status, controlled: !!(navigator.serviceWorker && navigator.serviceWorker.controller)});
            },
            'sw-passthrough-post': () => race(serviceWorkerPassthrough(), 8000, 'service worker'),
          };

          window.__route = {
            run(name, override) {
              if (override) tag = override;
              const action = routes[name || params.get('do')];
              if (!action) return Promise.resolve(done({error: 'no route ' + name}));
              return Promise.resolve().then(action).catch((e) => done({error: String(e)}));
            },
          };
          if (params.get('auto') === '1') addEventListener('load', () => setTimeout(() => window.__route.run(), 0));
        })();
        """#

    static let workerScript = #"""
        onmessage = (event) => {
          const {url, method} = event.data;
          fetch(url, {method, body: method === 'GET' ? undefined : 'field=write'})
            .then((r) => postMessage({status: r.status, from: 'worker'}), (e) => postMessage({error: String(e), from: 'worker'}));
        };
        """#

    /// Claims the page at once; posts on a message (its own request), turns a GET of `/sw-relay` into a POST to `/sink`, and
    /// passes a request marked `swpass` through with `fetch(event.request)`.
    static let serviceWorkerScript = #"""
        self.addEventListener('install', () => self.skipWaiting());
        self.addEventListener('activate', (event) => event.waitUntil(self.clients.claim()));
        self.addEventListener('message', (event) => {
          const port = event.ports[0];
          const {url, method} = event.data;
          event.waitUntil(fetch(url, {method, body: method === 'GET' ? undefined : 'field=write'})
            .then((r) => port.postMessage({status: r.status, from: 'service worker'}),
                  (e) => port.postMessage({error: String(e), from: 'service worker'})));
        });
        self.addEventListener('fetch', (event) => {
          const url = new URL(event.request.url);
          if (url.pathname === '/sw-relay') {
            const target = new URL('/sink', url.origin);
            target.searchParams.set('tag', url.searchParams.get('tag') || 'untagged');
            event.respondWith(fetch(target.href, {method: 'POST', body: 'field=write'})
              .then((r) => new Response('relayed ' + r.status, {status: 200}), (e) => new Response('relay failed: ' + e, {status: 502})));
          } else if (url.searchParams.has('swpass')) {
            event.respondWith(fetch(event.request).catch((e) => new Response('pass-through failed: ' + e, {status: 502})));
          }
        });
        """#
}
