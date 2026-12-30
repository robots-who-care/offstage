import Foundation
import OffstageEngine

// The screenshot tool's capture (ofs-5uz.11; docs/architecture.md, "The screenshot tool").
//
// A capture is `takeSnapshot` on the tab's view as it is hosted: hidden by default, with no window (spike 3; measured
// again on macOS 27.3 by ScreenshotTests: a hidden capture holds the page's blocks, 2D canvases and WebGL canvases the page
// drew, and a change made after the page's process was suspended). A hidden page lacks rendering: it loads no video,
// runs no animation frames and holds CSS animations at their start. So when the hidden capture of the area holds a video
// with no frame (`ScreenshotMediaItem.needsRendering`) or a canvas that came out one flat color
// (`ScreenshotPass.flatCanvases`), and the tab is hidden, the page goes live on demand (decision on ofs-1t4.7): the
// hosting switch moves it into the session's parked window (alpha 0, off every display), a second capture waits up to
// `screenshotVideoWait` for those videos to have a frame, and the switch takes the page back to hidden, which replaces
// its view so it can be suspended again (a reload) or keeps it with the reason. A WebGL canvas cannot be told apart
// without asking it for a context, which would change the page, so the flat-canvas test stands in for it; it also
// catches a canvas the page left empty or filled with one color, which costs a needless detour. Canvases stay a trigger
// until the user rules on it (docs/architecture.md, "Canvases as a trigger"); videos alone is `videos > 0` below.

extension WebKitSession {
    /// How long a page that went live for a screenshot gets for its videos to have a frame before the capture.
    static let screenshotVideoWait: Duration = .seconds(3)

    /// The screenshot of `tab`. `rendersOnDemand` false keeps every capture hidden (tests; the product renders).
    func screenshot(_ target: ScreenshotTarget, of tab: WebKitTab, rendersOnDemand: Bool,
                    timeout: Duration) async throws(EngineError) -> Screenshot {
        let deadline = ContinuousClock.now + timeout
        func remaining() throws(EngineError) -> Duration {
            let left = ContinuousClock.now.duration(to: deadline)
            guard left > .zero else { throw .timedOut(operation: "taking the screenshot") }
            return left
        }
        let first = try await whileUnblocked(tab, observesOnly: true) { () async throws(EngineError) -> ScreenshotPass in
            let area = try await tab.screenshotArea(target, timeout: try remaining())
            return try await tab.screenshotPass(area, timeout: try remaining())
        }
        let videos = first.videosNeedingRendering
        let canvases = first.flatCanvases
        guard rendersOnDemand, videos + canvases > 0, tab.hostingMode == .hidden else { return first.screenshot() }
        guard hostingMode == .hidden else {
            return first.screenshot(rendering: ScreenshotRendering(
                videos: videos, canvases: canvases, capturedLive: false,
                notRenderedReason: "another tab of this session is live, and a session renders one page at a time", elapsedMilliseconds: 0))
        }
        return await renderedScreenshot(of: tab, first: first, videos: videos, canvases: canvases, deadline: deadline)
    }

    /// The live detour: to live, a capture once the videos have a frame, back to hidden. Never throws: what went wrong is
    /// in the rendering report, and the hidden capture stands in for a live one that failed.
    private func renderedScreenshot(of tab: WebKitTab, first: ScreenshotPass, videos: Int, canvases: Int,
                                    deadline: ContinuousClock.Instant) async -> Screenshot {
        let started = ContinuousClock.now
        var live: ScreenshotPass?
        var notRendered: String?
        var reloaded = false
        do throws(EngineError) {
            let reports = try await switchHosting(.live, of: tab)
            reports.forEach(keepAutomaticSwitch)
            let toLive = reports.last
            switch (toLive?.to, toLive?.method) {
            case (.live?, .inPlace?):
                let left = ContinuousClock.now.duration(to: deadline)
                do throws(EngineError) {
                    guard left > .seconds(1) else { throw .timedOut(operation: "the screenshot while the page rendered") }
                    live = try await whileUnblocked(tab, observesOnly: true) { () async throws(EngineError) -> ScreenshotPass in
                        try await tab.screenshotPass(first.area, videoWait: videos > 0 ? Self.screenshotVideoWait : .zero, timeout: left)
                    }
                } catch {
                    notRendered = "the capture while it rendered failed (\(error.description))"
                }
            case (.live?, _):
                // In place it did not render, so the switch gave it a new view, which loaded the page again: a capture now
                // would not be of the page the agent read.
                reloaded = true
                notRendered = "it did not render in place, and the view made for it loaded the page again"
            default:
                notRendered = "it did not go live (\(toLive?.reason ?? "the switch moved nothing"))"
            }
        } catch {
            notRendered = "it could not go live (\(error.description))"
        }
        var kept: String?
        if tab.hostingMode == .live {
            do throws(EngineError) {
                let reports = try await switchHosting(.hidden, of: tab)
                reports.forEach(keepAutomaticSwitch)
                if let back = reports.last {
                    reloaded = reloaded || back.method == .replaced
                    if !back.willSuspend, !tab.isClosed {
                        kept = back.reason ?? "the view it rendered in stays, so the page will not be suspended"
                    }
                }
            } catch {
                kept = "the switch back to hidden was refused (\(error.description))"
            }
        }
        let rendering = ScreenshotRendering(videos: videos, canvases: canvases, capturedLive: live != nil, notRenderedReason: notRendered,
                                            pageReloaded: reloaded, keptViewReason: kept,
                                            elapsedMilliseconds: Self.milliseconds(since: started))
        return (live ?? first).screenshot(rendering: rendering)
    }
}

extension ScreenshotPass {
    /// The engine's value for the agent: the PNG and what Offstage knows about it.
    func screenshot(rendering: ScreenshotRendering? = nil) -> Screenshot {
        Screenshot(png: capture.png, pixelWidth: capture.pixelWidth, pixelHeight: capture.pixelHeight,
                   area: ScreenshotRect(area.area), viewport: ScreenshotRect(area.viewport), scrolledIntoView: area.scrolled,
                   cutToViewport: area.cut, hosting: hosting, possiblyBlank: gaps, rendering: rendering)
    }
}
