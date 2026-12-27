import AppKit
import ImageIO
import OffstageEngine
import SPIGuard
import UniformTypeIdentifiers
import WebKit

/// The screenshot tool's capture (ofs-5uz.11; docs/architecture.md, "The screenshot tool"): `WKWebView.takeSnapshot`,
/// public API. On macOS it is a software paint of the page in its web content process, so it needs no window: a hidden
/// tab is captured as it is hosted (spike 3: snapshots of suspended pages completed every time and were never blank). It is
/// the only capture path: no screen or window capture API is used for screenshots, and nothing is shown.
///
/// The image is one pixel per point of the web view (a CSS pixel at Offstage's page zoom of 1), in sRGB, whatever the
/// display's backing scale: WebKit paints at the size `snapshotWidth` asks for times its device scale, so the width asked
/// for is divided by that scale, and an image that still comes back another size or in another color space is drawn into
/// one of the exact size (`normalized`).
@MainActor
enum ScreenshotCapture {
    /// A CGImage handed between the main actor and the encoder. CGImage is immutable.
    struct Image: @unchecked Sendable {
        let cgImage: CGImage
    }

    /// What one capture produced, before Offstage adds what it knows about the page.
    struct Capture: Sendable {
        let png: Data
        let pixelWidth: Int
        let pixelHeight: Int
        /// The image WebKit returned, before `normalized`: its pixel size and whether it had to be redrawn.
        let paintedWidth: Int
        let paintedHeight: Int
        let redrawn: Bool
        /// Distinct colors among 64 sampled pixels: 1 means one flat color.
        let sampledColors: Int
        /// For each region asked about (`flatChecks`), whether it came out one flat color.
        let flatRegions: [Bool]
    }

    /// Paints `rect` (view points, whole numbers, inside the view's bounds) and encodes it as PNG; says for each of
    /// `flatChecks` (rectangles in the image's own points) whether it came out one flat color. The encoding and the pixel
    /// work run off the main actor.
    static func capture(_ webView: WKWebView, rect: CGRect, flatChecks: [CGRect] = [], timeout: Duration) async throws(EngineError) -> Capture {
        let width = Int(rect.width.rounded())
        let height = Int(rect.height.rounded())
        guard width > 0, height > 0 else { throw .invalidRequest("nothing to capture: the area has no size") }
        let image = try await snapshot(webView, rect: rect, snapshotWidth: rect.width / deviceScale(of: webView), timeout: timeout)
        let encoded = await Task.detached(priority: .userInitiated) { () -> Capture? in
            Self.encode(image, width: width, height: height, flatChecks: flatChecks)
        }.value
        guard let encoded else { throw .capabilityUnavailable("the screenshot could not be encoded as PNG") }
        return encoded
    }

    /// The scale WebKit paints a snapshot at: the window's backing scale, or with no window the main display's.
    static func deviceScale(of webView: WKWebView) -> CGFloat {
        let scale = webView.window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 1
        return scale > 0 ? scale : 1
    }

    /// `takeSnapshot` with a timeout. A snapshot of a suspended page wakes its process for the call (spike 3: 53 to 132
    /// ms on real sites).
    static func snapshot(_ webView: WKWebView, rect: CGRect, snapshotWidth: CGFloat?, timeout: Duration) async throws(EngineError) -> Image {
        let configuration = WKSnapshotConfiguration()
        configuration.rect = rect
        configuration.afterScreenUpdates = true
        if let snapshotWidth { configuration.snapshotWidth = NSNumber(value: Double(snapshotWidth)) }
        let result: Result<Image, EngineError>
        do {
            result = try await awaitCallback("screenshot", timeout: timeout) { done in
                webView.takeSnapshot(with: configuration) { image, error in
                    guard let image else {
                        done(.failure(.scriptFailed("WebKit took no screenshot: \(error?.localizedDescription ?? "no image and no error")")))
                        return
                    }
                    var proposed = CGRect(origin: .zero, size: image.size)
                    guard let cgImage = image.cgImage(forProposedRect: &proposed, context: nil, hints: nil) else {
                        done(.failure(.scriptFailed("WebKit's screenshot had no bitmap")))
                        return
                    }
                    done(.success(Image(cgImage: cgImage)))
                }
            }
        } catch {
            throw EngineError(error)
        }
        return try result.get()
    }

    // MARK: Off the main actor

    nonisolated static let sRGB = CGColorSpace(name: CGColorSpace.sRGB)!

    /// The image at exactly `width` x `height` pixels in sRGB (WebKit's own when it already is), encoded as PNG.
    nonisolated static func encode(_ image: Image, width: Int, height: Int, flatChecks: [CGRect] = []) -> Capture? {
        let painted = image.cgImage
        let (normal, redrawn) = normalized(painted, width: width, height: height)
        guard let normal, let png = pngData(of: normal) else { return nil }
        let pixels = RGBAPixels(normal)
        return Capture(png: png, pixelWidth: normal.width, pixelHeight: normal.height, paintedWidth: painted.width,
                       paintedHeight: painted.height, redrawn: redrawn, sampledColors: pixels.map { sampledColors(of: $0, in: nil) } ?? 0,
                       flatRegions: flatChecks.map { region in pixels.map { sampledColors(of: $0, in: region) == 1 } ?? false })
    }

    /// `image` itself when it is `width` x `height` and sRGB, else drawn into an sRGB bitmap of that size.
    nonisolated static func normalized(_ image: CGImage, width: Int, height: Int) -> (CGImage?, Bool) {
        if image.width == width, image.height == height, image.colorSpace?.name == CGColorSpace.sRGB { return (image, false) }
        guard let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0, space: sRGB,
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return (nil, true) }
        context.interpolationQuality = .high
        context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        return (context.makeImage(), true)
    }

    nonisolated static func pngData(of image: CGImage) -> Data? {
        let data = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(data, UTType.png.identifier as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImage(destination, image, nil)
        guard CGImageDestinationFinalize(destination) else { return nil }
        return data as Data
    }

    /// Distinct colors among an 8 x 8 grid of pixels over `region` (image points; nil: the whole image), its edge pixels
    /// left out where it is wide enough: 1 means one flat color.
    nonisolated static func sampledColors(of pixels: RGBAPixels, in region: CGRect?) -> Int {
        let whole = CGRect(x: 0, y: 0, width: pixels.width, height: pixels.height)
        var box = (region ?? whole).integral.intersection(whole)
        guard !box.isNull, box.width >= 1, box.height >= 1 else { return 0 }
        if region != nil, box.width > 4, box.height > 4 { box = box.insetBy(dx: 1, dy: 1) }
        let left = Int(box.minX), top = Int(box.minY), right = Int(box.maxX) - 1, bottom = Int(box.maxY) - 1
        var seen = Set<UInt32>()
        for row in 0..<8 {
            for column in 0..<8 {
                seen.insert(pixels.packed(x: left + (right - left) * column / 7, y: top + (bottom - top) * row / 7))
            }
        }
        return seen.count
    }
}

/// An image's pixels as 8-bit sRGB RGBA (premultiplied), top row first, for checks of what a capture holds.
struct RGBAPixels: Sendable {
    let width: Int
    let height: Int
    let bytes: [UInt8]

    init?(_ image: CGImage) {
        let width = image.width
        let height = image.height
        guard width > 0, height > 0 else { return nil }
        self.width = width
        self.height = height
        var buffer = [UInt8](repeating: 0, count: width * height * 4)
        let drawn = buffer.withUnsafeMutableBytes { raw -> Bool in
            guard let context = CGContext(data: raw.baseAddress, width: width, height: height, bitsPerComponent: 8,
                                          bytesPerRow: width * 4, space: ScreenshotCapture.sRGB,
                                          bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return false }
            context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
            return true
        }
        guard drawn else { return nil }
        bytes = buffer
    }

    init?(png: Data) {
        guard let source = CGImageSourceCreateWithData(png as CFData, nil),
              let image = CGImageSourceCreateImageAtIndex(source, 0, nil) else { return nil }
        self.init(image)
    }

    /// The pixel at (x, y), counted from the top left: red, green, blue, alpha.
    func rgba(x: Int, y: Int) -> (r: Int, g: Int, b: Int, a: Int) {
        let index = (min(max(y, 0), height - 1) * width + min(max(x, 0), width - 1)) * 4
        return (Int(bytes[index]), Int(bytes[index + 1]), Int(bytes[index + 2]), Int(bytes[index + 3]))
    }

    func packed(x: Int, y: Int) -> UInt32 {
        let (r, g, b, a) = rgba(x: x, y: y)
        return UInt32(r) << 24 | UInt32(g) << 16 | UInt32(b) << 8 | UInt32(a)
    }
}
