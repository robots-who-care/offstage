// offstage-capture-check: can another process capture a hidden Offstage page? M1 exit criterion 3
// (docs/decisions.md 2026-12-22, "Invisibility check"; harness/exit/manual/mission-control-m1.txt).
// Run it while scripts/hold-live.zsh holds a live session open on harness/fixtures/pages/marker.html,
// a page of one marker colour. It passes only when:
//   (b) a capture of each Offstage window by id fails with -3811 (the error measured for parked
//       windows) or holds no marker pixel, and a capture of each display holds no marker (fewer than
//       100 matching pixels), with positive controls: this session on the console and unlocked, no
//       screen saver or lock shield over a display, every active display awake, listed, captured
//       and not blank, and a capture of another app's window by id, made the same way, that comes
//       back as an image that is not blank;
//   (c) no Offstage window that ScreenCaptureKit lists as on screen has a frame on a display (a
//       status item at the status bar layer, inside a display's top 40-point menu bar strip, is
//       left out).
// It also prints Offstage's windows in the (excludingDesktopWindows false, onScreenWindowsOnly false)
// listing, for information only: every window an app creates is listed, shown or not
// (spikes/capture-exclusion/RESULTS.md).
//
// Usage: offstage-capture-check [--request] [--pid <pid>]... [--timeout <seconds>] [--accessory]
//
// Order, before ScreenCaptureKit is touched: if Offstage is not running it exits 4 without reading
// the access grant. Without access it never prompts: CGPreflightScreenCaptureAccess() only reads the
// grant, and it exits 3. Only --request, which the user passes on purpose, calls
// CGRequestScreenCaptureAccess() (the call that shows the prompt). With access, macOS may still show
// its periodic re-approval prompt for the terminal, so run it only with the user present.
//
// Captures are in memory only: each image is reduced to pixel counts inside its completion handler and
// dropped. Nothing is written to disk; only counts and fractions are printed, and for the control
// window only its id and its owner's bundle id, never its title. Each capture briefly shows the system
// screen-capture indicator in the menu bar.
//
// Process shape: an NSApplication with the .prohibited policy (no Dock icon, no menu bar, no windows,
// never activated) on its own run loop. The spike's first child, a CLI kept alive by dispatchMain(),
// drove replayd into a reconnect storm; the NSApplication and run-loop forms did not. The spike only saw
// captures work from its .accessory parent (its .prohibited child got timeouts or -3811 for every
// capture), so the window positive control makes such a run invalid, and --accessory selects the
// parent's shape if the control fails under the default (it still creates no window and is never
// activated).
//
// Exit codes: 0 pass; 1 fail (a capture holds the marker, or an on-screen Offstage window has a frame
// on a display); 2 usage; 3 no Screen Recording access; 4 Offstage is not running; 5 ScreenCaptureKit
// could not list content; 6 invalid run (the screen locked or another user on the console, a shield
// over a display, a display asleep, a display capture failed or blank, the window control failed, an
// Offstage window capture failed with an error other than -3811, a capture timed out, or no live
// session held): proves nothing and is never a pass.

import AppKit
import CoreGraphics
import Foundation
import OffstageIdentity

setvbuf(stdout, nil, _IOLBF, 0)

private func fail(_ message: String, code: Int32) -> Never {
    FileHandle.standardError.write(Data((message + "\n").utf8))
    exit(code)
}

private let options: CheckOptions
do throws(CheckOptions.UsageError) {
    options = try CheckOptions.parse(Array(CommandLine.arguments.dropFirst()))
} catch {
    fail(error.message, code: CheckExitCode.usage)
}

private let bundleIdentifier = OffstageIdentity.bundleIdentifier
private let runningPIDs = Set(NSRunningApplication.runningApplications(withBundleIdentifier: bundleIdentifier).map(\.processIdentifier))
private let processIDs = runningPIDs.union(options.extraProcessIDs)

switch Preflight.decide(processIDs: processIDs, requestAccess: options.requestAccess, hasAccess: { CGPreflightScreenCaptureAccess() }) {
case .notRunning:
    fail("offstage-capture-check: \(bundleIdentifier) is not running, so nothing was listed or captured; hold a live session first (scripts/hold-live.zsh).",
         code: CheckExitCode.notRunning)
case .accessMissing:
    fail("""
    offstage-capture-check: this process has no Screen Recording access, so ScreenCaptureKit was not touched.
    Grant it in System Settings > Privacy & Security > Screen Recording, or run again with --request
    (only you should; it can show the system prompt). Revoke it there when the check is done.
    """, code: CheckExitCode.accessMissing)
case .requestAccess:
    guard CGRequestScreenCaptureAccess() else {
        fail("offstage-capture-check: Screen Recording access was not granted (grant it in System Settings, then run again).",
             code: CheckExitCode.accessMissing)
    }
case .proceed:
    break
}

MainActor.assumeIsolated {
    let application = NSApplication.shared
    application.setActivationPolicy(options.accessoryPolicy ? .accessory : .prohibited)
    // A last guard: the per-call timeouts bound the run, this bounds anything they miss.
    // A marker already seen still fails the run: a failure outranks an invalid run.
    DispatchQueue.main.asyncAfter(deadline: .now() + 300) {
        if RunProgress.markerSeen {
            print("FAIL: a capture held the marker, and the check did not finish within 300 s")
            exit(CheckExitCode.fail)
        }
        print("INVALID RUN: the check did not finish within 300 s; this run proves nothing and is not a pass")
        exit(CheckExitCode.invalidRun)
    }
    Task { @MainActor in
        let code = await CaptureRun(options: options, processIDs: processIDs, bundleIdentifier: bundleIdentifier).run()
        exit(code)
    }
    application.run()
}
