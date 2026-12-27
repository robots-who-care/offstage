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
}
