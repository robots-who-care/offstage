import CoreGraphics
import Foundation
import Testing

@testable import offstage_capture_check

/// Pixel buffers and images are built in memory; nothing here captures the screen.
@Suite("Marker pixels")
struct MarkerPixelTests {
    static let rule = MarkerRule()

    /// `harness/fixtures/pages/marker.html`, found from this file's location.
    static let markerPage = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        .appendingPathComponent("harness/fixtures/pages/marker.html")

    /// A premultiplied RGBA8 buffer of one colour, with an optional square patch of another at the origin.
    static func buffer(width: Int, height: Int, fill: [UInt8], patch: (side: Int, rgba: [UInt8])? = nil) -> [UInt8] {
        var pixels = [UInt8](repeating: 0, count: width * height * 4)
        for y in 0..<height {
            for x in 0..<width {
                let rgba = patch.map { x < $0.side && y < $0.side ? $0.rgba : fill } ?? fill
                pixels.replaceSubrange((y * width + x) * 4..<(y * width + x) * 4 + 4, with: rgba)
            }
        }
        return pixels
    }

    static let marker: [UInt8] = [255, 0, 200, 255]
    static let grey: [UInt8] = [128, 128, 128, 255]

    @Test("the marker page and the check agree on one colour, and the page shows nothing else")
    func markerPageMatchesTheCheck() throws {
        let html = try String(contentsOf: Self.markerPage, encoding: .utf8)
        let meta = try #require(html.firstMatch(of: /<meta name="offstage-marker" content="(\d+),(\d+),(\d+)">/))
        let fromMeta = try MarkerColor(red: #require(UInt8(meta.1)), green: #require(UInt8(meta.2)), blue: #require(UInt8(meta.3)))
        #expect(fromMeta == MarkerColor.fixture)
        let background = try #require(html.firstMatch(of: /background:rgb\((\d+),(\d+),(\d+)\)/))
        #expect("\(background.1),\(background.2),\(background.3)" == "\(meta.1),\(meta.2),\(meta.3)")
        #expect(html.contains("<body></body>"), "the marker page must have no text")
        #expect(html.contains("margin:0"))
        #expect(MarkerColor.fixture.css == "rgb(255, 0, 200)")
    }

    @Test("a pixel is the marker within the tolerance, at enough alpha, after undoing premultiplication")
    func classification() {
        let rule = Self.rule
        #expect(rule.matches(red: 255, green: 0, blue: 200, alpha: 255))
        #expect(rule.matches(red: 239, green: 16, blue: 216, alpha: 255))
        #expect(!rule.matches(red: 238, green: 0, blue: 200, alpha: 255))
        #expect(!rule.matches(red: 255, green: 17, blue: 200, alpha: 255))
        #expect(!rule.matches(red: 255, green: 0, blue: 183, alpha: 255))
        // A half-transparent copy of the page, premultiplied: still the marker.
        #expect(rule.matches(red: 200, green: 0, blue: 157, alpha: 200))
        // Pixels below the alpha floor, and fully transparent ones, never count.
        #expect(!rule.matches(red: 15, green: 0, blue: 12, alpha: 15))
        #expect(!rule.matches(red: 0, green: 0, blue: 0, alpha: 0))
        // Look-alikes a desktop might show.
        #expect(!rule.matches(red: 255, green: 0, blue: 255, alpha: 255))  // magenta
        #expect(!rule.matches(red: 255, green: 64, blue: 129, alpha: 255))  // pink
        #expect(!rule.matches(red: 128, green: 128, blue: 128, alpha: 255))
    }

    /// The marker as a window capture returns it at window alpha `alpha`: premultiplied, rounded.
    static func premultipliedMarker(alpha: Int) -> [UInt8] {
        [255, 0, 200].map { UInt8((Int($0) * alpha + 127) / 255) } + [UInt8(alpha)]
    }

    @Test("a faint copy of the page still counts: premultiplied marker pixels at alpha 16, 32 and 77",
          arguments: [16, 32, 77])
    func faintCopies(alpha: Int) {
        let pixel = Self.premultipliedMarker(alpha: alpha)
        #expect(Self.rule.matches(red: pixel[0], green: pixel[1], blue: pixel[2], alpha: pixel[3]), "\(pixel)")
        let faint = PixelTally(rgba: Self.buffer(width: 20, height: 20, fill: pixel), width: 20, height: 20, rule: Self.rule)
        #expect(faint.markerPixels == 400)
        #expect(Self.rule.windowHoldsMarker(faint))
        // A faint grey window at the same alpha is not the marker.
        let grey = [128, 128, 128].map { UInt8(($0 * alpha + 127) / 255) } + [UInt8(alpha)]
        #expect(!Self.rule.matches(red: grey[0], green: grey[1], blue: grey[2], alpha: grey[3]))
    }

    @Test("a display capture holds the marker from 100 matching pixels")
    func displayThreshold() {
        let below = PixelTally(rgba: Self.buffer(width: 100, height: 100, fill: Self.grey, patch: (9, Self.marker)), width: 100, height: 100, rule: Self.rule)
        #expect(below.markerPixels == 81)
        #expect(!Self.rule.displayHoldsMarker(below))
        let at = PixelTally(rgba: Self.buffer(width: 100, height: 100, fill: Self.grey, patch: (10, Self.marker)), width: 100, height: 100, rule: Self.rule)
        #expect(at.markerPixels == 100)
        #expect(Self.rule.displayHoldsMarker(at))
        #expect(abs(at.markerFraction - 0.01) < 1e-9)
        let full = PixelTally(rgba: Self.buffer(width: 20, height: 20, fill: Self.marker), width: 20, height: 20, rule: Self.rule)
        #expect(full.markerPixels == 400)
        #expect(Self.rule.displayHoldsMarker(full))
    }

    @Test("a window capture holds the marker from a single matching pixel")
    func windowThreshold() {
        let none = PixelTally(rgba: Self.buffer(width: 50, height: 50, fill: [0, 0, 0, 0]), width: 50, height: 50, rule: Self.rule)
        #expect(!Self.rule.windowHoldsMarker(none))
        let one = PixelTally(rgba: Self.buffer(width: 50, height: 50, fill: [0, 0, 0, 0], patch: (1, Self.marker)), width: 50, height: 50, rule: Self.rule)
        #expect(one.markerPixels == 1)
        #expect(Self.rule.windowHoldsMarker(one))
        #expect(!Self.rule.displayHoldsMarker(one))
        let few = PixelTally(rgba: Self.buffer(width: 50, height: 50, fill: Self.grey, patch: (3, Self.marker)), width: 50, height: 50, rule: Self.rule)
        #expect(few.markerPixels == 9)
        #expect(Self.rule.windowHoldsMarker(few))
    }

    @Test("blank: no pixels, all transparent, or one flat colour nearly everywhere")
    func blank() {
        let transparent = PixelTally(rgba: Self.buffer(width: 40, height: 40, fill: [0, 0, 0, 0]), width: 40, height: 40, rule: Self.rule)
        #expect(transparent.isBlank)
        #expect(transparent.transparentFraction == 1)
        #expect(transparent.markerPixels == 0)
        let black = PixelTally(rgba: Self.buffer(width: 40, height: 40, fill: [0, 0, 0, 255]), width: 40, height: 40, rule: Self.rule)
        #expect(black.isBlank)
        // Dithering inside one colour bin is still flat.
        var dithered = Self.buffer(width: 40, height: 40, fill: [64, 64, 64, 255])
        for index in stride(from: 0, to: dithered.count, by: 8) { dithered[index] = 66 }
        #expect(PixelTally(rgba: dithered, width: 40, height: 40, rule: Self.rule).isBlank)
        // A desktop-like image: a wallpaper and a menu bar.
        let desktop = PixelTally(rgba: Self.buffer(width: 100, height: 100, fill: [20, 60, 140, 255], patch: (30, [235, 235, 235, 255])), width: 100, height: 100, rule: Self.rule)
        #expect(!desktop.isBlank)
        #expect(abs(desktop.dominantFraction - 0.91) < 1e-9)
        #expect(PixelTally(rgba: [], width: 0, height: 0, rule: Self.rule).isBlank)
    }

    @Test("images are converted to sRGB before counting: a P3 rendering of the marker still counts")
    func imagesAreColourManaged() throws {
        let sRGB = try #require(CGColorSpace(name: CGColorSpace.sRGB))
        let p3 = try #require(CGColorSpace(name: CGColorSpace.displayP3))
        let markerColor = try #require(CGColor(colorSpace: sRGB, components: [1, 0, 200.0 / 255, 1]))
        for space in [sRGB, p3] {
            let image = try Self.image(width: 64, height: 48, space: space) { $0.setFillColor(markerColor); $0.fill(CGRect(x: 0, y: 0, width: 64, height: 48)) }
            let tally = try #require(PixelTally(image: image, rule: Self.rule))
            #expect(tally.width == 64 && tally.height == 48)
            #expect(tally.markerPixels == 64 * 48, "space \(space.name.map { $0 as String } ?? "?")")
        }
        let clear = try Self.image(width: 32, height: 32, space: sRGB) { $0.clear(CGRect(x: 0, y: 0, width: 32, height: 32)) }
        let tally = try #require(PixelTally(image: clear, rule: Self.rule))
        #expect(tally.transparentFraction == 1)
        #expect(!Self.rule.windowHoldsMarker(tally))
    }

    static func image(width: Int, height: Int, space: CGColorSpace, draw: (CGContext) -> Void) throws -> CGImage {
        let context = try #require(CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                                             space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        draw(context)
        return try #require(context.makeImage())
    }
}
