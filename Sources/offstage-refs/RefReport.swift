import AppKit
import CorpusPreparation
import Foundation
import OffstageEngine
import SPIGuard
import WebKit
@_spi(Check) import WebKitEngine

/// One page's result.
struct PageRow: Codable, Sendable {
    var id: String
    var url: String
    /// `measured`, or `error` when the page could not be loaded, prepared, read or measured (a setup failure, exit 2).
    var status = "measured"
    var error: String?
    /// `plain`: no preparation step is declared for the page; `prepared`: its steps were applied after every load,
    /// before the read (decision 2026-12-24, ofs-vhe.31); `as-is`: a page with steps, measured without them.
    var run = "plain"
    /// Whether the row counts for the gate (`plain` and `prepared`). As-is rows are reported for information under the
    /// report's `as_is` key and never gated.
    var gated = true
    /// What the preparation steps did and the checks that they did it (a `prepared` row only).
    var preparation: PreparationReport?
    /// Lines with a ref in the read.
    var refsAvailable = 0
    var excluded = 0
    var excludedReasons: [String: Int] = [:]
    /// `refsAvailable - excluded`: the population the sample is drawn from.
    var eligible = 0
    var sampled = 0
    var hits = 0
    var misses = 0
    var unresolved = 0
    var navigated = 0
    var popups = 0
    /// SPI and NSEvent routes: samples the point route refused because something covers the element, naming it (ofs-vhe.8).
    var refused = 0
    /// Samples the pinned route does not take on their target, found before anything was sent (`ClickOutcome.routeGap`:
    /// on nsevent, a click whose point is in a menu-style `<select>`). Always 0 on js and spi so far.
    var routeGaps = 0
    /// `hits / sampled`, refusals and route gaps counted against it; nil when nothing was sampled. The gate (`pass`, the
    /// run's `pages_below_threshold` and its exit status) is this rate.
    var rate: Double?
    var pass = false
    /// `hits / (sampled - refused - routeGaps)`: the rate over the clicks the route attempted, refusals and route gaps left
    /// out of the denominator, reported beside `rate` and never gated; nil when nothing was attempted.
    var rateExcludingRefusals: Double?
    var passExcludingRefusals = false
    /// Refused samples by what covers them (`role "name" (tag)`), for checking that each refusal is a real overlay.
    var refusedBy: [String: Int] = [:]
    /// Route gaps by the route's reason (`ClickRecord.routeGap`).
    var routeGapsBy: [String: Int] = [:]
    /// NSEvent route: how the tab was hosted live after each load, and its window after the last switch. Nil on the
    /// routes whose tabs stay hidden.
    var liveHosting: LiveHosting?
    var frames = 0
    var omittedFrames = 0
    var lines = 0
    var degraded: [String] = []
    /// Which reader took the page's read: `extraction`, or `dom-reader` when the extraction could not be used or read
    /// (ofs-xqd.23; `OFFSTAGE_SPI_DISABLE` naming the extraction's selector forces it).
    var reader = ""
    /// Lines with a ref whose name is not empty.
    var refsNamed = 0
    /// Lines with a ref, by role, to compare the two readers page by page.
    var refsByRole: [String: Int] = [:]
    /// The refs come from the engine's snapshot read, the call the read tool's snapshot mode makes (ofs-vhe.6): its
    /// lines with a ref, and whether they equal the held read's refs in order, after every read of the page. A
    /// mismatch fails the page as a setup error, so the oracle always measures what the agent gets.
    var snapshotRefs = 0
    var snapshotRefsMatch: Bool?
    /// Fingerprints to compare runs: the eligible refs' roles and tags in read order, and the sampled positions with
    /// their keys. The same seed on the same page bytes gives the same two.
    var populationDigest = ""
    var sampleDigest = ""
    var samplePositions: [Int] = []
    var reloads = 0
    /// Frames where the recorder was not there from document start and had to be installed late.
    var lateInstalls = 0
    /// Times the recorder found its listeners gone (`document.open`) and added them again.
    var relistens = 0
    /// `document.fullscreenEnabled` in the main frame.
    var fullscreenEnabled: Bool?
    /// SPI route, from the geometry read before each click: samples whose element had no point in its frame's
    /// viewport, and how many of those still hit; samples in view whose frame's hit test missed them (covered), and
    /// how many of those hit; clicks during which the ref's frame scrolled.
    var outOfView = 0
    var outOfViewHits = 0
    var coveredBefore = 0
    var coveredHits = 0
    var scrolledClicks = 0
    /// Hits by where the click landed: `self`, `descendant`, or `inside-frame` (a frame element's ref, clicked into the
    /// frame it holds).
    var hitsBy: [String: Int] = [:]
    /// SPI route, the cost of the point route (ofs-vhe.8): WebKit's identity check alone before each uid sample
    /// (milliseconds, in sample order; `identity_passed` of them confirmed the element), and each whole click at the ref.
    var identitySamplesMs: [Double] = []
    var identityPassed = 0
    var clickSamplesMs: [Double] = []
    var identityMsMedian: Double?
    var identityMsMax: Double?
    var clickMsMedian: Double?
    var clickMsMax: Double?
    /// The actionability checks' share of each click that went out (ofs-vhe.13), in sample order, and its median and max.
    var checksSamplesMs: [Double] = []
    var checksMsMedian: Double?
    var checksMsMax: Double?
    /// Counts of the causes of everything but hits.
    var causes: [String: Int] = [:]
    /// Every sample that was not a hit.
    var details: [ClickRecord] = []
    var seconds = 0.0

    init(id: String, url: String) {
        self.id = id
        self.url = url
    }

    mutating func note(_ read: CheckedRead) {
        frames = read.frames.count
        omittedFrames = read.omittedFrames
        lines = read.lineCount
        degraded = read.degraded
        reader = read.reader
        refsNamed = read.refs.filter { !$0.name.trimmingCharacters(in: .whitespaces).isEmpty }.count
        refsByRole = read.refs.reduce(into: [:]) { counts, ref in counts[ref.role, default: 0] += 1 }
    }

    /// Checks that the snapshot the read tool would show carries exactly the held read's refs, in order.
    mutating func check(_ snapshot: PageSnapshot, against read: CheckedRead) -> Bool {
        let shown = snapshot.lines.compactMap(\.ref)
        snapshotRefs = shown.count
        let match = shown == read.refs.map(\.ref) && snapshot.lines.count == read.lineCount
        snapshotRefsMatch = (snapshotRefsMatch ?? true) && match
        return match
    }

    mutating func exclude(because reason: String) {
        excluded += 1
        excludedReasons[reason, default: 0] += 1
    }

    mutating func add(_ record: ClickRecord) {
        sampled += 1
        switch record.outcome {
        case .hit: hits += 1
        case .miss: misses += 1
        case .unresolved: unresolved += 1
        case .navigated: navigated += 1
        case .popup: popups += 1
        case .refused:
            refused += 1
            refusedBy[record.cover ?? "unnamed", default: 0] += 1
        case .routeGap:
            routeGaps += 1
            routeGapsBy[record.routeGap ?? "unnamed", default: 0] += 1
        }
        if record.inViewport == false {
            outOfView += 1
            if record.outcome == .hit { outOfViewHits += 1 }
        } else if record.inViewport == true, record.hitTestOk == false {
            coveredBefore += 1
            if record.outcome == .hit { coveredHits += 1 }
        }
        if record.scrolled == true { scrolledClicks += 1 }
        if let ms = record.identityMs {
            identitySamplesMs.append(ms)
            if record.identityPassed == true { identityPassed += 1 }
        }
        if let ms = record.clickMs { clickSamplesMs.append(ms) }
        if let ms = record.checksMs { checksSamplesMs.append(ms) }
        guard record.outcome != .hit else {
            hitsBy[record.relation ?? "unknown", default: 0] += 1
            return
        }
        causes[Self.causeKey(record), default: 0] += 1
        details.append(record)
    }

    /// The cause without its free-text tail, for counting.
    static func causeKey(_ record: ClickRecord) -> String {
        let cause = record.cause ?? "unknown"
        let head = cause.split(separator: "(").first.map { $0.trimmingCharacters(in: .whitespaces) } ?? cause
        return "\(record.outcome.rawValue): \(head)"
    }

    mutating func finish(threshold: Double) {
        rate = sampled > 0 ? Double(hits) / Double(sampled) : nil
        pass = sampled > 0 && Double(hits) + 1e-9 >= threshold * Double(sampled)
        let attempted = sampled - refused - routeGaps
        rateExcludingRefusals = attempted > 0 ? Double(hits) / Double(attempted) : nil
        passExcludingRefusals = attempted > 0 && Double(hits) + 1e-9 >= threshold * Double(attempted)
        identityMsMedian = Self.median(identitySamplesMs)
        identityMsMax = identitySamplesMs.max()
        clickMsMedian = Self.median(clickSamplesMs)
        clickMsMax = clickSamplesMs.max()
        checksMsMedian = Self.median(checksSamplesMs)
        checksMsMax = checksSamplesMs.max()
        if sampled == 0, status == "measured" { error = "no refs to sample" }
    }

    /// The median, to a hundredth.
    static func median(_ values: [Double]) -> Double? {
        guard !values.isEmpty else { return nil }
        let sorted = values.sorted()
        let middle = sorted.count / 2
        let value = sorted.count % 2 == 1 ? sorted[middle] : (sorted[middle - 1] + sorted[middle]) / 2
        return (value * 100).rounded() / 100
    }

    mutating func fail(_ message: String) {
        status = "error"
        error = String(message.prefix(300))
        pass = false
    }
}

/// What the run saw of the protections that keep it invisible and silent. Every count but `menuRoute` should be 0.
struct SafetyReport: Codable, Sendable {
    /// `menu-gate` when `<select>` menus are swallowed by the gate; `unavailable` when selects are excluded.
    var menuRoute: String?
    var windowsOnScreen = 0
    var visibleWindows = 0
    var activations = 0
    var beepsSuppressed = 0
    /// Menus the gate swallowed, and menus the safety net had to cancel after they began tracking (a bug if above 0).
    var menusSuppressed = 0
    var safetyNetCancellations = 0
    var popoversSuppressed = 0
    var childWindowsRefused = 0
    var popupsClosed = 0
    var dialogsDismissed = 0
    /// NSEvent route: injection spans opened (each NSEvent send runs inside one, `InjectionScope.injecting`: a click is two,
    /// its mouse-down and its mouse-up) and refused (a send while a session was revealed; should stay 0). 0 on the other
    /// routes.
    var injectionSpansOpened = 0
    var injectionSpansRefused = 0

    @MainActor
    static func baseline() -> SafetyReport {
        var counts = SafetyReport()
        counts.injectionSpansOpened = InjectionScope.spanCounts.opened
        counts.injectionSpansRefused = InjectionScope.spanCounts.refused
        counts.beepsSuppressed = AppKitPatches.suppressedBeepCount
        counts.menusSuppressed = NativePopupSuppression.suppressedMenuCount
        counts.safetyNetCancellations = NativePopupSuppression.safetyNetCancellationCount
        counts.popoversSuppressed = NativePopupSuppression.suppressedPopoverCount
        counts.childWindowsRefused = NativePopupSuppression.refusedChildWindows
        return counts
    }

    /// The run's counts since `baseline`, over every oracle (session) it used.
    @MainActor
    static func since(_ baseline: SafetyReport, oracles: [RefOracle]) -> SafetyReport {
        let now = Self.baseline()
        var counts = SafetyReport()
        counts.menuRoute = NativePopupSuppression.menuRoute?.rawValue
        counts.windowsOnScreen = RunGuard.ownWindowsOnScreen().count
        // A live tab's parked session window is ordered in, so AppKit counts it visible; it is not one a person could see.
        counts.visibleWindows = NSApp.windows.filter { $0.isVisible && !RunGuard.isParkedHostWindow($0) }.count
        counts.injectionSpansOpened = now.injectionSpansOpened - baseline.injectionSpansOpened
        counts.injectionSpansRefused = now.injectionSpansRefused - baseline.injectionSpansRefused
        counts.activations = RunGuard.activations
        counts.beepsSuppressed = now.beepsSuppressed - baseline.beepsSuppressed
        counts.menusSuppressed = now.menusSuppressed - baseline.menusSuppressed
        counts.safetyNetCancellations = now.safetyNetCancellations - baseline.safetyNetCancellations
        counts.popoversSuppressed = now.popoversSuppressed - baseline.popoversSuppressed
        counts.childWindowsRefused = now.childWindowsRefused - baseline.childWindowsRefused
        counts.popupsClosed = oracles.map(\.popupsClosed).reduce(0, +)
        counts.dialogsDismissed = oracles.map(\.dialogsDismissed).reduce(0, +)
        return counts
    }
}

/// The JSON a run writes (harness/results/refs/<UTC>.json) and the table it prints. `pages` and `overall` hold only gated
/// rows (`plain` and `prepared`), so the exit status and thresholds.json's `ref_hit_pages_below_95` see nothing else; the
/// as-is runs of pages with preparation steps are under `as_is`, with their own `overall`, for information.
struct RefReport: Codable, Sendable {
    /// The as-is runs: each page with preparation steps, measured without them (the overlay left up). Never gated.
    struct AsIs: Codable, Sendable {
        var gated = false
        var about = "pages with preparation steps (harness/corpus/pages.json), measured without them; reported for information, never gated"
        var pages: [PageRow]
        var overall: Overall
    }

    struct Overall: Codable, Sendable {
        var pages = 0
        var pagesMeasured = 0
        var pagesPassing = 0
        var pagesBelowThreshold = 0
        var pagesWithErrors = 0
        var sampled = 0
        var hits = 0
        var rate: Double?
        var minRate: Double?
        var ok = false
        /// SPI and NSEvent routes: refusals (a named cover) and route gaps, and the same page counts and rates with both
        /// left out of each page's denominator. Reported, never gated: `ok` and the exit status use the rates above.
        var refused = 0
        var routeGaps = 0
        var pagesPassingExcludingRefusals = 0
        var rateExcludingRefusals: Double?
        var minRateExcludingRefusals: Double?

        init(rows pages: [PageRow]) {
            self.pages = pages.count
            let measured = pages.filter { $0.status == "measured" && $0.sampled > 0 }
            pagesMeasured = measured.count
            pagesPassing = measured.filter(\.pass).count
            pagesBelowThreshold = measured.count - pagesPassing
            pagesWithErrors = pages.count - measured.count
            sampled = measured.map(\.sampled).reduce(0, +)
            hits = measured.map(\.hits).reduce(0, +)
            rate = sampled > 0 ? Double(hits) / Double(sampled) : nil
            minRate = measured.compactMap(\.rate).min()
            refused = measured.map(\.refused).reduce(0, +)
            routeGaps = measured.map(\.routeGaps).reduce(0, +)
            pagesPassingExcludingRefusals = measured.filter(\.passExcludingRefusals).count
            let attempted = sampled - refused - routeGaps
            rateExcludingRefusals = attempted > 0 ? Double(hits) / Double(attempted) : nil
            minRateExcludingRefusals = measured.compactMap(\.rateExcludingRefusals).min()
            ok = pagesWithErrors == 0 && pagesBelowThreshold == 0 && !measured.isEmpty
        }
    }

    /// 2: rows carry `run`, `gated` and `preparation`, and the as-is runs are under `as_is`.
    var schema = 2
    var tool = "harness/refs.zsh"
    var gitSha: String
    var timestamp: String
    var corpus: String
    /// The route asked for, and the route that ran (the same; a route that cannot run is refused before any page).
    var route: String
    var routeRan: String
    var seed: UInt64
    var sample: Int
    var threshold: Double
    var macosBuild: String
    var webkitVersion: String
    var safety: SafetyReport
    /// Gated rows only.
    var pages: [PageRow]
    var overall: Overall
    var asIs: AsIs?

    /// `pages` may hold gated and as-is rows in any order; they are split here.
    init(arguments: RefArguments, macosBuild: String, safety: SafetyReport, pages rows: [PageRow]) {
        gitSha = arguments.gitSHA
        timestamp = arguments.timestamp
        corpus = arguments.corpus
        route = arguments.route.rawValue
        routeRan = arguments.route.rawValue
        seed = arguments.seed
        sample = arguments.sample
        threshold = arguments.threshold
        self.macosBuild = macosBuild
        webkitVersion = Bundle(for: WKWebView.self).infoDictionary?["CFBundleVersion"] as? String ?? "unknown"
        self.safety = safety
        pages = rows.filter(\.gated)
        overall = Overall(rows: pages)
        let informational = rows.filter { !$0.gated }
        asIs = informational.isEmpty ? nil : AsIs(pages: informational, overall: Overall(rows: informational))
    }

    /// 2 when a gated page could not be measured or a window showed, 1 when a gated page is below the threshold, else
    /// 0. The as-is runs never change it.
    var exitStatus: Int32 {
        if overall.pagesWithErrors > 0 || overall.pagesMeasured == 0 || safety.windowsOnScreen > 0 { return 2 }
        return overall.pagesBelowThreshold > 0 ? 1 : 0
    }

    func json() throws -> Data {
        let encoder = JSONEncoder()
        encoder.keyEncodingStrategy = .convertToSnakeCase
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        return try encoder.encode(self)
    }

    /// The per-page table, the overall line and the top causes of everything that was not a hit.
    func table() -> String {
        func percent(_ value: Double?) -> String { value.map { String(format: "%5.1f%%", $0 * 100) } ?? "    - " }
        func pad(_ text: String, _ width: Int, right: Bool = true) -> String {
            text.count >= width ? text : right ? String(repeating: " ", count: width - text.count) + text
                : text + String(repeating: " ", count: width - text.count)
        }
        var lines = ["refs: route \(route) (ran \(routeRan)), corpus \(corpus), seed \(seed), sample \(sample), threshold "
            + String(format: "%.0f%%", threshold * 100) + "; gated rows (a page with preparation steps: its prepared run)"]
        let header = [pad("page", 10, right: false), pad("refs", 6), pad("excl", 5), pad("sampled", 8), pad("hit", 5), pad("miss", 5),
                      pad("unres", 6), pad("nav", 4), pad("popup", 6), pad("refused", 8), pad("gap", 4), pad("rate", 8), pad("excl.ref", 9),
                      "  verdict"].joined()
        func row(_ page: PageRow) -> String {
            var verdict = page.status != "measured" ? "ERROR: \(page.error ?? "")" : page.sampled == 0 ? "ERROR: no refs" : page.pass ? "PASS" : "BELOW"
            if !page.gated { verdict += ", not gated" }
            let both = page.status == "measured" && page.sampled > 0 && page.refused + page.routeGaps > 0
                ? " (\(page.passExcludingRefusals ? "PASS" : "BELOW") with refusals excluded)" : ""
            let run = page.run == "plain" ? "" : " [\(page.run)]"
            return [pad(page.id, 10, right: false), pad("\(page.refsAvailable)", 6), pad("\(page.excluded)", 5), pad("\(page.sampled)", 8),
                    pad("\(page.hits)", 5), pad("\(page.misses)", 5), pad("\(page.unresolved)", 6), pad("\(page.navigated)", 4),
                    pad("\(page.popups)", 6), pad("\(page.refused)", 8), pad("\(page.routeGaps)", 4), pad(percent(page.rate), 8),
                    pad(percent(page.rateExcludingRefusals), 9), "  \(verdict)\(both)\(run)"].joined()
        }
        func refusals(_ rows: [PageRow], _ overall: Overall, label: String) {
            guard overall.refused + overall.routeGaps > 0 else { return }
            let attempted = overall.sampled - overall.refused - overall.routeGaps
            let excluded = overall.routeGaps > 0 ? "refusals and route gaps" : "refusals"
            lines.append("\(label)with \(excluded) excluded (reported, not gated): \(overall.pagesPassingExcludingRefusals)/\(overall.pages) pages at or "
                + "above the threshold; \(overall.hits)/\(attempted) hits (\(percent(overall.rateExcludingRefusals).trimmingCharacters(in: .whitespaces)))")
            func counted(_ counts: [String: Int]) -> String {
                counts.sorted { $0.value != $1.value ? $0.value > $1.value : $0.key < $1.key }.map { "\($0.key) \($0.value)" }.joined(separator: "; ")
            }
            for page in rows where page.refused > 0 {
                lines.append("refused on \(page.id)\(page.gated ? "" : " (as-is)"), by cover: \(counted(page.refusedBy))")
            }
            for page in rows where page.routeGaps > 0 {
                lines.append("route gaps on \(page.id)\(page.gated ? "" : " (as-is)") (the route does not take the click; nothing sent), by reason: "
                    + counted(page.routeGapsBy))
            }
        }
        lines.append(header)
        for page in pages { lines.append(row(page)) }
        lines.append("overall: \(overall.pagesPassing)/\(overall.pages) pages at or above the threshold; \(overall.hits)/\(overall.sampled) hits ("
            + "\(percent(overall.rate).trimmingCharacters(in: .whitespaces)))")
        refusals(pages, overall, label: "")
        for page in pages {
            guard let preparation = page.preparation else { continue }
            for step in preparation.steps {
                let lock = step.scrollLockRemoved.map { $0 ? ", scroll lock removed" : ", no scroll lock to remove" } ?? ""
                lines.append("prepared \(page.id) (\(preparation.loadsPrepared) load(s)): \(step.kind) \(step.what.prefix(48)): overlay up after "
                    + "\(step.waitedMs) ms (center on \(step.centerBefore ?? "nothing")), removed \(step.removed) matching \(step.overlay)\(lock); "
                    + "checked: \(step.remainingAfter.reduce(0, +)) left, center on \(step.centerAfter ?? "nothing")")
            }
        }
        if let asIs {
            lines.append("as-is runs, for information, not gated (pages with preparation steps, measured without them):")
            lines.append(header)
            for page in asIs.pages { lines.append(row(page)) }
            lines.append("as-is overall (not gated): \(asIs.overall.pagesPassing)/\(asIs.overall.pages) pages at or above the threshold; "
                + "\(asIs.overall.hits)/\(asIs.overall.sampled) hits (\(percent(asIs.overall.rate).trimmingCharacters(in: .whitespaces)))")
            refusals(asIs.pages, asIs.overall, label: "as-is ")
        }
        var causes: [String: Int] = [:]
        for page in pages { for (cause, count) in page.causes { causes[cause, default: 0] += count } }
        if !causes.isEmpty {
            let top = causes.sorted { $0.value != $1.value ? $0.value > $1.value : $0.key < $1.key }.prefix(6)
            lines.append("not hits, by cause: " + top.map { "\($0.key) \($0.value)" }.joined(separator: "; "))
        }
        if let route = RefRoute(rawValue: routeRan), route.usesPointRoute {
            func total(_ count: KeyPath<PageRow, Int>) -> Int { pages.map { $0[keyPath: count] }.reduce(0, +) }
            let sent = route == .nsevent ? ", sent as NSEvents to the tab's parked host window" : ""
            lines.append("\(routeRan) clicks by the point route (hit-tested in Offstage's world, scrolled in when needed\(sent)): "
                + "\(total(\.outOfView)) samples started out of view (\(total(\.outOfViewHits)) hit), "
                + "\(total(\.coveredBefore)) covered at their first point before any scroll (\(total(\.coveredHits)) hit)")
            func ms(_ value: Double?) -> String { value.map { String(format: "%.1f", $0) } ?? "-" }
            let costs = pages.filter { !$0.clickSamplesMs.isEmpty }.map { page in
                "\(page.id) \(ms(page.identityMsMedian))/\(ms(page.identityMsMax)) (\(page.identityPassed)/\(page.identitySamplesMs.count) confirmed), "
                    + "click \(ms(page.clickMsMedian))/\(ms(page.clickMsMax)), checks \(ms(page.checksMsMedian))/\(ms(page.checksMsMax))"
            }
            if !costs.isEmpty {
                lines.append("cost, median/max ms: WebKit's identity check alone; the whole click at the ref; the actionability checks' share of it: "
                    + costs.joined(separator: "; "))
            }
        }
        let hosted = (pages + (asIs?.pages ?? [])).compactMap { page in page.liveHosting.map { (page, $0) } }
        if !hosted.isEmpty {
            let switches = hosted.map(\.1.switches).reduce(0, +)
            var methods: [String: Int] = [:]
            for (_, hosting) in hosted { for (method, count) in hosting.byMethod { methods[method, default: 0] += count } }
            let byMethod = methods.sorted { $0.key < $1.key }.map { "\($0.key) \($0.value)" }.joined(separator: ", ")
            let slowest = hosted.compactMap(\.1.msMax).max().map { String(format: "%.0f", $0) } ?? "-"
            let slowestFrames = hosted.compactMap(\.1.framesPerSecondMin).min().map { String(format: "%.1f", $0) } ?? "-"
            let unparked = hosted.filter { !($0.1.window ?? "").hasPrefix("parked host window") }.map(\.0.id)
            lines.append("live hosting (both runs): \(switches) switches by the engine's hosting switch after each load (\(byMethod)), longest "
                + "\(slowest) ms, lowest probe \(slowestFrames) fps; the tab's window after its last switch: "
                + (unparked.isEmpty ? "the parked host window on every page (alpha 0, click-through, never key, off every display)"
                    : "NOT parked on \(unparked.joined(separator: ", "))"))
        }
        let checked = pages.filter { $0.snapshotRefsMatch != nil }
        lines.append("refs from the snapshot read (the read tool's call): \(checked.filter { $0.snapshotRefsMatch == true }.count)/\(pages.count) pages "
            + "with the held read's refs in order (\(pages.map(\.snapshotRefs).reduce(0, +)) refs)")
        let excluded = pages.map(\.excluded).reduce(0, +)
        if excluded > 0 { lines.append("excluded from sampling: \(excluded) (see excluded_reasons)") }
        let spans = routeRan == RefRoute.nsevent.rawValue
            ? ", injection spans \(safety.injectionSpansOpened) opened, \(safety.injectionSpansRefused) refused" : ""
        lines.append("safety (both runs): windows on screen \(safety.windowsOnScreen), activations \(safety.activations), popups closed \(safety.popupsClosed), "
            + "dialogs dismissed \(safety.dialogsDismissed), menu route \(safety.menuRoute ?? "none"), safety-net menus \(safety.safetyNetCancellations)\(spans)")
        return lines.joined(separator: "\n")
    }
}
