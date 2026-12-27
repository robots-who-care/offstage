import AppKit
import SPIGuard
import WebKit
import WebKitEngine

/// Where a probe session's web view is right now.
enum Placement: String {
    /// In no window.
    case windowless
    /// In the session's own borderless window, parked beyond every display.
    case offscreen
    /// In the same window, moved onto the main display for the user (spike 10's reveal).
    case visible
    /// Hosted by the engine's live mode (config c). The probe does not move it.
    case engineLive = "engine-live"

    init(argument: String) throws(ProbeError) {
        switch argument {
        case "windowless": self = .windowless
        case "offscreen": self = .offscreen
        case "visible": self = .visible
        default: throw .invalid("--to must be windowless, offscreen or visible, not \(argument)")
        }
    }
}

/// The window behind the offscreen and visible placements. It refuses picker child windows
/// while the session is hidden (it is the product's `HostWindow`), and takes key focus only
/// while revealed, or for the instant of an NSEvent click.
final class ProbeHostWindow: NativePopupSuppression.HostWindow {
    var acceptsKeyFocus = false
    override var canBecomeKey: Bool { acceptsKeyFocus }
    override var canBecomeMain: Bool { acceptsKeyFocus }
}

/// Moves one web view between no window, a parked window and the user's display, keeping the
/// same window throughout, as the session window of ofs-ml8.2 would.
@MainActor
final class WindowParking {
    /// As `TabHost`: far enough left and down to clear any realistic display arrangement.
    static let parkingOrigin = NSPoint(x: -30_000, y: -30_000)

    private(set) var window: ProbeHostWindow?
    private(set) var isShown = false
    /// The web view's size when it was first parked; restored whenever it leaves the display.
    private var contentSize = CGSize(width: 1280, height: 800)

    /// Parks `webView` offscreen: in a new window, or by hiding the shown one. Occlusion
    /// detection applies only to a new window; off makes the parked page render (live).
    func park(_ webView: WKWebView, occlusionDetection: Bool) {
        if let window {
            if isShown { hide(window, webView) }
            return
        }
        contentSize = webView.frame.size
        let window = ProbeHostWindow(contentRect: CGRect(origin: Self.parkingOrigin, size: contentSize),
                                     styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        HostWindowPolicy.apply(to: window)
        window.contentView = webView
        if !occlusionDetection { try? SPIWebView(webView).setOcclusionDetectionEnabled(false) }
        window.alphaValue = 0
        window.ignoresMouseEvents = true
        window.orderBack(nil)
        window.setFrameOrigin(Self.parkingOrigin)
        self.window = window
    }

    /// Moves the parked window onto the main display, titled, and lets native pickers through.
    /// It is ordered front without activating the app; the user's click activates it.
    func show(_ webView: WKWebView, title: String) throws(ProbeError) {
        if window == nil { park(webView, occlusionDetection: true) }
        guard let window, let screen = NSScreen.main else { throw .refused("no main display to reveal on") }
        window.alphaValue = 1
        window.ignoresMouseEvents = false
        window.styleMask = [.titled, .resizable, .miniaturizable]
        window.title = title
        window.acceptsKeyFocus = true
        NativePopupSuppression.setRevealed(true, for: webView)
        window.setFrame(Self.centeredFrame(for: window, contentSize: contentSize, in: screen.visibleFrame), display: true)
        window.orderFrontRegardless()
        isShown = true
    }

    /// Takes `webView` out of its window and closes the window.
    func unpark(_ webView: WKWebView) {
        guard let window else { return }
        if isShown { hide(window, webView) }
        window.contentView = nil
        webView.removeFromSuperview()
        webView.frame = CGRect(origin: .zero, size: contentSize)
        window.close()
        self.window = nil
    }

    /// Puts a parked window back at the parking origin; a display change can move it.
    func repark() {
        guard let window, !isShown else { return }
        window.alphaValue = 0
        window.ignoresMouseEvents = true
        window.setFrameOrigin(Self.parkingOrigin)
    }

    private func hide(_ window: ProbeHostWindow, _ webView: WKWebView) {
        NativePopupSuppression.setRevealed(false, for: webView)
        window.acceptsKeyFocus = false
        window.alphaValue = 0
        window.ignoresMouseEvents = true
        window.styleMask = [.borderless]
        window.setFrame(CGRect(origin: Self.parkingOrigin, size: contentSize), display: false)
        window.orderBack(nil)
        window.setFrameOrigin(Self.parkingOrigin)
        isShown = false
    }

    /// The window frame for `contentSize`, shrunk to fit `visibleFrame` and centered in it.
    private static func centeredFrame(for window: NSWindow, contentSize: CGSize, in visibleFrame: CGRect) -> CGRect {
        var frame = window.frameRect(forContentRect: CGRect(origin: .zero, size: contentSize))
        frame.size.width = min(frame.width, visibleFrame.width)
        frame.size.height = min(frame.height, visibleFrame.height)
        frame.origin.x = visibleFrame.midX - frame.width / 2
        frame.origin.y = visibleFrame.midY - frame.height / 2
        return frame
    }
}
