import Foundation
import WebKit

/// The Playwright benchmark's five pages, in its order. `--pages-file` replaces them with the
/// local corpus URLs, in the same order.
nonisolated(unsafe) var benchmarkPages = [
    "https://www.bbc.com/news",
    "https://github.com/microsoft/playwright",
    "https://en.wikipedia.org/wiki/Apple_Inc.",
    "https://react.dev/learn",
    "https://developer.mozilla.org/en-US/docs/Web/JavaScript",
].map { URL(string: $0)! }

/// Replaces `benchmarkPages` with the URLs in a JSON array of strings; exits 2 on a bad file.
func loadBenchmarkPages(from path: String) {
    guard let data = FileManager.default.contents(atPath: path),
          let strings = try? JSONSerialization.jsonObject(with: data) as? [String],
          strings.count == benchmarkPages.count else { fail("--pages-file must hold a JSON array of \(benchmarkPages.count) URLs") }
    let urls = strings.compactMap(URL.init(string:))
    guard urls.count == strings.count else { fail("--pages-file holds an invalid URL") }
    benchmarkPages = urls
}

/// Runs one scenario and returns one results line. Timings, page order and
/// step labels copy `playwright-baseline/bench.js`, so rows line up.
@MainActor
final class ScenarioRunner {
    private let browser: NativeBrowser
    private let idleMilliseconds: Int
    private let auditNetwork: Bool
    private var steps: [[String: Any]] = []
    private var errors: [String] = []
    private var extras: [String: Any] = [:]

    init(browser: NativeBrowser, idleMilliseconds: Int, auditNetwork: Bool) {
        self.browser = browser
        self.idleMilliseconds = idleMilliseconds
        self.auditNetwork = auditNetwork
    }

    func run(_ scenario: String) async -> [String: Any] {
        await pause(milliseconds: 3000)
        switch scenario {
        case "cold": await step("cold")
        case "cold_blank": await runColdBlank()
        case "one": await runOnePage()
        case "five_idle": await runFiveIdle()
        case "three_ctx": await runThreeContexts(sharingOneStore: false)
        case "three_ctx_shared": await runThreeContexts(sharingOneStore: true)
        default: errors.append("unknown scenario \(scenario)")
        }
        await finish()
        return extras.merging(["scenario": scenario, "errors": errors, "steps": steps]) { $1 }
    }

    /// bench.js `step`: settle for two seconds, then measure.
    @discardableResult
    private func step(_ label: String) async -> Measurement {
        await pause(milliseconds: 2000)
        return record(await ProcessProbe.measure(label))
    }

    @discardableResult
    private func record(_ measurement: Measurement) -> Measurement {
        steps.append(measurement.json)
        return measurement
    }

    private func load(_ url: URL, in context: BrowsingContext) async {
        let page = browser.newPage(in: context)
        if let error = await browser.load(url, in: page) { errors.append(error) }
    }

    /// Native only: the cost of the first page's processes, with nothing loaded.
    private func runColdBlank() async {
        let started = Date()
        await load(URL(string: "about:blank")!, in: browser.newContext())
        extras["firstBlankPageMs"] = Int(Date().timeIntervalSince(started) * 1000)
        await step("cold_blank")
    }

    private func runOnePage() async {
        await load(benchmarkPages[0], in: browser.newContext())
        await step("1page")
    }

    private func runFiveIdle() async {
        let context = browser.newContext()
        for url in benchmarkPages {
            await load(url, in: context)
            await pause(milliseconds: 1000)
        }
        let fiveTabs = await step("5tabs")
        if auditNetwork {
            let audit = await ProcessProbe.externalConnections(of: Set(fiveTabs.samples.map(\.pid)))
            extras["externalConnections"] = audit.external
            extras["socketsSeen"] = audit.socketsSeen
        }
        let start = record(await ProcessProbe.measure("idle_start"))
        let powerSeconds = min(30, idleMilliseconds / 2000)
        extras["idlePower"] = await ProcessProbe.topPower(Set(start.samples.map(\.pid)), seconds: powerSeconds)
        await pause(milliseconds: max(0, idleMilliseconds - powerSeconds * 1000))
        let end = record(await ProcessProbe.measure("idle_end"))
        extras["idleCpuSec"] = cpuDelta(from: start, to: end)
        extras["idleSecs"] = idleMilliseconds / 1000
    }

    /// CPU seconds used between two measurements by processes present in both.
    private func cpuDelta(from start: Measurement, to end: Measurement) -> Double {
        let before = Dictionary(start.samples.map { ($0.pid, $0.cpuSeconds) }, uniquingKeysWith: { $1 })
        return end.samples.reduce(0) { total, sample in
            guard let earlier = before[sample.pid] else { return total }
            return total + sample.cpuSeconds - earlier
        }
    }

    /// Three contexts of two pages each. With `sharingOneStore`, all three use
    /// one data store, which isolates the cost of a store per session.
    private func runThreeContexts(sharingOneStore: Bool) async {
        var contexts: [BrowsingContext] = []
        for contextIndex in 0..<3 {
            let context = browser.newContext(sharing: sharingOneStore ? contexts.first : nil)
            contexts.append(context)
            for pageIndex in 0..<2 {
                await load(benchmarkPages[(contextIndex + pageIndex * 2) % 5], in: context)
                await pause(milliseconds: 500)
            }
        }
        await step("3ctx_x2")
        for context in contexts { browser.close(context) }
        await step("after_ctx_close")
        await pause(milliseconds: 8000)
        record(await ProcessProbe.measure("after_ctx_close+8s"))
    }

    /// bench.js measures `pre_close`, closes the browser, waits 2.5 s and
    /// counts leftovers. Natively, "close" releases every page and store; the
    /// host process itself is not counted as a leftover.
    private func finish() async {
        let preClose = record(await ProcessProbe.measure("pre_close"))
        extras["preClosePids"] = preClose.samples.map(\.pid).filter { $0 != getpid() }
        browser.closeAll()
        await pause(milliseconds: 2500)
        let remaining = ProcessProbe.attributedProcessIDs().subtracting([getpid()])
        extras["leftover"] = remaining.count
        extras["leftoverKinds"] = await ProcessProbe.measure("after_close_all").processKinds
    }
}
