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
//
// Before that, with going live on demand on (ofs-24d): a hidden tab whose page waits on rendering (animation frames it
// asked for, animations held at their start, `RenderingWait`) goes live on demand first, in place, once its target's area
// is found, and stays live like every tab live on demand; the capture is then live, with no detour. A hidden capture of such a page shows it held at its
// animations' start, with what it draws in frames missing, which is what a read of it reports too; the screenshot is how
// an agent sees the page as it renders.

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
        // A page that just went live gets the detour's wait for its videos to have a frame. The area is found again once
        // live (the page may have moved it), keeping that the first look scrolled it into view.
        var videoWait: Duration = .zero
        var scrolledBefore = false
        if rendersOnDemand, let checked = try await goLiveForScreenshot(tab, target, deadline: deadline) {
            videoWait = Self.screenshotVideoWait
            scrolledBefore = checked.scrolled
        }
        let first = try await whileUnblocked(tab, observesOnly: true) { () async throws(EngineError) -> ScreenshotPass in
            var area = try await tab.screenshotArea(target, timeout: try remaining())
            if scrolledBefore, !area.scrolled {
                area = ScreenshotArea(area: area.area, viewRect: area.viewRect, viewport: area.viewport, scrolled: true, cut: area.cut)
            }
            return try await tab.screenshotPass(area, videoWait: videoWait, timeout: try remaining())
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

    /// Before a screenshot of the hidden `tab`: goes live on demand in place when its page waits on rendering, and lets the
    /// page run what it waited on (ofs-24d). The target's area is found first, hidden, so a screenshot that fails on its
    /// target (a stale ref, an element with no box) takes no tab live. Returns that area when the tab went live for the
    /// capture, else nil. A tab that is live, a page that waits on nothing, going live on demand off, or the person having
    /// the session's window open change nothing; a switch that cannot be made is logged by `goLiveOnDemand`, and the
    /// capture goes on hidden (with the detour below when it finds a video or a canvas).
    private func goLiveForScreenshot(_ tab: WebKitTab, _ target: ScreenshotTarget,
                                     deadline: ContinuousClock.Instant) async throws(EngineError) -> ScreenshotArea? {
        guard liveOnDemand != nil, tab.hostingMode == .hidden, !isRevealed else { return nil }
        guard let wait = await renderingWaitAsCall(of: tab) else { return nil }
        let area = try await whileUnblocked(tab, observesOnly: true) { () async throws(EngineError) -> ScreenshotArea in
            let left = ContinuousClock.now.duration(to: deadline)
            guard left > .zero else { throw .timedOut(operation: "taking the screenshot") }
            return try await tab.screenshotArea(target, timeout: left)
        }
        guard await goLiveOnDemand(tab, because: .renderingWait(wait), trigger: .screenshot) == nil else { return nil }
        await letPageRender(tab)
        return area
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
            // The switch to live keeps the view (it never loads the page again, ofs-fyc), so the capture is of the page the
            // agent read, even one that renders below the live bar.
            let toLive = reports.last
            if toLive?.to == .live {
                let left = ContinuousClock.now.duration(to: deadline)
                do throws(EngineError) {
                    guard left > .seconds(1) else { throw .timedOut(operation: "the screenshot while the page rendered") }
                    live = try await whileUnblocked(tab, observesOnly: true) { () async throws(EngineError) -> ScreenshotPass in
                        try await tab.screenshotPass(first.area, videoWait: videos > 0 ? Self.screenshotVideoWait : .zero, timeout: left)
                    }
                } catch {
                    notRendered = "the capture while it rendered failed (\(error.description))"
                }
            } else {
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
                    reloaded = back.method == .replaced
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
