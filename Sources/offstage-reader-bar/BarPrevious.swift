import Foundation

/// An earlier run of this harness, per page, reported beside the new numbers for information and never gated: items 2
/// to 5 as that run judged them, and which lines it left out of items 3 to 5 (decision of 2026-12-24, "Reader bar: BBC's
/// consent banner is cleared there too, and the census hit test sees into shadow roots": the previous numbers beside the
/// new ones). harness/reader-bar.zsh passes the run at 638d8c7 by default
/// (harness/results/reader-bar/20261224T202733Z.json): BBC measured with its consent banner up and the hit test not
/// applied there, and the census hit test the document's `elementFromPoint`, which stops at a shadow host.
enum BarPrevious {
    struct Run {
        /// The file, as given (repository-relative when the script passes it so).
        let source: String
        let gitSHA: String
        let timestamp: String
        /// The run's page rows by page id.
        let rows: [String: [String: Any]]
    }

    struct Failure: Error, CustomStringConvertible { let description: String }

    static let rules = "the rulings before 2026-12-24's follow-ups (ofs-vhe.6, ofs-vhe.33): BBC measured as recorded, its consent banner up, "
        + "with the hit test not applied there (no line of either reader passed it); the census hit test the document's elementFromPoint, "
        + "which stops at a shadow host; information, never gated"

    static func load(_ path: String, source: String) throws(Failure) -> Run {
        guard let data = FileManager.default.contents(atPath: path) else { throw Failure(description: "cannot read the previous run \(path)") }
        return try parse(data, source: source)
    }

    static func parse(_ data: Data, source: String) throws(Failure) -> Run {
        guard let report = try? JSONSerialization.jsonObject(with: data) as? [String: Any], let pages = report["pages"] as? [[String: Any]] else {
            throw Failure(description: "the previous run \(source) is not a reader-bar result")
        }
        var rows: [String: [String: Any]] = [:]
        for row in pages { if let id = row["page"] as? String { rows[id] = row } }
        return Run(source: source, gitSHA: report["git_sha"] as? String ?? "?", timestamp: report["timestamp"] as? String ?? "?", rows: rows)
    }

    /// The block for one page (`previousRun` in its row), or nil when the previous run has no such page.
    static func block(page: String, run: Run) -> [String: Any]? {
        guard let row = run.rows[page] else { return nil }
        var block: [String: Any] = ["source": run.source, "gitSha": run.gitSHA, "timestamp": run.timestamp, "rules": rules]
        if let error = row["error"] {
            block["error"] = error
            return block
        }
        // The judged items and, on the fixture, items 1-5 reported for information.
        let items = (row["information"] as? [String: Any] ?? [:]).merging(row["bar"] as? [String: Any] ?? [:]) { _, judged in judged }
        let census = row["census"] as? [String: Any] ?? [:]
        let p = census["production"] as? [String: Any] ?? [:], w = census["playwright"] as? [String: Any] ?? [:]
        var two: [String: Any] = ["pass": (items["2"] as? [String: Any])?["pass"] ?? NSNull()]
        if let note = (items["2"] as? [String: Any])?["note"] { two["note"] = note }
        if !census.isEmpty {
            two["production"] = ["hitTestOk": p["hitTestOk"] ?? 0, "samples": p["samples"] ?? 0, "landed": p["hitTestOkHoverLanded"] ?? 0]
            two["playwright"] = ["hitTestOk": w["hitTestOk"] ?? 0, "samples": w["samples"] ?? 0]
        }
        block["2"] = two
        for key in ["3", "4", "5"] { block[key] = items[key] ?? NSNull() }
        if let reachable = row["reachable"] as? [String: Any] {
            block["reachable"] = [
                "playwrightInteractive": reachable["playwrightInteractive"] ?? 0, "reachable": reachable["reachable"] ?? 0,
                "leftOut": reachable["leftOut"] ?? [:], "hitTestApplied": reachable["hitTestApplied"] ?? NSNull(),
                "hitTestFailuresNotApplied": reachable["hitTestFailuresNotApplied"] ?? 0,
            ] as [String: Any]
        }
        return block
    }

    /// The table line under a page.
    static func line(_ block: [String: Any]) -> String {
        let sha = String((block["gitSha"] as? String ?? "?").prefix(7))
        if let error = block["error"] { return "previous run (\(sha), information, not gated): error \(error)" }
        func mark(_ item: Any?) -> String {
            switch (item as? [String: Any])?["pass"] as? Bool { case true?: "pass"; case false?: "miss"; default: "n/a" }
        }
        let two = block["2"] as? [String: Any] ?? [:]
        var census = ""
        if let p = two["production"] as? [String: Any], let w = two["playwright"] as? [String: Any] {
            census = " \(p["hitTestOk"] ?? 0)/\(p["samples"] ?? 0) vs \(w["hitTestOk"] ?? 0)/\(w["samples"] ?? 0); landed \(p["landed"] ?? 0)/\(p["hitTestOk"] ?? 0)"
        }
        func ratio(_ key: String, _ a: String, _ b: String) -> String {
            guard let item = block[key] as? [String: Any] else { return "\(key) -" }
            return "\(key) \(mark(item)) \(item[a] ?? 0)/\(item[b] ?? 0)"
        }
        var out = "previous run (\(sha), information, not gated): 2 \(mark(two))\(census); "
            + [ratio("3", "matchedNamed", "named"), ratio("4", "equalOrContained", "matchedNamed"), ratio("5", "roleExact", "matched")].joined(separator: "; ")
        if let reachable = block["reachable"] as? [String: Any] {
            let leftOut = reachable["leftOut"] as? [String: Any] ?? [:]
            out += "; left out \(leftOut["unrendered"] ?? 0) unrendered, \(leftOut["hitTestFailure"] ?? 0) failing its hit test"
            if reachable["hitTestApplied"] as? Bool == false {
                out += " (hit test not applied: \(reachable["hitTestFailuresNotApplied"] ?? 0) failures kept)"
            }
        }
        return out
    }
}
