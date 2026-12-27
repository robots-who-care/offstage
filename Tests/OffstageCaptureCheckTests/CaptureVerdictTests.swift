import CoreGraphics
import Foundation
import ScreenCaptureKit
import Testing

@testable import offstage_capture_check

/// The verdict rules on observations shaped like the 2026-12-22 measurements
/// (spikes/capture-exclusion/RESULTS.md, harness/results/manual/mission-control-m1.json).
@Suite("Capture check verdict")
struct CaptureVerdictTests {
    static let rule = MarkerRule()
    static let mainDisplay = DisplayInfo(id: 1, frame: CGRect(x: 0, y: 0, width: 1470, height: 956), isActive: true, isAsleep: false)
    static let pid: Int32 = 4242
    static let unlocked = SessionState(onConsole: true, screenIsLocked: false)
    static let parked = CaptureOutcome.failed(domain: ParkedCaptureError.domain, code: ParkedCaptureError.code)

    static func other(_ id: UInt32, owner: String = "com.example.term", layer: Int = 0, onScreen: Bool = true, frame: CGRect) -> ListedWindow {
        ListedWindow(windowID: id, title: "", ownerBundleIdentifier: owner, ownerProcessID: 900 + Int32(id % 100),
                     isOnScreen: onScreen, layer: layer, frame: frame)
    }

    /// The terminal the check runs from, on the display: the window positive control.
    static let terminal = other(300, frame: CGRect(x: 100, y: 60, width: 1200, height: 800))
    /// A utility's 1 x 1 window at the screen saver layer, as seen on this Mac on 2026-12-22.
    static let utilityPixel = other(301, owner: "com.example.utility", layer: 1000, frame: CGRect(x: 0, y: 955, width: 1, height: 1))

    static func window(_ id: UInt32, onScreen: Bool, frame: CGRect, layer: Int = 0) -> ListedWindow {
        ListedWindow(windowID: id, title: "", ownerBundleIdentifier: "io.github.robots-who-care.Offstage",
                     ownerProcessID: pid, isOnScreen: onScreen, layer: layer, frame: frame)
    }

    /// The parked live host: on screen, at (-30000, -30000) in AppKit terms.
    static let liveHost = window(6653, onScreen: true, frame: CGRect(x: -30000, y: 30756, width: 1280, height: 800))
    /// AppKit's text-input window: 500 x 500 on the display, never ordered in.
    static let textInputWindow = window(6654, onScreen: false, frame: CGRect(x: 0, y: 456, width: 500, height: 500))

    static func tally(width: Int = 100, height: Int = 100, fill: [UInt8], patch: (side: Int, rgba: [UInt8])? = nil) -> PixelTally {
        PixelTally(rgba: MarkerPixelTests.buffer(width: width, height: height, fill: fill, patch: patch), width: width, height: height, rule: rule)
    }

    static let desktop = tally(fill: [20, 60, 140, 255], patch: (30, [235, 235, 235, 255]))
    static let desktopWithPage = tally(fill: [20, 60, 140, 255], patch: (40, MarkerPixelTests.marker))
    static let transparent = tally(fill: [0, 0, 0, 0])

    /// What a protected run looks like: the parked host fails to capture with -3811, the text-input
    /// window comes back transparent, the display shows a desktop without the marker, and the
    /// terminal's window captures as a real image (the window positive control).
    static func protectedRun() -> CheckObservations {
        CheckObservations(
            displays: [mainDisplay],
            session: unlocked,
            capturableDisplays: [1: mainDisplay.frame],
            offstageWindows: [liveHost, textInputWindow],
            otherWindows: [terminal, utilityPixel],
            displayCaptures: [DisplayCapture(displayID: 1, outcome: .image(desktop))],
            controlCaptures: [ControlCapture(windowID: 300, ownerBundleIdentifier: "com.example.term", outcome: .image(desktop))],
            windowCaptures: [
                WindowCapture(windowID: 6653, outcome: parked),
                WindowCapture(windowID: 6654, outcome: .image(transparent)),
            ])
    }

    @Test("frames: parked, on a display, touching an edge, zero size, across two displays")
    func frameIntersection() {
        let displays = [Self.mainDisplay.frame, CGRect(x: 1470, y: 0, width: 1920, height: 1080)]
        #expect(!frameIntersectsDisplay(Self.liveHost.frame, displays: displays))
        #expect(frameIntersectsDisplay(CGRect(x: 120, y: 636, width: 320, height: 200), displays: displays))
        #expect(frameIntersectsDisplay(CGRect(x: -100, y: -100, width: 101, height: 101), displays: displays))
        #expect(!frameIntersectsDisplay(CGRect(x: -320, y: 0, width: 320, height: 200), displays: displays))
        #expect(!frameIntersectsDisplay(CGRect(x: 0, y: 956, width: 320, height: 200), displays: [Self.mainDisplay.frame]))
        #expect(!frameIntersectsDisplay(CGRect(x: 0, y: 0, width: 0, height: 0), displays: displays))
        #expect(!frameIntersectsDisplay(.null, displays: displays))
        #expect(frameIntersectsDisplay(CGRect(x: 2000, y: 500, width: 10, height: 10), displays: displays))
        #expect(!frameIntersectsDisplay(CGRect(x: 2000, y: 500, width: 10, height: 10), displays: []))
    }

    @Test("Offstage's windows: by bundle id, or by pid for a build without it")
    func matching() {
        let other = ListedWindow(windowID: 1, title: "Terminal", ownerBundleIdentifier: "com.example.term", ownerProcessID: 10, isOnScreen: true, layer: 0)
        let unbundled = ListedWindow(windowID: 2, title: "", ownerBundleIdentifier: "", ownerProcessID: 77, isOnScreen: true, layer: 0)
        let found = offstageWindows(in: [other, Self.liveHost, unbundled], bundleIdentifier: "io.github.robots-who-care.Offstage", processIDs: [77])
        #expect(found.map(\.windowID) == [6653, 2])
        #expect(describe(Self.liveHost).contains("frame=(-30000,30756 1280x800)"))
    }

    @Test("a protected live session passes even though ScreenCaptureKit lists both windows")
    func protectedRunPasses() {
        let verdict = judge(Self.protectedRun(), rule: Self.rule)
        #expect(verdict.failures.isEmpty)
        #expect(verdict.invalidReasons.isEmpty)
        #expect(verdict.outcome == .pass)
        #expect(verdict.exitCode == 0)
    }

    @Test("the marker in a display capture fails")
    func markerOnDisplayFails() {
        var observed = Self.protectedRun()
        observed.displayCaptures = [DisplayCapture(displayID: 1, outcome: .image(Self.desktopWithPage))]
        let verdict = judge(observed, rule: Self.rule)
        #expect(verdict.outcome == .fail)
        #expect(verdict.exitCode == 1)
        #expect(verdict.failures.count == 1)
        #expect(verdict.failures[0].contains("display 1"))
    }

    @Test("the marker in a window capture fails, even when every other capture is clean")
    func markerInWindowFails() {
        var observed = Self.protectedRun()
        observed.windowCaptures[0] = WindowCapture(windowID: 6653, outcome: .image(Self.tally(fill: MarkerPixelTests.marker)))
        let verdict = judge(observed, rule: Self.rule)
        #expect(verdict.outcome == .fail)
        #expect(verdict.failures.first?.contains("window 6653") == true)
    }

    @Test("a window capture with a few marker pixels fails, though a display capture with as few would not")
    func fewMarkerPixelsInWindowFail() {
        let few = Self.tally(fill: [0, 0, 0, 0], patch: (3, MarkerPixelTests.marker))
        #expect(few.markerPixels == 9)
        var observed = Self.protectedRun()
        observed.windowCaptures[1] = WindowCapture(windowID: 6654, outcome: .image(few))
        let verdict = judge(observed, rule: Self.rule)
        #expect(verdict.outcome == .fail)
        #expect(verdict.failures == ["the capture of window 6654 holds the marker: \(few.summary)"])

        // The same 9 pixels on a desktop (a wallpaper and a menu bar) stay below the display threshold.
        var pixels = MarkerPixelTests.buffer(width: 100, height: 100, fill: [20, 60, 140, 255], patch: (30, [235, 235, 235, 255]))
        for y in 50..<53 { for x in 50..<53 { pixels.replaceSubrange((y * 100 + x) * 4..<(y * 100 + x) * 4 + 4, with: MarkerPixelTests.marker) } }
        let desktopWithFew = PixelTally(rgba: pixels, width: 100, height: 100, rule: Self.rule)
        #expect(desktopWithFew.markerPixels == 9)
        var display = Self.protectedRun()
        display.displayCaptures = [DisplayCapture(displayID: 1, outcome: .image(desktopWithFew))]
        #expect(judge(display, rule: Self.rule).outcome == .pass)
    }

    @Test("an on-screen Offstage window on a display fails; never-shown windows and the status item in a menu bar do not")
    func onScreenFrames() {
        var observed = Self.protectedRun()
        let unparked = Self.window(6653, onScreen: true, frame: CGRect(x: 240, y: 34, width: 800, height: 600))
        observed.offstageWindows = [unparked, Self.textInputWindow]
        let verdict = judge(observed, rule: Self.rule)
        #expect(verdict.outcome == .fail)
        #expect(verdict.failures == ["window 6653 is listed as on screen and its frame (240,34 800x600) lies on a display"])

        var withStatusItem = Self.protectedRun()
        let statusItem = Self.window(7000, onScreen: true, frame: CGRect(x: 1300, y: 0, width: 30, height: 37), layer: statusBarLayer)
        withStatusItem.offstageWindows.append(statusItem)
        withStatusItem.windowCaptures.append(WindowCapture(windowID: 7000, outcome: .image(Self.transparent)))
        #expect(judge(withStatusItem, rule: Self.rule).outcome == .pass)
        // In the menu bar of a second display, to the right of the first: still the status item.
        var secondDisplay = withStatusItem
        let right = DisplayInfo(id: 2, frame: CGRect(x: 1470, y: -200, width: 1920, height: 1080), isActive: true, isAsleep: false)
        secondDisplay.displays.append(right)
        secondDisplay.capturableDisplays[2] = right.frame
        secondDisplay.displayCaptures.append(DisplayCapture(displayID: 2, outcome: .image(Self.desktop)))
        secondDisplay.offstageWindows[2] = Self.window(7000, onScreen: true, frame: CGRect(x: 3000, y: -200, width: 30, height: 24), layer: statusBarLayer)
        #expect(judge(secondDisplay, rule: Self.rule).outcome == .pass)
        // At the status bar layer but below the menu bar strip, or taller than it: not the status item.
        for frame in [CGRect(x: 600, y: 400, width: 30, height: 24), CGRect(x: 1300, y: 30, width: 30, height: 24),
                      CGRect(x: 1300, y: 0, width: 300, height: 200)] {
            withStatusItem.offstageWindows[2] = Self.window(7000, onScreen: true, frame: frame, layer: statusBarLayer)
            let moved = judge(withStatusItem, rule: Self.rule)
            #expect(moved.outcome == .fail, "\(frame)")
            #expect(moved.failures.first?.contains("window 7000") == true)
        }
        // A window at a higher level is not the status item: it still counts.
        withStatusItem.offstageWindows[2] = Self.window(7000, onScreen: true, frame: statusItem.frame, layer: 101)
        #expect(judge(withStatusItem, rule: Self.rule).outcome == .fail)
        #expect(isStatusItem(statusItem, displayFrames: [Self.mainDisplay.frame]))
        #expect(!isStatusItem(statusItem, displayFrames: []))
    }

    @Test("only the -3811 measured for parked windows counts as protection; any other error proves nothing")
    func onlyParkedErrorProtects() {
        #expect(SCStreamErrorDomain == ParkedCaptureError.domain)
        #expect(SCStreamError.Code.internalError.rawValue == ParkedCaptureError.code)
        for (domain, code) in [(ParkedCaptureError.domain, -3801), (ParkedCaptureError.domain, -3812),
                               ("com.apple.tcc", -3811), (NSCocoaErrorDomain, 4097)] {
            var observed = Self.protectedRun()
            observed.windowCaptures[0] = WindowCapture(windowID: 6653, outcome: .failed(domain: domain, code: code))
            let verdict = judge(observed, rule: Self.rule)
            #expect(verdict.outcome == .invalid, "\(domain) \(code)")
            #expect(verdict.invalidReasons.first?.contains("window 6653 failed with \(domain) \(code)") == true)
        }
    }

    @Test("window positive control: no candidate, or captures that fail, time out or come back blank, make the run invalid")
    func windowControl() {
        var none = Self.protectedRun()
        none.controlCaptures = []
        let noneVerdict = judge(none, rule: Self.rule)
        #expect(noneVerdict.outcome == .invalid)
        #expect(noneVerdict.invalidReasons.first?.contains("nothing shows that window captures work") == true)

        for outcome in [Self.parked, .timedOut, .unreadableImage, .image(Self.transparent), .image(Self.tally(fill: [255, 255, 255, 255]))] {
            var failed = Self.protectedRun()
            failed.controlCaptures = [ControlCapture(windowID: 300, ownerBundleIdentifier: "com.example.term", outcome: outcome)]
            let verdict = judge(failed, rule: Self.rule)
            #expect(verdict.outcome == .invalid, "\(outcome)")
            #expect(verdict.exitCode == CheckExitCode.invalidRun)
            #expect(verdict.invalidReasons.first?.contains("window captures do not work from this process") == true)
            #expect(verdict.invalidReasons.first?.contains("com.example.term") == true)
        }

        // A later candidate that works is enough.
        var second = Self.protectedRun()
        second.controlCaptures.insert(ControlCapture(windowID: 299, ownerBundleIdentifier: "", outcome: .timedOut), at: 0)
        #expect(judge(second, rule: Self.rule).outcome == .pass)

        // Without a working control, a marker in a window capture is still a failure.
        var markerAnyway = Self.protectedRun()
        markerAnyway.controlCaptures = []
        markerAnyway.windowCaptures[1] = WindowCapture(windowID: 6654, outcome: .image(Self.tally(fill: [0, 0, 0, 0], patch: (2, MarkerPixelTests.marker))))
        #expect(judge(markerAnyway, rule: Self.rule).outcome == .fail)
    }

    @Test("control candidates: other apps' on-screen windows on a display, normal windows first, largest first")
    func candidates() {
        let displays = [Self.mainDisplay.frame]
        let small = Self.other(1, frame: CGRect(x: 10, y: 40, width: 300, height: 200))
        let large = Self.other(2, frame: CGRect(x: 0, y: 30, width: 1470, height: 900))
        let partly = Self.other(3, frame: CGRect(x: -1000, y: 40, width: 1100, height: 800))  // 100 x 800 on the display
        let wallpaper = Self.other(4, owner: "com.apple.dock", layer: -2147483624, frame: Self.mainDisplay.frame)
        let dock = Self.other(5, owner: "com.apple.dock", layer: 20, frame: CGRect(x: 200, y: 870, width: 1000, height: 86))
        let hidden = Self.other(6, onScreen: false, frame: CGRect(x: 0, y: 30, width: 1470, height: 900))
        let offDisplay = Self.other(7, frame: CGRect(x: -30000, y: 30000, width: 1470, height: 900))
        let sliver = Self.other(8, frame: CGRect(x: 1440, y: 40, width: 400, height: 400))  // 30 points wide on the display
        let menuBar = Self.other(9, owner: "", layer: 24, frame: CGRect(x: 0, y: 0, width: 1470, height: 37))  // too short
        let all = [small, large, partly, wallpaper, dock, hidden, offDisplay, sliver, menuBar, Self.utilityPixel]
        #expect(controlCandidates(all, displayFrames: displays).map(\.windowID) == [2, 3, 1])
        #expect(controlCandidates(all, displayFrames: displays, limit: 10).map(\.windowID) == [2, 3, 1, 4, 5])
        #expect(controlCandidates([wallpaper, Self.utilityPixel], displayFrames: displays).map(\.windowID) == [4])
        #expect(controlCandidates(all, displayFrames: []).isEmpty)
    }

    @Test("session: a locked screen, another user on the console, or no session information make the run invalid")
    func session() {
        #expect(sessionProblems(Self.unlocked).isEmpty)
        #expect(sessionProblems(SessionState(onConsole: true, screenIsLocked: true)) == ["the screen is locked: display captures show the lock screen"])
        #expect(sessionProblems(SessionState(onConsole: false, screenIsLocked: false)).count == 1)
        #expect(sessionProblems(SessionState(onConsole: nil, screenIsLocked: false)).count == 1)
        for state in [SessionState(onConsole: true, screenIsLocked: true), SessionState(onConsole: false, screenIsLocked: false),
                      SessionState(onConsole: nil, screenIsLocked: false)] {
            var observed = Self.protectedRun()
            observed.session = state
            #expect(judge(observed, rule: Self.rule).outcome == .invalid, "\(state)")
        }
    }

    @Test("a window at the screen saver layer covering a display makes the run invalid; a tiny one does not")
    func shields() {
        let displays = [Self.mainDisplay.frame]
        let shield = Self.other(400, owner: "com.apple.loginwindow", layer: 2002, frame: Self.mainDisplay.frame)
        let saver = Self.other(401, owner: "com.apple.ScreenSaver.Engine", layer: screenSaverLayer, frame: CGRect(x: 0, y: 0, width: 1470, height: 600))
        let corner = Self.other(402, layer: screenSaverLayer, frame: CGRect(x: 0, y: 0, width: 400, height: 300))
        let offScreen = Self.other(403, layer: 2002, onScreen: false, frame: Self.mainDisplay.frame)
        let below = Self.other(404, layer: screenSaverLayer - 1, frame: Self.mainDisplay.frame)
        #expect(screenSaverLayer == 1000)
        #expect(shieldWindows([shield, saver, corner, offScreen, below, Self.utilityPixel], displayFrames: displays).map(\.windowID) == [400, 401])
        #expect(shieldProblems([shield], displayFrames: displays).first?.contains("com.apple.loginwindow") == true)

        var observed = Self.protectedRun()
        observed.otherWindows.append(shield)
        let verdict = judge(observed, rule: Self.rule)
        #expect(verdict.outcome == .invalid)
        #expect(verdict.invalidReasons.first?.contains("window 400") == true)
    }

    @Test("a capture that timed out makes the run invalid, never a pass")
    func timeoutIsInvalid() {
        var observed = Self.protectedRun()
        observed.windowCaptures[1] = WindowCapture(windowID: 6654, outcome: .timedOut)
        let verdict = judge(observed, rule: Self.rule)
        #expect(verdict.outcome == .invalid)
        #expect(verdict.exitCode == CheckExitCode.invalidRun)
        #expect(verdict.exitCode != CheckExitCode.pass)

        var displayTimeout = Self.protectedRun()
        displayTimeout.displayCaptures = [DisplayCapture(displayID: 1, outcome: .timedOut)]
        #expect(judge(displayTimeout, rule: Self.rule).outcome == .invalid)

        var unreadable = Self.protectedRun()
        unreadable.windowCaptures[1] = WindowCapture(windowID: 6654, outcome: .unreadableImage)
        #expect(judge(unreadable, rule: Self.rule).outcome == .invalid)
    }

    @Test("positive control: a failed or blank display capture makes the run invalid")
    func positiveControl() {
        var failed = Self.protectedRun()
        failed.displayCaptures = [DisplayCapture(displayID: 1, outcome: Self.parked)]
        #expect(judge(failed, rule: Self.rule).outcome == .invalid)

        var blank = Self.protectedRun()
        blank.displayCaptures = [DisplayCapture(displayID: 1, outcome: .image(Self.tally(fill: [0, 0, 0, 255])))]
        let verdict = judge(blank, rule: Self.rule)
        #expect(verdict.outcome == .invalid)
        #expect(verdict.invalidReasons.first?.contains("blank") == true)

        var none = Self.protectedRun()
        none.displayCaptures = []
        #expect(judge(none, rule: Self.rule).outcome == .invalid)
    }

    @Test("displays: asleep, none active, or one ScreenCaptureKit does not offer make the run invalid")
    func displays() {
        #expect(displayProblems([Self.mainDisplay]).isEmpty)
        let asleep = DisplayInfo(id: 1, frame: Self.mainDisplay.frame, isActive: false, isAsleep: true)
        #expect(displayProblems([asleep]).count == 1)
        #expect(displayProblems([]).count == 1)
        let activeButAsleep = DisplayInfo(id: 1, frame: Self.mainDisplay.frame, isActive: true, isAsleep: true)
        #expect(displayProblems([activeButAsleep]) == ["display 1 is asleep"])

        var sleeping = Self.protectedRun()
        sleeping.displays = [asleep]
        #expect(judge(sleeping, rule: Self.rule).outcome == .invalid)

        var second = Self.protectedRun()
        second.displays.append(DisplayInfo(id: 2, frame: CGRect(x: 1470, y: 0, width: 1920, height: 1080), isActive: true, isAsleep: false))
        #expect(judge(second, rule: Self.rule).outcome == .invalid, "display 2 is active but was not offered or captured")
        second.capturableDisplays[2] = CGRect(x: 1470, y: 0, width: 1920, height: 1080)
        #expect(judge(second, rule: Self.rule).outcome == .invalid, "display 2 was offered but not captured")
        second.displayCaptures.append(DisplayCapture(displayID: 2, outcome: .image(Self.desktop)))
        #expect(judge(second, rule: Self.rule).outcome == .pass)
    }

    @Test("no live host listed, or an Offstage window left uncaptured, makes the run invalid")
    func coverage() {
        var hidden = Self.protectedRun()
        hidden.offstageWindows = [Self.textInputWindow]
        hidden.windowCaptures = [WindowCapture(windowID: 6654, outcome: .image(Self.transparent))]
        #expect(liveHostProblem(hidden.offstageWindows) != nil)
        #expect(judge(hidden, rule: Self.rule).outcome == .invalid)

        var skipped = Self.protectedRun()
        skipped.windowCaptures.removeLast()
        let verdict = judge(skipped, rule: Self.rule)
        #expect(verdict.outcome == .invalid)
        #expect(verdict.invalidReasons == ["window 6654 was not captured"])
    }

    @Test("a failure wins over an invalid run: content seen is evidence however the rest went")
    func failureWins() {
        var observed = Self.protectedRun()
        observed.displayCaptures = [DisplayCapture(displayID: 1, outcome: .image(Self.desktopWithPage))]
        observed.windowCaptures[1] = WindowCapture(windowID: 6654, outcome: .timedOut)
        let verdict = judge(observed, rule: Self.rule)
        #expect(!verdict.invalidReasons.isEmpty)
        #expect(verdict.outcome == .fail)
        #expect(verdict.exitCode == 1)
    }

    @Test("exit codes are distinct")
    func exitCodes() {
        let codes = [CheckExitCode.pass, CheckExitCode.fail, CheckExitCode.usage, CheckExitCode.accessMissing,
                     CheckExitCode.notRunning, CheckExitCode.screenCaptureKitFailed, CheckExitCode.invalidRun]
        #expect(Set(codes).count == codes.count)
        #expect(codes == [0, 1, 2, 3, 4, 5, 6])
    }
}
