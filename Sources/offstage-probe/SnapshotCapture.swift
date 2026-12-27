import AppKit
import SPIGuard
import WebKit

/// `takeSnapshot` with a timeout, encoded as PNG, with a check for an all-one-color image.
@MainActor
enum SnapshotCapture {
    struct Outcome: Sendable {
        var completed = false
        var png: Data?
        var width = 0
        var height = 0
        /// Distinct colors among 64 sampled pixels; 1 means a blank image.
        var distinctSampleColors = 0
        var error: String?
    }

    static func take(_ webView: WKWebView, afterScreenUpdates: Bool, timeout: Duration) async -> Outcome {
        let configuration = WKSnapshotConfiguration()
        configuration.afterScreenUpdates = afterScreenUpdates
        do {
            return try await awaitCallback("snapshot", timeout: timeout) { done in
                webView.takeSnapshot(with: configuration) { image, error in
                    done(encode(image, error))
                }
            }
        } catch {
            return Outcome(error: "no completion within \(timeout)")
        }
    }

    private static func encode(_ image: NSImage?, _ error: (any Error)?) -> Outcome {
        guard let image else { return Outcome(completed: true, error: error?.localizedDescription ?? "no image and no error") }
        guard let tiff = image.tiffRepresentation, let bitmap = NSBitmapImageRep(data: tiff),
              let png = bitmap.representation(using: .png, properties: [:]) else {
            return Outcome(completed: true, error: "the image could not be encoded as PNG")
        }
        return Outcome(completed: true, png: png, width: bitmap.pixelsWide, height: bitmap.pixelsHigh,
                       distinctSampleColors: distinctColors(in: bitmap))
    }

    private static func distinctColors(in bitmap: NSBitmapImageRep) -> Int {
        var seen = Set<String>()
        for row in 0..<8 {
            for column in 0..<8 {
                let x = (bitmap.pixelsWide - 1) * column / 7
                let y = (bitmap.pixelsHigh - 1) * row / 7
                guard let color = bitmap.colorAt(x: x, y: y)?.usingColorSpace(.sRGB) else { continue }
                seen.insert(String(format: "%.2f %.2f %.2f %.2f", color.redComponent, color.greenComponent,
                                   color.blueComponent, color.alphaComponent))
            }
        }
        return seen.count
    }
}
