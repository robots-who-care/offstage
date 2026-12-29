// offstage-refs: the ref-click oracle behind harness/refs.zsh (ofs-vhe.5). For each page it opens a hidden tab of the
// real WebKitEngine, reads it through the production reader bridge, samples its refs with a seeded generator, clicks
// each by the chosen route and judges, with a recorder in Offstage's private content world, whether the click
// landed on the ref's element. On the nsevent route each tab is moved live after every load (the engine's hosting
// switch, into the session's host window parked off every display), since NSEvents go to the page's own host window.
// RefOracle.swift and OracleScript.swift describe the method.
//
//   offstage-refs --pages FILE --route js|spi|nsevent [--sample N] [--seed N] [--out FILE] ...
//
// Dev only, never bundled (scripts/bundle.zsh copies only Offstage and offstage-mcp). Silent and invisible: beep
// suppression before any view, activation policy prohibited, windowless tabs (on nsevent, the parked transparent host
// window), and exit 3 the moment a window of this process could be seen on screen (RunGuard). Loopback only: every page
// URL must be loopback, and a content rule list fences every load.
// Exit 0 when every page's hit rate is at least the threshold, 1 when one is below it, 2 on usage or setup failure.

import AppKit
import Foundation
import SPIGuard
@_spi(Check) import WebKitEngine

/// One run over the pages: measure, report, exit status.
@MainActor
struct RefRun {
    let arguments: RefArguments

    func run() async -> Int32 {
        let pages: [CorpusPage]
        do {
            pages = try arguments.pages()
        } catch {
            FileHandle.standardError.write(Data("\(error)\n".utf8))
            return 2
        }
        let oracle: RefOracle
        do {
            oracle = try await RefOracle.make(route: arguments.route)
        } catch {
            FileHandle.standardError.write(Data("offstage-refs: could not start the engine: \(error)\n".utf8))
            return 2
        }
        var options = RefOracle.Options()
        options.route = arguments.route
        options.sample = arguments.sample
        options.seed = arguments.seed
        options.threshold = arguments.threshold
        options.postClickWait = .milliseconds(arguments.postClickMilliseconds)
        let baseline = SafetyReport.baseline()
        var rows: [PageRow] = []
        // The gated run: every page, a page with preparation steps prepared after every load (`CorpusPage.prepare`).
        for page in pages {
            rows.append(await oracle.measure(page, options: options))
        }
        await oracle.stop()
        var oracles = [oracle]
        // The as-is runs, for information: each page with preparation steps again, without them, in a session of its own.
        let prepared = pages.filter { !$0.prepare.isEmpty }
        if !prepared.isEmpty {
            var asIsOptions = options
            asIsOptions.applyPreparation = false
            do {
                let asIs = try await RefOracle.make(engine: oracle.engine, route: arguments.route)
                oracles.append(asIs)
                for page in prepared {
                    rows.append(await asIs.measure(page, options: asIsOptions))
                }
                await asIs.stop()
            } catch {
                for page in prepared {
                    var row = PageRow(id: page.id, url: page.url.absoluteString)
                    row.run = "as-is"
                    row.gated = false
                    row.fail("could not start the as-is session: \(error)")
                    rows.append(row)
                }
            }
        }
        let safety = SafetyReport.since(baseline, oracles: oracles)
        let report = RefReport(arguments: arguments, macosBuild: Self.macOSBuild(), safety: safety, pages: rows)
        if let out = arguments.out {
            do {
                let url = URL(fileURLWithPath: out)
                try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
                try report.json().write(to: url)
            } catch {
                FileHandle.standardError.write(Data("offstage-refs: could not write \(out): \(error)\n".utf8))
                return 2
            }
        }
        print(report.table())
        return report.exitStatus
    }

    static func macOSBuild() -> String {
        var size = 0
        sysctlbyname("kern.osversion", nil, &size, nil, 0)
        var buffer = [CChar](repeating: 0, count: max(size, 1))
        sysctlbyname("kern.osversion", &buffer, &size, nil, 0)
        return String(decoding: buffer.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self)
    }
}

MainActor.assumeIsolated {
    // Before any view exists: hidden views must never beep.
    _ = AppKitPatches.suppressAlertBeeps()
    let arguments: RefArguments
    do {
        arguments = try RefArguments.parse(Array(CommandLine.arguments.dropFirst()))
    } catch let failure as RefArguments.Failure {
        FileHandle.standardError.write(Data("\(failure.message)\n".utf8))
        exit(failure.status)
    } catch {
        FileHandle.standardError.write(Data("offstage-refs: \(error)\n".utf8))
        exit(2)
    }
    if arguments.help {
        print(RefArguments.usage)
        exit(0)
    }
    let application = NSApplication.shared
    application.setActivationPolicy(.prohibited)
    RunGuard.start()
    Task { @MainActor in
        let status = await RefRun(arguments: arguments).run()
        RunGuard.check(during: "end")
        exit(status)
    }
    application.run()
}
