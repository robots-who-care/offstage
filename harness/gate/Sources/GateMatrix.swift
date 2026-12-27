import AppKit
import ObjectiveC
import WebKit

/// Runs the gate's matrix: one fresh web view per cell, in whatever process calls it. The
/// standalone binary (main.swift) and the signed app (BundleEntry.swift) share this code, so
/// "the same cases" is true by construction.
@MainActor
enum GateMatrix {
    /// Runs every mode x route cell in `options` and returns the results document. Stops after
    /// the first cell that put a window on a display (the run is aborted, see WindowSampler).
    static func run(
        _ options: SpikeOptions,
        forcedActiveInstalled: Bool,
        host: [String: Any],
        product: ProductLink? = nil
    ) async throws -> [String: Any] {
        guard let html = try? String(contentsOfFile: options.fixturePath, encoding: .utf8) else {
            throw GateUsageError(description: "cannot read fixture \(options.fixturePath)")
        }
        SPIGate.setRunDisabled(options.spiDisable)
        if options.product {
            guard let product else {
                throw GateUsageError(description: "product cells (--product) run only inside the app: harness/gate.zsh --target app")
            }
            return try await runProduct(options, html: html, host: host, link: product)
        }
        let schedulingPolicy = try options.resolvedSchedulingPolicy()
        let runner = TrialRunner(fixtureHTML: html, uploadFile: makeUploadFile(), focusWatch: FocusWatch(), displayWatch: DisplayWatch())
        var trials: [[String: Any]] = []
        var aborted = false
        for mode in options.modes where !aborted {
            for route in options.routes where !aborted {
                let config = TrialConfig(
                    mode: mode, route: route, policyName: options.policyName,
                    schedulingPolicy: schedulingPolicy, forcesActiveApp: options.forcesActiveApp,
                    backgroundExtraction: options.backgroundExtraction,
                    extended: options.extended, dwellCapSeconds: options.dwellCapSeconds
                )
                FileHandle.standardError.write(Data("trial \(mode.rawValue) / \(route.rawValue)\n".utf8))
                let trial = await runner.run(config)
                trials.append(trial)
                aborted = trial["windowViolation"] != nil
            }
        }
        return [
            "tool": "offstage-input-gate",
            "driver": "gate",
            "host": host,
            "aborted": aborted,
            "spiDisabled": SPIGate.disabledEntries,
            "spiBlocked": SPIGate.blockedNames.sorted(),
            "date": ISO8601DateFormatter().string(from: Date()),
            "macOS": ProcessInfo.processInfo.operatingSystemVersionString,
            "webKitVersion": Bundle(for: WKWebView.self).infoDictionary?["CFBundleVersion"] ?? NSNull(),
            "forcedActiveInstalled": forcedActiveInstalled,
            "displays": currentDisplays(),
            "trials": trials,
        ]
    }

    /// The product cells (ofs-vhe.21): one per product hosting mode, every step through the app's own engine. The
    /// fixture is served on loopback for the length of the run, since the product loads pages only by URL.
    private static func runProduct(
        _ options: SpikeOptions, html: String, host: [String: Any], link: ProductLink
    ) async throws -> [String: Any] {
        let server = try await LoopbackFixtureServer.start(html: html)
        defer { server.stop() }
        let runner = ProductTrialRunner(link: link, fixtureURL: server.url, focusWatch: FocusWatch(), displayWatch: DisplayWatch())
        var trials: [[String: Any]] = []
        var aborted = false
        for mode in options.productModeNames where !aborted {
            for route in options.productRoutes where !aborted {
                FileHandle.standardError.write(Data("trial \(mode) / \(route)\n".utf8))
                let trial = await runner.run(ProductCellConfig(mode: mode, route: route, dwellCapSeconds: options.dwellCapSeconds))
                trials.append(trial)
                aborted = trial["windowViolation"] != nil
            }
        }
        // Asked after the cells, so the factory's process-wide state (the menu route) is in place.
        let facts = await link.send(["op": "facts"])
        return [
            "tool": "offstage-input-gate",
            "driver": "production",
            "host": host,
            "product": facts,
            "productExchanges": link.exchanges,
            "fixtureRequests": server.served,
            "aborted": aborted,
            "spiDisabled": SPIGate.disabledEntries,
            "spiBlocked": SPIGate.blockedNames.sorted(),
            "date": ISO8601DateFormatter().string(from: Date()),
            "macOS": ProcessInfo.processInfo.operatingSystemVersionString,
            "webKitVersion": Bundle(for: WKWebView.self).infoDictionary?["CFBundleVersion"] ?? NSNull(),
            "forcedActiveInstalled": false,
            "displays": currentDisplays(),
            "trials": trials,
        ]
    }

    static func writeJSON(_ object: [String: Any], to path: String) throws {
        let data = try JSONSerialization.data(withJSONObject: object, options: [.prettyPrinted, .sortedKeys])
        try data.write(to: URL(fileURLWithPath: path))
    }

    private static func makeUploadFile() -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("offstage-upload-fixture.txt")
        try? Data("offstage spike upload fixture\n".utf8).write(to: url)
        return url
    }
}

/// Makes AppKit report the app as active even when it is not, the trick
/// WebKit's MiniBrowser uses so WebDriver input works behind other apps.
/// AppKit SPI; returns false if the selector no longer exists. The standalone binary only, on its own
/// NSApplication subclass before the application object exists (main.swift): app-global, as spike 1 ran it.
/// Inside the app the gate runs only product cells, whose NSEvent route needs no override (ofs-5uz.3).
func installForcedActiveApp(on applicationClass: AnyClass) -> Bool {
    guard SPIGate.instancesRespond(NSApplication.self, "_isActiveApp") else { return false }
    let selector = NSSelectorFromString("_isActiveApp")
    let alwaysActive: @convention(block) (AnyObject) -> Bool = { _ in true }
    return class_addMethod(applicationClass, selector, imp_implementationWithBlock(alwaysActive), "B@:")
}
