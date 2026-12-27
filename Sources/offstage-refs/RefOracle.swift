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
    /// SPI route (the point route, ofs-vhe.8): no input was sent because the element is covered at every point Offstage
    /// found for it, and the refusal names what covers it (`TargetRefusal.covered`, or `.intercepted` when the cover
    /// arrived as the input was sent). Not a hit, and not a miss: the route did what it must do when an overlay is on
    /// top. It counts against the rate like a miss; the rate with refusals left out of the denominator is reported
    /// beside it (`PageRow.rateExcludingRefusals`), and the gate is the first.
    case refused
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
    /// SPI route: before the click, whether the element had a point in its frame's viewport, and whether the frame's
    /// hit test at that point reached it (no scrolling).
    var inViewport: Bool?
    var hitTestOk: Bool?
    /// The ref's frame scrolled during the click.
    var scrolled: Bool?
    /// A refused sample (`ClickOutcome.refused`): the refusal's check (`covered`, `intercepted`) and what covers the
    /// element, as the engine named it: role, short name, tag, and where it is.
    var refusal: String?
    var cover: String?
    /// SPI route: WebKit's identity check alone on the ref's element (a uid line), run and timed just before the click
    /// (`checkedIdentity`), in milliseconds, and whether it passed; and the whole click at the ref (resolution,
    /// identity, point, frames above, guard, input), in milliseconds.
    var identityMs: Double?
    var identityPassed: Bool?
    var clickMs: Double?
    /// SPI route: the actionability checks' share of `clickMs` (ofs-vhe.13: the element's state and the stable check, one
    /// pass), in milliseconds, for a click that went out.
    var checksMs: Double?
    var note: String?
}

/// The oracle: a hidden `WebKitEngine` session whose tabs carry the loopback fence and the click recorder; it reads a
/// page through the reader bridge, samples its refs and clicks each one by the chosen route.
///
/// Miss, unresolved and refused causes:
/// - resolution (`resolve: stale <reason>`, `no-script-ref`, `gone`): the bridge refused the ref, or the element left;
/// - `action: ...`: the route itself failed (the engine's error kind), including a point-route refusal for another
///   reason than a cover (`action: refused (no-box)`, `out-of-view`, `identity-mismatch`, ...), which is unresolved;
/// - `covered` / `intercepted` (outcome `refused`): SPI route, the point route refused because something covers the
///   element, and named it (`ClickRecord.cover`); its own outcome. A refusal because the element is clipped at its
///   place (`action: refused (clipped)`) is unresolved: nothing covers it, a user could not click it either;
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
    /// gated run's pages stored is seen by their second load).
    static func make(engine existing: WebKitEngine? = nil) async throws -> RefOracle {
        let engine = existing ?? WebKitEngine()
        // `--route spi` measures the SPI route alone: the input router's fallthrough (ofs-vhe.10) must never turn a failed
        // SPI click into a script click here. Pinned whichever engine it is, before the session is made (a session takes the
        // engine's router when it is created). `--route js` sends no input through the engine.
        engine.pinInputRoute(.spi)
        // One pass of the actionability checks (ofs-vhe.13) and no wait: the oracle asks where a click on a still page
        // lands, which waiting does not change, and a sample under an overlay that never goes (BBC as is) would otherwise
        // spend the 5 s cap for the same refusal. Every check still runs once, so `click_ms` includes their cost and
        // `checks_ms` gives it alone.
        engine.setActionabilityCap(.zero)
        let session = try await engine.createSession(SessionOptions(storage: .ephemeral))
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

    /// Loads the page in a new tab, prepares it (its declared steps, unless `applyPreparation` is false), reads it,
    /// samples its refs and clicks each sample. A navigation or popup reloads the page, prepares it again and reads it
    /// again; the remaining samples are found again by role, tag, name and occurrence. A preparation step that fails
    /// (its target missing, or the overlay still there) fails the page as an error.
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
        do {
            try await load(page.url, in: tab, options: options)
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
        // 3. Before an SPI click: is the element in view, and does its frame's hit test reach it?
        var scrollBefore: (Double, Double)?
        if case .route(.spi) = action,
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
        case .route(.spi):
            // The point route (ofs-vhe.8), as the click tool takes it: the ref as the snapshot showed it. First the
            // identity check alone, timed, for its cost (the click runs it again).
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
                // A cover is refused at once with the zero cap: `notActionable` after one pass (ofs-vhe.13), or
                // `targetRefused` for what waiting cannot clear.
                if let reason = error.refusal, let cover = Self.cover(of: reason) {
                    record.outcome = .refused
                    record.refusal = reason.check
                    record.cover = cover.description
                    record.cause = reason.check
                    // An intercepted click was sent and stopped by the guard; read what the recorder saw of it.
                    if case .intercepted = reason { record.note = "the guard stopped the input after it was sent" }
                    await dismissDialogs(in: tab)
                    return (record, false)
                }
                record.cause = Self.cause(of: error, step: "action")
                await dismissDialogs(in: tab)
                return (record, false)
            }
        case .route(.nsevent):
            record.cause = "route-unavailable"
            return (record, false)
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

/// A frame and its document id carried across WebKit's completion handlers; only touched on the main actor.
private struct HeldFrame: @unchecked Sendable {
    struct Key: Sendable { let value: String? }
    let frame: WKFrameInfo?
}

/// A run that cannot measure what the agent gets.
enum OracleFailure: Error, CustomStringConvertible {
    /// The snapshot read's refs are not the held read's refs.
    case snapshotMismatch(shown: Int, held: Int)

    var description: String {
        switch self {
        case .snapshotMismatch(let shown, let held):
            "the snapshot's refs (\(shown)) are not the held read's refs (\(held)) in order"
        }
    }
}
