import CoreGraphics
import Foundation
import OffstageEngine
import WebKit

/// What to capture, worked out from the target before the first capture and kept for a second one.
struct ScreenshotArea: Equatable, Sendable {
    /// In the main frame's viewport, CSS pixels: the captured area, whole view points.
    let area: CGRect
    /// The same in the web view's points (`takeSnapshot`'s rectangle).
    let viewRect: CGRect
    let viewport: CGRect
    let scrolled: Bool
    let cut: Bool
}

/// One capture of the tab as it was hosted at the time, with the videos and canvases in it.
struct ScreenshotPass: Sendable {
    let area: ScreenshotArea
    let capture: ScreenshotCapture.Capture
    /// Videos and canvases with a part inside the captured area.
    let media: [ScreenshotMediaItem]
    let hosting: HostingMode

    /// Videos in the area that only a rendering page can show (`ScreenshotMediaItem.needsRendering`).
    var videosNeedingRendering: Int { media.filter(\.needsRendering).count }

    /// Canvases in the area that came out one flat color: a canvas drawn in animation frames is empty while the page is
    /// hidden (measured: WebGL and 2D alike), and so is one the page has not drawn yet.
    var flatCanvases: Int { zip(media, capture.flatRegions).filter { $0.kind == .canvas && $1 }.count }

    /// What may be blank in the image, in its own coordinates: videos with no frame, and, in a hidden capture, canvases
    /// that came out one flat color (`ScreenshotCapture.Capture.flatRegions`). A flat canvas in a live capture is what
    /// the rendering page shows.
    var gaps: [ScreenshotGap] {
        let origin = area.area.origin
        return zip(media, capture.flatRegions).compactMap { item, flat in
            let box = ScreenshotRect(item.box.offsetBy(dx: -origin.x, dy: -origin.y))
            switch item.kind {
            case .video: return item.hasFrame ? nil : ScreenshotGap(kind: .videoWithoutFrame, box: box)
            case .canvas: return flat && hosting == .hidden ? ScreenshotGap(kind: .flatCanvas, box: box) : nil
            }
        }
    }
}

extension WebKitTab {
    /// The area `target` names on this tab now: the viewport, or an element's box (`ReaderBridge.elementBox`: the ref
    /// resolved as actions resolve it, frames mapped, cut to the viewport, scrolled into view first when no part of it is
    /// in view), rounded out to whole view points.
    func screenshotArea(_ target: ScreenshotTarget, timeout: Duration) async throws(EngineError) -> ScreenshotArea {
        let scale = max(webView.pageZoom * webView.magnification, 0.01)
        let viewport = CGRect(x: 0, y: 0, width: webView.bounds.width / scale, height: webView.bounds.height / scale)
        var area = viewport
        var scrolled = false
        var cut = false
        if case .element(let ref) = target {
            let box = try await reader.elementBox(ref, viewport: viewport.size, timeout: timeout)
            area = box.visible
            scrolled = box.scrolled
            cut = box.isCut
        }
        // Whole points inside the view: WebKit paints the enclosing whole rectangle anyway.
        let viewRect = CGRect(x: area.minX * scale, y: area.minY * scale, width: area.width * scale, height: area.height * scale)
            .integral.intersection(webView.bounds)
        guard !viewRect.isNull, viewRect.width >= 1, viewRect.height >= 1 else {
            throw .invalidRequest("nothing to capture: the area inside the viewport has no size")
        }
        let captured = CGRect(x: viewRect.minX / scale, y: viewRect.minY / scale, width: viewRect.width / scale,
                              height: viewRect.height / scale)
        return ScreenshotArea(area: captured, viewRect: viewRect, viewport: viewport, scrolled: scrolled, cut: cut)
    }

    /// Captures `area` as the tab is hosted now (`ScreenshotCapture`), after listing the videos and canvases in it. With
    /// `videoWait`, first waits up to that long for every video in the area that wants to play to have a frame (a page
    /// that just started rendering is loading them). Runs inside `WebKitSession.whileUnblocked`, like every call that
    /// needs the page.
    func screenshotPass(_ area: ScreenshotArea, videoWait: Duration = .zero, timeout: Duration) async throws(EngineError) -> ScreenshotPass {
        let deadline = ContinuousClock.now + timeout
        func remaining() throws(EngineError) -> Duration {
            let left = ContinuousClock.now.duration(to: deadline)
            guard left > .zero else { throw .timedOut(operation: "taking the screenshot") }
            return left
        }
        let scanLimit = min(Self.mediaScanLimit, timeout / 2)
        var media = await mediaInside(area, timeout: scanLimit)
        let waitUntil = min(ContinuousClock.now + videoWait, deadline - .seconds(1))
        while media.contains(where: \.needsRendering), ContinuousClock.now < waitUntil {
            try? await Task.sleep(for: .milliseconds(100))
            media = await mediaInside(area, timeout: scanLimit)
        }
        if let probe = screenshotProbe { await probe(.beforeCapture) }
        // CSS pixels to the image's points (one per view point): the same at a page zoom of 1.
        let scale = area.viewRect.width / max(area.area.width, 1)
        let regions = media.map { item in
            let box = item.box.offsetBy(dx: -area.area.minX, dy: -area.area.minY)
            return CGRect(x: box.minX * scale, y: box.minY * scale, width: box.width * scale, height: box.height * scale)
        }
        let capture = try await ScreenshotCapture.capture(webView, rect: area.viewRect, flatChecks: regions, timeout: try remaining())
        if let probe = screenshotProbe { await probe(.captured) }
        return ScreenshotPass(area: area, capture: capture, media: media, hosting: hostingMode)
    }

    /// How long the scan for videos and canvases may take: it is advice for the reply.
    static let mediaScanLimit: Duration = .seconds(3)

    private func mediaInside(_ area: ScreenshotArea, timeout: Duration) async -> [ScreenshotMediaItem] {
        await reader.media(viewport: area.viewport.size, timeout: timeout).compactMap { item in
            let box = item.box.intersection(area.area)
            guard ReaderBridge.hasArea(box) else { return nil }
            return ScreenshotMediaItem(kind: item.kind, box: box, wantsToPlay: item.wantsToPlay, hasFrame: item.hasFrame)
        }
    }
}

/// Points in a screenshot where a test can act (`WebKitTab.screenshotProbe`).
enum ScreenshotStage: Equatable, Sendable {
    /// The area and the media in it are known; `takeSnapshot` follows.
    case beforeCapture
    /// WebKit has returned the image; the engine's fill-lock check follows.
    case captured
}

extension ScreenshotRect {
    init(_ rect: CGRect) {
        self.init(x: Double(rect.minX), y: Double(rect.minY), width: Double(rect.width), height: Double(rect.height))
    }
}
