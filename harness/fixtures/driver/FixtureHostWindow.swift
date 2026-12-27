import AppKit
import WebKit

/// Offscreen cases are hosted in the product's `NativePopupSuppression.HostWindow`, so the suite
/// proves that it refuses picker child windows. It keeps spike 1's `HostWindow` traits (it can
/// become key and main, which NSEvent input needs).
final class FixtureHostWindow: NativePopupSuppression.HostWindow {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { true }
}

/// Far enough left and down to clear any realistic display arrangement (as spike 1).
private let fixtureOffscreenOrigin = NSPoint(x: -30_000, y: -30_000)

/// Spike 1's `makeHostWindow`, except that the offscreen modes use `FixtureHostWindow`.
@MainActor
func makeFixtureHostWindow(for mode: HostingMode, containing webView: WKWebView) -> NSWindow? {
    guard mode == .offscreen || mode == .offscreenNoOcclusion else {
        return makeHostWindow(for: mode, containing: webView)
    }
    let window = FixtureHostWindow(contentRect: NSRect(origin: .zero, size: viewportSize),
                                   styleMask: [.borderless], backing: .buffered, defer: false)
    window.isReleasedWhenClosed = false
    // Without this, closing an ordered-in window runs the close animation, which keeps the
    // window server's window listed (800x600 near -30000, marked on screen) after the NSWindow
    // is deallocated. One leaked window per case; page loads hung after 63 (ofs-bls).
    window.animationBehavior = .none
    window.contentView = webView
    window.setFrameOrigin(fixtureOffscreenOrigin)
    window.orderFrontRegardless()
    // Ordering in can constrain the frame; put it back if it moved.
    window.setFrameOrigin(fixtureOffscreenOrigin)
    return window
}

/// Takes the web view out of its window and closes the window.
@MainActor
func tearDownFixtureWindow(_ window: NSWindow?, webView: WKWebView) {
    webView.stopLoading()
    webView.navigationDelegate = nil
    webView.uiDelegate = nil
    window?.contentView = nil
    webView.removeFromSuperview()
    window?.orderOut(nil)
    window?.close()
}
