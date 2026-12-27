import AppKit
import WebKit

// The standalone input gate: can an invisible web view still take trusted input without stealing
// focus? Grown from spikes/01-hidden-input. See ../README.md; harness/gate.zsh drives it. The
// same cases run inside the signed app through BundleEntry.swift (`harness/gate.zsh --bundle`).

func fail(_ message: String) -> Never {
    FileHandle.standardError.write(Data("gate: \(message)\n".utf8))
    exit(2)
}

/// An NSApplication subclass, so `_isActiveApp` can be overridden on request.
final class SpikeApplication: NSApplication {}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    private let options: SpikeOptions
    private let forcedActiveInstalled: Bool

    init(options: SpikeOptions, forcedActiveInstalled: Bool) {
        self.options = options
        self.forcedActiveInstalled = forcedActiveInstalled
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        Task { @MainActor in
            do {
                let host: [String: Any] = ["kind": "standalone-binary", "pid": getpid()]
                let report = try await GateMatrix.run(options, forcedActiveInstalled: forcedActiveInstalled, host: host)
                try GateMatrix.writeJSON(report, to: options.outputPath)
            } catch {
                fail("\(error)")
            }
            exit(0)
        }
    }
}

let options: SpikeOptions
do {
    options = try SpikeOptions.parse(Array(CommandLine.arguments.dropFirst()))
} catch {
    fail("\(error)")
}
let forcedActiveInstalled = options.forcesActiveApp ? installForcedActiveApp(on: SpikeApplication.self) : false
AlertBeepSuppression.install()
MainActor.assumeIsolated {
    let application = SpikeApplication.shared
    application.setActivationPolicy(.accessory)
    let appDelegate = AppDelegate(options: options, forcedActiveInstalled: forcedActiveInstalled)
    application.delegate = appDelegate
    application.run()
}
