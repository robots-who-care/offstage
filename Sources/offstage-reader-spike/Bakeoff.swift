import Foundation
import SPIGuard

/// `bakeoff`: one corpus page, read by both readers in both views (each view a fresh load):
/// size, time and process state per read, Markdown fidelity, ref and uid stability across two
/// reads, and the sampled refs and uids checked against their nodes and through a hover.
@MainActor
struct Bakeoff {
    let source: String
    let samples: Int
    let rawDirectory: String?

    func run(page id: String, url: URL) async throws -> [String: Any] {
        var report: [String: Any] = ["page": id, "url": url.absoluteString, "samplesPerStratum": samples]
        for view in [ViewState.hidden, .suspended] {
            report[view.rawValue] = try await PageHost.with { page in
                try await measureView(view, page: page, id: id, url: url)
            }
            WindowGuard.check(during: "\(id) \(view.rawValue)")
        }
        return report
    }

    private func measureView(_ view: ViewState, page: PageHost, id: String, url: URL) async throws -> [String: Any] {
        let run = ViewRun(view: view, page: page)
        run.note("load", try await page.load(url))
        if view == .hidden {
            try? await Task.sleep(for: .seconds(3))
        } else {
            run.note("firstSuspendSeconds", await page.waitUntilSuspended(timeout: .seconds(60)) as Any)
        }
        run.note("loadAverage", Measure.loadAverage())
        let outputs = try await readAll(run, page: page, raw: "\(id)-\(view.rawValue)")
        try await measureFidelity(run, page: page, outputs: outputs)
        try await sampleRefs(run, page: page, view: view)
        run.note("loadAverageEnd", Measure.loadAverage())
        return run.records
    }

    // MARK: Reads

    /// The text outputs the Markdown fidelity check compares.
    private struct Outputs {
        var plainText: String
        var markdown: String
        var innerText: String
    }

    private func readAll(_ run: ViewRun, page: PageHost, raw: String) async throws -> Outputs {
        let playwright = PlaywrightReader(page: page, source: source)
        let extraction = ExtractionReader(page: page)
        run.note("install", try await run.once("playwright.install") {
            let reply = try await playwright.install()
            return (reply, reply["wallMs"] as? Double ?? 0)
        })
        var frames = 0
        var pageMs: [Double] = []
        let snapshot = try await run.repeated("playwright.snapshot") {
            let result = try await playwright.snapshot()
            frames = result.frames
            pageMs.append(result.pageMs)
            return (result.text, result.wallMs)
        }
        run.note("playwright.snapshot.pageMs", pageMs)
        run.note("frames", frames)
        var texts: [ExtractionReader.Variant: String] = [:]
        var filtered: [String: Bool] = [:]
        var treeRuns: (first: String, last: String) = ("", "")
        for variant in ExtractionReader.Variant.allCases {
            let isTimed = variant != .treeAll && variant != .markdownInteractive
            let result = try await run.repeated("extraction.\(variant.rawValue)", hiddenRuns: isTimed ? 3 : 1,
                                                suspendedRuns: isTimed ? 2 : 1) {
                let (extracted, ms) = try await extraction.extract(variant)
                return ((text: extracted.text, filtered: extracted.filteredOutAnyText), ms)
            }
            texts[variant] = result.first.text
            filtered[variant.rawValue] = result.first.filtered
            if variant == .treeInteractive { treeRuns = (result.first.text, result.last.text) }
        }
        run.note("extraction.filteredOutAnyText", filtered)
        let inner = try await run.repeated("innerText") {
            let (reply, ms) = try await Measure.timed { try await page.scripts.json(Scripts.innerText, in: ReaderWorld.world) }
            return ((reply as? [String: Any])?["text"] as? String ?? "", ms)
        }
        var sizes: [String: Any] = ["playwright": Measure.size(of: snapshot.first), "innerText": Measure.size(of: inner.first)]
        for (variant, text) in texts { sizes[variant.rawValue] = Measure.size(of: text) }
        run.note("sizes", sizes)
        try save(raw, ["playwright-ai.yaml": snapshot.first, "inner-text.txt": inner.first]
            .merging(texts.map { ("extraction-\($0.key.rawValue).txt", $0.value) }) { first, _ in first })
        noteLineFacts(run, snapshot: snapshot, tree: treeRuns)
        return Outputs(plainText: texts[.plainText] ?? "", markdown: texts[.markdown] ?? "", innerText: inner.first)
    }

    /// Ref and uid counts, role mix, and how many survive a second read unchanged.
    private func noteLineFacts(_ run: ViewRun, snapshot: (first: String, last: String), tree: (first: String, last: String)) {
        let playwrightLines = (SnapshotLines.playwright(snapshot.first), SnapshotLines.playwright(snapshot.last))
        let extractionLines = (SnapshotLines.extraction(tree.first), SnapshotLines.extraction(tree.last))
        run.note("lines", [
            "playwright": lineFacts(playwrightLines.0),
            "extraction": lineFacts(extractionLines.0),
        ])
        run.note("stability", [
            "playwright": stability(playwrightLines.0, playwrightLines.1),
            "extraction": stability(extractionLines.0, extractionLines.1),
        ])
    }

    private func lineFacts(_ lines: [SnapshotLine]) -> [String: Any] {
        var roles: [String: Int] = [:]
        for line in lines { roles[line.role.isEmpty ? "(none)" : line.role, default: 0] += 1 }
        let top = roles.sorted { $0.value > $1.value }.prefix(8).map { ["role": $0.key, "count": $0.value] }
        return ["addressable": lines.count,
                "interactive": lines.filter { SnapshotLines.interactiveRoles.contains($0.role) }.count,
                "withName": lines.filter { !$0.name.isEmpty }.count,
                "topRoles": top]
    }

    /// Between two reads: ids present in both, and of those, ids whose line is the same.
    private func stability(_ first: [SnapshotLine], _ second: [SnapshotLine]) -> [String: Any] {
        let before = Dictionary(first.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let after = Dictionary(second.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let common = Set(before.keys).intersection(after.keys)
        let same = common.filter { before[$0]?.role == after[$0]?.role && before[$0]?.name == after[$0]?.name }
        return ["first": before.count, "second": after.count, "idsInBoth": common.count, "sameLine": same.count]
    }

    // MARK: Markdown

    private func measureFidelity(_ run: ViewRun, page: PageHost, outputs: Outputs) async throws {
        let facts = try await page.scripts.json(Scripts.domFacts, in: ReaderWorld.world) as? [String: Any] ?? [:]
        let inputs = MarkdownFidelity.Inputs(headings: facts["headings"] as? [[String: Any]] ?? [],
                                             links: facts["links"] as? [[String: Any]] ?? [],
                                             pageURL: page.webView.url, markdown: outputs.markdown,
                                             plainText: outputs.plainText, innerText: outputs.innerText)
        run.note("markdownFidelity", MarkdownFidelity.measure(inputs))
    }

    // MARK: Samples

    /// Hidden: refs from a fresh read, used at once. Suspended: refs read with the page awake,
    /// used after WebKit has suspended it again, as an agent would act after a pause.
    private func sampleRefs(_ run: ViewRun, page: PageHost, view: ViewState) async throws {
        let sampler = RefSampler(page: page)
        let playwright = PlaywrightReader(page: page, source: source)
        let snapshot = try await playwright.snapshot()
        let (extraction, _) = try await ExtractionReader(page: page).extract(.treeInteractive)
        try await sampler.prepare()
        var result: [String: Any] = [:]
        let extractionLines = SnapshotLines.extraction(extraction.text)
        for (name, lines) in [("playwright", SnapshotLines.playwright(snapshot.text)),
                              ("extraction", extractionLines), ("extraction-point", extractionLines)] {
            var strata: [String: Any] = [:]
            for (stratum, pool) in [("all", lines), ("interactive", lines.filter { SnapshotLines.interactiveRoles.contains($0.role) })] {
                var suspendWait: Double?
                if view == .suspended { suspendWait = await page.waitUntilSuspended() }
                let stateBefore = page.processState()
                var records: [[String: Any]] = []
                for line in SnapshotLines.evenSample(pool, count: samples) {
                    switch name {
                    case "playwright": records.append(await sampler.checkPlaywright(line))
                    case "extraction": records.append(await sampler.checkExtraction(line, in: extraction, route: .node))
                    default: records.append(await sampler.checkExtraction(line, in: extraction, route: .point))
                    }
                }
                strata[stratum] = ["pool": pool.count, "suspendWaitSeconds": suspendWait as Any, "stateBefore": stateBefore,
                                   "tally": SampleTally.summarize(records), "records": records]
            }
            result[name] = strata
        }
        run.note("samples", result)
    }

    // MARK: Raw outputs

    /// Raw page text goes under build/ only: it is the recorded sites' content.
    private func save(_ prefix: String, _ files: [String: String]) throws {
        guard let rawDirectory else { return }
        try FileManager.default.createDirectory(atPath: rawDirectory, withIntermediateDirectories: true)
        for (name, text) in files {
            try text.write(toFile: (rawDirectory as NSString).appendingPathComponent("\(prefix)-\(name)"), atomically: true, encoding: .utf8)
        }
    }
}
