import AppKit
import WebKit

// Spike 2: is native WKWebView lighter than Playwright's WebKit and Chromium
// headless-shell, and what does a data store per session cost?
// See ../README.md for the method and how results compare with the baseline.

/// Command-line options for one scenario run.
struct BenchOptions {
    var engineLabel = ""
    var scenario = ""
    var rep = 0
    var idleMilliseconds = 120_000
    var outputPath = ""
    /// JSON file holding an array of page URLs that replaces the five live pages (the local corpus).
    var pagesFile: String?
    /// Record the non-loopback network connections of the WebKit processes after the pages load.
    var auditNetwork = false
    /// `$EPOCHREALTIME` taken by the driver just before exec, for launch time.
    var launchEpoch: Double?
    var settings = EngineSettings()

    static func parse(_ arguments: [String]) -> BenchOptions {
        var options = BenchOptions()
        var iterator = arguments.dropFirst().makeIterator()
        while let flag = iterator.next() {
            switch flag {
            case "--engine": options.engineLabel = iterator.next() ?? ""
            case "--scenario": options.scenario = iterator.next() ?? ""
            case "--rep": options.rep = Int(iterator.next() ?? "") ?? 0
            case "--idle-ms": options.idleMilliseconds = Int(iterator.next() ?? "") ?? 120_000
            case "--out": options.outputPath = iterator.next() ?? ""
            case "--launch-epoch": options.launchEpoch = Double(iterator.next() ?? "")
            case "--policy": options.settings.schedulingPolicy = policy(named: iterator.next() ?? "")
            case "--no-occlusion": options.settings.occlusionDetection = false
            case "--no-timer-throttling": options.settings.hiddenPageTimerThrottling = false
            case "--no-visibility-suppression": options.settings.visibilityBasedSuppression = false
            case "--pages-file": options.pagesFile = iterator.next()
            case "--audit-network": options.auditNetwork = true
            case "--background-extraction": options.settings.backgroundExtraction = true
            default: fail("unknown option \(flag)")
            }
        }
        if options.engineLabel.isEmpty || options.scenario.isEmpty || options.outputPath.isEmpty {
            fail("--engine, --scenario and --out are required")
        }
        return options
    }

    private static func policy(named name: String) -> WKPreferences.InactiveSchedulingPolicy {
        switch name {
        case "suspend": return .suspend
        case "throttle": return .throttle
        case "none": return .none
        default: fail("unknown policy \(name)")
        }
    }
}

func fail(_ message: String) -> Never {
    FileHandle.standardError.write(Data("memory-bench: \(message)\n".utf8))
    exit(2)
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    private let options: BenchOptions
    private let windowGuard = WindowGuard()

    init(options: BenchOptions) {
        self.options = options
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        windowGuard.start()
        let launchMs = options.launchEpoch.map { Int((Date().timeIntervalSince1970 - $0) * 1000) }
        Task { @MainActor in
            let runner = ScenarioRunner(browser: NativeBrowser(settings: options.settings),
                                        idleMilliseconds: options.idleMilliseconds,
                                        auditNetwork: options.auditNetwork)
            var line = await runner.run(options.scenario)
            line["engine"] = options.engineLabel
            line["rep"] = options.rep
            line["launchMs"] = launchMs ?? NSNull()
            line["settings"] = options.settings.json
            line["selfResponsible"] = ProcessProbe.isSelfResponsible
            line["webKitVersion"] = Bundle(for: WKWebView.self).infoDictionary?["CFBundleVersion"] ?? NSNull()
            line["pagesFile"] = options.pagesFile.map {
                recordedPath($0, repositoryRoot: benchRepositoryRoot(executablePath: Bundle.main.executablePath))
            } ?? NSNull()
            line["pages"] = benchmarkPages.map(\.absoluteString)
            line["alertBeepsSuppressed"] = AlertBeepSuppression.suppressedCount
            line["windowGuardCleanPolls"] = windowGuard.cleanPolls
            line["load"] = await ProcessProbe.runTool("/usr/sbin/sysctl", ["-n", "vm.loadavg"])
                .trimmingCharacters(in: .whitespacesAndNewlines)
            appendLine(line, to: options.outputPath)
            exit(0)
        }
    }
}

func appendLine(_ object: [String: Any], to path: String) {
    guard var data = try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]) else {
        fail("cannot encode results")
    }
    data.append(0x0A)
    if let handle = FileHandle(forWritingAtPath: path) {
        handle.seekToEndOfFile()
        handle.write(data)
        handle.closeFile()
    } else {
        FileManager.default.createFile(atPath: path, contents: data)
    }
}

// Silence first: unhandled key events in hidden views would otherwise beep.
AlertBeepSuppression.install()
let options = BenchOptions.parse(CommandLine.arguments)
if let pagesFile = options.pagesFile { loadBenchmarkPages(from: pagesFile) }
MainActor.assumeIsolated {
    let application = NSApplication.shared
    application.setActivationPolicy(.accessory)
    let appDelegate = AppDelegate(options: options)
    application.delegate = appDelegate
    application.run()
}
