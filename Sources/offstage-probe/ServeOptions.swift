import Foundation

/// The three hosting configurations spike 3 compares (bead ofs-1t4.3).
enum HostingConfig: String, CaseIterable {
    /// (a) No window; WebKit's default `.suspend` policy.
    case windowless
    /// (b) A borderless window parked beyond every display, occlusion detection left on, `.suspend`.
    case offscreen
    /// (c) The engine's live hosting (occlusion detection off), plus hidden-page timer
    /// throttling and process suppression off.
    case live

    /// Accepts `a`, `b`, `c` or the names.
    init(argument: String) throws(ProbeError) {
        switch argument {
        case "a", "windowless": self = .windowless
        case "b", "offscreen": self = .offscreen
        case "c", "live": self = .live
        default: throw .invalid("--config must be a, b or c (windowless, offscreen, live), not \(argument)")
        }
    }

    var letter: String {
        switch self {
        case .windowless: "a"
        case .offscreen: "b"
        case .live: "c"
        }
    }
}

/// `offstage-probe serve` options.
struct ServeOptions {
    var probeName = "probe"
    var outputDirectory: URL?
    var config = HostingConfig.windowless
    var store = StoreSlot.ephemeral
    /// Open a session called `main` at start.
    var opensMainSession = true
    /// Allow `reveal --to visible`, which puts a window on the user's display.
    var allowsReveal = false
    /// Allow `click --route nsevent`. No active-app override is installed for it (ofs-5uz.27).
    var enablesNSEventRoute = false
    /// Show URLs with their query strings in replies.
    var showsFullURLs = false

    var socketPath: String { ProbePaths.socketPath(probe: probeName) }

    var resolvedOutputDirectory: URL {
        outputDirectory ?? ProbePaths.probeDirectory.appendingPathComponent("\(probeName)-out", isDirectory: true)
    }

    static func parse(_ arguments: [String]) throws(ProbeError) -> ServeOptions {
        var options = ServeOptions()
        var remaining = arguments[...]
        while let flag = remaining.popFirst() {
            switch flag {
            case "--probe": options.probeName = try value(for: flag, from: &remaining)
            case "--out-dir": options.outputDirectory = ProbePaths.resolve(try value(for: flag, from: &remaining))
            case "--config": options.config = try HostingConfig(argument: try value(for: flag, from: &remaining))
            case "--store": options.store = try StoreCatalog.slot(named: try value(for: flag, from: &remaining))
            case "--no-session": options.opensMainSession = false
            case "--allow-reveal": options.allowsReveal = true
            case "--nsevent": options.enablesNSEventRoute = true
            case "--full-urls": options.showsFullURLs = true
            default: throw .usage("unknown serve option \(flag)")
            }
        }
        guard options.probeName.range(of: #"^[A-Za-z0-9._-]+$"#, options: .regularExpression) != nil else {
            throw .invalid("--probe may hold letters, digits, . _ and - only")
        }
        return options
    }

    private static func value(for flag: String, from remaining: inout ArraySlice<String>) throws(ProbeError) -> String {
        guard let value = remaining.popFirst() else { throw .missingArgument(String(flag.dropFirst(2))) }
        return value
    }
}
