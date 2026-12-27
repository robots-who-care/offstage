// offstage-webview-check: drives a WebKitEngine session through hidden and live hosting
// against the fixture server and prints one JSON report (scripts/test-webview-factory.zsh).
//
//   offstage-webview-check [--base http://127.0.0.1:18461]
//   offstage-webview-check --delete-store-first [--unguarded]
//
// `--delete-store-first` deletes a data store as this process's first WebKit call and exits 0 when
// that returned (ofs-bgn). `--unguarded` skips the product helper and calls WebKit directly, to
// show the crash the helper prevents; it is for a person to run, never for a test.
//
// Exit 0 when every assertion held, 1 when one failed or the run errored, 3 when a window of
// this process reached a display (the run aborts at once).

import AppKit
import Foundation
import SPIGuard
import WebKitEngine

MainActor.assumeIsolated {
    let arguments = CommandLine.arguments
    if arguments.contains("--delete-store-first") {
        StoreRemovalCheck.run(unguarded: arguments.contains("--unguarded"))
    }
    AppKitPatches.suppressAlertBeeps()
    let base = arguments.firstIndex(of: "--base").map { arguments[$0 + 1] } ?? "http://127.0.0.1:18461"
    let application = NSApplication.shared
    application.setActivationPolicy(.prohibited)
    Task { @MainActor in
        let check = FactoryCheck(engine: WebKitEngine(), baseURL: URL(string: base)!)
        do {
            let report = try await check.run()
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            print(String(decoding: try encoder.encode(report), as: UTF8.self))
            exit(report.passed ? 0 : 1)
        } catch {
            FileHandle.standardError.write(Data("FAILED: \(error)\n".utf8))
            exit(1)
        }
    }
    application.run()
}
