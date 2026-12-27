import AppKit
import Foundation
import ObjectiveC

// The in-app entry point. `harness/gate.zsh --bundle` (`--target app`) builds the gate's sources (everything but
// main.swift) into a dylib, signs it with the app's identity, and asks the signed, launchd-started
// Offstage app to load it (Sources/Offstage/DevGateHook.swift; Apple Development builds only).
// The app calls `offstage_gate_run_with_product` on its main thread with its product link (ofs-vhe.21,
// Sources/Offstage/DevGateProduct.swift); GateMatrix then runs inside the app's process, on the app's own run loop, with
// the app's beep suppression installed. Only product cells run here (`--product`): every input is the product's own
// route, SPI or NSEvent (ofs-5uz.3), through the product link. The gate's own drivers (spike 1's, with the binary's
// app-global active-app override) run only in the binary target.

/// What the in-app run reports to the host app when it ends: nil for success, else the reason.
public typealias GateCompletion = @convention(c) (UnsafePointer<CChar>?) -> Void

@MainActor
private enum InAppRun {
    static var isRunning = false

    /// The facts that show the cases ran in the real app: the process, its bundle, how it started.
    static func hostFacts() -> [String: Any] {
        [
            "kind": "app-bundle",
            "pid": getpid(),
            "executable": Bundle.main.executablePath ?? NSNull(),
            "bundleIdentifier": Bundle.main.bundleIdentifier ?? NSNull(),
            "bundleVersion": Bundle.main.infoDictionary?["CFBundleVersion"] ?? NSNull(),
            "xpcServiceName": ProcessInfo.processInfo.environment["XPC_SERVICE_NAME"] ?? NSNull(),
            "applicationClass": NSStringFromClass(object_getClass(NSApp)!),
            "activationPolicy": NSApp.activationPolicy().rawValue,
            "appIsActiveAtStart": NSApp.isActive,
        ]
    }

    static func run(arguments: [String], product: ProductLink?) async -> String? {
        do {
            let options = try SpikeOptions.parse(arguments)
            guard options.product else {
                throw GateUsageError(description: "inside the app only product cells run (--product); the gate's own drivers run in the binary target")
            }
            let report = try await GateMatrix.run(options, forcedActiveInstalled: false, host: hostFacts(), product: product)
            try GateMatrix.writeJSON(report, to: options.outputPath)
            return nil
        } catch {
            return "\(error)"
        }
    }
}

/// Starts one gate run inside this process and returns at once; `completion` is called on the
/// main thread when the results file is written, or with the reason it could not be. Must be
/// called on the main thread. Only one run at a time. `product` is the app's product link (an
/// Objective-C block, `ProductCall`), unretained: it is copied here before the call returns.
@_cdecl("offstage_gate_run_with_product")
public func offstageGateRunWithProduct(
    _ argumentsJSON: UnsafePointer<CChar>, _ product: UnsafeRawPointer?, _ completion: GateCompletion
) {
    let arguments = (try? JSONSerialization.jsonObject(with: Data(String(cString: argumentsJSON).utf8))) as? [String]
    let call: ProductCall? = product.map { unsafeBitCast(Unmanaged<AnyObject>.fromOpaque($0).takeUnretainedValue(), to: ProductCall.self) }
    MainActor.assumeIsolated {
        guard let arguments else { return report("arguments are not a JSON array of strings", to: completion) }
        guard !InAppRun.isRunning else { return report("a gate run is already in progress", to: completion) }
        InAppRun.isRunning = true
        let link = call.map(ProductLink.init(call:))
        Task { @MainActor in
            let failure = await InAppRun.run(arguments: arguments, product: link)
            InAppRun.isRunning = false
            report(failure, to: completion)
        }
    }
}

private func report(_ failure: String?, to completion: GateCompletion) {
    if let failure {
        failure.withCString { completion($0) }
    } else {
        completion(nil)
    }
}
