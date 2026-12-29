import CorpusPreparation
import Foundation
import OffstageEngine

/// The click route a run uses.
enum RefRoute: String, CaseIterable, Sendable {
    /// A click event dispatched on the element the bridge resolved (`OracleScript.dispatchClick`): a resolution check.
    case js
    /// The production trusted click at a ref: `perform(.click(.ref(ref)))`, the point route (ofs-vhe.8) through the
    /// input actor (ofs-vhe.7).
    case spi
    /// The production click at a ref on the NSEvent route (ofs-5uz.3): `perform(.click(.ref(ref)))` with the session pinned
    /// to that route alone and the interaction SPI treated as missing, so the point route's checked point gets a mouse-down
    /// and a mouse-up sent to the tab's own host window. The route needs a tab hosted live, so each tab is moved live by
    /// the engine's hosting switch after every load (`RefOracle.hostLive`), into the session's host window, which stays
    /// parked off every display, transparent and click-through.
    case nsevent

    /// The engine route the oracle's sessions are pinned to, alone and with no fallthrough (`InputRouter.Mode.only`). The
    /// js route sends no input through the engine, so it keeps the SPI pin it always had.
    var engineRoute: ActionRoute { self == .nsevent ? .nsevent : .spi }

    /// The private symbols the oracle's sessions treat as missing (`pinInputRoute(_:treatingAsMissing:for:)`): on the
    /// nsevent route the interaction SPI, so nothing can reach the page by the SPI route, as the end-to-end runner's
    /// `--route nsevent` and the in-app gate's NSEvent cells pin it. None on the other routes.
    var symbolsTreatedAsMissing: [String] { self == .nsevent ? ["_performInteraction:"] : [] }

    /// Whether the oracle hosts each tab live before its read: only the NSEvent route needs the page's own host window.
    var hostsTabsLive: Bool { self == .nsevent }

    /// Whether the click goes through `perform` at the ref, and so through the point route's checks (spi and nsevent).
    var usesPointRoute: Bool { self != .js }
}

/// One page to measure: its id, a loopback URL, and the preparation steps declared for it in
/// harness/corpus/pages.json for this harness (`PreparationStep`), applied after every load.
struct CorpusPage: Sendable, Equatable {
    let id: String
    let url: URL
    var prepare: [PreparationStep] = []
}

/// The driver's command line.
struct RefArguments: Sendable {
    /// A usage or setup problem: printed, then the process exits with `status` (2).
    struct Failure: Error, CustomStringConvertible {
        let message: String
        var status: Int32 = 2
        var description: String { message }
    }

    static let usage = """
        offstage-refs --pages FILE --route js|spi|nsevent [--prepare FILE] [--sample N] [--seed N] [--out FILE]
                      [--corpus NAME] [--git-sha SHA] [--timestamp UTC] [--threshold 0.95] [--post-click-ms N]

          --pages FILE   one "<id> <url>" per line (harness/corpus/serve.zsh --urls); every URL must be loopback
          --prepare FILE harness/corpus/pages.json: each page's "prepare" steps that list "refs" in "harnesses" are
                         applied after every load, before the read (the gated run); such a page is also measured
                         without them (the as-is run, reported for information, never gated)
          --route        js: script click on the resolved node; spi: the production trusted click at a ref, the
                         point route (a covered element is refused, never clicked through); nsevent: the same click
                         at a ref on the NSEvent route, each tab hosted live in its session's host window (parked
                         off every display, alpha 0, click-through), the interaction SPI treated as missing
          --sample N     refs per page (default 20); --seed N: the sampler's seed (default 1)
          --out FILE     the JSON result (default: stdout only gets the table)

        Exit 0 when every gated page's hit rate is at least the threshold, 1 when one is below it, 2 on usage or
        setup failure (bad arguments, a page that would not load or read, a tab that would not go live on the nsevent
        route, a preparation step whose target is missing or whose overlay remains), 3 when a window of this process
        could be seen on screen (the run stops at once). It also stops (2) when the process that started it is gone.
        """

    var pagesFile = ""
    /// harness/corpus/pages.json, for the pages' preparation steps; nil: no page is prepared.
    var prepareFile: String?
    var route = RefRoute.js
    var sample = 20
    var seed: UInt64 = 1
    var out: String?
    var corpus = "local"
    var gitSHA = "unknown"
    var timestamp = ""
    var threshold = 0.95
    var postClickMilliseconds = 120
    var help = false

    static func parse(_ arguments: [String]) throws(Failure) -> RefArguments {
        var parsed = RefArguments()
        var index = 0
        func value(_ flag: String) throws(Failure) -> String {
            guard index + 1 < arguments.count else { throw Failure(message: "offstage-refs: \(flag) needs a value") }
            index += 1
            return arguments[index]
        }
        while index < arguments.count {
            let flag = arguments[index]
            switch flag {
            case "--pages": parsed.pagesFile = try value(flag)
            case "--prepare": parsed.prepareFile = try value(flag)
            case "--route":
                let text = try value(flag)
                guard let route = RefRoute(rawValue: text) else {
                    throw Failure(message: "offstage-refs: --route must be js, spi or nsevent, not \(text)")
                }
                parsed.route = route
            case "--sample":
                guard let number = Int(try value(flag)), number > 0 else { throw Failure(message: "offstage-refs: --sample needs a positive integer") }
                parsed.sample = number
            case "--seed":
                guard let number = UInt64(try value(flag)) else { throw Failure(message: "offstage-refs: --seed needs a non-negative integer") }
                parsed.seed = number
            case "--out": parsed.out = try value(flag)
            case "--corpus": parsed.corpus = try value(flag)
            case "--git-sha": parsed.gitSHA = try value(flag)
            case "--timestamp": parsed.timestamp = try value(flag)
            case "--threshold":
                guard let number = Double(try value(flag)), number > 0, number <= 1 else {
                    throw Failure(message: "offstage-refs: --threshold needs a number in (0, 1]")
                }
                parsed.threshold = number
            case "--post-click-ms":
                guard let number = Int(try value(flag)), number >= 0 else { throw Failure(message: "offstage-refs: --post-click-ms needs a non-negative integer") }
                parsed.postClickMilliseconds = number
            case "-h", "--help": parsed.help = true
            default: throw Failure(message: "offstage-refs: unknown argument \(flag)\n\(usage)")
            }
            index += 1
        }
        if parsed.help { return parsed }
        guard !parsed.pagesFile.isEmpty else { throw Failure(message: "offstage-refs: --pages is required\n\(usage)") }
        return parsed
    }

    /// The pages in `pagesFile`, with their preparation steps from `prepareFile`. Every URL must be loopback: the oracle
    /// never loads a real site.
    func pages() throws(Failure) -> [CorpusPage] {
        guard let text = try? String(contentsOfFile: pagesFile, encoding: .utf8) else {
            throw Failure(message: "offstage-refs: cannot read \(pagesFile)")
        }
        var pages = try Self.pages(from: text)
        if let prepareFile {
            guard let data = FileManager.default.contents(atPath: prepareFile) else {
                throw Failure(message: "offstage-refs: cannot read \(prepareFile)")
            }
            let steps = try Self.preparation(from: data)
            for index in pages.indices { pages[index].prepare = steps[pages[index].id] ?? [] }
        }
        return pages
    }

    /// The preparation steps for this harness (`harnesses` lists `refs`), by page id, from harness/corpus/pages.json,
    /// parsed by the parser offstage-reader-bar shares (`PreparationSpec`, CorpusPreparation). A step of an unknown kind,
    /// or with no overlay selector, is a setup failure: it is refused before anything loads.
    static func preparation(from data: Data) throws(Failure) -> [String: [PreparationStep]] {
        do {
            return try PreparationSpec.steps(from: data, harness: "refs")
        } catch {
            throw Failure(message: "offstage-refs: \(error.description)")
        }
    }

    static func pages(from text: String) throws(Failure) -> [CorpusPage] {
        var pages: [CorpusPage] = []
        for line in text.split(whereSeparator: \.isNewline) {
            let fields = line.split(separator: " ", omittingEmptySubsequences: true)
            guard !fields.isEmpty, !fields[0].hasPrefix("#") else { continue }
            guard fields.count == 2, let url = URL(string: String(fields[1])) else {
                throw Failure(message: "offstage-refs: a pages line must be \"<id> <url>\": \(line)")
            }
            guard isLoopback(url) else { throw Failure(message: "offstage-refs: \(url.absoluteString) is not a loopback address") }
            pages.append(CorpusPage(id: String(fields[0]), url: url))
        }
        guard !pages.isEmpty else { throw Failure(message: "offstage-refs: no pages given") }
        return pages
    }

    /// http(s) on 127.0.0.1, ::1, localhost or a `*.localhost` name (the corpus's virtual hosts).
    static func isLoopback(_ url: URL) -> Bool {
        guard let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https",
              let host = url.host?.lowercased() else { return false }
        return host == "127.0.0.1" || host == "::1" || host == "[::1]" || host == "localhost" || host.hasSuffix(".localhost")
    }
}
