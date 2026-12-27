import AppKit
import Foundation
import OffstageEngine
import SPIGuard
import Testing
import WebKit
@_spi(Check) @testable import WebKitEngine

/// The screenshot capture (ofs-5uz.11) in hidden product tabs fenced to loopback: the viewport and element targets with
/// pixel checks (`screenshot.html`: blocks of known colors at known places), elements in a same-origin and a cross-origin
/// frame, cut to the viewport and scrolled into view, the ref errors, the fill lock before and during a capture, and what a
/// hidden and a live capture hold for media (`screenshot-media.html`: the table in docs/architecture.md, "The screenshot
/// tool"), with the live detour the engine takes for it. A sentinel samples the screen every 10 ms in each test, and each
/// test ends by checking that no window of this process was visible and that the app never became active. No PNG is
/// written anywhere: the tests read the bytes in memory.
@MainActor
@Suite("Screenshot", .serialized, .registryIsolated, .timeLimit(.hangBackstop))
struct ScreenshotTests {
    init() {
        _ = NSApplication.shared
        AppKitPatches.suppressAlertBeeps()
    }

    // MARK: Rig

    @MainActor
    struct Rig {
        let engine: WebKitEngine
        let session: SessionID
        let tab: TabID
        let server: FixtureServer
        let second: FixtureServer
        let sentinel: NativeSurfaceTests.ScreenSentinel

        var view: WKWebView { try! engine.webView(of: tab) }
        var bridge: ReaderBridge { try! engine.readerBridge(for: tab) }

        func shoot(_ target: ScreenshotTarget = .viewport) async throws(EngineError) -> Screenshot {
            try await engine.screenshot(target, in: tab, timeout: .seconds(20))
        }

        /// The snapshot read, as the read tool makes it; refs resolve against it.
        @discardableResult
        func read() async throws -> ReaderRead {
            _ = try await engine.read(tab, as: .snapshot, timeout: .seconds(20))
            return try #require(bridge.held)
        }

        func ref(_ role: String, _ name: String, sourceLocation: SourceLocation = #_sourceLocation) throws -> String {
            let held = try #require(bridge.held, sourceLocation: sourceLocation)
            return try #require(held.lines.first { $0.role == role && $0.name == name && $0.ref != nil }?.ref,
                                "no \(role) \"\(name)\" with a ref in \(held.lines.compactMap { $0.ref == nil ? nil : "\($0.role) \($0.name)" })",
                                sourceLocation: sourceLocation)
        }

        func pageScript(_ body: String, _ arguments: [String: Any] = [:]) async throws -> Any? {
            try await view.callAsyncJavaScript(body, arguments: arguments, in: nil, contentWorld: .page)
        }

        func process() async throws -> EngineProcess? {
            let pid = try SPIWebView(view).webContentProcessIdentifier()
            return try await engine.diagnostics(of: session).processes.first { $0.pid == Int(pid) }
        }

        func waitForSuspension(limit: Duration = .seconds(30)) async throws -> Duration? {
            let started = ContinuousClock.now
            while ContinuousClock.now - started < limit {
                if try await process()?.state == .suspended { return ContinuousClock.now - started }
                try await Task.sleep(for: .milliseconds(250))
            }
            return nil
        }

        func stop(sourceLocation: SourceLocation = #_sourceLocation) async {
            for summary in (try? await engine.tabs(in: session)) ?? [] { try? await engine.closeTab(summary.tab) }
            server.stop()
            second.stop()
            sentinel.stop()
            #expect(sentinel.samples > 0, "the screen sentinel never sampled", sourceLocation: sourceLocation)
            #expect(NativeSurfaceTests.ScreenSentinel.ownWindowsOnScreen().isEmpty, sourceLocation: sourceLocation)
            #expect(ReaderPage.noWindowVisible, "a window of the test process was visible", sourceLocation: sourceLocation)
            #expect(!NSApp.isActive, sourceLocation: sourceLocation)
        }
    }

    private func rig(_ page: String, label: String) async throws -> Rig {
        try Task.checkCancellation()
        let (server, second) = try await FixtureServer.startPair()
        let sentinel = NativeSurfaceTests.ScreenSentinel(label: label)
        do {
            let engine = WebKitEngine()
            let session = try await engine.createSession(SessionOptions(storage: .ephemeral))
            let tab = try await engine.openTab(in: session)
            try engine.webView(of: tab).configuration.userContentController.add(try await ReaderPage.fence())
            try #require(NativePopupSuppression.menuRoute == .menuGate, "the menu gate must be in place before the page loads")
            _ = try await engine.navigate(tab, to: .url(server.url(page)), timeout: .seconds(30))
            return Rig(engine: engine, session: session, tab: tab, server: server, second: second, sentinel: sentinel)
        } catch {
            server.stop()
            second.stop()
            sentinel.stop()
            throw error
        }
    }

    // MARK: Pixels

    typealias Color = (r: Int, g: Int, b: Int)
    static let white: Color = (255, 255, 255)

    static func pixels(of shot: Screenshot, sourceLocation: SourceLocation = #_sourceLocation) throws -> RGBAPixels {
        #expect(shot.png.starts(with: [0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A]), "not a PNG", sourceLocation: sourceLocation)
        let pixels = try #require(RGBAPixels(png: shot.png), sourceLocation: sourceLocation)
        #expect(pixels.width == shot.pixelWidth && pixels.height == shot.pixelHeight, sourceLocation: sourceLocation)
        return pixels
    }

    static func near(_ pixels: RGBAPixels, _ x: Int, _ y: Int, _ color: Color, tolerance: Int = 6) -> Bool {
        let p = pixels.rgba(x: x, y: y)
        return abs(p.r - color.r) <= tolerance && abs(p.g - color.g) <= tolerance && abs(p.b - color.b) <= tolerance
    }

    static func expectColor(_ pixels: RGBAPixels, _ x: Int, _ y: Int, _ color: Color, _ label: String,
                            sourceLocation: SourceLocation = #_sourceLocation) {
        #expect(near(pixels, x, y, color), "\(label) at \(x),\(y) is \(pixels.rgba(x: x, y: y)), not \(color)", sourceLocation: sourceLocation)
    }

    /// The image is all `color`: its corners, an inset each side and its centre.
    static func expectFilled(_ pixels: RGBAPixels, _ color: Color, _ label: String, sourceLocation: SourceLocation = #_sourceLocation) {
        let w = pixels.width, h = pixels.height
        for (x, y) in [(1, 1), (w - 2, 1), (1, h - 2), (w - 2, h - 2), (w / 2, h / 2), (w / 4, h / 2), (3 * w / 4, h / 2)] {
            expectColor(pixels, x, y, color, label, sourceLocation: sourceLocation)
        }
    }

    static func distinctColors(_ pixels: RGBAPixels) -> Int {
        var seen = Set<UInt32>()
        for y in stride(from: 0, to: pixels.height, by: 10) {
            for x in stride(from: 0, to: pixels.width, by: 10) { seen.insert(pixels.packed(x: x, y: y)) }
        }
        return seen.count
    }

    // MARK: Viewport

    @Test("viewport: a hidden tab's capture is the viewport at one pixel per CSS pixel, with each block at its place, frames included",
          .runLimit(.minutes(1)))
    func viewport() async throws {
        let rig = try await rig("screenshot.html", label: "screenshot-viewport")
        #expect(rig.view.window == nil, "the hidden tab has no window")
        let shot = try await rig.shoot()
        let pixels = try Self.pixels(of: shot)
        let bounds = rig.view.bounds
        print("SCREENSHOT-RECORD viewport \(shot.pixelWidth)x\(shot.pixelHeight) \(shot.png.count) bytes, view \(bounds.size), "
            + "backing scale \(NSScreen.main?.backingScaleFactor ?? 0)")

        #expect(shot.pixelWidth == Int(bounds.width) && shot.pixelHeight == Int(bounds.height), "one pixel per CSS pixel")
        #expect(shot.area == ScreenshotRect(x: 0, y: 0, width: Double(bounds.width), height: Double(bounds.height)))
        #expect(shot.viewport == shot.area)
        #expect(shot.hosting == .hidden && shot.rendering == nil && shot.possiblyBlank.isEmpty)
        #expect(!shot.scrolledIntoView && !shot.cutToViewport)
        Self.expectColor(pixels, 1, 1, (255, 0, 0), "red's top-left")
        Self.expectColor(pixels, 198, 98, (255, 0, 0), "red's bottom-right")
        Self.expectColor(pixels, 201, 50, Self.white, "right of red")
        Self.expectColor(pixels, 100, 101, Self.white, "below red")
        Self.expectColor(pixels, 1082, 702, (0, 0, 255), "blue's top-left")
        Self.expectColor(pixels, 1278, 798, (0, 0, 255), "blue's bottom-right, the image's last pixel")
        Self.expectColor(pixels, 380, 230, (0, 160, 0), "green")
        Self.expectColor(pixels, 660, 80, (255, 255, 0), "yellow")
        Self.expectColor(pixels, 1000, 150, Self.white, "the page")
        Self.expectColor(pixels, 380, 360, (0, 200, 200), "teal, in the same-origin frame")
        Self.expectColor(pixels, 780, 360, (200, 200, 0), "olive, in the cross-origin frame")
        Self.expectColor(pixels, 1240, 450, (255, 128, 0), "orange, half past the right edge")
        #expect(Self.distinctColors(pixels) >= 8, "the image is not one color")
        #expect(rig.view.window == nil, "still no window")
        await rig.stop()
    }

    // MARK: Elements

    @Test("element: the box of a ref, in the main frame and in same-origin and cross-origin frames, cut to the viewport (a frame's too), scrolled into view",
          .runLimit(.minutes(2)))
    func elements() async throws {
        let rig = try await rig("screenshot.html", label: "screenshot-elements")
        try await rig.read()

        let green = try await rig.shoot(.element(ref: try rig.ref("button", "Green")))
        #expect(green.area == ScreenshotRect(x: 300, y: 200, width: 160, height: 60))
        #expect(green.pixelWidth == 160 && green.pixelHeight == 60)
        #expect(!green.cutToViewport && !green.scrolledIntoView && green.hosting == .hidden)
        Self.expectFilled(try Self.pixels(of: green), (0, 160, 0), "green")

        let edge = try await rig.shoot(.element(ref: try rig.ref("button", "Edge")))
        #expect(edge.area == ScreenshotRect(x: 1200, y: 420, width: 80, height: 60), "the part inside the viewport")
        #expect(edge.cutToViewport && !edge.scrolledIntoView)
        #expect(edge.pixelWidth == 80 && edge.pixelHeight == 60)
        Self.expectFilled(try Self.pixels(of: edge), (255, 128, 0), "edge")

        let teal = try await rig.shoot(.element(ref: try rig.ref("button", "Teal")))
        #expect(teal.area == ScreenshotRect(x: 320, y: 340, width: 120, height: 40), "the same-origin frame's place added")
        #expect(!teal.cutToViewport)
        Self.expectFilled(try Self.pixels(of: teal), (0, 200, 200), "teal")

        let olive = try await rig.shoot(.element(ref: try rig.ref("button", "Olive")))
        #expect(olive.area == ScreenshotRect(x: 720, y: 340, width: 120, height: 40), "the cross-origin frame's place added")
        #expect(!olive.cutToViewport)
        Self.expectFilled(try Self.pixels(of: olive), (200, 200, 0), "olive")

        // A frame past the right edge: its own viewport holds the whole button, the main viewport cuts it.
        let rim = try await rig.shoot(.element(ref: try rig.ref("button", "Rim")))
        #expect(rim.area == ScreenshotRect(x: 1200, y: 520, width: 80, height: 40), "cut by the main viewport, not the frame's")
        #expect(rim.cutToViewport && !rim.scrolledIntoView)
        Self.expectFilled(try Self.pixels(of: rim), (0, 255, 255), "rim")

        // Last: the scroll moves every other block.
        let before = try await rig.pageScript("return window.scrollY") as? Double
        let farRef = try rig.ref("button", "Far")
        let far = try await rig.shoot(.element(ref: farRef))
        let after = try await rig.pageScript("return window.scrollY") as? Double
        print("SCREENSHOT-RECORD far: ref \(farRef), area \(far.area), \(far.pixelWidth)x\(far.pixelHeight) \(far.png.count) bytes, "
            + "scrollY \(before ?? -1) -> \(after ?? -1)")
        #expect(far.scrolledIntoView && !far.cutToViewport)
        #expect(far.pixelWidth == 160 && far.pixelHeight == 60)
        #expect(far.area.x == 500 && far.area.y >= 0 && far.area.y + far.area.height <= far.viewport.height)
        #expect(before == 0 && (after ?? 0) > 2_000)
        Self.expectFilled(try Self.pixels(of: far), (128, 0, 128), "far")
        await rig.stop()
    }

    @Test("element errors: unknown, stale after a reload and removed refs fail as click does; no area, out of reach and no ref fail plainly",
          .runLimit(.minutes(2)))
    func elementErrors() async throws {
        let rig = try await rig("screenshot.html", label: "screenshot-errors")
        try await rig.read()
        let engine = rig.engine, tab = rig.tab

        /// What click answers for `ref` now: its error, which the screenshot must match.
        func clickError(_ ref: String) async -> EngineError? {
            do {
                _ = try await engine.perform(.click(.ref(ref)), in: tab, timeout: .seconds(10))
                return nil
            } catch {
                return error
            }
        }
        func shotError(_ target: ScreenshotTarget) async -> EngineError? {
            do {
                _ = try await engine.screenshot(target, in: tab, timeout: .seconds(20))
                return nil
            } catch {
                return error
            }
        }

        let unknown = await shotError(.element(ref: "999999"))
        #expect(unknown == .staleRef("999999", reason: .unknown), "\(String(describing: unknown))")
        #expect(unknown == (await clickError("999999")))
        let malformed = await shotError(.element(ref: "e9999"))
        #expect(malformed.map { if case .invalidRequest = $0 { true } else { false } } == true, "\(String(describing: malformed))")
        #expect(malformed == (await clickError("e9999")))

        let gone = try rig.ref("button", "Gone")
        _ = try await rig.pageScript("document.getElementById('gone').remove(); return true")
        let goneError = await shotError(.element(ref: gone))
        #expect(goneError == .staleRef(gone, reason: .elementGone))
        #expect(goneError == (await clickError(gone)))

        let shrink = try rig.ref("button", "Shrink")
        _ = try await rig.pageScript("const s = document.getElementById('shrink').style; s.width = '0px'; s.height = '0px'; return true")
        #expect(await shotError(.element(ref: shrink)) == .targetRefused(shrink, reason: .noBox))

        let offside = try rig.ref("button", "Offside")
        #expect(await shotError(.element(ref: offside)) == .targetRefused(offside, reason: .outOfView))

        for empty in ["", "  "] {
            #expect(await shotError(.element(ref: empty)) == .invalidRequest("an element screenshot needs a ref from a read of the page"))
        }

        let green = try rig.ref("button", "Green")
        _ = try await engine.navigate(tab, to: .reload, timeout: .seconds(30))
        let stale = await shotError(.element(ref: green))
        #expect(stale == .staleRef(green, reason: .documentChanged), "\(String(describing: stale))")
        #expect(stale == (await clickError(green)))

        // The tab still captures.
        #expect(try await rig.shoot().pixelWidth > 0)
        await rig.stop()
    }

    // MARK: Fill lock

    @Test("the fill lock refuses a capture before it and drops one it overlaps, engaged or engaged and released", .runLimit(.minutes(1)))
    func fillLock() async throws {
        let rig = try await rig("screenshot.html", label: "screenshot-fill-lock")
        try await rig.read()
        let engine = rig.engine, tab = rig.tab
        let lock = FillLock(tab: tab)
        let green = try rig.ref("button", "Green")

        let (_, page) = try engine.lookup(tab)
        var stages: [ScreenshotStage] = []
        page.screenshotProbe = { stages.append($0) }
        try engine.engageFillLock(on: tab)
        for target in [ScreenshotTarget.viewport, .element(ref: green)] {
            await #expect(throws: EngineError.fillLocked(lock), "\(target)") { _ = try await rig.shoot(target) }
        }
        #expect(stages.isEmpty, "a capture was taken under a lock held before the call")
        try engine.releaseFillLock(on: tab)
        #expect(try await rig.shoot().pixelWidth > 0)
        #expect(stages == [.beforeCapture, .captured])

        for releases in [false, true] {
            stages = []
            page.screenshotProbe = { stage in
                stages.append(stage)
                guard stage == .captured else { return }
                try? engine.engageFillLock(on: tab)
                if releases { try? engine.releaseFillLock(on: tab) }
            }
            await #expect(throws: EngineError.fillLocked(lock), "released: \(releases)") { _ = try await rig.shoot(.element(ref: green)) }
            #expect(stages == [.beforeCapture, .captured], "the image was taken, then dropped")
            page.screenshotProbe = nil
            try? engine.releaseFillLock(on: tab)
        }
        #expect(try await rig.shoot(.element(ref: green)).pixelWidth == 160)
        await rig.stop()
    }

    // MARK: Media, hidden and live

    /// One measured cell: the pixel at a cell's centre in `screenshot-media.html`, read as what it shows.
    static func reading(_ pixels: RGBAPixels, x: Int, y: Int, expected: Color) -> String {
        let (r, g, b, a) = pixels.rgba(x: x, y: y)
        if near(pixels, x, y, expected, tolerance: 8) { return "drawn" }
        if near(pixels, x, y, white, tolerance: 8) { return "blank(white)" }
        if a == 0 { return "blank(transparent)" }
        if near(pixels, x, y, (0, 0, 0), tolerance: 8) { return "blank(black)" }
        return "other(\(r),\(g),\(b))"
    }

    static let mediaCells: [(name: String, x: Int, y: Int, color: Color)] = [
        ("plain", 120, 90, (255, 0, 0)), ("canvas2d", 340, 90, (0, 0, 255)), ("webgl", 560, 90, (0, 255, 0)),
        ("webgl-preserve", 780, 90, (255, 0, 255)), ("video", 1000, 90, (0, 255, 255)),
        ("webgl-raf", 560, 250, (255, 128, 0)), ("canvas2d-raf", 780, 250, (128, 0, 128)), ("video-autoplay", 1000, 250, (0, 255, 255)),
    ]

    @discardableResult
    static func measure(_ label: String, _ shot: Screenshot) throws -> [String: String] {
        let pixels = try pixels(of: shot)
        var cells: [String: String] = [:]
        for cell in mediaCells { cells[cell.name] = reading(pixels, x: cell.x, y: cell.y, expected: cell.color) }
        cells["anim-gray"] = "\(pixels.rgba(x: 120, y: 250).r)"
        cells["changed"] = "\(pixels.rgba(x: 340, y: 250))"
        print("SCREENSHOT-MEASURE \(label) \(shot.pixelWidth)x\(shot.pixelHeight) hosting=\(shot.hosting) "
            + cells.sorted { $0.key < $1.key }.map { "\($0.key)=\($0.value)" }.joined(separator: " "))
        return cells
    }

    @Test("measure: what a hidden and a live capture hold for a plain block, 2D and WebGL canvases drawn once and in animation frames, playing and autoplay videos, a CSS animation and a change after suspension",
          .runLimit(.minutes(2)), .runsAlone)
    func measureHiddenAndLive() async throws {
        let rig = try await rig("screenshot-media.html", label: "screenshot-measure")
        rig.engine.rendersForScreenshots = false
        try await Task.sleep(for: .milliseconds(500))
        print("SCREENSHOT-MEASURE hidden-state \(String(describing: try await rig.pageScript("return JSON.stringify(window.__mediaState())")))")
        let hiddenA = try Self.measure("hidden-a", try await rig.shoot())
        try await Task.sleep(for: .milliseconds(600))
        let hiddenB = try Self.measure("hidden-b", try await rig.shoot())
        let suspendedAfter = try await rig.waitForSuspension()
        print("SCREENSHOT-MEASURE suspended-after \(String(describing: suspendedAfter))")
        let suspended = try Self.measure("hidden-suspended", try await rig.shoot())
        print("SCREENSHOT-MEASURE process-after-capture \(String(describing: try await rig.process()?.state))")
        let suspendedAgain = try await rig.waitForSuspension()
        print("SCREENSHOT-MEASURE suspended-again \(String(describing: suspendedAgain))")
        _ = try await rig.pageScript("document.getElementById('changed').style.background = 'rgb(0,128,255)'; return true")
        let changed = try Self.measure("hidden-changed-after-suspension", try await rig.shoot())

        let live = try await rig.engine.switchHosting(.live, ofTab: rig.tab)
        print("SCREENSHOT-MEASURE to-live \(live.map { "\($0.method) \($0.elapsedMilliseconds) ms fps \($0.framesPerSecond ?? -1)" })")
        let started = ContinuousClock.now
        while ContinuousClock.now - started < .seconds(4) {
            let ready = try await rig.pageScript("const s = window.__mediaState(); return s.video.readyState >= 2 && s.videoAuto.readyState >= 2")
            if ready as? Bool == true { break }
            try await Task.sleep(for: .milliseconds(100))
        }
        print("SCREENSHOT-MEASURE live-state after \(ContinuousClock.now - started): "
            + "\(String(describing: try await rig.pageScript("return JSON.stringify(window.__mediaState())")))")
        let liveA = try Self.measure("live-a", try await rig.shoot())
        try await Task.sleep(for: .milliseconds(600))
        let liveB = try Self.measure("live-b", try await rig.shoot())
        _ = try await rig.pageScript("document.getElementById('changed').style.background = 'rgb(255,0,128)'; return true")
        let liveChanged = try Self.measure("live-changed", try await rig.shoot())
        #expect(NativeSurfaceTests.ScreenSentinel.ownWindowsOnScreen().isEmpty)
        let back = try await rig.engine.switchHosting(.hidden, ofTab: rig.tab)
        print("SCREENSHOT-MEASURE to-hidden \(back.map { "\($0.method) \($0.elapsedMilliseconds) ms willSuspend \($0.willSuspend)" })")

        // What the design rests on (docs/architecture.md, "The screenshot tool"): a hidden capture holds what the page drew,
        // WebGL included, and a change after suspension; it lacks video, animation frames and CSS animation, which a live
        // capture holds.
        for cells in [hiddenA, hiddenB, suspended, changed] {
            for name in ["plain", "canvas2d", "webgl", "webgl-preserve"] { #expect(cells[name] == "drawn", "hidden \(name)") }
            for name in ["video", "video-autoplay", "webgl-raf", "canvas2d-raf"] { #expect(cells[name] != "drawn", "hidden \(name)") }
        }
        #expect(hiddenA["anim-gray"] == hiddenB["anim-gray"], "a hidden page's CSS animation does not advance")
        #expect(changed["changed"]?.contains("r: 0, g: 128, b: 255") == true, "a change after suspension is captured")
        for cells in [liveA, liveB, liveChanged] {
            for cell in Self.mediaCells { #expect(cells[cell.name] == "drawn", "live \(cell.name)") }
        }
        #expect(liveA["anim-gray"] != liveB["anim-gray"], "a live page's CSS animation advances")
        #expect(liveChanged["changed"]?.contains("r: 255, g: 0, b: 128") == true)
        await rig.stop()
    }

    @Test("a hidden capture names its videos with no frame and flat canvases; with rendering on, the page goes live in its parked window for the capture and back, for flat canvases with no video too",
          .runLimit(.minutes(2)), .runsAlone)
    func rendersOnDemand() async throws {
        let rig = try await rig("screenshot-media.html", label: "screenshot-render")
        try await Task.sleep(for: .milliseconds(500))

        rig.engine.rendersForScreenshots = false
        let hidden = try await rig.shoot()
        try Self.measure("product-hidden", hidden)
        let hiddenKinds = hidden.possiblyBlank.map(\.kind)
        print("SCREENSHOT-RECORD hidden gaps \(hidden.possiblyBlank.map { "\($0.kind.rawValue)@\($0.box.x),\($0.box.y)" })")
        #expect(hidden.rendering == nil && hidden.hosting == .hidden)
        #expect(hiddenKinds.filter { $0 == .videoWithoutFrame }.count == 2, "both videos")
        // Every canvas here is one color, drawn or not: the false positive the reply admits to.
        #expect(hiddenKinds.filter { $0 == .flatCanvas }.count == 5, "the five canvases")
        #expect(hidden.possiblyBlank.contains(ScreenshotGap(kind: .videoWithoutFrame, box: ScreenshotRect(x: 900, y: 40, width: 200, height: 100))))

        rig.engine.rendersForScreenshots = true
        let shot = try await rig.shoot()
        let cells = try Self.measure("product-rendered", shot)
        let rendering = try #require(shot.rendering)
        print("SCREENSHOT-RECORD rendering \(rendering)")
        #expect(rendering.videos == 2 && rendering.canvases == 5)
        #expect(rendering.capturedLive && rendering.notRenderedReason == nil)
        #expect(shot.hosting == .live, "captured while the page rendered")
        for cell in Self.mediaCells { #expect(cells[cell.name] == "drawn", "rendered \(cell.name)") }
        #expect(shot.possiblyBlank.isEmpty, "\(shot.possiblyBlank)")
        let (_, page) = try rig.engine.lookup(rig.tab)
        #expect(page.hostingMode == .hidden, "back to hidden")
        let switches = try await rig.engine.diagnostics(of: rig.session).automaticSwitches ?? []
        print("SCREENSHOT-RECORD switches \(switches.map { "\($0.from)->\($0.to) \($0.method) \($0.elapsedMilliseconds) ms" })")
        #expect(switches.count == 2 && switches.first?.to == .live && switches.last?.to == .hidden)
        #expect(rendering.pageReloaded == (switches.last?.method == .replaced))
        // The page reloaded hidden: its videos have no frame again, so a hidden capture names them again.
        rig.engine.rendersForScreenshots = false
        #expect(try await rig.shoot().possiblyBlank.contains { $0.kind == .videoWithoutFrame })

        // Canvases alone, with no video in the area, take the page live too, and the two drawn only in animation frames are
        // drawn in the image. The three drawn once are one flat color as well and count with them: the needless part of
        // the trigger, which the docs and the reply admit to.
        _ = try await rig.engine.navigate(rig.tab, to: .url(rig.server.url("screenshot-media.html?novideo")), timeout: .seconds(30))
        try await Task.sleep(for: .milliseconds(500))
        let hiddenCanvases = try await rig.shoot()
        let hiddenCanvasCells = try Self.measure("product-hidden-novideo", hiddenCanvases)
        #expect(hiddenCanvases.possiblyBlank.map(\.kind) == Array(repeating: .flatCanvas, count: 5), "\(hiddenCanvases.possiblyBlank)")
        for name in ["webgl-raf", "canvas2d-raf"] { #expect(hiddenCanvasCells[name] != "drawn", "hidden \(name) with no video") }
        rig.engine.rendersForScreenshots = true
        let canvasesOnly = try await rig.shoot()
        let canvasCells = try Self.measure("product-rendered-novideo", canvasesOnly)
        let canvasRendering = try #require(canvasesOnly.rendering, "canvases alone did not take the page live")
        print("SCREENSHOT-RECORD rendering-novideo \(canvasRendering)")
        #expect(canvasRendering.videos == 0 && canvasRendering.canvases == 5)
        #expect(canvasRendering.capturedLive && canvasesOnly.hosting == .live)
        for name in ["webgl-raf", "canvas2d-raf"] { #expect(canvasCells[name] == "drawn", "rendered \(name) with no video") }
        #expect(canvasesOnly.possiblyBlank.isEmpty, "\(canvasesOnly.possiblyBlank)")
        let allSwitches = try await rig.engine.diagnostics(of: rig.session).automaticSwitches ?? []
        #expect(allSwitches.count == 4 && allSwitches.dropFirst(2).first?.to == .live && allSwitches.last?.to == .hidden)
        await rig.stop()
    }
}
