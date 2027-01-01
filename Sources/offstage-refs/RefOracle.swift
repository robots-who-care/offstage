import AppKit
import CorpusPreparation
import CoreGraphics
import Foundation
import OffstageEngine
import SPIGuard
import WebKit
@_spi(Check) import WebKitEngine

/// What became of one sampled ref.
enum ClickOutcome: String, Codable, Sendable, CaseIterable {
    /// The click's innermost target is the ref's element or inside it.
    case hit
    /// A click was made and landed elsewhere, or landed nowhere the recorder saw.
    case miss
    /// No click was made: the ref did not resolve, had no target for the route, or the route failed.
    case unresolved
    /// The main frame or the ref's frame navigated (or its URL changed) after the click; the page was reloaded.
    case navigated
    /// The page opened a tab; it was closed at once and the page reloaded.
    case popup
    /// SPI and NSEvent routes (the point route, ofs-vhe.8, which both take): no input was sent because the element is
    /// covered at every point Offstage found for it, and the refusal names what covers it (`TargetRefusal.covered`, or
    /// `.intercepted` when the cover arrived as the input was sent). Not a hit, and not a miss: the route did what it must
    /// do when an overlay is on top. It counts against the rate like a miss; the rate with refusals left out of the
    /// denominator is reported beside it (`PageRow.rateExcludingRefusals`), and the gate is the first.
    case refused
    /// The pinned route does not take this click on this target, found once the target was looked at and before anything
    /// was sent (`capabilityUnavailable` with the gap `notOnRoute`): on the NSEvent route, a click whose point is in a
    /// menu-style `<select>`, whose native menu it would open (ofs-5uz.3). The record names the route's reason in
    /// Offstage's words (`ClickRecord.routeGap`). Not a hit and not a miss: the route is built not to send it. It counts
    /// against the rate like a refusal, and is left out of the rate with refusals excluded.
    case routeGap = "route-gap"
}

/// One sampled ref and what its click did. Short on purpose: tags, ids and classes, never page text beyond the
/// line's own name (cut to 40 characters).
struct ClickRecord: Codable, Sendable, Equatable {
    /// The ref's position among the page's eligible refs (read order).
    var position: Int
    var ref: String
    var role: String
    var name: String
    var nodeName: String
    /// "main", or "frame <n>" in the read's frame order.
    var frame: String
    var outcome: ClickOutcome
    /// For anything but a hit, a short category (`RefOracle` lists them).
    var cause: String?
    /// The recorded click's innermost target, when there was one.
    var target: String?
    /// `event.target` as a listener on `window` saw it, when it differs from `target`: the outermost shadow host.
    var retargeted: String?
    /// `self`, `descendant`, `ancestor` (the click landed on a node that contains the element) or `other`.
    var relation: String?
    /// Where the press (`mousedown`) landed, when it differs from the click's target.
    var pressTarget: String?
    var trusted: Bool?
    /// SPI and NSEvent routes: before the click, whether the element had a point in its frame's viewport, and whether the
    /// frame's hit test at that point reached it (no scrolling).
    var inViewport: Bool?
    var hitTestOk: Bool?
    /// The ref's frame scrolled during the click.
    var scrolled: Bool?
    /// A refused sample (`ClickOutcome.refused`): the refusal's check (`covered`, `intercepted`) and what covers the
    /// element, as the engine named it: role, short name, tag, and where it is.
    var refusal: String?
    var cover: String?
    /// A route gap (`ClickOutcome.routeGap`): the route's reason, its first clause, in Offstage's fixed words (never page
    /// text).
    var routeGap: String?
    /// SPI and NSEvent routes: WebKit's identity check alone on the ref's element (a uid line), run and timed just before
    /// the click (`checkedIdentity`), in milliseconds, and whether it passed; and the whole click at the ref (resolution,
    /// identity, point, frames above, guard, input), in milliseconds.
    var identityMs: Double?
    var identityPassed: Bool?
    var clickMs: Double?
    /// SPI and NSEvent routes: the actionability checks' share of `clickMs` (ofs-vhe.13: the element's state and the stable
    /// check, one pass), in milliseconds, for a click that went out.
    var checksMs: Double?
    var note: String?
}

/// The oracle: a `WebKitEngine` session whose tabs carry the loopback fence and the click recorder; it reads a page
/// through the reader bridge, samples its refs and clicks each one by the chosen route. Its tabs are hidden and
/// windowless, except on the nsevent route, which hosts each one live after every load (`hostLive`).
///
/// Miss, unresolved and refused causes:
/// - resolution (`resolve: stale <reason>`, `no-script-ref`, `gone`): the bridge refused the ref, or the element left;
/// - `action: ...`: the route itself failed (the engine's error kind), including a point-route refusal for another
///   reason than a cover (`action: refused (no-box)`, `out-of-view`, `identity-mismatch`, ...), which is unresolved;
/// - `covered` / `intercepted` (outcome `refused`): SPI and NSEvent routes, the point route refused because something
///   covers the element, and named it (`ClickRecord.cover`); its own outcome. A refusal because the element is clipped
///   at its place (`action: refused (clipped)`) is unresolved: nothing covers it, a user could not click it either;
/// - `not-on-route` (outcome `routeGap`): the pinned route does not take the click on this target (the NSEvent route
///   clicks no menu-style `<select>`), with the route's reason (`ClickRecord.routeGap`); its own outcome;
/// - `action: no input route`: the router ruled the route out before anything was sent; on the NSEvent route that means
///   the tab was not hosted live at the click, which `hostLive` checks before every read, so it should not happen;
/// - `out-of-view`, `covered`, `landed-on-ancestor`, `elsewhere`: the click landed on another node, and before it the
///   element was out of its frame's viewport, covered at its point, or neither;
/// - `other-frame`: the click landed in another frame; `no-click`: no frame the read listed saw one.
///
/// A click on a frame element's ref that lands in the frame the element holds is a hit, with relation `inside-frame`
/// (`OracleScript`, "The judge").
@MainActor
final class RefOracle {
    struct Options {
        var route = RefRoute.js
        var sample = 20
        var seed: UInt64 = 1
        var threshold = 0.95
        /// How long after a click the oracle waits for a navigation or a popup to show itself.
        var postClickWait: Duration = .milliseconds(120)
        /// False: the recorder is installed lazily by the first `arm`, after the page's own scripts (tests use it to
        /// make a page listener run first).
        var installAtDocumentStart = true
        /// After each load: the main frame done and the DOM quiet, or the cap. Nil: only the navigation's own load
        /// wait (tests on static fixtures; the settle wait holds a process-wide timer lease that other suites check).
        var settle: SettleRequest? = SettleRequest(signals: [.navigation, .dom], quietWindow: .milliseconds(500), cap: .seconds(8))
        var loadTimeout: Duration = .seconds(60)
        /// True: a page's preparation steps (`CorpusPage.prepare`) are applied after every load, before the read; the
        /// row is the gated run (`prepared`). False: the page is measured as it loads; a page with steps then gives the
        /// as-is run, reported for information and never gated.
        var applyPreparation = true
    }

    /// How one click is made. `script` runs an expression in the ref's frame instead of a route, so tests can make a
    /// click land on a chosen node.
    enum Action {
        case route(RefRoute)
        case script(String)

        var routeName: String {
            switch self {
            case .route(let route): route.rawValue
            case .script: "script"
            }
        }
    }

    let engine: WebKitEngine
    let session: SessionID
    private(set) var events: [EngineEvent] = []
    private var listener: Task<Void, Never>?
    private var generation = 0
    private(set) var popupsClosed = 0
    private(set) var dialogsDismissed = 0
    /// Per page, reset by `measure`.
    private var lateInstalls: Set<String> = []
    private var relistens = 0

    init(engine: WebKitEngine, session: SessionID, events: AsyncStream<EngineEvent>) {
        self.engine = engine
        self.session = session
        listener = Task { @MainActor [weak self] in
            for await event in events { self?.events.append(event) }
        }
    }

    /// One ephemeral session, in a new engine or in `engine` (the as-is runs take a session of their own, so nothing the
    /// gated run's pages stored is seen by their second load), pinned to `route`'s engine route.
    static func make(engine existing: WebKitEngine? = nil, route: RefRoute = .spi) async throws -> RefOracle {
        let engine = existing ?? WebKitEngine()
        // `--route spi` measures the SPI route alone: the input router's fallthrough (ofs-vhe.10) must never turn a failed
        // SPI click into a script click here. Pinned whichever engine it is, before the session is made (a session takes the
        // engine's router when it is created). `--route js` sends no input through the engine. `--route nsevent` pins the
        // NSEvent route the same way, and its session below.
        engine.pinInputRoute(route.engineRoute)
        // One pass of the actionability checks (ofs-vhe.13) and no wait: the oracle asks where a click on a still page
        // lands, which waiting does not change, and a sample under an overlay that never goes (BBC as is) would otherwise
        // spend the 5 s cap for the same refusal. Every check still runs once, so `click_ms` includes their cost and
        // `checks_ms` gives it alone.
        engine.setActionabilityCap(.zero)
        let session = try await engine.createSession(SessionOptions(storage: .ephemeral))
        // The NSEvent route alone, with the interaction SPI treated as missing in a capability record of the session's own
        // (`SessionInputRouteControl`, the pin the end-to-end runner sets through `dev-input-route`), so nothing can reach the
        // page by the SPI route whatever the router's mode. The process-wide registry is left alone.
        if !route.symbolsTreatedAsMissing.isEmpty {
            _ = try await engine.pinInputRoute(route.engineRoute, treatingAsMissing: route.symbolsTreatedAsMissing, for: session)
        }
        return RefOracle(engine: engine, session: session, events: try await engine.events(for: session))
    }

    /// Unloads the session's tabs and stops listening. `.releasePages`, never `.terminateProcesses`: with no other
    /// session loaded in this engine, the hard depth ends the network process, which every other engine in the
    /// process shares (in the test process, it failed other suites' loads with WebKit's internal error 300).
    func stop() async {
        try? await engine.unload(session, depth: .releasePages)
        listener?.cancel()
    }

    // MARK: Tabs

    /// A hidden tab: the loopback fence and, unless `installAtDocumentStart` is false, the recorder in every frame from
    /// document start. Both apply to documents loaded after this returns.
    func openTab(installAtDocumentStart: Bool = true) async throws -> TabID {
        let tab = try await engine.openTab(in: session)
        let controller = try engine.webView(of: tab).configuration.userContentController
        controller.add(try await LoopbackFence.ruleList())
        if installAtDocumentStart {
            controller.addUserScript(WKUserScript(source: OracleScript.install + ";", injectionTime: .atDocumentStart,
                                                  forMainFrameOnly: false, in: WebKitEngine.agentWorld))
        }
        return tab
    }

    func load(_ url: URL, in tab: TabID, options: Options) async throws {
        _ = try await engine.navigate(tab, to: .url(url), timeout: options.loadTimeout)
        if let settle = options.settle { _ = try await engine.waitForSettle(in: tab, settle) }
    }

    // MARK: A page

    /// Loads the page in a new tab, hosts it live on the nsevent route (`hostLive`), prepares it (its declared steps,
    /// unless `applyPreparation` is false), reads it, samples its refs and clicks each sample. A navigation or popup
    /// reloads the page, hosts it live again, prepares it again and reads it again; the remaining samples are found again
    /// by role, tag, name and occurrence. A preparation step that fails (its target missing, or the overlay still there),
    /// or a tab that does not go live, fails the page as an error.
    func measure(_ page: CorpusPage, options: Options) async -> PageRow {
        let started = ContinuousClock.now
        var row = PageRow(id: page.id, url: page.url.absoluteString)
        let steps = options.applyPreparation ? page.prepare : []
        row.run = page.prepare.isEmpty ? "plain" : options.applyPreparation ? "prepared" : "as-is"
        row.gated = page.prepare.isEmpty || options.applyPreparation
        lateInstalls = []
        relistens = 0
        let tab: TabID
        do {
            tab = try await openTab(installAtDocumentStart: options.installAtDocumentStart)
        } catch {
            row.fail("tab: \(error)")
            return row
        }
        // A live tab's native menu would open on a real display, so the NSEvent route clicks nothing without the menu gate
        // (a rule of this project's test views; the gate is in place once the product's first web view is made). The route also refuses a select
        // click by itself (a route gap), and the recorder cancels every press.
        if options.route.hostsTabsLive, NativePopupSuppression.menuRoute != .menuGate {
            row.fail("the native menu gate is not in place, so nothing is clicked in a live tab (ofs-b29)")
            try? await engine.closeTab(tab)
            return row
        }
        do {
            try await load(page.url, in: tab, options: options)
            try await hostLive(tab, options: options, row: &row)
            try await prepare(steps, in: tab, row: &row)
            var read = try await snapshotRead(tab, row: &row)
            row.note(read)
            row.fullscreenEnabled = (try? await engine.checkedScript(OracleScript.fullscreen, inFrame: read.frames[0].key, of: tab)
                as? [String: Any])?["enabled"] as? Bool
            let menuRoute = NativePopupSuppression.menuRoute
            var eligible = Self.eligible(read.refs, menuRoute: menuRoute, row: &row)
            let keys = Self.stableKeys(eligible)
            row.populationDigest = RefSampler.digest(eligible.map { "\($0.role)|\($0.nodeName)" })
            let positions = RefSampler.sample(population: eligible.count, size: options.sample, seed: options.seed, salt: page.id)
            row.samplePositions = positions
            row.sampleDigest = RefSampler.digest(positions.map { "\($0)|\(keys[$0])" })
            var current = Dictionary(uniqueKeysWithValues: eligible.indices.map { (keys[$0], $0) })
            for position in positions {
                RunGuard.check(during: "\(page.id) sample \(position)")
                guard let index = current[keys[position]] else {
                    row.add(ClickRecord(position: position, ref: "", role: "", name: Self.short(keys[position]), nodeName: "", frame: "",
                                        outcome: .unresolved, cause: "lost-after-reload"))
                    continue
                }
                let (record, reload) = await click(eligible[index], position: position, read: read, in: tab,
                                                   action: .route(options.route), options: options)
                row.add(record)
                guard reload else { continue }
                row.reloads += 1
                try await load(page.url, in: tab, options: options)
                try await hostLive(tab, options: options, row: &row)
                try await prepare(steps, in: tab, row: &row)
                read = try await snapshotRead(tab, row: &row)
                var ignored = PageRow(id: page.id, url: page.url.absoluteString)
                eligible = Self.eligible(read.refs, menuRoute: menuRoute, row: &ignored)
                let reloadedKeys = Self.stableKeys(eligible)
                current = Dictionary(uniqueKeysWithValues: eligible.indices.map { (reloadedKeys[$0], $0) })
            }
            row.lateInstalls = lateInstalls.count
            row.relistens = relistens
            row.finish(threshold: options.threshold)
        } catch {
            row.fail("\(error)")
        }
        try? await engine.closeTab(tab)
        let elapsed = started.duration(to: .now).components
        row.seconds = ((Double(elapsed.seconds) + Double(elapsed.attoseconds) / 1e18) * 10).rounded() / 10
        return row
    }

    /// NSEvent route (`RefRoute.hostsTabsLive`): moves the tab live through the engine's hosting switch, after a load and
    /// before the preparation and the read whose refs are sampled, and checks that its view is in the session's host
    /// window. Nothing on the other routes, whose tabs stay hidden and windowless.
    ///
    /// The switch is `switchHosting(.live, ofTab:)`, the one the app's `dev-hosting live` hook reaches through the session
    /// level (`WebKitSession.switchHosting(_:of:)`): the same view moves into the session window, parked at
    /// `SessionWindow.parkedOrigin` off every display, alpha 0 and click-through, ordered to the back and never front or
    /// key; a view that does not render live in place is replaced by one made for live hosting and its page restored. A tab
    /// that is live already (a reload after a navigation keeps its view) is only brought to the front of the window. After a
    /// switch that changed anything the page gets the settle wait again (a replacement loaded it again, and an in-place
    /// move changes its visibility). Undone by closing the tab: its view leaves the window, which closes with its last
    /// view; no switch back to hidden, which would replace the view for nothing.
    ///
    /// A tab that is not live afterward, or whose window is not the parked host window, fails the page (`notLive`, exit 2).
    func hostLive(_ tab: TabID, options: Options, row: inout PageRow) async throws {
        guard options.route.hostsTabsLive else { return }
        let reports = try await engine.switchHosting(.live, ofTab: tab)
        var hosting = row.liveHosting ?? LiveHosting()
        hosting.note(reports.filter { $0.tab == tab })
        let window = try engine.webView(of: tab).window
        let parked = (window as? NativePopupSuppression.HostWindow).map(LiveHosting.parkedState)
        hosting.window = parked?.description ?? window.map { "not the host window: \(type(of: $0))" } ?? "no window"
        row.liveHosting = hosting
        guard try await engine.hostingMode(ofTab: tab) == .live, let parked, parked.isParked else {
            let reason = reports.last(where: { $0.tab == tab })?.reason ?? "the switch gave no reason"
            throw OracleFailure.notLive(window: hosting.window ?? "no window", reason: reason)
        }
        if reports.contains(where: { $0.tab == tab && $0.method != .unchanged }), let settle = options.settle {
            _ = try await engine.waitForSettle(in: tab, settle)
        }
    }

    /// Applies the page's preparation steps to the tab's main frame (`PagePreparation`) and records what they did: the
    /// first load's reports, and the count of loads prepared. Nothing when there are no steps.
    func prepare(_ steps: [PreparationStep], in tab: TabID, row: inout PageRow) async throws {
        guard !steps.isEmpty else { return }
        let reports = try await PagePreparation.apply(steps, in: try engine.webView(of: tab))
        var preparation = row.preparation ?? PreparationReport()
        if preparation.steps.isEmpty { preparation.steps = reports }
        preparation.loadsPrepared += 1
        row.preparation = preparation
    }

    /// Reads the tab through the engine's snapshot read (what the read tool's snapshot mode returns) and checks that the
    /// snapshot's refs are the held read's, which the clicks resolve against.
    func snapshotRead(_ tab: TabID, row: inout PageRow) async throws -> CheckedRead {
        let (snapshot, read) = try await engine.checkedSnapshotRead(tab)
        guard row.check(snapshot, against: read) else {
            throw OracleFailure.snapshotMismatch(shown: snapshot.lines.compactMap(\.ref).count, held: read.refs.count)
        }
        return read
    }

    /// The refs that may be sampled, in read order. The only exclusion: without the menu gate a `<select>` cannot be
    /// clicked safely (the engine refuses it, ofs-b29), so selects leave the population and are counted.
    static func eligible(_ refs: [CheckedRead.Ref], menuRoute: NativePopupSuppression.MenuRoute?, row: inout PageRow) -> [CheckedRead.Ref] {
        row.refsAvailable = refs.count
        var out: [CheckedRead.Ref] = []
        for ref in refs {
            if ref.nodeName == "select", menuRoute != .menuGate {
                row.exclude(because: "select without the menu gate (ofs-b29)")
                continue
            }
            out.append(ref)
        }
        row.eligible = out.count
        return out
    }

    /// A key per ref that survives a reload: role, tag, name and the occurrence among refs with the same three.
    static func stableKeys(_ refs: [CheckedRead.Ref]) -> [String] {
        var seen: [String: Int] = [:]
        return refs.map { ref in
            let base = "\(ref.role)|\(ref.nodeName)|\(ref.name)"
            let occurrence = seen[base, default: 0]
            seen[base] = occurrence + 1
            return "\(base)#\(occurrence)"
        }
    }

    // MARK: One click

    /// Resolves the ref through the bridge, arms every frame of the read, makes the click and judges it. `reload` is
    /// true when the page must be loaded again before the next sample.
    func click(_ item: CheckedRead.Ref, position: Int, read: CheckedRead, in tab: TabID, action: Action,
               options: Options) async -> (record: ClickRecord, reload: Bool) {
        var record = ClickRecord(position: position, ref: item.ref, role: item.role, name: Self.short(item.name), nodeName: item.nodeName,
                                 frame: Self.frameLabel(item.frameKey, in: read), outcome: .unresolved)
        // 1. The bridge's own checks, as an action on the ref would meet them.
        let resolved: CheckedRead.Ref
        do {
            resolved = try await engine.checkedResolve(item.ref, in: tab)
        } catch {
            record.cause = Self.cause(of: error, step: "resolve")
            return (record, false)
        }
        guard let scriptRef = resolved.scriptRef, let frameKey = resolved.frameKey else {
            record.cause = "no-script-ref"
            record.note = "the join did not reach the element, so the oracle cannot judge it"
            return (record, false)
        }
        // 2. Arm every frame the read listed, so a click that lands in another frame is seen there.
        generation += 1
        let sample = generation
        for frame in read.frames {
            guard let reply = try? await engine.checkedScript(OracleScript.arm, arguments: ["generation": sample], inFrame: frame.key, of: tab)
                as? [String: Any] else { continue }
            if reply["installedNow"] as? Bool == true { lateInstalls.insert(frame.key) }
            if reply["relistened"] as? Bool == true { relistens += 1 }
        }
        // 3. Before a click by the point route (spi, nsevent): is the element in view, and does its frame's hit test reach it?
        var scrollBefore: (Double, Double)?
        if case .route(let route) = action, route.usesPointRoute,
           let geometry = try? await engine.checkedScript(OracleScript.geometry, arguments: ["ref": scriptRef], inFrame: frameKey, of: tab)
            as? [String: Any], geometry["status"] as? String == "ok" {
            record.inViewport = geometry["inViewport"] as? Bool
            record.hitTestOk = geometry["hit"] as? Bool
            scrollBefore = (Self.number(geometry["scrollX"]), Self.number(geometry["scrollY"]))
        }
        let mark = events.count
        let view = try? engine.webView(of: tab)
        let urlBefore = view?.url
        // 4. The click.
        switch action {
        case .route(.js):
            do {
                let reply = try await engine.checkedScript(OracleScript.dispatchClick, arguments: ["ref": scriptRef], inFrame: frameKey, of: tab)
                if (reply as? [String: Any])?["status"] as? String == "gone" {
                    record.cause = "gone"
                    return (record, false)
                }
            } catch {
                record.cause = Self.cause(of: error, step: "dispatch")
                return (record, false)
            }
        case .route(.spi), .route(.nsevent):
            // The point route (ofs-vhe.8), as the click tool takes it: the ref as the snapshot showed it, on the route the
            // session is pinned to (`make`): `_performInteraction` at the point on spi, a mouse-down and a mouse-up sent to
            // the tab's parked host window on nsevent. First the identity check alone, timed, for its cost (the click runs
            // it again).
            if resolved.uid != nil, let timed = try? await engine.checkedIdentity(item.ref, in: tab) {
                record.identityMs = Self.rounded(timed.milliseconds)
                record.identityPassed = timed.checked
            }
            let clock = ContinuousClock()
            let start = clock.now
            do {
                let outcome = try await engine.perform(.click(.ref(item.ref)), in: tab, timeout: .seconds(10))
                record.clickMs = Self.rounded(Self.milliseconds(clock.now - start))
                record.checksMs = outcome.actionability.map { Self.rounded(Self.milliseconds($0.elapsed)) }
                if outcome.openedDialog != nil { record.note = "a dialog opened" }
            } catch {
                record.clickMs = Self.rounded(Self.milliseconds(clock.now - start))
                Self.failure(of: error).apply(to: &record)
                await dismissDialogs(in: tab)
                return (record, false)
            }
        case .script(let expression):
            _ = try? await engine.checkedScript(expression, inFrame: frameKey, of: tab)
        }
        // 5. Give a navigation or popup the click started time to show itself, then clear up after it.
        try? await Task.sleep(for: options.postClickWait)
        let popups = await closePopups(since: mark)
        if await dismissDialogs(in: tab) > 0 { record.note = "a dialog opened" }
        var navigation = navigationEvent(since: mark, in: tab)
        if navigation == nil, let view, view.url != urlBefore { navigation = "url changed" }
        if navigation == nil, let view, view.isLoading { navigation = "main frame loading" }
        // 6. The verdict, in the ref's frame.
        var verdict: [String: Any]?
        do {
            verdict = try await engine.checkedScript(OracleScript.verdict, arguments: ["ref": scriptRef, "generation": sample],
                                                     inFrame: frameKey, of: tab) as? [String: Any]
        } catch EngineError.staleRef(_, reason: .documentChanged) {
            navigation = navigation ?? "the ref's frame holds another document"
        } catch {
            record.note = Self.cause(of: error, step: "verdict")
        }
        if let verdict {
            record.trusted = verdict["trusted"] as? Bool
            record.target = verdict["target"] as? String
            record.retargeted = verdict["retargeted"] as? String
            record.relation = verdict["relation"] as? String
            if let press = verdict["pressTarget"] as? String, press != record.target { record.pressTarget = press }
            if let scrollBefore {
                record.scrolled = scrollBefore != (Self.number(verdict["scrollX"]), Self.number(verdict["scrollY"]))
            }
        }
        if let navigation {
            record.outcome = .navigated
            record.cause = navigation
            return (record, true)
        }
        if popups > 0 {
            record.outcome = .popup
            record.cause = "the page opened \(popups) tab(s)"
            return (record, true)
        }
        guard let verdict, verdict["status"] as? String == "ok" else {
            record.outcome = .unresolved
            record.cause = record.note ?? "no-recorder"
            return (record, false)
        }
        if verdict["hit"] as? Bool == true {
            record.outcome = .hit
            return (record, false)
        }
        record.outcome = .miss
        if (verdict["clicks"] as? Int ?? 0) > 0 {
            if record.relation == "ancestor" {
                record.cause = "landed-on-ancestor"
            } else if record.inViewport == false {
                record.cause = "out-of-view"
            } else if record.hitTestOk == false {
                record.cause = "covered"
            } else {
                record.cause = "elsewhere"
            }
            return (record, false)
        }
        for frame in read.frames where frame.key != frameKey {
            guard let summary = try? await engine.checkedScript(OracleScript.summary, arguments: ["generation": sample], inFrame: frame.key, of: tab)
                as? [String: Any], (summary["clicks"] as? Int ?? 0) > 0 else { continue }
            record.target = "\(Self.frameLabel(frame.key, in: read)): \(summary["target"] as? String ?? "?")"
            record.trusted = summary["trusted"] as? Bool
            if await landedInHeldFrame(frame, ref: scriptRef, refFrame: frameKey, nodeName: item.nodeName, read: read, in: tab) {
                record.outcome = .hit
                record.relation = "inside-frame"
                return (record, false)
            }
            record.cause = "other-frame"
            return (record, false)
        }
        record.cause = verdict["connected"] as? Bool == false ? "gone" : "no-click"
        if record.inViewport == false { record.note = "the element was out of view" }
        return (record, false)
    }

    /// For a frame element's ref (`iframe`, `frame`, `object`): whether `landed` is the frame the element holds, or a
    /// frame inside it (its path in the read extends the held frame's).
    private func landedInHeldFrame(_ landed: CheckedRead.Frame, ref: String, refFrame: String, nodeName: String,
                                   read: CheckedRead, in tab: TabID) async -> Bool {
        guard ["iframe", "frame", "object"].contains(nodeName),
              let key = await heldFrameKey(ref: ref, refFrame: refFrame, in: tab),
              let held = read.frames.first(where: { $0.key == key }) else { return false }
        return landed.key == held.key
            || (landed.path.count > held.path.count && Array(landed.path.prefix(held.path.count)) == held.path)
    }

    /// The read's key for the frame a frame element holds, asked of WebKit rather than worked out: a handle of the agent
    /// world for the element's content window gives that frame's `WKFrameInfo` (as the reader's frame enumeration gets
    /// it), and the reader script there gives its document id, which is the frame's key in the read. Nothing is counted
    /// or walked, so neither a frame inserted or removed since the read nor a change to the reader's frame order can
    /// credit a click in another frame (`RefOracleTests.frameRule`). Nil when the element is gone, holds no window, or
    /// the frame does not answer within 3 s.
    private func heldFrameKey(ref: String, refFrame: String, in tab: TabID) async -> String? {
        guard let handle = (try? await engine.checkedScript(OracleScript.heldWindow, arguments: ["ref": ref], inFrame: refFrame, of: tab))
                as? WKJSHandle,
              let view = try? engine.webView(of: tab),
              let held: HeldFrame = try? await awaitCallback("held frame", timeout: .seconds(3), { done in
                  handle.getWindowProxyFrame { frame in done(HeldFrame(frame: frame)) }
              }),
              let frame = held.frame else { return nil }
        let reply: HeldFrame.Key? = try? await awaitCallback("held frame's document", timeout: .seconds(3)) { done in
            view.callAsyncJavaScript(OracleScript.documentId, arguments: [:], in: frame, in: WebKitEngine.agentWorld) { result in
                done(HeldFrame.Key(value: (try? result.get()) as? String))
            }
        }
        return reply?.value
    }

    // MARK: Clearing up

    /// Closes every tab a page opened since event `mark`. The click recorder stops every page handler, so none is
    /// expected; one that appears anyway is closed at once and counted.
    private func closePopups(since mark: Int) async -> Int {
        var closed = 0
        for event in events[min(mark, events.count)...] {
            guard case .tabOpened(let popup, _) = event else { continue }
            try? await engine.closeTab(popup)
            closed += 1
        }
        popupsClosed += closed
        return closed
    }

    /// Dismisses every held confirm or prompt on the tab (alerts are accepted by the engine's policy and never held).
    @discardableResult
    private func dismissDialogs(in tab: TabID) async -> Int {
        var dismissed = 0
        while let open = try? await engine.openDialogs(in: tab), !open.isEmpty, dismissed < 10 {
            _ = try? await engine.answerDialog(.dismiss, in: tab)
            dismissed += 1
        }
        dialogsDismissed += dismissed
        return dismissed
    }

    /// The first main-frame navigation event of `tab` since event `mark`, described.
    private func navigationEvent(since mark: Int, in tab: TabID) -> String? {
        for event in events[min(mark, events.count)...] {
            switch event {
            case .navigationCommitted(tab, _): return "main frame committed a navigation"
            case .navigationFailed(tab, _, _): return "main frame navigation failed (blocked or refused)"
            case .navigationFinished(tab, _): return "main frame finished a navigation"
            case .urlChanged(tab, _): return "url changed"
            case .redirected(tab, _, _): return "redirected"
            default: continue
            }
        }
        return nil
    }

    // MARK: Helpers

    static func frameLabel(_ key: String?, in read: CheckedRead) -> String {
        guard let key, let index = read.frames.firstIndex(where: { $0.key == key }) else { return "unknown frame" }
        if index == 0 { return "main" }
        return read.frames[index].isCrossOrigin ? "frame \(index) (cross-origin)" : "frame \(index)"
    }

    /// The name with whitespace collapsed, cut to 40 characters.
    static func short(_ text: String) -> String {
        let collapsed = text.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        return collapsed.count > 40 ? String(collapsed.prefix(39)) + "~" : collapsed
    }

    /// A short, text-free category for an engine error.
    static func cause(of error: any Error, step: String) -> String {
        guard let error = error as? EngineError else { return "\(step): error" }
        switch error {
        case .staleRef(_, let reason):
            let kind = switch reason {
            case .documentChanged: "document changed"
            case .notInLatestRead: "not in latest read"
            case .elementGone: "element gone"
            case .unknown: "unknown ref"
            }
            return "\(step): stale (\(kind))"
        case .timedOut: return "\(step): timed out"
        case .capabilityUnavailable: return "\(step): capability unavailable"
        case .invalidRequest: return "\(step): invalid request"
        case .actionFailed(let message): return "\(step): failed (\(message.prefix(60)))"
        case .scriptFailed(let message): return "\(step): script failed (\(message.prefix(60)))"
        case .blockedByDialog: return "\(step): blocked by a dialog"
        case .targetRefused(_, let reason): return "\(step): refused (\(reason.check))"
        case .notActionable(let failure): return "\(step): not actionable (\(failure.finding.check))"
        default: return "\(step): \(String(describing: error).prefix(60))"
        }
    }

    /// How a click at a ref that `perform` did not make is counted, on either route that takes the point route (spi and
    /// nsevent share its checks, so the same error gives the same outcome on both):
    /// - a refusal that names a cover (`covered`, `intercepted`; `targetRefused`, or `notActionable` after the one pass the
    ///   zero cap allows) is `refused`, with the check and the cover;
    /// - `capabilityUnavailable` with the gap `notOnRoute` is `routeGap`, with the route's reason (its first clause);
    /// - `capabilityUnavailable` with the gap `noInputRoute` is unresolved, `action: no input route`: the router ruled the
    ///   pinned route out before anything was sent (on nsevent, a tab not hosted live);
    /// - `capabilityUnavailable` with the gap `sessionRevealed` is unresolved, `action: session revealed`: the NSEvent route
    ///   was refused while a session window was shown to the person, which says nothing about the ref (ofs-i77);
    /// - anything else is unresolved, with the error's short category (`cause(of:step:)`).
    static func failure(of error: EngineError) -> ClickFailure {
        if let reason = error.refusal, let cover = cover(of: reason) {
            var failure = ClickFailure(outcome: .refused, cause: reason.check)
            failure.refusal = reason.check
            failure.cover = cover.description
            // An intercepted click was sent and stopped by the guard; read what the recorder saw of it.
            if case .intercepted = reason { failure.note = "the guard stopped the input after it was sent" }
            return failure
        }
        switch error {
        case .capabilityUnavailable(let detail, gap: .notOnRoute):
            var failure = ClickFailure(outcome: .routeGap, cause: "not-on-route")
            failure.routeGap = gapReason(detail)
            return failure
        case .capabilityUnavailable(let detail, gap: .noInputRoute):
            var failure = ClickFailure(outcome: .unresolved, cause: "action: no input route")
            failure.note = String(detail.prefix(200))
            return failure
        case .capabilityUnavailable(let detail, gap: .sessionRevealed):
            var failure = ClickFailure(outcome: .unresolved, cause: "action: session revealed")
            failure.note = String(detail.prefix(200))
            return failure
        default:
            return ClickFailure(outcome: .unresolved, cause: cause(of: error, step: "action"))
        }
    }

    /// A route gap's reason for counting: the detail's first clause (up to the first semicolon), cut to 100 characters.
    /// The detail is Offstage's fixed words (`NSEventInput`), never the page's.
    static func gapReason(_ detail: String) -> String {
        let clause = detail.split(separator: ";", maxSplits: 1).first.map { $0.trimmingCharacters(in: .whitespaces) } ?? detail
        return clause.count > 100 ? String(clause.prefix(99)) + "~" : clause
    }

    /// What covers the element, for a refusal that names a cover (`covered`, `intercepted`); nil for any other.
    static func cover(of reason: TargetRefusal) -> CoveringElement? {
        switch reason {
        case .covered(let cover), .intercepted(let cover): cover
        default: nil
        }
    }

    static func number(_ value: Any?) -> Double { (value as? NSNumber)?.doubleValue ?? 0 }

    static func milliseconds(_ duration: Duration) -> Double {
        let parts = duration.components
        return Double(parts.seconds) * 1000 + Double(parts.attoseconds) / 1e15
    }

    /// To a tenth of a millisecond.
    static func rounded(_ milliseconds: Double) -> Double { (milliseconds * 10).rounded() / 10 }
}

/// What became of a click at a ref that the route did not make (`RefOracle.failure(of:)`): the outcome and its cause, and
/// for a refusal its check and cover, for a route gap the route's reason.
struct ClickFailure: Equatable, Sendable {
    var outcome: ClickOutcome
    var cause: String
    var refusal: String?
    var cover: String?
    var routeGap: String?
    var note: String?

    init(outcome: ClickOutcome, cause: String) {
        self.outcome = outcome
        self.cause = cause
    }

    /// Writes the failure into `record`; a note already there is kept unless the failure has its own.
    func apply(to record: inout ClickRecord) {
        record.outcome = outcome
        record.cause = cause
        record.refusal = refusal
        record.cover = cover
        record.routeGap = routeGap
        if let note { record.note = note }
    }
}

/// NSEvent route: how a page's tab was hosted live (`RefOracle.hostLive`), one switch after each load of the page, and
/// what its window was after the last one. Offstage's words only, never page text.
struct LiveHosting: Codable, Sendable, Equatable {
    /// The window's state that the route relies on and the run's invisibility needs.
    struct ParkedState: Equatable, CustomStringConvertible {
        var alpha: Double
        var ignoresMouse: Bool
        var isKey: Bool
        var canBecomeKey: Bool
        /// Where the window server has the window (its coordinates, origin at the top left of the main display), and
        /// whether that meets an online display, asleep ones included (`DisplayGeometry`). Nil bounds: not listed.
        var bounds: CGRect?
        var onDisplay: Bool

        /// Parked: transparent, click-through, not key and unable to become key, and listed by the window server as off
        /// every display. A window the server does not list could be anywhere, so it is not parked.
        var isParked: Bool { alpha == 0 && ignoresMouse && !isKey && !canBecomeKey && bounds != nil && !onDisplay }

        var description: String {
            let place = bounds.map { "at (\(Int($0.minX)), \(Int($0.minY))) \(Int($0.width))x\(Int($0.height))" } ?? "not listed by the window server"
            return isParked ? "parked host window: alpha 0, click-through, never key, off every display, \(place)"
                : "host window not parked: alpha \(alpha), click-through \(ignoresMouse), key \(isKey), can become key "
                    + "\(canBecomeKey), on a display \(onDisplay), \(place)"
        }
    }

    /// Switches made: one after each load (the first and every reload).
    var switches = 0
    /// Switches by how they went: `in-place` (the same view moved into the window), `replaced` (a view made for live
    /// hosting, the page restored), `unchanged` (live already, brought to the front).
    var byMethod: [String: Int] = [:]
    /// The longest switch, in milliseconds.
    var msMax: Double?
    /// The lowest animation-frame rate the switch's rendering probe read, when it ran.
    var framesPerSecondMin: Double?
    /// The switches' reasons, in Offstage's words, each once (cut to 160 characters).
    var reasons: [String] = []
    /// The tab's window after the last switch (`ParkedState`).
    var window: String?

    /// Adds the reports of one switch for the tab (the target's own report; a switch of one tab in a one-tab session
    /// moves no other).
    mutating func note(_ reports: [HostingSwitchReport]) {
        for report in reports {
            switches += 1
            byMethod[report.method.rawValue, default: 0] += 1
            msMax = max(msMax ?? 0, (report.elapsedMilliseconds * 10).rounded() / 10)
            if let fps = report.framesPerSecond { framesPerSecondMin = min(framesPerSecondMin ?? fps, (fps * 10).rounded() / 10) }
            if let reason = report.reason {
                let short = reason.count > 160 ? String(reason.prefix(159)) + "~" : reason
                if !reasons.contains(short) { reasons.append(short) }
            }
        }
    }

    @MainActor
    static func parkedState(_ window: NSWindow) -> ParkedState {
        let bounds = RunGuard.windowServerBounds(of: window.windowNumber)
        return ParkedState(alpha: window.alphaValue, ignoresMouse: window.ignoresMouseEvents, isKey: window.isKeyWindow,
                           canBecomeKey: window.canBecomeKey, bounds: bounds,
                           onDisplay: bounds.map { DisplayGeometry.isOnDisplay($0, displays: DisplayGeometry.frames()) } ?? false)
    }
}

/// A frame and its document id carried across WebKit's completion handlers; only touched on the main actor.
private struct HeldFrame: @unchecked Sendable {
    struct Key: Sendable { let value: String? }
    let frame: WKFrameInfo?
}

/// A run that cannot measure what the agent gets.
enum OracleFailure: Error, CustomStringConvertible {
    /// The snapshot read's refs are not the held read's refs.
    case snapshotMismatch(shown: Int, held: Int)
    /// NSEvent route: after the hosting switch the tab was not live in its parked host window, so the route could not be
    /// measured on it. The window as found and the switch's reason, in Offstage's words.
    case notLive(window: String, reason: String)

    var description: String {
        switch self {
        case .snapshotMismatch(let shown, let held):
            "the snapshot's refs (\(shown)) are not the held read's refs (\(held)) in order"
        case .notLive(let window, let reason):
            "the tab did not go live in its parked host window (\(window)); the switch said: \(reason)"
        }
    }
}
