// offstage-reader-spike: spikes 6 and 8, the reader bake-off (bead ofs-1t4.1). Compares the
// vendored Playwright injected script, run in a private content world, with WebKit's text
// extraction (filters off) on hidden windowless and suspended tabs from WebKitEngine, whose
// web views come from WebViewFactory. Results and method: spikes/06-reader/README.md.
//
//   offstage-reader-spike bakeoff  --page ID --url URL --bundle PATH --out FILE [--samples N] [--raw-dir DIR]
//   offstage-reader-spike lifetime --fixture-base URL --bundle PATH --out FILE
//   offstage-reader-spike stable   --fixture-base URL --bundle PATH --out FILE
//   offstage-reader-spike explore  --url URL --bundle PATH --raw-dir DIR
//
// Dev only, never bundled. Silent and invisible: beep suppression before any view, activation
// policy prohibited, no window ever; exit 3 the moment a window of this process is on a display.
// Exit 0 when the mode ran (its findings are in the file), 1 on a failure, 2 on bad arguments.

import AppKit
import Foundation
import SPIGuard

@MainActor
func runMode(_ arguments: SpikeArguments) async throws -> [String: Any] {
    let bundle = try String(contentsOfFile: try arguments.string("bundle"), encoding: .utf8)
    switch arguments.mode {
    case "explore":
        return try await Explore(source: bundle, rawDirectory: try arguments.string("raw-dir")).run(try arguments.url("url"))
    case "bakeoff":
        let bakeoff = Bakeoff(source: bundle, samples: try arguments.int("samples", default: 30),
                              rawDirectory: arguments.optional("raw-dir"))
        return try await bakeoff.run(page: try arguments.string("page"), url: try arguments.url("url"))
    case "lifetime":
        return try await LifetimeCheck(source: bundle, fixtureBase: try arguments.url("fixture-base")).run()
    case "stable":
        return try await StableCheck(source: bundle, fixtureBase: try arguments.url("fixture-base")).run()
    default:
        throw SpikeError.invalid(SpikeArguments.usage)
    }
}

@MainActor
func write(_ object: [String: Any], to path: String) throws {
    // Compact: the sample records make a pretty-printed file about four times larger.
    let data = try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])
    try data.write(to: URL(fileURLWithPath: path))
}

MainActor.assumeIsolated {
    // Before any view exists: hidden views must never beep.
    _ = AppKitPatches.suppressAlertBeeps()
    let application = NSApplication.shared
    application.setActivationPolicy(.prohibited)
    let arguments: SpikeArguments
    do {
        arguments = try SpikeArguments(Array(CommandLine.arguments.dropFirst()))
    } catch {
        FileHandle.standardError.write(Data("\(error)\n".utf8))
        exit(2)
    }
    WindowGuard.start()
    Task { @MainActor in
        let started = ContinuousClock.now
        var report: [String: Any] = ["mode": arguments.mode, "startedAt": Measure.timestamp(),
                                     "loadAverageStart": Measure.loadAverage(),
                                     "macOS": ProcessInfo.processInfo.operatingSystemVersionString]
        var status: Int32 = 0
        do {
            report["result"] = try await runMode(arguments)
        } catch {
            report["failure"] = String(describing: error)
            status = 1
        }
        WindowGuard.check(during: "end")
        report["loadAverageEnd"] = Measure.loadAverage()
        report["totalMs"] = started.duration(to: .now).milliseconds
        report["beepsSuppressed"] = AppKitPatches.suppressedBeepCount
        if let path = arguments.optional("out") {
            do { try write(report, to: path) } catch { status = 1 }
        } else if let data = try? JSONSerialization.data(withJSONObject: report, options: [.prettyPrinted, .sortedKeys]) {
            print(String(decoding: data, as: UTF8.self))
        }
        exit(status)
    }
    application.run()
}
