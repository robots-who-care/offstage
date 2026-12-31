import AppKit
import CoreGraphics
import Foundation
import ScreenCaptureKit

/// Carries ScreenCaptureKit's content from its completion queue to the main actor, where alone it is read.
private final class ContentBox: @unchecked Sendable {
    let content: SCShareableContent
    init(_ content: SCShareableContent) { self.content = content }
}

private struct CheckError: Error, CustomStringConvertible {
    let description: String
}

/// What the run has seen so far, for the overall guard in main.swift: a marker already seen must still
/// exit 1 when the guard fires, because a failure outranks an invalid run.
@MainActor
enum RunProgress {
    static var markerSeen = false
}

/// The ScreenCaptureKit half of the check: lists, captures in memory, counts pixels, and hands the
/// counts to `judge`. Called only after the preflight passed (Offstage running, access granted).
/// Images live only inside the capture's completion handler: each is drawn into a buffer, counted
/// and dropped. Nothing is written to disk and only counts and fractions are printed.
@MainActor
struct CaptureRun {
    let options: CheckOptions
    let processIDs: Set<Int32>
    let bundleIdentifier: String
    let rule = MarkerRule()

    func run() async -> Int32 {
        print("offstage-capture-check: marker \(rule.color.css) (harness/fixtures/pages/marker.html), "
              + "tolerance \(rule.tolerance) levels per channel at alpha \(rule.minimumAlpha) or more; a window capture holds "
              + "the marker from \(rule.minimumWindowPixels) matching pixel(s), a display capture from \(rule.minimumDisplayPixels); "
              + "timeout \(String(format: "%g", options.timeoutSeconds)) s per ScreenCaptureKit call")
        print("Offstage pids: \(processIDs.sorted().map(String.init).joined(separator: ","))")

        // The session and the displays first: a locked screen, another user on the console or no
        // awake display makes display captures blind and window captures fail, which would look
        // like protection.
        let session = Self.currentSession()
        print("session: onConsole=\(session.onConsole.map(String.init) ?? "unknown") screenLocked=\(session.screenIsLocked)")
        let displays = Self.currentDisplays()
        for display in displays {
            print("display \(display.id): \(describe(display.frame)) \(display.isActive ? "active" : "inactive") \(display.isAsleep ? "asleep" : "awake")")
        }
        let early = sessionProblems(session) + displayProblems(displays)
        if !early.isEmpty {
            print("nothing was listed or captured")
            return finish(Verdict(failures: [], invalidReasons: early))
        }

        let listed = await awaitCompletion(timeout: options.timeoutSeconds) { (done: @escaping @Sendable (Result<ContentBox, any Error>) -> Void) in
            SCShareableContent.getExcludingDesktopWindows(false, onScreenWindowsOnly: false) { content, error in
                if let content { done(.success(ContentBox(content))) } else { done(.failure(error ?? CheckError(description: "no content and no error"))) }
            }
        }
        let content: SCShareableContent
        switch listed {
        case .value(let box): content = box.content
        case .failure(let error):
            print("offstage-capture-check: ScreenCaptureKit could not list shareable content: \(Self.text(for: error))")
            return CheckExitCode.screenCaptureKitFailed
        case .timedOut:
            print("offstage-capture-check: ScreenCaptureKit did not list shareable content within \(String(format: "%g", options.timeoutSeconds)) s")
            return CheckExitCode.screenCaptureKitFailed
        }

        // The full (false, false) listing of Offstage's windows, for information only. Other apps'
        // windows are kept without their titles, for the shield check and the window control.
        let windows = content.windows.map(Self.listedWindow)
        let ours = offstageWindows(in: windows, bundleIdentifier: bundleIdentifier, processIDs: processIDs)
        let oursIDs = Set(ours.map(\.windowID))
        let others = windows.filter { !oursIDs.contains($0.windowID) }.map(\.untitled)
        print("shareable windows (excludingDesktopWindows false, onScreenWindowsOnly false): \(windows.count); Offstage's: \(ours.count)")
        ours.forEach { print("listed (information only): \(describe($0))") }

        let capturable = Dictionary(content.displays.map { ($0.displayID, $0.frame) }, uniquingKeysWith: { first, _ in first })
        var observed = CheckObservations(
            displays: displays, session: session, capturableDisplays: capturable, offstageWindows: ours, otherWindows: others)
        let beforeCapture = shieldProblems(others, displayFrames: observed.displayFrames) + [liveHostProblem(ours)].compactMap { $0 }
        if !beforeCapture.isEmpty {
            print("nothing was captured")
            return finish(Verdict(failures: [], invalidReasons: beforeCapture))
        }

        // After the first capture that times out the run is already invalid, so no new capture is
        // started: ScreenCaptureKit calls left pending are the pattern closest to the replayd
        // reconnect storm in the capture-exclusion spike's results. What was collected is still judged,
        // so a marker already seen still fails the run.
        var stopped = false
        func stopIfTimedOut(_ outcome: CaptureOutcome) {
            guard outcome == .timedOut, !stopped else { return }
            stopped = true
            print("a capture timed out: no further capture is started (the run is invalid)")
        }

        // (b) Every display, whole, at its native pixel size.
        for display in content.displays.sorted(by: { $0.displayID < $1.displayID }) where !stopped {
            let outcome = await capture(SCContentFilter(display: display, excludingWindows: []), singleWindow: false)
            print("capture display \(display.displayID): \(describe(outcome))")
            observed.displayCaptures.append(DisplayCapture(displayID: display.displayID, outcome: outcome))
            if case .image(let tally) = outcome, rule.displayHoldsMarker(tally) { RunProgress.markerSeen = true }
            stopIfTimedOut(outcome)
        }

        // The window positive control: another app's window on a display, captured exactly like the
        // Offstage windows below, until one comes back as an image that is not blank. Only its id,
        // its owner's bundle id and the counts are printed, never its title.
        let byID = Dictionary(content.windows.map { ($0.windowID, $0) }, uniquingKeysWith: { first, _ in first })
        for candidate in controlCandidates(others, displayFrames: observed.displayFrames) where !stopped {
            guard let scWindow = byID[candidate.windowID] else { continue }
            let outcome = await capture(SCContentFilter(desktopIndependentWindow: scWindow), singleWindow: true)
            let owner = candidate.ownerBundleIdentifier.isEmpty ? "no bundle id" : candidate.ownerBundleIdentifier
            print("control window \(candidate.windowID) (\(owner), layer \(candidate.layer)): \(describe(outcome))")
            observed.controlCaptures.append(ControlCapture(windowID: candidate.windowID, ownerBundleIdentifier: candidate.ownerBundleIdentifier, outcome: outcome))
            stopIfTimedOut(outcome)
            if outcome.isNonBlankImage { break }
        }

        // (b) Every Offstage window by id, as another process would try it.
        for window in ours where !stopped {
            guard let scWindow = byID[window.windowID] else { continue }
            let outcome = await capture(SCContentFilter(desktopIndependentWindow: scWindow), singleWindow: true)
            print("capture window \(window.windowID): \(describe(outcome))")
            observed.windowCaptures.append(WindowCapture(windowID: window.windowID, outcome: outcome))
            if case .image(let tally) = outcome, rule.windowHoldsMarker(tally) { RunProgress.markerSeen = true }
            stopIfTimedOut(outcome)
        }

        let onDisplay = onScreenWindowsOnDisplays(ours, displayFrames: observed.displayFrames)
        print("on-screen Offstage windows with a frame on a display: \(onDisplay.count) "
              + "(of \(ours.filter(\.isOnScreen).count) listed as on screen; a status item at layer \(statusBarLayer) "
              + "inside a display's top \(Int(menuBarStripHeight))-point menu bar strip is left out)")
        return finish(judge(observed, rule: rule))
    }

    private func finish(_ verdict: Verdict) -> Int32 {
        verdict.failures.forEach { print("FAIL: \($0)") }
        verdict.invalidReasons.forEach { print("INVALID: \($0)") }
        switch verdict.outcome {
        case .pass:
            print("OK: no capture holds the marker, captures work, and no on-screen Offstage window has a frame on a display")
        case .fail:
            print("FAIL: \(verdict.failures.count) finding(s): hidden content can be captured or an Offstage window is on a display")
        case .invalid:
            print("INVALID RUN: \(verdict.invalidReasons.count) reason(s); this run proves nothing and is not a pass")
        }
        return verdict.exitCode
    }

    /// One in-memory capture, reduced to pixel counts inside the completion handler.
    private func capture(_ filter: SCContentFilter, singleWindow: Bool) async -> CaptureOutcome {
        let scale = CGFloat(filter.pointPixelScale)
        let rect = filter.contentRect
        let configuration = SCStreamConfiguration()
        configuration.width = Self.pixels(rect.width * scale)
        configuration.height = Self.pixels(rect.height * scale)
        configuration.showsCursor = false
        configuration.capturesAudio = false
        configuration.colorSpaceName = CGColorSpace.sRGB
        if singleWindow {
            // As much of the window as the server will give: no shadow, no clipping to the screen.
            configuration.ignoreShadowsSingleWindow = true
            configuration.ignoreGlobalClipSingleWindow = true
        }
        let rule = self.rule
        let result = await awaitCompletion(timeout: options.timeoutSeconds) { (done: @escaping @Sendable (Result<PixelTally?, any Error>) -> Void) in
            SCScreenshotManager.captureImage(contentFilter: filter, configuration: configuration) { image, error in
                if let image { done(.success(PixelTally(image: image, rule: rule))) } else { done(.failure(error ?? CheckError(description: "no image and no error"))) }
            }
        }
        switch result {
        case .value(let tally?): return .image(tally)
        case .value(nil): return .unreadableImage
        case .failure(let error):
            let error = error as NSError
            return .failed(domain: error.domain, code: error.code)
        case .timedOut: return .timedOut
        }
    }

    private static func pixels(_ value: CGFloat) -> Int {
        guard value.isFinite else { return 2 }
        return min(8_192, max(2, Int(value.rounded())))
    }

    private static func listedWindow(_ window: SCWindow) -> ListedWindow {
        ListedWindow(
            windowID: window.windowID,
            title: window.title ?? "",
            ownerBundleIdentifier: window.owningApplication?.bundleIdentifier ?? "",
            ownerProcessID: window.owningApplication?.processID ?? -1,
            isOnScreen: window.isOnScreen,
            layer: window.windowLayer,
            frame: window.frame)
    }

    /// The login session's console and lock state. Reads the session dictionary only.
    static func currentSession() -> SessionState {
        guard let session = CGSessionCopyCurrentDictionary() as? [String: Any] else {
            return SessionState(onConsole: nil, screenIsLocked: false)
        }
        // kCGSessionOnConsoleKey is a C macro, so its string is spelled out here.
        return SessionState(
            onConsole: session["kCGSSessionOnConsoleKey"] as? Bool,
            screenIsLocked: session["CGSSessionScreenIsLocked"] as? Bool ?? false)
    }

    /// Online displays with their active and asleep states. Reads the display configuration only.
    static func currentDisplays() -> [DisplayInfo] {
        func list(_ fill: (UInt32, UnsafeMutablePointer<CGDirectDisplayID>?, UnsafeMutablePointer<UInt32>?) -> CGError) -> [CGDirectDisplayID] {
            var count: UInt32 = 0
            guard fill(0, nil, &count) == .success, count > 0 else { return [] }
            var ids = [CGDirectDisplayID](repeating: 0, count: Int(count))
            guard fill(count, &ids, &count) == .success else { return [] }
            return Array(ids.prefix(Int(count)))
        }
        // Already the online list (asleep displays included); the active list only marks each display's state (ofs-coo).
        let active = Set(list(CGGetActiveDisplayList))
        return list(CGGetOnlineDisplayList).map { id in
            DisplayInfo(id: id, frame: CGDisplayBounds(id), isActive: active.contains(id), isAsleep: CGDisplayIsAsleep(id) != 0)
        }
    }

    static func text(for error: any Error) -> String {
        let error = error as NSError
        return "\(error.domain) \(error.code)"
    }
}
