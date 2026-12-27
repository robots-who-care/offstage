import Foundation

// The screenshot tool's engine types (ofs-5uz.11; docs/architecture.md, "The screenshot tool").

/// What `BrowserEngine.screenshot` captures.
public enum ScreenshotTarget: Sendable, Equatable {
    /// The tab's viewport as the page is now.
    case viewport
    /// One element's box in the main frame's viewport (its frames' places included), cut to the viewport. The ref comes
    /// from a snapshot read and is resolved with the stale checks actions use; an element entirely outside the viewport is
    /// scrolled into view first.
    case element(ref: String)
}

/// A rectangle in CSS pixels.
public struct ScreenshotRect: Sendable, Equatable {
    public var x: Double
    public var y: Double
    public var width: Double
    public var height: Double

    public init(x: Double, y: Double, width: Double, height: Double) {
        self.x = x
        self.y = y
        self.width = width
        self.height = height
    }

    /// `width`x`height`, rounded to whole pixels.
    public var sizeText: String { "\(Int(width.rounded()))x\(Int(height.rounded()))" }
}

/// Content in the captured area that may be blank in the image though a person looking at the page would see something
/// there. WebKit's capture paints what the page holds, WebGL and video frames included (measured on macOS 27.3); what a
/// hidden page lacks is rendering: it loads no video and runs no animation frames. Found by Offstage's own script and the
/// image's pixels, never by page text.
public struct ScreenshotGap: Sendable, Equatable {
    public enum Kind: String, Sendable, Equatable {
        /// A `<video>` with no frame to show: a hidden page does not load video.
        case videoWithoutFrame = "video"
        /// A `<canvas>` that came out one flat color: a canvas the page draws in animation frames (most WebGL scenes and
        /// animated charts) stays empty while the page is hidden. Also a canvas the page left empty or filled with one
        /// color: Offstage cannot tell them apart without changing the page.
        case flatCanvas = "canvas"
    }

    public var kind: Kind
    /// Its part inside the captured area, in CSS pixels from the image's top-left corner.
    public var box: ScreenshotRect

    public init(kind: Kind, box: ScreenshotRect) {
        self.kind = kind
        self.box = box
    }
}

/// One capture: a PNG of the page's own pixels, and what Offstage knows about it. Never logged.
public struct Screenshot: Sendable, Equatable {
    /// The PNG file's bytes.
    public var png: Data
    public var pixelWidth: Int
    public var pixelHeight: Int
    /// The captured area in the main frame's viewport, in CSS pixels.
    public var area: ScreenshotRect
    /// The viewport's size, in CSS pixels.
    public var viewport: ScreenshotRect
    /// The element was scrolled into view before the capture (an element target entirely outside the viewport). The page
    /// can see that scroll.
    public var scrolledIntoView: Bool
    /// The element's box reached past the viewport (or a frame it is in), so the capture holds only its part inside.
    public var cutToViewport: Bool
    /// How the page was hosted when the capture was taken.
    public var hosting: HostingMode
    /// Videos and canvases in the captured area that may be blank in the image.
    public var possiblyBlank: [ScreenshotGap]
    /// Set when the hidden capture needed the page to render (a video with no frame, a flat canvas): what Offstage did.
    public var rendering: ScreenshotRendering?

    public init(png: Data, pixelWidth: Int, pixelHeight: Int, area: ScreenshotRect, viewport: ScreenshotRect,
                scrolledIntoView: Bool = false, cutToViewport: Bool = false, hosting: HostingMode = .hidden,
                possiblyBlank: [ScreenshotGap] = [], rendering: ScreenshotRendering? = nil) {
        self.png = png
        self.pixelWidth = pixelWidth
        self.pixelHeight = pixelHeight
        self.area = area
        self.viewport = viewport
        self.scrolledIntoView = scrolledIntoView
        self.cutToViewport = cutToViewport
        self.hosting = hosting
        self.possiblyBlank = possiblyBlank
        self.rendering = rendering
    }
}

/// What a screenshot did when the hidden capture of its area held something only a rendering page shows: a video with no
/// frame, or a canvas that came out one flat color (decision on ofs-1t4.7: a page goes live on demand for a screenshot
/// that needs rendering). The page went live in its session's parked window (alpha 0, off every display) for a second
/// capture, then back to hidden through the hosting switch, which replaces its view (a reload) so it can be suspended
/// again; when a replacement would lose something, the view is kept and the page will not be suspended.
public struct ScreenshotRendering: Sendable, Equatable {
    /// Videos in the area with no frame in the hidden capture.
    public var videos: Int
    /// Canvases in the area that came out one flat color in the hidden capture.
    public var canvases: Int
    /// The image was taken while the page rendered.
    public var capturedLive: Bool
    /// Why the page did not render for the capture, in Offstage's words; nil when it did.
    public var notRenderedReason: String?
    /// The tab's view was replaced afterwards, so the page was loaded again: what it held only in memory is gone and refs
    /// from earlier reads are stale.
    public var pageReloaded: Bool
    /// Why the page kept the view it rendered in (so it will not be suspended), in Offstage's words; nil when it did not.
    public var keptViewReason: String?
    /// The whole detour: to live, the capture, back to hidden.
    public var elapsedMilliseconds: Double

    public init(videos: Int, canvases: Int = 0, capturedLive: Bool, notRenderedReason: String? = nil, pageReloaded: Bool = false,
                keptViewReason: String? = nil, elapsedMilliseconds: Double) {
        self.videos = videos
        self.canvases = canvases
        self.capturedLive = capturedLive
        self.notRenderedReason = notRenderedReason
        self.pageReloaded = pageReloaded
        self.keptViewReason = keptViewReason
        self.elapsedMilliseconds = elapsedMilliseconds
    }
}
