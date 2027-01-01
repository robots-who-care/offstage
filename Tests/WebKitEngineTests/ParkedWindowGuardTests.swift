import AppKit
import Testing

@testable import WebKitEngine

/// The windows here are never ordered in, so nothing appears on screen while they run.
@MainActor
@Suite("Parked window guard", .registryIsolated, .timeLimit(.hangBackstop))
struct ParkedWindowGuardTests {
    private static let parked = NSPoint(x: -30_000, y: -30_000)
    /// Where the input gate and the idle spike found parked windows after a display change.
    private static let relocated = NSPoint(x: 240, y: 34)

    private func makeParkedWindow() -> NSWindow {
        _ = NSApplication.shared
        let window = NSWindow(
            contentRect: NSRect(origin: Self.parked, size: NSSize(width: 800, height: 600)),
            styleMask: [.borderless], backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        window.setFrameOrigin(Self.parked)
        return window
    }

    @Test("a window that is already parked is left alone")
    func parkedWindowStays() {
        let window = makeParkedWindow()
        let guardian = ParkedWindowGuard(window: window, parkedOrigin: Self.parked)
        #expect(!guardian.repark())
        #expect(guardian.repositionCount == 0)
    }

    @Test("repark moves a relocated window back")
    func reparkMovesBack() {
        let window = makeParkedWindow()
        let guardian = ParkedWindowGuard(window: window, parkedOrigin: Self.parked)
        window.setFrameOrigin(Self.relocated)
        #expect(guardian.repark())
        #expect(window.frame.origin == Self.parked)
        #expect(guardian.repositionCount == 1)
    }

    @Test("a screen-parameters change re-parks a relocated window, and again after the settle delay")
    func screenChangeReparks() async throws {
        let window = makeParkedWindow()
        let guardian = ParkedWindowGuard(window: window, parkedOrigin: Self.parked)
        guardian.start()
        defer { guardian.stop() }

        window.setFrameOrigin(Self.relocated)
        NotificationCenter.default.post(name: NSApplication.didChangeScreenParametersNotification, object: NSApp)
        #expect(window.frame.origin == Self.parked)

        // AppKit may move it again once it has settled; the guard looks again after its delay.
        window.setFrameOrigin(Self.relocated)
        try await Task.sleep(for: ParkedWindowGuard.settleDelay + .milliseconds(300))
        #expect(window.frame.origin == Self.parked)
    }

    @Test("after stop the guard no longer reacts")
    func stoppedGuardIsIdle() {
        let window = makeParkedWindow()
        let guardian = ParkedWindowGuard(window: window, parkedOrigin: Self.parked)
        guardian.start()
        guardian.stop()
        window.setFrameOrigin(Self.relocated)
        NotificationCenter.default.post(name: NSApplication.didChangeScreenParametersNotification, object: NSApp)
        #expect(window.frame.origin == Self.relocated)
    }

    // MARK: Transparent and click-through while parked (ofs-8j0)

    @Test("a started guard parks the window at alpha 0 and click-through; only reveal restores it")
    func concealedUntilRevealed() {
        let window = makeParkedWindow()
        let guardian = ParkedWindowGuard(window: window, parkedOrigin: Self.parked)
        guardian.start()
        defer { guardian.stop() }
        #expect(window.alphaValue == 0)
        #expect(window.ignoresMouseEvents)

        guardian.reveal()
        #expect(window.alphaValue == 1)
        #expect(!window.ignoresMouseEvents)
        #expect(!guardian.repark(), "a revealed window is not moved or hidden by a display event")
        #expect(window.alphaValue == 1)

        guardian.conceal()
        #expect(window.alphaValue == 0)
        #expect(window.ignoresMouseEvents)
    }

    @Test("a screen-parameters change restores alpha 0, click-through and the origin in the same runloop turn")
    func screenChangeConcealsAgain() {
        let window = makeParkedWindow()
        let guardian = ParkedWindowGuard(window: window, parkedOrigin: Self.parked)
        guardian.start()
        defer { guardian.stop() }

        // What the spike saw: the system moved the window onto a display, visible.
        window.setFrameOrigin(Self.relocated)
        window.alphaValue = 1
        window.ignoresMouseEvents = false
        NotificationCenter.default.post(name: NSApplication.didChangeScreenParametersNotification, object: NSApp)

        #expect(window.frame.origin == Self.parked)
        #expect(window.alphaValue == 0)
        #expect(window.ignoresMouseEvents)
    }

    // MARK: The window server's copy (ofs-n7m)

    /// A parked window that records every origin AppKit is asked to move it to.
    private final class RecordingWindow: NSWindow {
        var origins: [NSPoint] = []
        override func setFrameOrigin(_ point: NSPoint) {
            origins.append(point)
            super.setFrameOrigin(point)
        }
    }

    /// The window server as a test tells it: where it lists the window (nil: not at all), with the window counted as
    /// ordered in, and the orders the guard gives recorded instead of made, so the window is never ordered in. With
    /// `resendMoves`, a listing on the display moves off it once the guard has sent the frame again, as a real resend would.
    @MainActor
    private final class FakeServer {
        var listed: CGRect?
        var resendMoves = false
        var looks = 0
        var orders: [String] = []
        /// The main display's top-left corner, as the window server's global coordinates have it.
        static let onDisplay = CGRect(x: 0, y: 0, width: 800, height: 600)
        static let parked = CGRect(x: -30_000, y: 30_000, width: 800, height: 600)

        func install(on guardian: ParkedWindowGuard) {
            guardian.windowServer = ParkedWindowGuard.WindowServer(
                bounds: { [unowned self] window in
                    looks += 1
                    if resendMoves, (window as? RecordingWindow)?.origins.isEmpty == false { return Self.parked }
                    return listed
                },
                meetsDisplay: { $0.intersects(Self.onDisplay) },
                isOrderedIn: { _ in true },
                orderOut: { [unowned self] _ in orders.append("out") },
                orderBack: { [unowned self] _ in orders.append("back") })
        }
    }

    /// Waits until the guard has stopped asking the window server. Counted in checks, not time: under a loaded main actor
    /// the checks' 20 ms pauses run late, so a wall-time bound on when they stop would fail for the load's sake.
    private func checksEnd(_ guardian: ParkedWindowGuard) async -> Bool {
        let deadline = ContinuousClock.now + .seconds(30)
        while guardian.isCheckingServer, ContinuousClock.now < deadline { try? await Task.sleep(for: .milliseconds(10)) }
        return !guardian.isCheckingServer
    }

    private func makeRecordingWindow() -> RecordingWindow {
        _ = NSApplication.shared
        let window = RecordingWindow(contentRect: NSRect(origin: Self.parked, size: NSSize(width: 800, height: 600)),
                                     styleMask: [.borderless], backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        window.origins = []
        return window
    }

    @Test("a parked window the window server lists on a display while AppKit has it parked is sent again, moved one point and back; one listed off every display is left alone")
    func serverCopyOnDisplayIsResent() {
        let window = makeRecordingWindow()
        let guardian = ParkedWindowGuard(window: window, parkedOrigin: Self.parked)
        let server = FakeServer()
        server.install(on: guardian)

        server.listed = nil
        #expect(guardian.checkServer() == .notListed)
        server.listed = FakeServer.parked
        #expect(guardian.checkServer() == .offDisplay)
        #expect(window.origins.isEmpty && guardian.serverResendCount == 0, "nothing sent for a window the server has off every display")

        // What the test processes saw: the server's copy at (0, 0) on the main display, AppKit's frame parked.
        server.listed = FakeServer.onDisplay
        #expect(guardian.checkServer() == .resent)
        #expect(window.origins == [NSPoint(x: Self.parked.x + 1, y: Self.parked.y), Self.parked], "\(window.origins)")
        #expect(window.frame.origin == Self.parked && guardian.serverResendCount == 1)
        server.listed = FakeServer.parked
        #expect(guardian.checkServer() == .offDisplay)
        #expect(server.orders.isEmpty, "a window the resend fixed is not ordered out")

        // A revealed window, or one AppKit has elsewhere, is not the guard's to compare.
        server.listed = FakeServer.onDisplay
        guardian.reveal()
        #expect(guardian.checkServer() == .notParked)
        guardian.conceal()
        window.origins = []
        window.setFrameOrigin(Self.relocated)
        #expect(guardian.checkServer() == .notParked)
        window.setFrameOrigin(Self.parked)
    }

    @Test("a window the window server keeps on a display after the resends is ordered out, and a display event orders it back in and checks again")
    func serverCopyStaysOnDisplay() async throws {
        let window = makeRecordingWindow()
        let guardian = ParkedWindowGuard(window: window, parkedOrigin: Self.parked)
        let server = FakeServer()
        server.install(on: guardian)
        server.listed = FakeServer.onDisplay
        for _ in 0..<ParkedWindowGuard.serverResends { #expect(guardian.checkServer() == .resent) }
        #expect(guardian.checkServer() == .orderedOut)
        #expect(server.orders == ["out"] && guardian.isOrderedOutOffDisplay && guardian.orderedOutCount == 1)
        #expect(guardian.serverResendCount == ParkedWindowGuard.serverResends)

        guardian.start()
        defer { guardian.stop() }
        server.listed = FakeServer.parked
        let looksBefore = server.looks
        NotificationCenter.default.post(name: NSApplication.didChangeScreenParametersNotification, object: NSApp)
        #expect(server.orders == ["out", "back"] && !guardian.isOrderedOutOffDisplay, "\(server.orders)")
        // The checks after the event find the window off every display twice and stop, resending nothing.
        #expect(await checksEnd(guardian), "the guard went on asking the window server")
        #expect(server.looks - looksBefore >= 2, "looks since the event: \(server.looks - looksBefore)")
        #expect(server.orders == ["out", "back"] && guardian.serverResendCount == ParkedWindowGuard.serverResends)
    }

    @Test("after start the guard asks the window server where the window is until it has listed it off every display twice, and resends meanwhile")
    func startChecksTheServer() async throws {
        let window = makeRecordingWindow()
        let guardian = ParkedWindowGuard(window: window, parkedOrigin: Self.parked)
        let server = FakeServer()
        server.install(on: guardian)
        server.listed = FakeServer.onDisplay
        server.resendMoves = true
        guardian.start()
        defer { guardian.stop() }
        #expect(guardian.isCheckingServer)
        // The first look comes a check interval after the start and finds the window on the display: one resend, after
        // which the server lists it off every display, twice, and the checks stop.
        #expect(await checksEnd(guardian), "the guard went on asking the window server")
        #expect(guardian.serverResendCount == 1 && window.origins.count == 2, "\(guardian.serverResendCount) resends, \(window.origins)")
        #expect(server.looks >= 3, "looks \(server.looks): one on the display, then two off it")
        #expect(server.orders.isEmpty && guardian.orderedOutCount == 0)
    }
}
