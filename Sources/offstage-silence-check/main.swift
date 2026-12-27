// offstage-silence-check: drives hidden WebKitEngine sessions in this process and reports whether they stayed silent.
// scripts/test-silence.zsh runs it, with and without the beep suppression, under a sound interposer that counts the calls
// AppKit makes to play a beep and plays nothing.
//
//   offstage-silence-check [--no-suppression] [--skip-beeps] [--skip-audio]
//
// Prints one JSON object. Exit 0 when the checks that ran passed, 1 when one failed or could not run, 3 when a window of
// this process could be seen (the run aborts at once), 4 when the run cannot prove that the sound interposer is loaded in
// this process: it then creates and presses nothing (SoundInterposerProof). Every run needs the proof, the audio-only
// runs (--skip-beeps) included, so no run of the checker can reach the alert sound unguarded.
//
// --no-suppression is the control: the beep suppression is withheld for the whole process, including the copy
// WebViewFactory installs with the first web view (ofs-285.13), so the keys reach the alert, which the interposer counts.

import AppKit
import Foundation
import OffstageEngine
@_spi(SilenceControl) import SPIGuard
import WebKitEngine

/// The whole result, as printed.
struct SilenceReport: Codable {
    var beeps: BeepReport?
    var audio: AudioReport?
    var failure: String?
    /// The proof, taken before anything was created, that the sound interposer is loaded in this process.
    var interposer: SoundInterposerProof?
    /// Why the run pressed nothing: the sound interposer was not proven loaded in this process.
    var interposerRefusal: String?
}

func printReport(_ report: SilenceReport) {
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
    print(String(decoding: (try? encoder.encode(report)) ?? Data(), as: UTF8.self))
}

@MainActor
func runChecks(arguments: Set<String>, proof: SoundInterposerProof) async -> SilenceReport {
    var report = SilenceReport(interposer: proof)
    let engine = WebKitEngine()
    do {
        if !arguments.contains("--skip-beeps") {
            report.beeps = try await BeepCheck(engine: engine, proof: proof)
                .run(suppressionRequested: !arguments.contains("--no-suppression"))
        }
        if !arguments.contains("--skip-audio") {
            report.audio = try await AudioCheck(engine: engine).run()
        }
    } catch {
        report.failure = String(describing: error)
    }
    return report
}

let arguments = Set(CommandLine.arguments.dropFirst())

// The safety rule, before anything else in the process: every run needs proof that the sound interposer is loaded here,
// the audio-only runs included (they press no key, but they make web views, and anything that reaches the alert must be
// counted, not played). Without it nothing is created and nothing is pressed.
let proof: SoundInterposerProof
do {
    proof = try SoundInterposerProof.take()
} catch {
    FileHandle.standardError.write(Data("ABORT: the sound interposer is not proven loaded in pid \(getpid()): \(error); nothing was pressed\n".utf8))
    printReport(SilenceReport(interposerRefusal: error.description))
    exit(4)
}

MainActor.assumeIsolated {
    if arguments.contains("--no-suppression") {
        guard AppKitPatches.withholdAlertBeepSuppression() else {
            FileHandle.standardError.write(Data("ABORT: the beep suppression is already installed, so there is no control; nothing was pressed\n".utf8))
            printReport(SilenceReport(failure: "the beep suppression was installed before the control could withhold it"))
            exit(1)
        }
    } else {
        AppKitPatches.suppressAlertBeeps()
    }
    let application = NSApplication.shared
    application.setActivationPolicy(.prohibited)
    WindowGuard.startSentinel()
    let runProof = proof
    Task { @MainActor in
        let report = await runChecks(arguments: arguments, proof: runProof)
        printReport(report)
        let passed = report.failure == nil && (report.audio?.passed ?? true)
        exit(passed ? 0 : 1)
    }
    application.run()
}
