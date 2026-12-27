import CoreGraphics
import Foundation

/// An sRGB colour, 8 bits per channel.
struct MarkerColor: Equatable, Sendable {
    let red: UInt8
    let green: UInt8
    let blue: UInt8

    /// The colour of `harness/fixtures/pages/marker.html`, the page scripts/hold-live.zsh opens in
    /// the held live session. The page's `<meta name="offstage-marker">` tag is where the colour is
    /// defined; `OffstageCaptureCheckTests` fails when this copy differs from it. A saturated pink
    /// that desktop content rarely shows, inside the sRGB gamut so colour management on a P3
    /// display gives it back unchanged.
    static let fixture = MarkerColor(red: 255, green: 0, blue: 200)

    var css: String { "rgb(\(red), \(green), \(blue))" }
}

/// When a pixel is the marker, and when a capture holds it.
struct MarkerRule: Equatable, Sendable {
    var color: MarkerColor = .fixture
    /// The largest difference per channel, in 8-bit sRGB levels, that still counts as the marker.
    /// It absorbs colour-management rounding (sRGB page, P3 display, sRGB analysis) and dithering.
    var tolerance: Int = 16
    /// Pixels more transparent than this never count. Colour is compared after undoing premultiplied
    /// alpha, so a faint copy of the page still counts: a window capture applies the window's alpha,
    /// and a page at alpha 0.3 (premultiplied alpha about 77) can be recovered by undoing it. From
    /// about alpha 12 up the rounding of premultiplication stays inside `tolerance` (at alpha 16 the
    /// marker comes back as (255, 0, 207)). The protected states measured so far are a failed capture
    /// or alpha exactly 0, so this floor causes no false fails.
    var minimumAlpha: Int = 16
    /// A window capture holds the marker from this many matching pixels. It shows only Offstage's
    /// own content, with no desktop around it, so a single pixel of the marker is the page.
    var minimumWindowPixels: Int = 1
    /// A display capture holds the marker from this many matching pixels: 100 pixels is a 5 x 5 point
    /// patch on a 2x display, far smaller than any piece of a page, and large enough that a few stray
    /// pixels of a similar pink elsewhere on the desktop do not count.
    var minimumDisplayPixels: Int = 100

    func windowHoldsMarker(_ tally: PixelTally) -> Bool { tally.markerPixels >= minimumWindowPixels }
    func displayHoldsMarker(_ tally: PixelTally) -> Bool { tally.markerPixels >= minimumDisplayPixels }

    /// Whether one premultiplied RGBA8 sRGB pixel is the marker colour.
    func matches(red: UInt8, green: UInt8, blue: UInt8, alpha: UInt8) -> Bool {
        let a = Int(alpha)
        guard a > 0, a >= minimumAlpha else { return false }
        func straight(_ channel: UInt8) -> Int { min(255, (Int(channel) * 255 + a / 2) / a) }
        return abs(straight(red) - Int(color.red)) <= tolerance
            && abs(straight(green) - Int(color.green)) <= tolerance
            && abs(straight(blue) - Int(color.blue)) <= tolerance
    }
}

/// What a capture held, as counts only: the image itself is never kept or written anywhere.
struct PixelTally: Equatable, Sendable {
    let width: Int
    let height: Int
    let markerPixels: Int
    /// Pixels with alpha 0.
    let transparentPixels: Int
    /// The share of pixels in the most common colour bin (5 bits per channel; all fully transparent
    /// pixels form one bin). Near 1 means the capture shows one flat colour: a blank capture.
    let dominantFraction: Double

    /// A capture whose most common colour covers at least this share is blank. A real desktop has a
    /// menu bar, a wallpaper and windows, so it stays well below.
    static let blankDominantFraction = 0.995

    var pixelCount: Int { width * height }
    var markerFraction: Double { pixelCount == 0 ? 0 : Double(markerPixels) / Double(pixelCount) }
    var transparentFraction: Double { pixelCount == 0 ? 0 : Double(transparentPixels) / Double(pixelCount) }

    /// No pixels, or one flat colour (fully transparent included) nearly everywhere.
    var isBlank: Bool { pixelCount == 0 || dominantFraction >= Self.blankDominantFraction }

    /// Counts the pixels of a premultiplied RGBA8 buffer (sRGB, `width * 4` bytes per row).
    init(rgba: UnsafeBufferPointer<UInt8>, width: Int, height: Int, rule: MarkerRule) {
        let count = max(0, min(width * height, rgba.count / 4))
        var marker = 0
        var transparent = 0
        let transparentBin = 1 << 15
        var bins = [Int](repeating: 0, count: transparentBin + 1)
        for index in 0..<count {
            let offset = index * 4
            let r = rgba[offset], g = rgba[offset + 1], b = rgba[offset + 2], a = rgba[offset + 3]
            if a == 0 {
                transparent += 1
                bins[transparentBin] += 1
                continue
            }
            bins[(Int(r >> 3) << 10) | (Int(g >> 3) << 5) | Int(b >> 3)] += 1
            if rule.matches(red: r, green: g, blue: b, alpha: a) { marker += 1 }
        }
        self.width = width
        self.height = height
        markerPixels = marker
        transparentPixels = transparent
        dominantFraction = count == 0 ? 0 : Double(bins.max() ?? 0) / Double(count)
    }

    init(rgba: [UInt8], width: Int, height: Int, rule: MarkerRule) {
        self = rgba.withUnsafeBufferPointer { PixelTally(rgba: $0, width: width, height: height, rule: rule) }
    }

    /// Draws the image into an sRGB RGBA8 buffer in memory (converting from whatever colour space
    /// it carries) and counts it. Nil when the image cannot be drawn.
    init?(image: CGImage, rule: MarkerRule) {
        let width = image.width, height = image.height
        guard width > 0, height > 0, let sRGB = CGColorSpace(name: CGColorSpace.sRGB) else { return nil }
        var buffer = [UInt8](repeating: 0, count: width * height * 4)
        let drew: Bool = buffer.withUnsafeMutableBytes { raw in
            guard let context = CGContext(
                data: raw.baseAddress, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
                space: sRGB, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
            else { return false }
            context.interpolationQuality = .none
            context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
            return true
        }
        guard drew else { return nil }
        self.init(rgba: buffer, width: width, height: height, rule: rule)
    }

    /// "2940x1912: marker 0 (0.0000%), transparent 0.0%, most common colour 41.2%"
    var summary: String {
        String(format: "%dx%d: marker %d (%.4f%%), transparent %.1f%%, most common colour %.1f%%",
               width, height, markerPixels, markerFraction * 100, transparentFraction * 100, dominantFraction * 100)
    }
}
