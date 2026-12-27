import AppKit
import WebKit

/// Where a session's web view lives while the agent drives it.
enum HostingMode: String, CaseIterable {
    /// Control: an ordinary titled window on screen. The user can see it.
    case visible
    /// On screen but fully transparent and click-through.
    case transparent
    /// Ordered in, but positioned beyond every display.
    case offscreen
    /// As `offscreen`, with WebKit's window occlusion detection turned off (SPI).
    case offscreenNoOcclusion = "offscreen-noocclusion"
    /// Created but never ordered in.
    case orderedOut = "orderedout"
    /// As `orderedOut`, with occlusion detection turned off (SPI).
    case orderedOutNoOcclusion = "orderedout-noocclusion"
    /// The web view is in no window at all.
    case windowless

    var disablesOcclusionDetection: Bool {
        self == .offscreenNoOcclusion || self == .orderedOutNoOcclusion
    }

    var hasWindow: Bool { self != .windowless }
}

/// A window that can become key even when borderless, which WebDriver-style
/// input needs.
final class HostWindow: NSWindow {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { true }
}

let viewportSize = NSSize(width: 800, height: 600)

/// Far enough left and down to clear any realistic display arrangement.
private let farOffscreenOrigin = NSPoint(x: -30_000, y: -30_000)

/// Creates the window for `mode`, puts `webView` in it and orders it as the
/// mode requires. Returns nil for `.windowless`.
@MainActor
func makeHostWindow(for mode: HostingMode, containing webView: WKWebView) -> HostWindow? {
    guard mode.hasWindow else {
        webView.frame = NSRect(origin: .zero, size: viewportSize)
        return nil
    }
    let styleMask: NSWindow.StyleMask = mode == .visible ? [.titled] : [.borderless]
    let window = HostWindow(
        contentRect: NSRect(origin: onScreenOrigin(), size: viewportSize),
        styleMask: styleMask,
        backing: .buffered,
        defer: false
    )
    window.isReleasedWhenClosed = false
    window.title = "Offstage gate host window"
    window.contentView = webView
    order(window, for: mode)
    return window
}

@MainActor
private func order(_ window: HostWindow, for mode: HostingMode) {
    switch mode {
    case .visible:
        window.orderFrontRegardless()
    case .transparent:
        window.alphaValue = 0
        window.ignoresMouseEvents = true
        window.orderFrontRegardless()
    case .offscreen, .offscreenNoOcclusion:
        // Parked windows are transparent and click-through, as the product's (ofs-8j0).
        window.alphaValue = 0
        window.ignoresMouseEvents = true
        window.setFrameOrigin(farOffscreenOrigin)
        window.orderFrontRegardless()
        // Ordering in can constrain the frame; put it back if it moved.
        window.setFrameOrigin(farOffscreenOrigin)
    case .orderedOut, .orderedOutNoOcclusion, .windowless:
        break
    }
}

@MainActor
private func onScreenOrigin() -> NSPoint {
    let visibleFrame = NSScreen.main?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
    return NSPoint(x: visibleFrame.minX + 40, y: visibleFrame.minY + 40)
}

/// Takes the web view out of its window and closes the window.
@MainActor
func tearDown(window: HostWindow?, webView: WKWebView) {
    webView.removeFromSuperview()
    window?.orderOut(nil)
    window?.contentView = nil
    window?.close()
}
