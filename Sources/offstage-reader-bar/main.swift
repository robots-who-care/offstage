// offstage-reader-bar: the reader bar of docs/decisions.md (2026-12-23, "Reader: WebKit text extraction") measured on
// the production read (ofs-vhe.6). For each page it opens a hidden tab of the real WebKitEngine, reads it through the
// engine's snapshot read (what the read tool's snapshot mode returns) and through Playwright's AI snapshot (the
// vendored bundle, harness/vendor/playwright, in a private content world of the same view), and judges the six bar
// items the confirming bake-off judged (spikes/06-reader/native/confirm), with its rules except items 3 to 5, which are
// judged on reachable lines matched by element (the user's ruling of 2026-12-24, ofs-vhe.30; BarReachable.swift), and
// with the census hit test shadow-aware (ofs-vhe.33). A page's declared preparation steps (harness/corpus/pages.json,
// those naming "reader-bar": BBC's consent banner, ofs-vhe.6) are applied after its load, before either reader reads
// (CorpusPreparation, shared with offstage-refs). BarRun.swift describes the method.
//
//   offstage-reader-bar --pages FILE --bundle FILE [--prepare FILE] [--previous FILE] [--out FILE] [--raw-dir DIR]
//                       [--census all|none|id,id]
//
// Dev only, never bundled (scripts/bundle.zsh copies only Offstage and offstage-mcp). Silent and invisible: beep
// suppression before any view, activation policy prohibited, windowless tabs with the product's native popup
// suppression, and exit 3 the moment a window of this process is on screen. Hovers only: no click, no key. Loopback
// only: every page URL must be loopback, and a content rule list fences every load.
// Exit 0 when every bar item passes on every page, 1 when one misses, 2 on usage or setup failure (a preparation step
// whose target is missing or whose overlay remains or comes back included).

import AppKit
import CorpusPreparation
import Foundation
import SPIGuard
@_spi(Check) import WebKitEngine

struct BarArguments {
    struct Failure: Error { let message: String; var status: Int32 = 2 }

    var pagesFile = ""
    var bundle = ""
    /// harness/corpus/pages.json, for the pages' preparation steps naming `reader-bar`; nil: no page is prepared.
    var prepareFile: String?
    /// An earlier result of this harness whose items 2-5 are reported beside each page's (`BarPrevious`); nil: none.
    var previousFile: String?
    var out: String?
    var rawDirectory: String?
    /// Pages whose interactive lines are all hovered (the census); nil: every page.
    var census: Set<String>?
    var settleMilliseconds = 1_000
    /// Information only: read with the clipped-content switch treated as missing (`BarMain.clipOn`).
    var clipOn = false
    var gitSHA = ""
    var timestamp = ""
    var help = false

    static let usage = """
        offstage-reader-bar --pages FILE --bundle FILE [--prepare FILE] [--previous FILE] [--out FILE] [--raw-dir DIR]
                            [--census all|none|id,id] [--settle-ms N] [--clip-on]
          FILE of --pages: one "<id> <loopback url>" per line (harness/corpus/serve.zsh --urls, plus the fixture).
          --bundle: Playwright's injected script (harness/vendor/playwright/injectedScript.js).
          --prepare: harness/corpus/pages.json; each page's "prepare" steps that list "reader-bar" in "harnesses" are applied
            after the load, before either reader reads, and checked again after the census (a failed step: exit 2).
          --previous: an earlier result of this harness; each page's items 2-5 from it are reported beside the new ones,
            for information, never gated.
          --raw-dir: where page text goes (snapshots, miss lists); keep it under a results/private/ folder.
          --clip-on: information only, not the production setting: the clipped-content switch's own symbol is treated
            as missing, so the production reader takes its fallback (WebKit's default keeps clipped content, and the
            reader drops nodes with an empty rect), the "clip on" reader of the confirming bake-off.
        """

    static func parse(_ arguments: [String]) throws -> BarArguments {
        var parsed = BarArguments()
        var index = 0
        func value() throws -> String {
            index += 1
            guard index < arguments.count else { throw Failure(message: "offstage-reader-bar: \(arguments[index - 1]) needs a value") }
            return arguments[index]
        }
        while index < arguments.count {
            switch arguments[index] {
            case "--pages": parsed.pagesFile = try value()
            case "--bundle": parsed.bundle = try value()
            case "--prepare": parsed.prepareFile = try value()
            case "--previous": parsed.previousFile = try value()
            case "--out": parsed.out = try value()
            case "--raw-dir": parsed.rawDirectory = try value()
            case "--census":
                let list = try value()
                parsed.census = list == "all" ? nil : list == "none" ? [] : Set(list.split(separator: ",").map(String.init))
            case "--settle-ms":
                guard let milliseconds = Int(try value()), milliseconds >= 0 else { throw Failure(message: "offstage-reader-bar: --settle-ms needs a number") }
                parsed.settleMilliseconds = milliseconds
            case "--clip-on": parsed.clipOn = true
            case "--git-sha": parsed.gitSHA = try value()
            case "--timestamp": parsed.timestamp = try value()
            case "-h", "--help": parsed.help = true
            default: throw Failure(message: "offstage-reader-bar: unknown argument \(arguments[index])\n\(usage)")
            }
            index += 1
        }
        guard parsed.help || (!parsed.pagesFile.isEmpty && !parsed.bundle.isEmpty) else {
            throw Failure(message: "offstage-reader-bar: --pages and --bundle are required\n\(usage)")
        }
        return parsed
    }

    /// The pages, each a loopback URL.
    func pages() throws -> [(id: String, url: URL)] {
        let text: String
        do { text = try String(contentsOfFile: pagesFile, encoding: .utf8) } catch {
            throw Failure(message: "offstage-reader-bar: cannot read \(pagesFile): \(error)")
        }
        var out: [(String, URL)] = []
        for line in text.split(separator: "\n") where !line.trimmingCharacters(in: .whitespaces).isEmpty {
            let parts = line.split(separator: " ", maxSplits: 1).map(String.init)
            guard parts.count == 2, let url = URL(string: parts[1].trimmingCharacters(in: .whitespaces)),
                  ["127.0.0.1", "localhost", "::1"].contains(url.host ?? "") || (url.host ?? "").hasSuffix(".localhost") else {
                throw Failure(message: "offstage-reader-bar: not a loopback page line: \(line)")
            }
            out.append((parts[0], url))
        }
        guard !out.isEmpty else { throw Failure(message: "offstage-reader-bar: no pages in \(pagesFile)") }
        return out
    }

    /// The preparation steps naming `reader-bar`, by page id (`PreparationSpec`, the parser offstage-refs shares).
    func preparation() throws -> [String: [PreparationStep]] {
        guard let prepareFile else { return [:] }
        guard let data = FileManager.default.contents(atPath: prepareFile) else {
            throw Failure(message: "offstage-reader-bar: cannot read \(prepareFile)")
        }
        do {
            return try PreparationSpec.steps(from: data, harness: "reader-bar")
        } catch {
            throw Failure(message: "offstage-reader-bar: \(error.description)")
        }
    }

    /// The earlier run whose numbers go beside each page's, or nil.
    func previous() throws -> BarPrevious.Run? {
        guard let previousFile else { return nil }
        do {
            return try BarPrevious.load(previousFile, source: Self.repositoryRelative(previousFile))
        } catch {
            throw Failure(message: "offstage-reader-bar: \(error.description)")
        }
    }

    /// `path` from `harness/` on when it lies in a checkout (the report names files the way the docs do), else as given.
    static func repositoryRelative(_ path: String) -> String {
        guard let range = path.range(of: "/harness/") else { return path }
        return String(path[path.index(after: range.lowerBound)...])
    }
}

MainActor.assumeIsolated {
    // Before any view exists: hidden views must never beep.
    _ = AppKitPatches.suppressAlertBeeps()
    let arguments: BarArguments
    do {
        arguments = try BarArguments.parse(Array(CommandLine.arguments.dropFirst()))
    } catch let failure as BarArguments.Failure {
        FileHandle.standardError.write(Data("\(failure.message)\n".utf8))
        exit(failure.status)
    } catch {
        FileHandle.standardError.write(Data("offstage-reader-bar: \(error)\n".utf8))
        exit(2)
    }
    if arguments.help {
        print(BarArguments.usage)
        exit(0)
    }
    let application = NSApplication.shared
    application.setActivationPolicy(.prohibited)
    BarGuard.start()
    Task { @MainActor in
        let status = await BarMain.run(arguments)
        BarGuard.check(during: "end")
        exit(status)
    }
    application.run()
}

@MainActor
enum BarMain {
    static func run(_ arguments: BarArguments) async -> Int32 {
        let pages: [(id: String, url: URL)]
        let source: String
        let preparation: [String: [PreparationStep]]
        let previous: BarPrevious.Run?
        do {
            pages = try arguments.pages()
            preparation = try arguments.preparation()
            previous = try arguments.previous()
            source = try String(contentsOfFile: arguments.bundle, encoding: .utf8)
        } catch let failure as BarArguments.Failure {
            FileHandle.standardError.write(Data("\(failure.message)\n".utf8))
            return 2
        } catch {
            FileHandle.standardError.write(Data("offstage-reader-bar: cannot read the bundle \(arguments.bundle): \(error)\n".utf8))
            return 2
        }
        if arguments.clipOn { clipOn() }
        let run: BarRun
        do {
            run = try await BarRun.make(playwrightSource: source, rawDirectory: arguments.rawDirectory)
        } catch {
            FileHandle.standardError.write(Data("offstage-reader-bar: could not start the engine: \(error)\n".utf8))
            return 2
        }
        var rows: [[String: Any]] = []
        for page in pages {
            // A census hovers every interactive line once: Wikipedia has thousands.
            BarGuard.deadline = .now + .seconds(2_400)
            let census = arguments.census.map { $0.contains(page.id) } ?? true
            let steps = preparation[page.id] ?? []
            FileHandle.standardError.write(Data("offstage-reader-bar: \(page.id) (census \(census ? "on" : "off")\(steps.isEmpty ? "" : ", prepared"))\n".utf8))
            var row = await run.measure(id: page.id, url: page.url, census: census, settle: .milliseconds(arguments.settleMilliseconds),
                                        prepare: steps)
            if let previous, let block = BarPrevious.block(page: page.id, run: previous) { row["previousRun"] = block }
            rows.append(row)
            // After every page, so a run stopped later keeps what it measured.
            guard write(rows, run: run, arguments: arguments, complete: false) else { return 2 }
        }
        BarGuard.deadline = nil
        await run.stop()
        guard write(rows, run: run, arguments: arguments, complete: true) else { return 2 }
        print(BarRun.table(rows))
        return status(rows)
    }

    /// The run's exit status from its rows: 2 when a page is an error (it did not load, a preparation step failed or
    /// its overlay came back, or a reader failed), else 0 when every page's bar passes and 1 when one misses.
    static func status(_ rows: [[String: Any]]) -> Int32 {
        if rows.contains(where: { $0["error"] != nil }) { return 2 }
        return rows.allSatisfy { ($0["barPass"] as? Bool) == true } ? 0 : 1
    }

    static func write(_ rows: [[String: Any]], run: BarRun, arguments: BarArguments, complete: Bool) -> Bool {
        guard let out = arguments.out else { return true }
        var report: [String: Any] = [
            "tool": "offstage-reader-bar", "bead": "ofs-vhe.6", "git_sha": arguments.gitSHA, "timestamp": arguments.timestamp,
            "macos_build": macOSBuild(), "bar": BarRun.barDescription, "pages": rows, "complete": complete,
            "judgement": "items 3-5 on reachable lines matched by element (docs/decisions.md 2026-12-24, ofs-vhe.30), on every page, with BBC's "
                + "consent banner cleared before either reader reads (ofs-vhe.6) and the census hit test shadow-aware (ofs-vhe.33): each page's "
                + "reachable block; nameRule per page is the name-based rule over every line and previousRun the previous run's items 2-5, "
                + "both for information, never gated",
            "allPass": rows.allSatisfy { ($0["barPass"] as? Bool) == true },
            "safety": ["windowsSeen": 0, "activations": BarGuard.activations, "beepsSuppressed": AppKitPatches.suppressedBeepCount,
                       "dialogs": run.dialogs, "popupsClosed": run.popupsClosed],
        ]
        report["census"] = arguments.census.map { $0.sorted() as Any } ?? "all"
        report["prepare"] = arguments.prepareFile.map { BarArguments.repositoryRelative($0) as Any } ?? NSNull()
        report["previousRun"] = arguments.previousFile.map { BarArguments.repositoryRelative($0) as Any } ?? NSNull()
        // A variant run (--clip-on, or OFFSTAGE_SPI_DISABLE) treats private symbols as missing, the way a Mac without
        // them would, so the production reader takes its fallback; the result says which, and that it is not the
        // production setting.
        let disabled = SPIRegistry.availability.disableList.entries
        report["spiDisabled"] = disabled
        report["variant"] = arguments.clipOn
            ? "clip-on, information only: the production reader with the clipped-content switch treated as missing (WebKit's default keeps clipped content; the reader drops empty-rect nodes)"
            : disabled.isEmpty ? "production" : "information only: the production reader with the private symbols in spiDisabled treated as missing"
        do {
            let url = URL(fileURLWithPath: out)
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try JSONSerialization.data(withJSONObject: report, options: [.prettyPrinted, .sortedKeys]).write(to: url, options: .atomic)
            return true
        } catch {
            FileHandle.standardError.write(Data("offstage-reader-bar: could not write \(out): \(error)\n".utf8))
            return false
        }
    }

    /// Treats the symbols only the clipped-content switch needs (not the text extraction's own) as missing, as
    /// `OFFSTAGE_SPI_DISABLE` naming them would, without spelling a private name here.
    static func clipOn() {
        let own = Set(SPIFeature.extractionClippedContent.requiredSymbols).subtracting(SPIFeature.textExtraction.requiredSymbols)
        let names = own.compactMap(SPISymbolTable.declaration).map(\.identifier).sorted()
        SPIRegistry.reevaluate(disableList: SPIDisableList(entries: SPIRegistry.availability.disableList.entries + names))
    }

    static func macOSBuild() -> String {
        var size = 0
        sysctlbyname("kern.osversion", nil, &size, nil, 0)
        var buffer = [CChar](repeating: 0, count: max(size, 1))
        sysctlbyname("kern.osversion", &buffer, &size, nil, 0)
        return String(decoding: buffer.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self)
    }
}
