import AppKit
import CorpusPreparation
import Foundation
import OffstageEngine
import WebKit
@_spi(Check) import WebKitEngine

/// The comparison, per page: load the page in a hidden tab, apply the page's declared preparation steps (harness/corpus/
/// pages.json, those naming `reader-bar`: BBC's consent banner, decision of 2026-12-24 on ofs-vhe.6; `PagePreparation`,
/// shared with offstage-refs), take Playwright's AI snapshot and the production snapshot read of the same document, then
/// judge the bar items the confirming bake-off judged, with its rules:
///
/// 1. Hidden lines: every interactive production line (a ref and an interactive role) resolved in Offstage's world and
///    checked with `checkVisibility({visibilityProperty: true})`; the item passes with 0 unrendered.
/// 2. Input, by census: every interactive line of each reader tried once, from scroll position 0. Production: the
///    ref's element, the point with the children fallback (scrolled into view when needed; a same-origin subframe's
///    point moved into the main frame, which must hit the frame element), the document's hit test, and when it passes,
///    the engine's trusted hover at that point (`perform(.hover(.point))`) read back by a recorder in the element's
///    frame. Playwright: the aria-ref's element, its own first box (the bake-off's `playwright` route), the same hit
///    test and hover. The item passes when every production hover whose hit test passed landed and the production
///    hit-test pass rate is at least Playwright's. The hit test is shadow-aware (ruling of 2026-12-24, ofs-vhe.33;
///    `BarScripts.helpers`): it descends through open shadow roots from the document's hit, never into a closed one, and
///    "the element or inside it" follows the event path across shadow boundaries; the hover's verdict uses the same
///    relation. Each tally also counts the hit test before the ruling (`hitTestOkDocument`) and the hits that stopped at
///    a host with a closed root (`closedRootStops`).
/// 3-5. Coverage, names, roles, thresholds 97%, 95%, 99%: on reachable lines, matched by element (`BarReachable`; the
///    user's ruling of 2026-12-24, ofs-vhe.30, with its follow-ups on ofs-vhe.6 and ofs-vhe.33). Playwright lines that
///    Playwright itself finds unrendered or that fail its own (shadow-aware) hit test in the census are left out, on
///    every page (no exception since BBC's banner is cleared first), and each remaining line's production line is the
///    one on its element, by the identity cross-check (marks the production side writes from Offstage's world). The
///    synthesis's name-based rule (`BarCompare`, with its URL fallback, over every Playwright line) is reported beside it
///    for information (`nameRule`), never gated; so is the previous run's judgement (`previousRun`, BarMain).
/// 6. The fixture: every element with an explicit role, a widget role and a `data-expect` must have a production line
///    with a ref and that role. ElementInternals-only widgets are exempt (decision 2026-12-24, ofs-vhe.1).
///
/// Only counts and roles go to the report; page text (both snapshots, the lists of misses) goes to `rawDirectory`.
@MainActor
final class BarRun {
    static let barDescription: [String: String] = [
        "1": "0 hidden interactive lines: checkVisibility({visibilityProperty:true}) false for no interactive production line",
        "2": "census: every production hover whose hit test passes lands, and the production hit-test pass rate >= Playwright's; the hit test descends through open shadow roots (decision 2026-12-24, ofs-vhe.33)",
        "3": "coverage of Playwright's reachable named interactive lines >= 97%, matched by element (lines Playwright finds unrendered or that fail its own hit test left out, on every page; decisions 2026-12-24, ofs-vhe.30, ofs-vhe.6)",
        "4": "names of the matched reachable lines equal or contained >= 95%",
        "5": "roles of the matched reachable lines equal >= 99%",
        "6": "fixture: every ARIA widget has a ref and the expected role (ElementInternals-only widgets exempt)",
    ]
    static let markAttribute = "data-ofs-bar"

    let engine: WebKitEngine
    let session: SessionID
    let source: String
    let rawDirectory: String?
    private(set) var dialogs = 0
    private(set) var popupsClosed = 0
    private var events: [EngineEvent] = []
    private var listener: Task<Void, Never>?

    init(engine: WebKitEngine, session: SessionID, events stream: AsyncStream<EngineEvent>, source: String, rawDirectory: String?) {
        self.engine = engine
        self.session = session
        self.source = source
        self.rawDirectory = rawDirectory
        listener = Task { @MainActor [weak self] in
            for await event in stream { self?.events.append(event) }
        }
    }

    static func make(playwrightSource: String, rawDirectory: String?) async throws -> BarRun {
        let engine = WebKitEngine()
        // Item 2's hover is the engine's trusted hover: never moved to the script route by the router (ofs-vhe.10).
        engine.pinInputRoute(.spi)
        let session = try await engine.createSession(SessionOptions(storage: .ephemeral))
        return BarRun(engine: engine, session: session, events: try await engine.events(for: session), source: playwrightSource,
                      rawDirectory: rawDirectory)
    }

    func stop() async {
        try? await engine.unload(session, depth: .releasePages)
        listener?.cancel()
    }

    struct Failure: Error, CustomStringConvertible { let description: String }

    // MARK: A page

    /// `prepare`: the page's declared steps for this harness, applied after the load (and its settle wait) and before
    /// either reader reads; checked again after the census (`PagePreparation.recheck`). A step whose target is missing,
    /// whose overlay remains or comes back fails the page as an error (exit 2).
    func measure(id: String, url: URL, census: Bool, settle: Duration, prepare steps: [PreparationStep] = []) async -> [String: Any] {
        let started = ContinuousClock.now
        var row: [String: Any] = ["page": id, "url": url.absoluteString, "census": census, "run": steps.isEmpty ? "plain" : "prepared"]
        let tab: TabID
        do {
            tab = try await engine.openTab(in: session)
            try engine.webView(of: tab).configuration.userContentController.add(try await BarFence.ruleList())
            _ = try await engine.navigate(tab, to: .url(url), timeout: .seconds(60))
            let settled = try await engine.waitForSettle(in: tab, SettleRequest(signals: [.navigation, .dom], quietWindow: .milliseconds(500),
                                                                                  cap: .seconds(8)))
            row["settle"] = settled.isSettled ? "settled" : "cap: \(settled.reason.map { "\($0)" } ?? "?")".prefix(120).description
        } catch {
            row["error"] = "load: \(error)"
            return row
        }
        var preparation: [String: Any]?
        if !steps.isEmpty {
            do {
                let reports = try await PagePreparation.apply(steps, in: try engine.webView(of: tab))
                preparation = ["steps": Self.json(reports) ?? NSNull(), "loadsPrepared": 1]
                row["preparation"] = preparation
            } catch {
                row["error"] = "prepare: \(error)"
                try? await engine.closeTab(tab)
                return row
            }
        }
        do {
            try await Task.sleep(for: settle)
        } catch {
            row["error"] = "load: \(error)"
            return row
        }
        let mark = events.count
        do {
            try await measure(id: id, tab: tab, census: census, row: &row)
            // The overlay stayed gone while both readers read and the census ran: the same checks once more.
            if var preparation {
                let rechecks = try await PagePreparation.recheck(steps, in: try engine.webView(of: tab))
                preparation["recheckAfterMeasuring"] = Self.json(rechecks) ?? NSNull()
                row["preparation"] = preparation
            }
        } catch {
            row["error"] = "\(error)"
        }
        for event in events[min(mark, events.count)...] {
            switch event {
            case .tabOpened(let popup, _):
                try? await engine.closeTab(popup)
                popupsClosed += 1
            case .dialogOpened: dialogs += 1
            default: break
            }
        }
        try? await engine.closeTab(tab)
        row["seconds"] = Self.seconds(since: started)
        return row
    }

    private func measure(id: String, tab: TabID, census: Bool, row: inout [String: Any]) async throws {
        let webView = try engine.webView(of: tab)
        let pw = PlaywrightSide(webView: webView, source: source)
        let install = await pw.install()
        guard install["error"] == nil, let pwText = await pw.snapshot() else { throw Failure(description: "Playwright did not install or read: \(install)") }
        let pwLines = PlaywrightParse.lines(pwText)
        let pwInteractive = pwLines.filter(\.isInteractive)

        let readStarted = ContinuousClock.now
        let (snapshot, read) = try await engine.checkedSnapshotRead(tab)
        let readSeconds = Self.seconds(since: readStarted)
        let shown = snapshot.lines.filter { $0.ref != nil }
        guard shown.map(\.ref) == read.refs.map(\.ref) else {
            throw Failure(description: "the snapshot's refs are not the held read's (\(shown.count) against \(read.refs.count))")
        }
        let mainKey = read.frames.first(where: \.isMainFrame)?.key
        let items = zip(shown, read.refs).enumerated().map { index, pair in
            ProductionItem(index: index, ref: pair.1.ref, scriptRef: pair.1.scriptRef, frameKey: pair.1.frameKey,
                           isMainFrame: pair.1.frameKey == nil || pair.1.frameKey == mainKey, role: pair.0.role, name: pair.0.name,
                           inline: pair.0.inline, scriptName: pair.0.scriptName, url: pair.0.url, nodeName: pair.1.nodeName,
                           isOrphan: pair.1.isOrphan)
        }
        let interactive = items.filter(\.isInteractive)
        row["playwright"] = ["refLines": pwLines.count, "interactive": pwInteractive.count,
                             "interactiveNamed": pwInteractive.filter { !Bar.norm($0.pwName).isEmpty }.count,
                             "interactiveByRole": Dictionary(grouping: pwInteractive, by: \.role).mapValues(\.count)]
        row["production"] = ["lines": snapshot.lines.count, "refLines": items.count, "interactive": interactive.count,
                             "interactiveByRole": Dictionary(grouping: interactive, by: \.role).mapValues(\.count),
                             "scriptRefs": items.filter { $0.ref.hasPrefix("s") }.count, "noScriptRef": items.filter { $0.scriptRef == nil }.count,
                             "frames": read.frames.count, "omittedFrames": read.omittedFrames, "degraded": read.degraded,
                             "inView": snapshot.lines.filter(snapshot.isInView).count, "readSeconds": readSeconds]
        saveRaw(id, "playwright-ai.yaml", pwText)
        saveRaw(id, "production-snapshot.txt", Self.render(snapshot))

        // 3-5, the previous judgement (information): the name-based rule over every Playwright line.
        let base = webView.url
        let compare = BarCompare.run(pw: pwLines, items: items, base: base)
        row["compare"] = compare.counts

        // 1. Hidden lines (and the fixture's data-fx, read in the same pass).
        let described = await describe(items, in: tab)
        let judged = interactive.filter { described[$0.index] != nil }
        let unrendered = judged.filter { described[$0.index]?["v"] as? Bool == false }
        row["hidden"] = ["interactive": interactive.count, "judged": judged.count, "unrendered": unrendered.count,
                         "unresolved": interactive.count - judged.count,
                         "unrenderedByRole": Dictionary(grouping: unrendered, by: \.role).mapValues(\.count),
                         "unrenderedByTag": Dictionary(grouping: unrendered, by: { described[$0.index]?["t"] as? String ?? "?" }).mapValues(\.count)]

        // Identity cross-check.
        let identity = await identityCheck(items: items, pw: pwLines, pwInteractive: pwInteractive, compare: compare, side: pw, tab: tab)
        row["identity"] = identity.report
        row["playwrightHidden"] = identity.pwHidden
        row["nameGaps"] = await diagnose(compare: compare, pw: pwLines, items: items, identity: identity.pairs, side: pw)
        row["unmatchedNamedCauses"] = identity.unmatchedCauses

        // 6. The fixture.
        var fixturePass: Bool?
        if let fixture = await fixtureCheck(id: id, items: items, described: described, snapshot: snapshot, read: read, tab: tab) {
            row["fixture"] = fixture
            fixturePass = fixture["pass"] as? Bool
        }

        // 2. Census.
        var hoverPass: Bool?
        var hitTests: [String: (ok: Bool, why: String?)] = [:]
        if census {
            let pwCensus = await playwrightCensus(pwInteractive, side: pw, tab: tab)
            hitTests = pwCensus.results
            let productionCensus = await productionCensus(interactive, read: read, mainKey: mainKey, tab: tab, id: id)
            let p = productionCensus.tally, w = pwCensus.tally
            let pRate = Self.rate(p["hitTestOk"], p["samples"]), wRate = Self.rate(w["hitTestOk"], w["samples"])
            let landedAll = (p["hitTestOkHoverLanded"] as? Int) == (p["hitTestOk"] as? Int)
            hoverPass = landedAll && pRate >= wRate
            // Each Playwright line whose hit test failed, against the production line on its element (identity).
            let uncoveredWhy = Dictionary(identity.uncovered.map { ($0.ref, $0.why) }, uniquingKeysWith: { a, _ in a })
            var paired: [String: Int] = [:]
            var pairedLines: [String] = []
            for failure in pwCensus.failures {
                let verdict: String
                if let why = uncoveredWhy[failure.ref] {
                    verdict = "no production line (\(why))"
                } else if let index = identity.pairs[failure.ref] {
                    verdict = productionCensus.failed.contains(index) ? "production line, its hit test fails too"
                        : productionCensus.tried.contains(index) ? "production line, its hit test passes" : "production line, not interactive"
                } else {
                    verdict = "not resolved by the identity check"
                }
                paired[verdict, default: 0] += 1
                pairedLines.append("pw no hit \(failure.role) \(Self.q(failure.name)) [\(failure.ref)] \(failure.why) -> \(verdict)")
            }
            saveRaw(id, "census-misses-playwright.txt", pairedLines.joined(separator: "\n") + "\n")
            row["census"] = ["production": p, "playwright": w, "productionRate": pRate, "playwrightRate": wRate,
                             "landedAmongPasses": landedAll, "playwrightHitFailuresByProductionLine": paired]
        }

        // Misses, with page text, for the private folder only.
        var misses: [String] = []
        for i in compare.unmatchedNamed {
            let l = pwLines[i]
            let covering = identity.pairs[l.ref].map { items[$0] }
            misses.append("unmatched pw \(l.role) \(Self.q(l.pwName)) [\(l.ref)] -> " + (covering.map { "production \($0.role) \(Self.q($0.label)) [ref=\($0.ref)]" } ?? "no production line on the element"))
        }
        for (p, x) in compare.namesDiffer {
            misses.append("name pw \(pwLines[p].role) \(Self.q(pwLines[p].pwName)) vs production \(items[x].role) \(Self.q(items[x].label)) [ref=\(items[x].ref)] scriptName=\(Self.q(items[x].scriptName ?? ""))")
        }
        for (p, x) in compare.rolesDiffer {
            misses.append("role pw \(pwLines[p].role) \(Self.q(pwLines[p].pwName)) vs production \(items[x].role) \(Self.q(items[x].label)) [ref=\(items[x].ref)]")
        }
        let pwByRef = Dictionary(pwLines.map { ($0.ref, $0) }, uniquingKeysWith: { a, _ in a })
        for (ref, why) in identity.uncovered {
            misses.append("uncovered pw \(pwByRef[ref]?.role ?? "?") \(Self.q(pwByRef[ref]?.pwName ?? "")) [\(ref)] -> \(why)")
        }
        for item in unrendered {
            misses.append("hidden production \(item.role) \(Self.q(item.label)) [ref=\(item.ref)] <\(described[item.index]?["t"] as? String ?? "?")>")
        }
        saveRaw(id, "misses.txt", misses.joined(separator: "\n") + "\n")

        // 3-5 on reachable lines, matched by element (the ruling of 2026-12-24, ofs-vhe.30), on every page: the hit test
        // is applied wherever the census ran (ofs-vhe.6: BBC's banner is cleared first, so it has no exception).
        let note: String? = census ? nil : "census not run on this page: only unrendered lines left out"
        let lines = pwInteractive.map { line in
            BarReachable.Line(ref: line.ref, role: line.role, name: line.pwName, rendered: identity.rendered[line.ref],
                              hitTest: hitTests[line.ref]?.ok, hitTestWhy: hitTests[line.ref]?.why, pair: identity.pairs[line.ref])
        }
        let reachable = BarReachable.judge(lines: lines, items: items, hitTestApplied: census, hitTestNote: note)
        row["reachable"] = reachable.report
        var reachableMisses: [String] = reachable.leftOut.map { "left out pw \(pwByRef[$0.ref]?.role ?? "?") \(Self.q(pwByRef[$0.ref]?.pwName ?? "")) [\($0.ref)] \($0.why)" }
        reachableMisses += reachable.uncovered.map { "uncovered reachable pw \(pwByRef[$0]?.role ?? "?") \(Self.q(pwByRef[$0]?.pwName ?? "")) [\($0)]" }
        reachableMisses += reachable.namesDiffer.map { "name pw \(Self.q(pwByRef[$0.ref]?.pwName ?? "")) [\($0.ref)] vs production \(Self.q(items[$0.item].label)) [ref=\(items[$0.item].ref)]" }
        reachableMisses += reachable.rolesDiffer.map { "role pw \(pwByRef[$0.ref]?.role ?? "?") [\($0.ref)] vs production \(items[$0.item].role) [ref=\(items[$0.item].ref)]" }
        saveRaw(id, "reachable.txt", reachableMisses.joined(separator: "\n") + "\n")
        let coverage = reachable.coverage, names = reachable.names, roles = reachable.roles
        var items6: [String: Any] = [
            "1": ["pass": unrendered.isEmpty, "unrendered": unrendered.count, "judged": judged.count],
            "3": ["pass": (coverage ?? 0) >= Bar.threshold.coverage, "value": coverage as Any,
                  "matchedNamed": reachable.namedCovered, "named": reachable.named],
            "4": ["pass": (names ?? 0) >= Bar.threshold.names, "value": names as Any,
                  "equalOrContained": reachable.nameEqual + reachable.nameContains, "matchedNamed": reachable.namedCovered],
            "5": ["pass": (roles ?? 0) >= Bar.threshold.roles, "value": roles as Any, "roleExact": reachable.roleExact, "matched": reachable.pairs],
        ]
        // The name rule, for information only: BarCompare's name-based rule over every Playwright line.
        let previousNames = (compare.counts["nameEqual"] as? Int ?? 0) + (compare.counts["nameContains"] as? Int ?? 0)
        row["nameRule"] = [
            "rule": "name-based matching with a URL fallback over every Playwright interactive line (BarCompare); information, never gated",
            "3": ["pass": (compare.coverage ?? 0) >= Bar.threshold.coverage, "value": compare.coverage as Any,
                  "matchedNamed": compare.counts["matchedNamed"] as Any, "named": compare.counts["named"] as Any],
            "4": ["pass": (compare.names ?? 0) >= Bar.threshold.names, "value": compare.names as Any, "equalOrContained": previousNames,
                  "matchedNamed": compare.counts["matchedNamed"] as Any],
            "5": ["pass": (compare.roles ?? 0) >= Bar.threshold.roles, "value": compare.roles as Any,
                  "roleExact": compare.counts["roleExact"] as Any, "matched": compare.counts["matched"] as Any],
        ] as [String: Any]
        if let census = row["census"] as? [String: Any], let p = census["production"] as? [String: Any], let w = census["playwright"] as? [String: Any],
           (p["hitTestOk"] as? Int ?? 0) == 0, (w["hitTestOk"] as? Int ?? 0) == 0 {
            // No reader passes a hit test (as BBC did with its consent frame over the page), so the item cannot be assessed.
            items6["2"] = ["pass": NSNull(), "note": "not assessable: no hit test passes for either reader"]
        } else {
            items6["2"] = hoverPass.map { ["pass": $0] as [String: Any] } ?? ["pass": NSNull(), "note": "census not run on this page"]
        }
        // The decision's scope: items 1-5 on the corpus pages, item 6 on the fixture. On the fixture, items 1-5 are
        // reported for information, as the bake-off reported them.
        if let fixturePass {
            row["bar"] = ["6": ["pass": fixturePass]]
            row["information"] = items6
        } else {
            row["bar"] = items6
        }
        let bar = row["bar"] as? [String: Any] ?? [:]
        let measured = bar.values.compactMap { ($0 as? [String: Any])?["pass"] as? Bool }
        row["barPass"] = !measured.contains(false)
        row["unmeasured"] = bar.filter { (($0.value as? [String: Any])?["pass"] as? Bool) == nil }.map(\.key).sorted()
    }

    // MARK: Production lines in Offstage's world

    /// Per item index: rendered (`v`), tag (`t`), data-fx (`fx`), for every item with a script ref; absent when the ref
    /// did not resolve.
    private func describe(_ items: [ProductionItem], in tab: TabID) async -> [Int: [String: Any]] {
        var out: [Int: [String: Any]] = [:]
        for (key, group) in Dictionary(grouping: items.filter { $0.scriptRef != nil && $0.frameKey != nil }, by: { $0.frameKey! }) {
            for start in stride(from: 0, to: group.count, by: 400) {
                let chunk = Array(group[start..<min(start + 400, group.count)])
                let reply = Self.parse(try? await engine.checkedScript(BarScripts.describeRefs, arguments: ["refs": chunk.map { $0.scriptRef! }],
                                                                       inFrame: key, of: tab, timeout: .seconds(60))) as? [Any] ?? []
                for (offset, value) in reply.enumerated() where offset < chunk.count {
                    if let entry = value as? [String: Any] { out[chunk[offset].index] = entry }
                }
            }
        }
        return out
    }

    private func forEachFrameGroup(_ items: [ProductionItem], tab: TabID, script: String, extra: [String: Any] = [:],
                                   arguments: ([ProductionItem]) -> [String: Any]) async {
        for (key, group) in Dictionary(grouping: items.filter { $0.scriptRef != nil && $0.frameKey != nil }, by: { $0.frameKey! }) {
            for start in stride(from: 0, to: group.count, by: 400) {
                let chunk = Array(group[start..<min(start + 400, group.count)])
                _ = try? await engine.checkedScript(script, arguments: arguments(chunk).merging(extra) { a, _ in a }, inFrame: key, of: tab,
                                                    timeout: .seconds(60))
            }
        }
    }

    struct Identity {
        var report: [String: Any]
        var pwHidden: [String: Any]
        /// Playwright ref -> index of the production item on the same element (itself, a descendant, or an ancestor
        /// with the same role).
        var pairs: [String: Int]
        var unmatchedCauses: [String: Int]
        /// Playwright refs no production line covers, with the reason.
        var uncovered: [(ref: String, why: String)] = []
        /// Playwright ref -> whether Playwright's element is rendered (`checkVisibility`), for every ref that resolved.
        var rendered: [String: Bool] = [:]
    }

    private func identityCheck(items: [ProductionItem], pw: [PlaywrightLine], pwInteractive: [PlaywrightLine], compare: BarCompare.Result,
                               side: PlaywrightSide, tab: TabID) async -> Identity {
        let attr = Self.markAttribute
        await forEachFrameGroup(items, tab: tab, script: BarScripts.mark, extra: ["attr": attr]) { chunk in
            ["refs": chunk.map { $0.scriptRef! }, "ids": chunk.map(\.index)]
        }
        let reply = await side.json(BarScripts.pwJudge, ["refs": pwInteractive.map(\.ref), "attr": attr]) as? [[String: Any]] ?? []
        await forEachFrameGroup(items, tab: tab, script: BarScripts.unmark, extra: ["attr": attr]) { chunk in ["refs": chunk.map { $0.scriptRef! }] }

        let byRef = Dictionary(pw.map { ($0.ref, $0) }, uniquingKeysWith: { a, _ in a })
        var relations: [String: Int] = [:], uncovered: [String: Int] = [:]
        var pairs: [String: Int] = [:]
        var named = 0, namedCovered = 0, equal = 0, contains = 0, roleExact = 0, pairCount = 0
        var reasons: [String: String] = [:]
        var uncoveredRefs: [(ref: String, why: String)] = []
        for entry in reply where entry["ok"] as? Bool == true {
            guard let ref = entry["r"] as? String, let line = byRef[ref] else { continue }
            let isNamed = !Bar.norm(line.pwName).isEmpty
            if isNamed { named += 1 }
            var usable = false
            var kind = "", index = -1
            if let relation = entry["rel"] as? [Any], let k = relation.first as? String, let i = (relation.last as? NSNumber)?.intValue, i >= 0, i < items.count {
                kind = k; index = i
                usable = k != "ancestor" || items[i].role == line.role
                if !usable { relations["ancestor-other-role", default: 0] += 1 }
            }
            guard usable else {
                var why = "other"
                if entry["lo"] as? Bool == true { why = "opacity-under-0.05" }
                else if entry["v"] as? Bool == false { why = "not-rendered" }
                else if entry["zero"] as? Bool == true { why = "no-box" }
                else if entry["clip"] as? Bool == true { why = "clipped-by-ancestor" }
                else if entry["sh"] as? Bool == true { why = "in-shadow-root" }
                uncovered["\(line.role):\(why)", default: 0] += 1
                reasons[ref] = why
                uncoveredRefs.append((ref, why))
                continue
            }
            relations[kind, default: 0] += 1
            pairs[ref] = index
            pairCount += 1
            if isNamed { namedCovered += 1 }
            let item = items[index]
            let xn = Bar.norm(item.label), pn = Bar.norm(line.pwName)
            if isNamed && !xn.isEmpty && xn == pn { equal += 1 } else if isNamed && !xn.isEmpty && (pn.contains(xn) || xn.contains(pn)) { contains += 1 }
            if item.role == line.role { roleExact += 1 }
        }
        var causes: [String: Int] = [:]
        for i in compare.unmatchedNamed {
            let line = pw[i]
            if let index = pairs[line.ref] {
                causes["\(line.role): a production \(items[index].role) line on the element, named otherwise", default: 0] += 1
            } else {
                causes["\(line.role): no production line on the element (\(reasons[line.ref] ?? "unresolved"))", default: 0] += 1
            }
        }
        let resolved = reply.filter { $0["ok"] as? Bool == true }
        var rendered: [String: Bool] = [:]
        for entry in resolved {
            if let ref = entry["r"] as? String, let visible = entry["v"] as? Bool { rendered[ref] = visible }
        }
        return Identity(
            report: ["pairs": pairCount, "relations": relations, "named": named, "namedCovered": namedCovered, "nameEqual": equal,
                     "nameContains": contains, "roleExact": roleExact, "uncoveredByRoleAndReason": uncovered,
                     "coverage": named > 0 ? Double(namedCovered) / Double(named) : NSNull(),
                     "names": namedCovered > 0 ? Double(equal + contains) / Double(namedCovered) : NSNull(),
                     "roles": pairCount > 0 ? Double(roleExact) / Double(pairCount) : NSNull()],
            pwHidden: ["interactive": pwInteractive.count, "resolved": resolved.count,
                       "unrendered": resolved.filter { $0["v"] as? Bool == false }.count],
            pairs: pairs, unmatchedCauses: causes, uncovered: uncoveredRefs, rendered: rendered)
    }

    /// Why names differ (confirm/Judge.swift, `Diagnose`): for each named Playwright interactive line whose production
    /// line (by name match, else by identity) has a name that is not equal, a category from Playwright's element.
    private func diagnose(compare: BarCompare.Result, pw: [PlaywrightLine], items: [ProductionItem], identity: [String: Int],
                          side: PlaywrightSide) async -> [String: [String: Int]] {
        var wanted: [(PlaywrightLine, ProductionItem?, String)] = []
        for (p, x) in compare.namesDiffer { wanted.append((pw[p], items[x], "differs")) }
        for p in compare.unmatchedNamed {
            let item = identity[pw[p].ref].map { items[$0] }
            wanted.append((pw[p], item, item.map { Bar.nameVerdict($0.label, pw[p].pwName) } ?? "no-line"))
        }
        guard !wanted.isEmpty else { return [:] }
        let features = await side.json(BarScripts.pwDiagnose, ["refs": wanted.map(\.0.ref)]) as? [Any] ?? []
        var out: [String: [String: Int]] = [:]
        for (k, entry) in wanted.enumerated() {
            let f = k < features.count ? features[k] as? [String: Any] ?? [:] : [:]
            out["\(entry.0.role): \(Self.category(f, productionEmpty: entry.1?.label.isEmpty ?? true))", default: [:]][entry.2, default: 0] += 1
        }
        return out
    }

    static func category(_ f: [String: Any], productionEmpty: Bool) -> String {
        let labelledBy = (f["labelledby"] as? NSNumber)?.intValue ?? 0
        if labelledBy > 32 { return "aria-labelledby text over 32 characters" }
        if labelledBy > 0 { return "aria-labelledby" }
        if f["select"] as? Bool == true && ((f["labels"] as? NSNumber)?.intValue ?? 0) > 0 { return "<label> of a <select>" }
        if f["cssContent"] as? Bool == true { return "CSS generated content (::before/::after)" }
        if f["hiddenText"] as? Bool == true { return "visually hidden text (clipped 1px box)" }
        if f["ariaHiddenText"] as? Bool == true { return "aria-hidden text kept in the name" }
        if f["svgTitle"] as? Bool == true { return "SVG <title>" }
        if f["title"] as? Bool == true { return "title attribute" }
        if f["ariaLabel"] as? Bool == true { return "aria-label" }
        return productionEmpty ? "other (no production name)" : "other"
    }

    // MARK: The fixture

    private func fixtureCheck(id: String, items: [ProductionItem], described: [Int: [String: Any]], snapshot: PageSnapshot, read: CheckedRead,
                              tab: TabID) async -> [String: Any]? {
        var expected: [[String: Any]] = []
        var seen = Set<String>()
        for frame in read.frames {
            let list = Self.parse(try? await engine.checkedScript(BarScripts.expected, inFrame: frame.key, of: tab, timeout: .seconds(30))) as? [[String: Any]] ?? []
            for entry in list {
                guard let fx = entry["fx"] as? String, seen.insert(fx).inserted else { continue }
                expected.append(entry)
            }
        }
        guard !expected.isEmpty else { return nil }
        if id == "aria", !seen.contains("shadow-closed-button") {
            expected.append(["fx": "shadow-closed-button", "expect": "button|Closed shadow action", "kind": "shadow", "aria": false])
        }
        var byFx: [String: ProductionItem] = [:]
        for item in items {
            if let fx = described[item.index]?["fx"] as? String, byFx[fx] == nil { byFx[fx] = item }
        }
        let structure = snapshot.lines.filter { $0.ref == nil && !$0.isText }
        var table: [[String: Any]] = []
        var widgets: [String] = [], exempt: [String] = [], actionable: [String] = []
        var noRef: [String] = [], wrongRole: [String] = [], absent: [String] = []
        for entry in expected {
            guard let fx = entry["fx"] as? String, let expect = entry["expect"] as? String else { continue }
            let parts = expect.split(separator: "|", maxSplits: 1).map(String.init)
            let wantRole = parts.first ?? "", wantName = parts.count > 1 ? parts[1] : ""
            let kind = entry["kind"] as? String ?? ""
            let aria = (entry["aria"] as? Bool ?? false) || kind == "internals"
            var cell: [String: Any] = ["fx": fx, "kind": kind, "ariaRole": aria, "expectRole": wantRole]
            var present = false, hasRef = false, roleOk = false
            if let item = byFx[fx] {
                present = true; hasRef = true; roleOk = item.role == wantRole
                cell["role"] = item.role
                cell["nameVerdict"] = Bar.nameVerdict(item.label, wantName)
                cell["refKind"] = item.ref.hasPrefix("s") ? "script" : "uid"
            } else if let line = structure.first(where: { $0.role == wantRole && ["equal", "contains"].contains(Bar.nameVerdict($0.name.isEmpty ? $0.inline : $0.name, wantName)) }) {
                present = true; roleOk = true
                cell["role"] = line.role
                cell["nameVerdict"] = Bar.nameVerdict(line.name.isEmpty ? line.inline : line.name, wantName)
            }
            cell["present"] = present
            cell["ref"] = hasRef
            cell["roleOk"] = roleOk
            table.append(cell)
            guard aria, Bar.widgetRoles.contains(wantRole) else { continue }
            if kind == "internals" { exempt.append(fx); continue }
            widgets.append(fx)
            if hasRef && roleOk { actionable.append(fx) }
            else if !present { absent.append(fx) }
            else if !hasRef { noRef.append(fx) }
            else { wrongRole.append(fx) }
        }
        return ["elements": table, "widgets": widgets.count, "actionable": actionable.count, "exemptElementInternals": exempt,
                "roleButNoRef": noRef, "wrongRole": wrongRole, "absent": absent, "pass": actionable.count == widgets.count,
                "expected": expected.count, "present": table.filter { $0["present"] as? Bool == true }.count,
                "withRef": table.filter { $0["ref"] as? Bool == true }.count,
                "roleOk": table.filter { $0["present"] as? Bool == true && $0["roleOk"] as? Bool == true }.count,
                "nameEqualOrContained": table.filter { ["equal", "contains"].contains($0["nameVerdict"] as? String ?? "") }.count]
    }

    // MARK: Census

    private func hover(_ point: [Double], in tab: TabID) async -> String? {
        guard point.count == 2 else { return "no point" }
        do {
            _ = try await engine.perform(.hover(.point(x: point[0], y: point[1])), in: tab, timeout: .seconds(10))
            return nil
        } catch {
            return "\(error)".prefix(120).description
        }
    }

    /// One Playwright line whose hit test failed: its aria-ref, role, name, and why (`reason=...` or `hit=<tag>`).
    struct HitFailure { let ref: String; let role: String; let name: String; let why: String }

    /// `results`: per aria-ref the census tried and resolved, whether its hit test passed and, when not, why
    /// (`no-box`, `outside-viewport`, or `hit <tag>`), for items 3-5's reachable lines. The Playwright world cannot see
    /// closed roots, so the hits that stopped at a possible host are settled afterwards by Offstage's world
    /// (`closedHostModes`) and counted as `closedRootStops`.
    private func playwrightCensus(_ lines: [PlaywrightLine], side: PlaywrightSide, tab: TabID)
        async -> (tally: [String: Any], failures: [HitFailure], results: [String: (ok: Bool, why: String?)]) {
        var t = Tally()
        var failures: [HitFailure] = []
        var results: [String: (ok: Bool, why: String?)] = [:]
        var hostOf: [String: Int] = [:]
        _ = await side.json(BarScripts.pwInstallRecorder)
        for line in lines {
            BarGuard.check(during: "playwright census")
            t.samples += 1
            guard let prep = await side.json(BarScripts.pwPrepare, ["ref": line.ref]) as? [String: Any], prep["resolved"] as? Bool == true else {
                t.unresolved += 1
                continue
            }
            t.record(prep)
            if let host = (prep["host"] as? NSNumber)?.intValue { hostOf[line.ref] = host }
            guard prep["hitOk"] as? Bool == true, let point = (prep["point"] as? [NSNumber])?.map(\.doubleValue) else {
                let why = (prep["reason"] as? String).map { "reason=\($0)" } ?? "hit=\(prep["hitTag"] as? String ?? "-")"
                failures.append(HitFailure(ref: line.ref, role: line.role, name: line.pwName, why: why))
                results[line.ref] = (false, (prep["reason"] as? String) ?? "hit \(prep["hitTag"] as? String ?? "nothing")")
                continue
            }
            results[line.ref] = (true, nil)
            let failure = await hover(point, in: tab)
            let verdict = await side.json(BarScripts.verdictBody) as? [String: Any]
            t.recordHover(failure: failure, verdict: verdict, role: line.role)
        }
        _ = await side.json(BarScripts.pwScrollTop)
        let modes = await closedHostModes(side: side)
        t.possibleClosedHosts = modes.count
        for (ref, host) in hostOf where modes[host] == "closed" {
            t.closedRootStops += 1
            if results[ref]?.ok == false { t.closedRootStopsFailed += 1 }
        }
        if !hostOf.isEmpty && modes.isEmpty { t.closedHostCheckFailed = true }
        return (t.report, failures, results)
    }

    /// The shadow-root mode, as Offstage's world sees it, of each possible closed host the Playwright census kept: marks
    /// them from the Playwright world, reads the marks from Offstage's world (main frame, which can read closed roots),
    /// and removes the marks. Index -> `closed`, `open`, `user-agent` or `none`.
    private func closedHostModes(side: PlaywrightSide) async -> [Int: String] {
        let attr = "data-ofs-bar-host"
        guard let marked = await side.json(BarScripts.pwHostMarks, ["attr": attr, "on": true]) as? Int, marked > 0 else { return [:] }
        let value = try? await side.webView.callAsyncJavaScript(BarScripts.hostModes, arguments: ["attr": attr], in: nil,
                                                                 contentWorld: WebKitEngine.agentWorld)
        _ = await side.json(BarScripts.pwHostMarks, ["attr": attr, "on": false])
        guard let text = value as? String,
              let reply = try? JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: String] else { return [:] }
        var out: [Int: String] = [:]
        for (key, mode) in reply { if let index = Int(key) { out[index] = mode } }
        return out
    }

    /// `tried`: the item indexes the census tried; `failed`: those whose hit test failed (or had no point).
    private func productionCensus(_ items: [ProductionItem], read: CheckedRead, mainKey: String?, tab: TabID,
                                  id: String) async -> (tally: [String: Any], misses: [String], tried: Set<Int>, failed: Set<Int>) {
        var t = Tally()
        var misses: [String] = []
        var tried: Set<Int> = [], failed: Set<Int> = []
        for frame in read.frames { _ = try? await engine.checkedScript(BarScripts.installRecorder, inFrame: frame.key, of: tab) }
        for item in items {
            BarGuard.check(during: "production census")
            t.samples += 1
            guard let scriptRef = item.scriptRef, let key = item.frameKey ?? mainKey else {
                t.unresolved += 1
                t.noScriptRef += 1
                continue
            }
            if let mainKey { _ = try? await engine.checkedScript(BarScripts.scrollTop, inFrame: mainKey, of: tab) }
            if !item.isMainFrame {
                t.framed += 1
                _ = try? await engine.checkedScript(BarScripts.showFrame, inFrame: key, of: tab)
            }
            guard let prep = Self.parse(try? await engine.checkedScript(BarScripts.prepare, arguments: ["ref": scriptRef], inFrame: key, of: tab))
                    as? [String: Any], prep["resolved"] as? Bool == true else {
                t.unresolved += 1
                continue
            }
            t.record(prep)
            tried.insert(item.index)
            if prep["framed"] as? Bool == true, prep["offset"] as? Bool != true, prep["reason"] is NSNull || prep["reason"] == nil { t.noFrameOffset += 1 }
            guard prep["hitOk"] as? Bool == true, let point = (prep["point"] as? [NSNumber])?.map(\.doubleValue) else {
                failed.insert(item.index)
                misses.append("no hit \(item.role) \(Self.q(item.label)) [ref=\(item.ref)] reason=\(prep["reason"] as? String ?? "covered") hit=\(prep["hitTag"] as? String ?? "-")")
                continue
            }
            let failure = await hover(point, in: tab)
            let verdict = Self.parse(try? await engine.checkedScript(BarScripts.verdict, inFrame: key, of: tab)) as? [String: Any]
            t.recordHover(failure: failure, verdict: verdict, role: item.role)
            if verdict?["hit"] as? Bool != true {
                misses.append("hover missed \(item.role) \(Self.q(item.label)) [ref=\(item.ref)] target=\(verdict?["targetTag"] as? String ?? "-") failure=\(failure ?? "-")")
            }
        }
        if let mainKey { _ = try? await engine.checkedScript(BarScripts.scrollTop, inFrame: mainKey, of: tab) }
        saveRaw(id, "census-misses.txt", misses.joined(separator: "\n") + "\n")
        return (t.report, misses, tried, failed)
    }

    struct Tally {
        var samples = 0, unresolved = 0, noScriptRef = 0, framed = 0, noFrameOffset = 0
        var visible = 0, hitTestOk = 0, hoverTried = 0, hoverLanded = 0, hoverTrusted = 0, actionErrors = 0, viaChildren = 0, scrolled = 0
        var noPoint: [String: Int] = [:]
        var notLandedByRole: [String: Int] = [:]
        var hitTags: [String: Int] = [:]
        /// The hit test before the ruling (the document's own hit, a DOM descendant), for information; the shadow-aware
        /// test's passes that one fails (`gained`) and its failures that one passes (`lost`); hit tests that went into at
        /// least one open root; hits that stopped at a host with a closed root, and those of them that failed.
        var hitTestOkDocument = 0, shadowGained = 0, shadowLost = 0, descended = 0
        var closedRootStops = 0, closedRootStopsFailed = 0
        /// Playwright's side only: possible closed hosts Offstage's world looked at, and whether that look failed.
        var possibleClosedHosts: Int?
        var closedHostCheckFailed = false
        /// Hovers that landed by the DOM-descendant rule before the ruling, for information.
        var hoverLandedByContains = 0

        mutating func record(_ prep: [String: Any]) {
            if prep["visible"] as? Bool == true { visible += 1 }
            if prep["viaChildren"] as? Bool == true { viaChildren += 1 }
            let ok = prep["hitOk"] as? Bool == true, okDocument = prep["hitOkDocument"] as? Bool == true
            if okDocument { hitTestOkDocument += 1 }
            if ok && !okDocument { shadowGained += 1 }
            if !ok && okDocument { shadowLost += 1 }
            if ((prep["descended"] as? NSNumber)?.intValue ?? 0) > 0 { descended += 1 }
            if prep["closedStop"] as? Bool == true {
                closedRootStops += 1
                if !ok { closedRootStopsFailed += 1 }
            }
            if ok { hitTestOk += 1 } else {
                if let reason = prep["reason"] as? String { noPoint[reason, default: 0] += 1 }
                else { hitTags[prep["hitTag"] as? String ?? "none", default: 0] += 1 }
            }
        }

        mutating func recordHover(failure: String?, verdict: [String: Any]?, role: String) {
            hoverTried += 1
            if failure != nil { actionErrors += 1 }
            if verdict?["trusted"] as? Bool == true { hoverTrusted += 1 }
            if verdict?["hitByContains"] as? Bool == true { hoverLandedByContains += 1 }
            if verdict?["hit"] as? Bool == true { hoverLanded += 1 } else { notLandedByRole[role, default: 0] += 1 }
        }

        var report: [String: Any] {
            var out: [String: Any] = [
                "samples": samples, "unresolved": unresolved, "noScriptRef": noScriptRef, "framed": framed, "noFrameOffset": noFrameOffset,
                "visible": visible, "hitTestOk": hitTestOk, "hitTestOkHoverLanded": hoverLanded, "hoverTried": hoverTried,
                "hoverTrusted": hoverTrusted, "actionErrors": actionErrors, "viaChildren": viaChildren, "noPoint": noPoint,
                "hitTestFailedOn": hitTags, "notLandedByRole": notLandedByRole,
                "hitTestOkDocument": hitTestOkDocument, "hitTestShadowGained": shadowGained, "hitTestShadowLost": shadowLost,
                "hitTestDescended": descended, "closedRootStops": closedRootStops, "closedRootStopsFailed": closedRootStopsFailed,
                "hoverLandedByContains": hoverLandedByContains,
            ]
            if let possibleClosedHosts { out["possibleClosedHosts"] = possibleClosedHosts }
            if closedHostCheckFailed { out["closedHostCheckFailed"] = true }
            return out
        }
    }

    // MARK: Output

    static func table(_ rows: [[String: Any]]) -> String {
        var lines = ["reader bar on the production read (docs/decisions.md 2026-12-23): items 1-5 on the corpus pages, 6 on the fixture;",
                     "items 3-5 on reachable lines matched by element (2026-12-24, ofs-vhe.30), on every page (BBC's banner cleared first, ofs-vhe.6);",
                     "census hit test shadow-aware (ofs-vhe.33); PASS/MISS judged, n/a not assessable, lower case reported for information only",
                     "page        1 hidden   2 census (prod vs pw hit-test passes; landed)        3 coverage        4 names          5 roles          6 fixture"]
        for row in rows {
            let id = (row["page"] as? String ?? "?").padding(toLength: 11, withPad: " ", startingAt: 0)
            if let error = row["error"] { lines.append("\(id) ERROR \(error)"); continue }
            let bar = row["bar"] as? [String: Any] ?? [:]
            let information = row["information"] as? [String: Any] ?? [:]
            func mark(_ k: String) -> String {
                if let item = bar[k] as? [String: Any] {
                    switch item["pass"] as? Bool { case true?: return "PASS"; case false?: return "MISS"; default: return "n/a" }
                }
                // Reported for information only (the fixture's items 1-5): lower case.
                switch (information[k] as? [String: Any])?["pass"] as? Bool { case true?: return "pass"; case false?: return "miss"; default: return "-" }
            }
            let hidden = row["hidden"] as? [String: Any] ?? [:]
            let compare = row["compare"] as? [String: Any] ?? [:]
            var census = "not run"
            if let c = row["census"] as? [String: Any], let p = c["production"] as? [String: Any], let w = c["playwright"] as? [String: Any] {
                census = "\(p["hitTestOk"] ?? 0)/\(p["samples"] ?? 0) vs \(w["hitTestOk"] ?? 0)/\(w["samples"] ?? 0); landed \(p["hitTestOkHoverLanded"] ?? 0)/\(p["hitTestOk"] ?? 0)"
            }
            let reachable = row["reachable"] as? [String: Any] ?? [:]
            let named = reachable["named"] as? Int ?? 0, matchedNamed = reachable["namedCovered"] as? Int ?? 0
            let names = (reachable["nameEqual"] as? Int ?? 0) + (reachable["nameContains"] as? Int ?? 0)
            let roleExact = reachable["roleExact"] as? Int ?? 0, pairs = reachable["pairs"] as? Int ?? 0
            let fixture = (row["fixture"] as? [String: Any]).map { "\(mark("6")) \($0["actionable"] ?? 0)/\($0["widgets"] ?? 0)" } ?? "-"
            lines.append("\(id) \(mark("1")) \(hidden["unrendered"] ?? 0)/\(hidden["judged"] ?? 0)   \(mark("2")) \(census)   "
                         + "\(mark("3")) \(matchedNamed)/\(named) \(pct(matchedNamed, named))   \(mark("4")) \(names)/\(matchedNamed) \(pct(names, matchedNamed))   "
                         + "\(mark("5")) \(roleExact)/\(pairs) \(pct(roleExact, pairs))   \(fixture)")
            // Which Playwright lines items 3-5 left out, and why.
            let leftOut = reachable["leftOut"] as? [String: Any] ?? [:]
            let by = (leftOut["hitTestFailureBy"] as? [String: Int] ?? [:]).sorted { $0.value != $1.value ? $0.value > $1.value : $0.key < $1.key }
                .map { "\($0.key) \($0.value)" }.joined(separator: ", ")
            var reach = "            reachable: \(reachable["reachable"] ?? 0) of \(reachable["playwrightInteractive"] ?? 0) Playwright interactive lines; left out "
                + "\(leftOut["unrendered"] ?? 0) unrendered, \(leftOut["hitTestFailure"] ?? 0) failing its hit test" + (by.isEmpty ? "" : " (\(by))")
            if let note = reachable["hitTestNote"] as? String {
                reach += "; \(note) (\(reachable["hitTestFailuresNotApplied"] ?? 0) hit-test failures kept)"
            }
            lines.append(reach)
            // The census hit test in detail: the rule before ofs-vhe.33 on the same hits, the open roots, the closed stops.
            if let c = row["census"] as? [String: Any], let p = c["production"] as? [String: Any], let w = c["playwright"] as? [String: Any] {
                func detail(_ t: [String: Any]) -> String {
                    "\(t["hitTestOk"] ?? 0)/\(t["samples"] ?? 0) (document hit test \(t["hitTestOkDocument"] ?? 0), +\(t["hitTestShadowGained"] ?? 0) "
                        + "-\(t["hitTestShadowLost"] ?? 0); into open roots \(t["hitTestDescended"] ?? 0); closed-root stops \(t["closedRootStops"] ?? 0), "
                        + "\(t["closedRootStopsFailed"] ?? 0) failing)"
                }
                lines.append("            census hit test (shadow-aware): production \(detail(p)); playwright \(detail(w))")
            }
            // The page's declared preparation steps: what they found and removed, and the check after the census.
            if let preparation = row["preparation"] as? [String: Any] {
                for step in preparation["steps"] as? [[String: Any]] ?? [] {
                    let remaining = (step["remainingAfter"] as? [Int] ?? []).reduce(0, +)
                    lines.append("            prepared: \(step["kind"] ?? "?") \(String(describing: step["what"] ?? "").prefix(48)): overlay up after "
                                 + "\(step["waitedMs"] ?? "?") ms (centre on \(step["centreBefore"] ?? "nothing")), removed \(step["removed"] ?? 0) matching "
                                 + "\(step["overlay"] ?? "?"); checked: \(remaining) left, centre on \(step["centreAfter"] ?? "nothing")")
                }
                for check in preparation["recheckAfterMeasuring"] as? [[String: Any]] ?? [] {
                    lines.append("            after the census: \((check["remaining"] as? [Int] ?? []).reduce(0, +)) left of \(check["overlay"] ?? "?"), "
                                 + "centre on \(check["centre"] ?? "nothing")")
                }
            }
            // The previous run (information, never gated): items 2-5 as the run before these rulings judged them.
            if let previous = row["previousRun"] as? [String: Any] { lines.append("            " + BarPrevious.line(previous)) }
            // The name rule (information, never gated): the synthesis's name-based matching over every Playwright line.
            let pNamed = compare["named"] as? Int ?? 0, pMatched = compare["matchedNamed"] as? Int ?? 0
            let pNames = (compare["nameEqual"] as? Int ?? 0) + (compare["nameContains"] as? Int ?? 0)
            let pRoles = compare["roleExact"] as? Int ?? 0, pAll = compare["matched"] as? Int ?? 0
            lines.append("            name rule, all lines (information, not gated): coverage \(pMatched)/\(pNamed) \(pct(pMatched, pNamed)), "
                         + "names \(pNames)/\(pMatched) \(pct(pNames, pMatched)), roles \(pRoles)/\(pAll) \(pct(pRoles, pAll))")
            // The identity cross-check (information, as the bake-off reported it beside the name rule).
            if let identity = row["identity"] as? [String: Any] {
                let named = identity["named"] as? Int ?? 0, covered = identity["namedCovered"] as? Int ?? 0, pairs = identity["pairs"] as? Int ?? 0
                let sameName = (identity["nameEqual"] as? Int ?? 0) + (identity["nameContains"] as? Int ?? 0)
                lines.append("            identity, all lines (information): coverage \(covered)/\(named) \(pct(covered, named)), names \(sameName)/\(covered) \(pct(sameName, covered)), "
                             + "roles \(identity["roleExact"] ?? 0)/\(pairs) \(pct(identity["roleExact"] as? Int ?? 0, pairs))")
            }
        }
        return lines.joined(separator: "\n")
    }

    /// An `Encodable` value as JSON objects for the report (JSONSerialization), or nil.
    static func json<T: Encodable>(_ value: T) -> Any? {
        guard let data = try? JSONEncoder().encode(value) else { return nil }
        return try? JSONSerialization.jsonObject(with: data, options: [.fragmentsAllowed])
    }

    static func pct(_ a: Int, _ b: Int) -> String { b == 0 ? "n/a" : String(format: "%.1f%%", 100.0 * Double(a) / Double(b)) }

    static func rate(_ a: Any?, _ b: Any?) -> Double {
        guard let a = a as? Int, let b = b as? Int, b > 0 else { return 0 }
        return Double(a) / Double(b)
    }

    static func seconds(since start: ContinuousClock.Instant) -> Double {
        let c = start.duration(to: .now).components
        return ((Double(c.seconds) + Double(c.attoseconds) / 1e18) * 10).rounded() / 10
    }

    static func parse(_ value: Any?) -> Any? {
        guard let text = value as? String else { return nil }
        return try? JSONSerialization.jsonObject(with: Data(text.utf8), options: [.fragmentsAllowed])
    }

    static func q(_ s: String) -> String {
        let cut = s.count > 80 ? String(s.prefix(80)) + "…" : s
        return "\"" + cut.replacingOccurrences(of: "\n", with: " ") + "\""
    }

    /// The snapshot as indented lines, for the private folder.
    static func render(_ snapshot: PageSnapshot) -> String {
        snapshot.lines.map { line in
            let indent = String(repeating: "  ", count: line.depth)
            if line.isText { return indent + "- text: " + line.inline }
            var out = indent + "- " + line.role
            if !line.name.isEmpty { out += " \"" + line.name.replacingOccurrences(of: "\n", with: " ") + "\"" }
            if let ref = line.ref { out += " [ref=\(ref)]" }
            for state in line.states { out += " [\(state)]" }
            if let frame = line.frame, frame > 0 { out += " [frame=\(frame)]" }
            if let url = line.url { out += " -> " + url }
            if !line.inline.isEmpty { out += ": " + line.inline }
            return out
        }.joined(separator: "\n") + "\n"
    }

    private func saveRaw(_ page: String, _ name: String, _ text: String) {
        guard let rawDirectory else { return }
        let directory = URL(fileURLWithPath: rawDirectory).appendingPathComponent(page, isDirectory: true)
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try? text.write(to: directory.appendingPathComponent(name), atomically: true, encoding: .utf8)
    }
}
