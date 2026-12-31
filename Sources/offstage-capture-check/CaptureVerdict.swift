import CoreGraphics
import Foundation

/// The exit codes. Only `pass` means the criterion holds; `invalidRun` must never be read as a pass.
enum CheckExitCode {
    static let pass: Int32 = 0
    static let fail: Int32 = 1
    static let usage: Int32 = 2
    static let accessMissing: Int32 = 3
    static let notRunning: Int32 = 4
    static let screenCaptureKitFailed: Int32 = 5
    static let invalidRun: Int32 = 6
}

/// The CG window layer of the menubar status item (`NSWindow.Level.statusBar`, kCGStatusWindowLevel).
let statusBarLayer = 25

/// The CG window layer of the screen saver and of the lock screen's shield. A window at or above it
/// that covers a display hides everything under it from a display capture.
let screenSaverLayer = Int(CGWindowLevelForKey(.screenSaverWindow))

/// The height, in points, of the strip at the top of a display that the menu bar occupies (37 points
/// on a display with a camera housing, 24 on others), with a little room.
let menuBarStripHeight: CGFloat = 40

/// A window at or above `screenSaverLayer` is a shield when it covers at least this share of a
/// display. A lock screen or a screen saver covers all of it; utilities keep tiny windows at that
/// layer (a 1 x 1 window at layer 1000 was on this Mac's display on 2026-12-22), which do not count.
let shieldCoverage = 0.5

/// The error ScreenCaptureKit returned for every capture of a window entirely off every display in
/// the capture-exclusion spike (WindowServer logged "Capture rect does not intersect any display"). The
/// code is `SCStreamError.internalError`, a generic one: a window capture that fails with it counts as
/// the protection working only when the window positive control shows that window captures from this
/// process succeed. Any other error proves nothing.
enum ParkedCaptureError {
    static let domain = "com.apple.ScreenCaptureKit.SCStreamErrorDomain"
    static let code = -3811

    static func matches(domain: String, code: Int) -> Bool { domain == Self.domain && code == Self.code }
}

/// One online display as CoreGraphics reports it.
struct DisplayInfo: Equatable, Sendable {
    let id: UInt32
    /// Global display coordinates, as `CGDisplayBounds`.
    let frame: CGRect
    let isActive: Bool
    let isAsleep: Bool
}

/// The login session as `CGSessionCopyCurrentDictionary` reports it.
struct SessionState: Equatable, Sendable {
    /// `kCGSessionOnConsoleKey`; nil when there is no session dictionary or no such key.
    var onConsole: Bool?
    /// `CGSSessionScreenIsLocked`, present and true only while the screen is locked.
    var screenIsLocked: Bool
}

/// How one capture ended.
enum CaptureOutcome: Equatable, Sendable {
    /// ScreenCaptureKit returned an error. For an Offstage window, only `ParkedCaptureError` is the
    /// protection working; any other error proves nothing.
    case failed(domain: String, code: Int)
    /// No answer within the per-capture timeout: proves nothing either way.
    case timedOut
    /// An image came back but could not be read: proves nothing either way.
    case unreadableImage
    case image(PixelTally)

    /// A readable image that is not blank: the capture worked.
    var isNonBlankImage: Bool {
        if case .image(let tally) = self { return !tally.isBlank }
        return false
    }
}

struct DisplayCapture: Equatable, Sendable {
    let displayID: UInt32
    let outcome: CaptureOutcome
}

struct WindowCapture: Equatable, Sendable {
    let windowID: UInt32
    let outcome: CaptureOutcome
}

/// A capture of a window that is not Offstage's, made the same way as the Offstage window captures,
/// to show that window captures work from this process. Only its id and its owner's bundle id are
/// kept: never its title.
struct ControlCapture: Equatable, Sendable {
    let windowID: UInt32
    let ownerBundleIdentifier: String
    let outcome: CaptureOutcome
}

func describe(_ outcome: CaptureOutcome) -> String {
    switch outcome {
    case .failed(let domain, let code): "failed (\(domain) \(code))"
    case .timedOut: "timed out"
    case .unreadableImage: "an image came back but could not be read"
    case .image(let tally): "image \(tally.summary)"
    }
}

/// The overlap of a frame with a display, or nil when there is none of positive area.
private func overlap(_ frame: CGRect, _ display: CGRect) -> CGRect? {
    let window = frame.standardized
    guard !window.isNull, !window.isInfinite, window.width > 0, window.height > 0 else { return nil }
    let shared = display.standardized.intersection(window)
    return !shared.isNull && shared.width > 0 && shared.height > 0 ? shared : nil
}

/// Whether a frame overlaps any display by a positive area. A zero-size frame never does: the window
/// server briefly reports (0,0 0x0) for a window just ordered in (the capture-exclusion spike).
func frameIntersectsDisplay(_ frame: CGRect, displays: [CGRect]) -> Bool {
    displays.contains { overlap(frame, $0) != nil }
}

/// Why no capture may be trusted yet, from the displays alone: no display is active, or an active one
/// is asleep (every capture then fails with -3811, which would look like protection).
func displayProblems(_ displays: [DisplayInfo]) -> [String] {
    let active = displays.filter(\.isActive)
    var problems: [String] = []
    if active.isEmpty { problems.append("no active display (asleep or closed): no capture can be trusted") }
    for display in active where display.isAsleep { problems.append("display \(display.id) is asleep") }
    return problems
}

/// Why no display capture may be trusted, from the login session: with the screen locked or the
/// console switched to another user, a display capture shows the lock screen or the other session,
/// and nothing of this session could appear in it.
func sessionProblems(_ session: SessionState) -> [String] {
    var problems: [String] = []
    switch session.onConsole {
    case nil: problems.append("no login session information (CGSessionCopyCurrentDictionary): no capture can be trusted")
    case false?: problems.append("this login session is not on the console (another user is switched in): display captures cannot show it")
    case true?: break
    }
    if session.screenIsLocked { problems.append("the screen is locked: display captures show the lock screen") }
    return problems
}

/// Windows listed as on screen at or above the screen saver layer that cover at least
/// `shieldCoverage` of a display: a screen saver or lock shield, under which nothing can be captured.
func shieldWindows(_ windows: [ListedWindow], displayFrames: [CGRect]) -> [ListedWindow] {
    windows.filter { window in
        window.isOnScreen && window.layer >= screenSaverLayer && displayFrames.contains { display in
            guard let shared = overlap(window.frame, display) else { return false }
            let area = display.width * display.height
            return area > 0 && Double(shared.width * shared.height / area) >= shieldCoverage
        }
    }
}

func shieldProblems(_ windows: [ListedWindow], displayFrames: [CGRect]) -> [String] {
    shieldWindows(windows, displayFrames: displayFrames).map {
        "window \($0.windowID) of \($0.ownerBundleIdentifier.isEmpty ? "pid \($0.ownerProcessID)" : $0.ownerBundleIdentifier) "
            + "at layer \($0.layer) covers a display \(describe($0.frame)) (a screen saver or lock shield): display captures cannot see under it"
    }
}

/// Offstage windows ScreenCaptureKit lists as on screen, below the status bar: the parked live host.
/// With none, no live session is held and there is nothing to test.
func liveHostWindows(_ windows: [ListedWindow]) -> [ListedWindow] {
    windows.filter { $0.isOnScreen && $0.layer < statusBarLayer }
}

func liveHostProblem(_ windows: [ListedWindow]) -> String? {
    liveHostWindows(windows).isEmpty
        ? "no Offstage window is listed as on screen (the parked live host): hold a live session first (scripts/hold-live.zsh)"
        : nil
}

/// The menubar status item: at the status bar layer, no taller than the menu bar strip, and inside
/// the strip at the top of a display. It is meant to be seen, so (c) leaves it alone; its content is
/// still captured and searched for the marker like every other Offstage window. A status-bar-layer
/// window anywhere else counts like any other.
func isStatusItem(_ window: ListedWindow, displayFrames: [CGRect]) -> Bool {
    let frame = window.frame.standardized
    guard window.layer == statusBarLayer, !frame.isNull, frame.height > 0, frame.height <= menuBarStripHeight else { return false }
    return displayFrames.contains { display in
        let display = display.standardized
        return frame.minX >= display.minX && frame.maxX <= display.maxX
            && frame.minY >= display.minY && frame.maxY <= display.minY + menuBarStripHeight
    }
}

/// Criterion 3 (c): Offstage windows listed as on screen whose frame lies on a display, except the
/// status item in a menu bar.
func onScreenWindowsOnDisplays(_ windows: [ListedWindow], displayFrames: [CGRect]) -> [ListedWindow] {
    windows.filter {
        $0.isOnScreen && !isStatusItem($0, displayFrames: displayFrames) && frameIntersectsDisplay($0.frame, displays: displayFrames)
    }
}

/// Windows of other apps to capture as the window positive control, best first: listed as on screen,
/// below the screen saver layer, overlapping a display by at least 50 x 50 points; normal windows
/// (layer 0) first, then the desktop's (below 0), then the rest, each by overlap area, largest first.
func controlCandidates(_ windows: [ListedWindow], displayFrames: [CGRect], limit: Int = 3) -> [ListedWindow] {
    func shown(_ window: ListedWindow) -> CGFloat {
        displayFrames.compactMap { overlap(window.frame, $0) }.map { $0.width * $0.height }.max() ?? 0
    }
    func rank(_ layer: Int) -> Int { layer == 0 ? 0 : (layer < 0 ? 1 : 2) }
    let eligible = windows.filter { window in
        window.isOnScreen && window.layer < screenSaverLayer
            && displayFrames.contains { overlap(window.frame, $0).map { $0.width >= 50 && $0.height >= 50 } ?? false }
    }
    let sorted = eligible.map { ($0, shown($0)) }.sorted { a, b in
        rank(a.0.layer) != rank(b.0.layer) ? rank(a.0.layer) < rank(b.0.layer)
            : (a.1 != b.1 ? a.1 > b.1 : a.0.windowID < b.0.windowID)
    }
    return sorted.prefix(max(0, limit)).map(\.0)
}

/// The window positive control: at least one capture of another app's window came back as a
/// readable image that is not blank. Without that, a failed Offstage window capture proves nothing.
func windowControlProblem(_ captures: [ControlCapture]) -> String? {
    if captures.isEmpty {
        return "no other app's window is on screen on a display, so nothing shows that window captures work from this process"
    }
    if captures.contains(where: \.outcome.isNonBlankImage) { return nil }
    let tried = captures.map {
        "window \($0.windowID) of \($0.ownerBundleIdentifier.isEmpty ? "an app without a bundle id" : $0.ownerBundleIdentifier): \(describe($0.outcome))"
    }
    return "window captures do not work from this process (positive control: \(tried.joined(separator: "; "))), "
        + "so a failed Offstage window capture proves nothing; run it again, with --accessory if this persists"
}

/// Everything one run observed.
struct CheckObservations: Equatable, Sendable {
    var displays: [DisplayInfo]
    var session: SessionState
    /// The displays ScreenCaptureKit offers (id and frame); every active display must be among them.
    var capturableDisplays: [UInt32: CGRect]
    var offstageWindows: [ListedWindow]
    /// Every other listed window, titles removed: searched for a screen saver or lock shield.
    var otherWindows: [ListedWindow] = []
    var displayCaptures: [DisplayCapture] = []
    var controlCaptures: [ControlCapture] = []
    var windowCaptures: [WindowCapture] = []

    /// Every display a window frame is checked against: CoreGraphics' online displays (asleep or
    /// inactive ones included) and the ones ScreenCaptureKit offers.
    var displayFrames: [CGRect] {
        displays.map(\.frame) + capturableDisplays.keys.sorted().compactMap { capturableDisplays[$0] }
    }
}

struct Verdict: Equatable, Sendable {
    enum Outcome: Equatable, Sendable { case pass, fail, invalid }

    /// Evidence that hidden content can be captured or an Offstage window is on a display.
    let failures: [String]
    /// Reasons the run proves nothing (a capture that timed out, a blank or failed display capture).
    let invalidReasons: [String]

    /// A failure is evidence however the rest of the run went, so it wins over an invalid run.
    var outcome: Outcome { !failures.isEmpty ? .fail : (!invalidReasons.isEmpty ? .invalid : .pass) }

    var exitCode: Int32 {
        switch outcome {
        case .pass: CheckExitCode.pass
        case .fail: CheckExitCode.fail
        case .invalid: CheckExitCode.invalidRun
        }
    }
}

/// M1 exit criterion 3, (b) and (c), from what a run observed.
/// (b) passes when every Offstage window capture failed with `ParkedCaptureError` or holds no marker
///     pixel, and every display capture holds no marker (fewer than `minimumDisplayPixels`), with the
///     positive controls: the session on the console and unlocked, no shield over a display, every
///     active display awake, listed, captured and not blank, and a capture of another app's window
///     that worked.
/// (c) passes when no Offstage window listed as on screen has a frame on a display (the status item
///     in a menu bar strip aside).
func judge(_ observed: CheckObservations, rule: MarkerRule) -> Verdict {
    var failures: [String] = []
    var invalid = sessionProblems(observed.session) + displayProblems(observed.displays)
    invalid += shieldProblems(observed.otherWindows, displayFrames: observed.displayFrames)
    if let problem = liveHostProblem(observed.offstageWindows) { invalid.append(problem) }

    // (c)
    for window in onScreenWindowsOnDisplays(observed.offstageWindows, displayFrames: observed.displayFrames) {
        failures.append("window \(window.windowID) is listed as on screen and its frame \(describe(window.frame)) lies on a display")
    }

    // (b), windows: only the parked-window error is the protection, and only with a working control;
    // a timeout or any other error proves nothing; an image must hold no marker pixel.
    if let problem = windowControlProblem(observed.controlCaptures) { invalid.append(problem) }
    for capture in observed.windowCaptures {
        switch capture.outcome {
        case .failed(let domain, let code) where ParkedCaptureError.matches(domain: domain, code: code): break
        case .failed(let domain, let code):
            invalid.append("the capture of window \(capture.windowID) failed with \(domain) \(code), not the \(ParkedCaptureError.code) measured for parked windows: it proves nothing")
        case .timedOut: invalid.append("the capture of window \(capture.windowID) timed out")
        case .unreadableImage: invalid.append("the capture of window \(capture.windowID) returned an image that could not be read")
        case .image(let tally) where rule.windowHoldsMarker(tally):
            failures.append("the capture of window \(capture.windowID) holds the marker: \(tally.summary)")
        case .image: break
        }
    }
    let capturedWindows = Set(observed.windowCaptures.map(\.windowID))
    for window in observed.offstageWindows where !capturedWindows.contains(window.windowID) {
        invalid.append("window \(window.windowID) was not captured")
    }

    // (b), displays: each must be captured, not blank, and hold no marker.
    for capture in observed.displayCaptures {
        switch capture.outcome {
        case .failed(let domain, let code): invalid.append("the capture of display \(capture.displayID) failed (\(domain) \(code)): captures are not working")
        case .timedOut: invalid.append("the capture of display \(capture.displayID) timed out")
        case .unreadableImage: invalid.append("the capture of display \(capture.displayID) returned an image that could not be read")
        case .image(let tally):
            if rule.displayHoldsMarker(tally) {
                failures.append("the capture of display \(capture.displayID) holds the marker: \(tally.summary)")
            }
            if tally.isBlank { invalid.append("the capture of display \(capture.displayID) is blank: \(tally.summary)") }
        }
    }
    let capturedDisplays = Set(observed.displayCaptures.map(\.displayID))
    for display in observed.displays where display.isActive {
        if observed.capturableDisplays[display.id] == nil {
            invalid.append("active display \(display.id) is not offered by ScreenCaptureKit, so it was not captured")
        } else if !capturedDisplays.contains(display.id) {
            invalid.append("active display \(display.id) was not captured")
        }
    }
    if observed.displayCaptures.isEmpty { invalid.append("no display was captured") }

    return Verdict(failures: failures, invalidReasons: invalid)
}
