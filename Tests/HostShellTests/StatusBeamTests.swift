import AppKit
import Foundation
import QuartzCore
import Testing

@testable import HostShell

/// A clock the tests move by hand: repeating and one-shot timers fire when it passes their time, in order.
@MainActor
final class ManualBeamScheduler: BeamScheduling {
    final class Handle: BeamTimerHandle {
        var canceled = false
        var due: Duration
        let interval: Duration?
        let fire: @MainActor () -> Void
        init(due: Duration, interval: Duration?, fire: @escaping @MainActor () -> Void) {
            self.due = due
            self.interval = interval
            self.fire = fire
        }
        func cancel() { canceled = true }
    }

    private(set) var now = Duration.zero
    private(set) var handles: [Handle] = []
    /// The intervals of the repeating timers made, in order.
    private(set) var intervals: [Duration] = []
    /// The delays of the one-shots made, in order.
    private(set) var delays: [Duration] = []
    /// Timers that exist now: not canceled and, for a one-shot, not fired.
    var live: Int { handles.filter { !$0.canceled }.count }

    func schedule(every interval: Duration, _ fire: @escaping @MainActor () -> Void) -> any BeamTimerHandle {
        intervals.append(interval)
        let handle = Handle(due: now + interval, interval: interval, fire: fire)
        handles.append(handle)
        return handle
    }

    func schedule(after delay: Duration, _ fire: @escaping @MainActor () -> Void) -> any BeamTimerHandle {
        delays.append(delay)
        let handle = Handle(due: now + delay, interval: nil, fire: fire)
        handles.append(handle)
        return handle
    }

    /// Moves the clock on, firing each timer whose time comes, earliest first; a repeating one fires again each interval.
    func advance(by duration: Duration) {
        let target = now + duration
        while let next = handles.filter({ !$0.canceled && $0.due <= target }).min(by: { $0.due < $1.due }) {
            now = next.due
            if let interval = next.interval { next.due += interval } else { next.canceled = true }
            next.fire()
        }
        now = target
    }
}

/// The glyphs from `assets/menubar`, as the app bundles them.
@MainActor
func beamTestRenderer() throws -> StatusIconRenderer {
    let assets = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        .deletingLastPathComponent().appendingPathComponent("assets/menubar")
    return StatusIconRenderer(
        outline: try #require(StatusGlyph.load(contentsOf: assets.appendingPathComponent("lucide-spotlight.svg"))),
        filled: try #require(StatusGlyph.load(contentsOf: assets.appendingPathComponent("lucide-extended-spotlight-filled.svg"))))
}

/// A status button that is never in a window or the menu bar, with the presenter the status item makes for it.
@MainActor
private final class IconHarness {
    let scheduler = ManualBeamScheduler()
    let button = NSStatusBarButton(frame: NSRect(x: 0, y: 0, width: 24, height: 22))
    let renderer: StatusIconRenderer
    let presenter: StatusIconPresenter

    init(drawing: BeamDrawing = .layers) throws {
        renderer = try beamTestRenderer()
        button.imagePosition = .imageOnly
        button.wantsLayer = true
        let box = Box()
        presenter = StatusIconPresenter(
            button: button, renderer: renderer, drawing: drawing, setAppearsDisabled: { box.disabled.append($0) },
            reducesMotion: { box.reduce }, scheduler: scheduler)
        self.box = box
    }

    /// The closures' state, so they need not capture the harness before it is made.
    final class Box {
        var disabled: [Bool] = []
        var reduce = false
    }
    private let box: Box
    var reducesMotion: Bool {
        get { box.reduce }
        set { box.reduce = newValue }
    }
    var disabledCalls: [Bool] { box.disabled }

    var beam: StatusBeamAnimator { presenter.beam! }
    var rays: [BeamRayView] { button.subviews.compactMap { $0 as? BeamRayView } }

    func animation(_ view: NSView) -> CAKeyframeAnimation? {
        view.layer?.animation(forKey: StatusBeamWave.animationKey) as? CAKeyframeAnimation
    }

    var label: String? { button.accessibilityLabel() }
}

/// The alpha of each pixel of `image` drawn 8 times its size.
@MainActor
private func alphas(_ image: NSImage) throws -> [UInt8] {
    let side = 18 * 8
    let rep = try #require(NSBitmapImageRep(
        bitmapDataPlanes: nil, pixelsWide: side, pixelsHigh: side, bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true,
        isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0))
    let context = try #require(NSGraphicsContext(bitmapImageRep: rep))
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = context
    image.draw(in: NSRect(x: 0, y: 0, width: side, height: side))
    NSGraphicsContext.restoreGraphicsState()
    return (0..<side * side).map { UInt8((rep.colorAt(x: $0 % side, y: $0 / side)?.alphaComponent ?? 0) * 255) }
}

/// The sum of the alpha in `rect` (glyph units, y down) of pixels from `alphas(_:)`.
private func ink(_ alphas: [UInt8], in rect: NSRect) -> Int {
    let side = 18 * 8, scale = Double(side) / 24
    var total = 0
    for row in max(0, Int(rect.minY * scale))..<min(side, Int((rect.maxY * scale).rounded(.up))) {
        for column in max(0, Int(rect.minX * scale))..<min(side, Int((rect.maxX * scale).rounded(.up))) {
            total += Int(alphas[row * side + column])
        }
    }
    return total
}

/// The view as AppKit draws it, subviews included, with nothing on screen.
@MainActor
private func render(_ view: NSView) throws -> NSBitmapImageRep {
    let rep = try #require(view.bitmapImageRepForCachingDisplay(in: view.bounds))
    view.cacheDisplay(in: view.bounds, to: rep)
    return rep
}

/// The largest difference between two renderings in any channel, 0 to 1.
private func difference(_ a: NSBitmapImageRep, _ b: NSBitmapImageRep) -> CGFloat {
    guard a.pixelsWide == b.pixelsWide, a.pixelsHigh == b.pixelsHigh else { return 1 }
    var worst: CGFloat = 0
    for y in 0..<a.pixelsHigh {
        for x in 0..<a.pixelsWide {
            guard let p = a.colorAt(x: x, y: y), let q = b.colorAt(x: x, y: y) else { return 1 }
            worst = max(worst, abs(p.redComponent - q.redComponent), abs(p.greenComponent - q.greenComponent),
                        abs(p.blueComponent - q.blueComponent), abs(p.alphaComponent - q.alphaComponent))
        }
    }
    return worst
}

/// The color of the most opaque pixel.
private func strongest(_ rep: NSBitmapImageRep) -> NSColor? {
    var best: NSColor?
    for y in 0..<rep.pixelsHigh {
        for x in 0..<rep.pixelsWide {
            guard let color = rep.colorAt(x: x, y: y) else { continue }
            if color.alphaComponent > (best?.alphaComponent ?? 0) { best = color }
        }
    }
    return best
}

@Suite("Status beam wave (ofs-ml8.23)")
@MainActor
struct StatusBeamWaveTests {
    @Test("each ray's animation: opacity keyframes over one 1.6 s period, smoothstep between them, repeated forever, in step")
    func animationShape() {
        for ray in 0..<3 {
            let animation = StatusBeamWave.animation(ray: ray, beginTime: 42)
            #expect(animation.keyPath == "opacity")
            #expect(animation.duration == 1.6)
            #expect(animation.repeatCount == .infinity)
            #expect(animation.isRemovedOnCompletion == false)
            #expect(animation.beginTime == 42)
            #expect(animation.calculationMode == .linear)
            #expect(animation.keyTimes?.map(\.doubleValue) == [0, 0.25, 0.5, 0.75, 1])
            let values = (animation.values as? [NSNumber])?.map(\.doubleValue) ?? []
            #expect(values.count == 5)
            #expect(values.first == values.last, "the repeat has no seam")
            #expect(values.allSatisfy { $0 == 1 || abs($0 - 0.25) < 1e-9 }, "full or the 25% rest: \(values)")
            let functions = animation.timingFunctions ?? []
            #expect(functions.count == 4)
            for function in functions {
                var first = [Float](repeating: 0, count: 2), second = [Float](repeating: 0, count: 2)
                function.getControlPoint(at: 1, values: &first)
                function.getControlPoint(at: 2, values: &second)
                #expect(abs(first[0] - 1.0 / 3) < 1e-6 && first[1] == 0 && abs(second[0] - 2.0 / 3) < 1e-6 && second[1] == 1,
                        "smoothstep: \(first) \(second)")
            }
            #expect(animation.preferredFrameRateRange.preferred == 30)
        }
    }

    @Test("ping-pong: the glow sits on the bottom, middle, top, middle, bottom ray at the quarters, the others at rest")
    func pingPongOrder() {
        let lit = (0..<5).map { key in (0..<3).max { StatusBeamWave.keyframes(ray: $0)[key] < StatusBeamWave.keyframes(ray: $1)[key] }! }
        #expect(lit == [0, 1, 2, 1, 0])
        for key in 0..<5 {
            let levels = (0..<3).map { StatusBeamWave.keyframes(ray: $0)[key] }
            #expect(levels.sorted() == [0.25, 0.25, 1], "quarter \(key): \(levels)")
        }
        // The same order in time: each ray's peaks, over two periods.
        let times = stride(from: 0.0, to: 3.2, by: 0.01).map { $0 }
        let leader = times.map { t in (0..<3).max { StatusBeamWave.level(ray: $0, at: t) < StatusBeamWave.level(ray: $1, at: t) }! }
        var order: [Int] = []
        for ray in leader where order.last != ray { order.append(ray) }
        #expect(order == [0, 1, 2, 1, 0, 1, 2, 1, 0], "the glow goes up and comes back down: \(order)")
    }

    @Test("continuous: no jump, no stop; the total ink stays constant and some ray is always well lit")
    func continuous() {
        var previous = (0..<3).map { StatusBeamWave.level(ray: $0, at: 0) }
        for step in 1...320 {
            let t = Double(step) * 0.01
            let levels = (0..<3).map { StatusBeamWave.level(ray: $0, at: t) }
            for (a, b) in zip(previous, levels) { #expect(abs(a - b) < 0.05, "t \(t): \(previous) to \(levels)") }
            #expect(abs(levels.reduce(0, +) - 1.5) < 1e-9, "the fading and brightening rays add up to one full and one at rest")
            #expect(levels.max()! >= 0.625 - 1e-9, "never all at rest: \(levels) at \(t)")
            #expect(levels.allSatisfy { $0 >= 0.25 - 1e-9 && $0 <= 1 + 1e-9 })
            previous = levels
        }
        for ray in 0..<3 {
            #expect(abs(StatusBeamWave.level(ray: ray, at: 1.6) - StatusBeamWave.level(ray: ray, at: 0)) < 1e-9, "wraps")
            for (key, time) in [0.0, 0.4, 0.8, 1.2].enumerated() {
                #expect(abs(StatusBeamWave.level(ray: ray, at: time) - StatusBeamWave.keyframes(ray: ray)[key]) < 1e-9)
            }
        }
    }

    @Test("the fallback's frames follow the same curve at 20 a second: 32 frames a period")
    func fallbackLevels() {
        #expect(StatusBeamAnimator.frameInterval == .milliseconds(50))
        #expect(StatusIconRenderer.beamFrameLevels.count == 32)
        for (frame, levels) in StatusIconRenderer.beamFrameLevels.enumerated() {
            #expect(levels == (0..<3).map { StatusBeamWave.level(ray: $0, at: Double(frame) * 0.05) })
        }
    }

    @Test("the drawing is layers unless the beamDrawing default names frames")
    func drawingChoice() {
        #expect(BeamDrawing.chosen { _ in nil } == .layers)
        #expect(BeamDrawing.chosen { $0 == "beamDrawing" ? "frames" : nil } == .frames)
        #expect(BeamDrawing.chosen { _ in "layers" } == .layers)
        #expect(BeamDrawing.chosen { _ in "sparkles" } == .layers)
        #expect(BeamDrawing.chosen { _ in 3 } == .layers)
    }
}

@Suite("Status icon presenter and the acting hold (ofs-ml8.23)")
@MainActor
struct StatusIconPresenterTests {
    @Test("idle: the state's image, no rays, no animation, no timer")
    func idleHasNothing() throws {
        let h = try IconHarness()
        h.presenter.show(.noSessions)
        h.presenter.show(.waiting)
        #expect(h.presenter.shownState == .waiting)
        #expect(h.rays.isEmpty && h.button.subviews.isEmpty)
        #expect(h.scheduler.handles.isEmpty, "no timer of any kind")
        #expect(h.beam.style == .none)
        #expect(h.button.image?.isTemplate == true)
        #expect(h.label == StatusIconState.waiting.accessibilityDescription)
        #expect(h.disabledCalls == [true, false])
    }

    @Test("acting: the body image and three ray layers, each with the wave's animation from the same moment, and no timer")
    func actingAddsLayers() throws {
        let h = try IconHarness()
        h.presenter.show(.waiting)
        h.presenter.show(.acting)
        #expect(h.beam.style == .layers)
        #expect(h.rays.map(\.ray) == [0, 1, 2])
        let animations = h.rays.compactMap(h.animation)
        #expect(animations.count == 3)
        #expect(Set(animations.map(\.beginTime)).count == 1, "the rays are in step")
        for (ray, animation) in zip(h.rays, animations) {
            #expect((animation.values as? [NSNumber])?.map(\.doubleValue) == StatusBeamWave.keyframes(ray: ray.ray).map(Double.init))
            #expect(animation.repeatCount == .infinity)
        }
        #expect(h.scheduler.handles.isEmpty, "Core Animation keeps the time: no timer while acting")
        #expect(h.button.image?.isTemplate == true)
        #expect(h.label == StatusIconState.acting.accessibilityDescription)
        #expect(h.disabledCalls.last == false)
        let rect = try #require(h.button.cell as? NSButtonCell).imageRect(forBounds: h.button.bounds)
        #expect(h.rays.allSatisfy { $0.frame == rect }, "over the rectangle where the cell draws the body")
    }

    @Test("the rays take no clicks and are not accessibility elements; the label is the state's throughout")
    func raysAreSilent() throws {
        let h = try IconHarness()
        h.presenter.show(.acting)
        for ray in h.rays {
            #expect(ray.hitTest(NSPoint(x: ray.frame.midX, y: ray.frame.midY)) == nil)
            #expect(ray.isAccessibilityElement() == false)
        }
        #expect(h.button.hitTest(NSPoint(x: 12, y: 11)) === h.button)
        h.presenter.show(.waiting)
        #expect(h.label == StatusIconState.acting.accessibilityDescription, "acting still shows during the hold")
        h.scheduler.advance(by: .seconds(1))
        #expect(h.label == StatusIconState.waiting.accessibilityDescription)
    }

    @Test("the hold: acting stays for 1 s after the last call, then the rays, their animations and the timer are gone")
    func holdThenIdle() throws {
        let h = try IconHarness()
        h.presenter.show(.waiting)
        h.presenter.show(.acting)
        let rays = h.rays
        h.presenter.show(.waiting)
        #expect(StatusIconPresenter.actingHold == .seconds(1))
        #expect(h.presenter.shownState == .acting && h.presenter.heldState == .waiting && h.presenter.isHolding)
        #expect(h.scheduler.delays == [.seconds(1)] && h.scheduler.live == 1)
        #expect(h.rays == rays && h.rays.allSatisfy { h.animation($0) != nil }, "the wave goes on during the hold")
        h.scheduler.advance(by: .milliseconds(990))
        #expect(h.presenter.shownState == .acting)
        h.scheduler.advance(by: .milliseconds(10))
        #expect(h.presenter.shownState == .waiting && !h.presenter.isHolding)
        #expect(h.rays.isEmpty && h.button.subviews.isEmpty)
        #expect(rays.allSatisfy { h.animation($0) == nil }, "the animations were removed with the layers")
        #expect(h.beam.style == .none)
        #expect(h.scheduler.live == 0, "no timer at idle")
        #expect(h.label == StatusIconState.waiting.accessibilityDescription)
    }

    @Test("back-to-back calls read as one wave: a call within the hold cancels it, nothing restarts, the image is set once")
    func backToBackCalls() throws {
        let h = try IconHarness()
        h.presenter.show(.waiting)
        h.presenter.show(.acting)
        let rays = h.rays
        let animations = rays.compactMap(h.animation)
        let body = h.button.image
        // Gaps between calls of 0.35, 0.2, 0.9 and 0.6 s, with the shell's once-a-second refresh showing waiting again
        // inside the gaps.
        for gap in [350, 200, 900, 600] {
            h.presenter.show(.waiting)
            h.scheduler.advance(by: .milliseconds(gap / 2))
            h.presenter.show(.waiting)
            h.scheduler.advance(by: .milliseconds(gap - gap / 2))
            #expect(h.presenter.shownState == .acting, "gap \(gap) ms")
            h.presenter.show(.acting)
            #expect(!h.presenter.isHolding)
            h.scheduler.advance(by: .milliseconds(700))
        }
        #expect(h.rays == rays, "the same ray layers throughout")
        #expect(zip(rays.compactMap(h.animation), animations).allSatisfy { $0 === $1 }, "the same animations: the wave never restarted")
        #expect(h.button.image === body, "the button's image was not set again between the calls")
        #expect(h.scheduler.delays.count == 4, "one hold per gap; the refresh inside a gap did not add one")
        #expect(h.scheduler.live == 0)
        h.presenter.show(.waiting)
        h.scheduler.advance(by: .seconds(1))
        #expect(h.presenter.shownState == .waiting && h.rays.isEmpty && h.scheduler.live == 0)
    }

    @Test("a gap longer than the hold shows waiting, and the next call starts a new wave")
    func longGap() throws {
        let h = try IconHarness()
        h.presenter.show(.acting)
        let first = h.rays.compactMap(h.animation)
        h.presenter.show(.waiting)
        h.scheduler.advance(by: .milliseconds(1500))
        #expect(h.presenter.shownState == .waiting && h.rays.isEmpty)
        h.presenter.show(.acting)
        #expect(h.rays.count == 3)
        #expect(zip(h.rays.compactMap(h.animation), first).allSatisfy { $0 !== $1 })
    }

    @Test("needs you and paused show at once, ending a hold; no sessions replaces the held state")
    func outrankingStates() throws {
        for urgent in [StatusIconState.needsYou, .pausedOrError] {
            let h = try IconHarness()
            h.presenter.show(.acting)
            h.presenter.show(.waiting)
            h.presenter.show(urgent)
            #expect(h.presenter.shownState == urgent && !h.presenter.isHolding && h.scheduler.live == 0)
            #expect(h.rays.isEmpty && h.beam.style == .none)
            #expect(h.label == urgent.accessibilityDescription)
            let direct = try IconHarness()
            direct.presenter.show(.acting)
            direct.presenter.show(urgent)
            #expect(direct.presenter.shownState == urgent && direct.scheduler.handles.isEmpty, "no hold before \(urgent)")
        }
        let h = try IconHarness()
        h.presenter.show(.acting)
        h.presenter.show(.waiting)
        h.presenter.show(.noSessions)
        #expect(h.scheduler.delays.count == 1)
        h.scheduler.advance(by: .seconds(1))
        #expect(h.presenter.shownState == .noSessions)
        #expect(h.disabledCalls.last == true, "no sessions dims the icon")
    }

    @Test("a state the dev hook forces skips the hold")
    func forcedSkipsHold() throws {
        let h = try IconHarness()
        h.presenter.show(.acting, immediately: true)
        h.presenter.show(.waiting, immediately: true)
        #expect(h.presenter.shownState == .waiting && h.scheduler.handles.isEmpty && h.rays.isEmpty)
        h.presenter.show(.acting)
        h.presenter.show(.waiting)
        h.presenter.show(.waiting, immediately: true)
        #expect(h.presenter.shownState == .waiting && h.scheduler.live == 0, "a forced state ends a running hold")
    }

    @Test("Reduce Motion: the static acting image, no layers, no animation, no timer; the hold still applies")
    func reduceMotion() throws {
        let h = try IconHarness()
        h.reducesMotion = true
        h.presenter.show(.acting)
        #expect(h.beam.style == .still)
        #expect(h.rays.isEmpty && h.scheduler.handles.isEmpty)
        let expected = try alphas(h.renderer.icon(for: .acting).image)
        let shown = try #require(h.button.image)
        #expect(try alphas(shown) == expected)
        h.presenter.show(.waiting)
        #expect(h.presenter.shownState == .acting && h.presenter.isHolding)
        h.scheduler.advance(by: .seconds(1))
        #expect(h.presenter.shownState == .waiting && h.beam.style == .none)
    }

    @Test("Reduce Motion turned on mid-wave takes the layers down and shows the static image; off again brings the wave back")
    func reduceMotionToggles() throws {
        let h = try IconHarness()
        h.presenter.show(.acting)
        let rays = h.rays
        h.reducesMotion = true
        h.presenter.motionSettingChanged()
        #expect(h.beam.style == .still && h.rays.isEmpty)
        #expect(rays.allSatisfy { h.animation($0) == nil && $0.superview == nil })
        let shown = try #require(h.button.image)
        #expect(try alphas(shown) == alphas(h.renderer.icon(for: .acting).image))
        h.presenter.motionSettingChanged()
        #expect(h.beam.style == .still)
        h.reducesMotion = false
        h.presenter.motionSettingChanged()
        #expect(h.beam.style == .layers && h.rays.count == 3 && h.rays.allSatisfy { h.animation($0) != nil })
        #expect(h.scheduler.handles.isEmpty)
    }

    @Test("a motion change while idle starts nothing")
    func motionChangeIdle() throws {
        let h = try IconHarness()
        h.presenter.show(.waiting)
        h.presenter.motionSettingChanged()
        h.reducesMotion = true
        h.presenter.motionSettingChanged()
        h.reducesMotion = false
        h.presenter.motionSettingChanged()
        #expect(h.scheduler.handles.isEmpty && h.rays.isEmpty && h.beam.style == .none)
    }

    @Test("a change of appearance redraws the rays in the new tint, the same as the cell's own body")
    func appearanceRetints() throws {
        let h = try IconHarness()
        h.button.appearance = NSAppearance(named: .vibrantLight)
        h.presenter.show(.acting)
        for (name, white) in [(NSAppearance.Name.aqua, CGFloat(0)), (.darkAqua, 1), (.aqua, 0), (.vibrantDark, 0.74)] {
            let requests = h.rays.map(\.redrawRequests)
            h.button.appearance = NSAppearance(named: name)
            #expect(h.rays.map(\.redrawRequests) == requests.map { $0 + 1 }, "\(name.rawValue): each ray is marked to draw again, once")
            let draws = h.rays[2].draws
            let color = try #require(strongest(try render(h.rays[2])))
            #expect(h.rays[2].draws > draws)
            #expect(abs(color.redComponent - white) < 0.03 && abs(color.blueComponent - white) < 0.03, "\(name.rawValue): \(color)")
        }
    }

    @Test("the rays line up with the body and take its tint: the button with its rays draws exactly the static acting icon")
    func raysMatchStaticIcon() throws {
        for name in [NSAppearance.Name.aqua, .darkAqua, .vibrantLight, .vibrantDark] {
            let wave = try IconHarness()
            wave.button.appearance = NSAppearance(named: name)
            wave.presenter.show(.acting)
            let still = try IconHarness()
            still.button.appearance = NSAppearance(named: name)
            still.reducesMotion = true
            still.presenter.show(.acting)
            #expect(still.button.subviews.isEmpty)
            let drawn = try render(wave.button), expected = try render(still.button)
            #expect(difference(drawn, expected) <= 2.0 / 255, "\(name.rawValue): off by \(difference(drawn, expected))")
            wave.button.highlight(true)
            still.button.highlight(true)
            wave.presenter.highlightMayHaveChanged()
            #expect(difference(try render(wave.button), try render(still.button)) <= 2.0 / 255, "\(name.rawValue), highlighted")
        }
    }

    @Test("the menu's opening redraws the rays and puts back an animation that went missing, in step")
    func highlightRedraws() throws {
        let h = try IconHarness()
        h.presenter.show(.acting)
        let began = try #require(h.animation(h.rays[0])).beginTime
        let requests = h.rays.map(\.redrawRequests)
        h.rays[1].layer?.removeAnimation(forKey: StatusBeamWave.animationKey)
        h.presenter.highlightMayHaveChanged()
        #expect(h.rays.map(\.redrawRequests) == requests.map { $0 + 1 })
        #expect(h.rays.compactMap(h.animation).map(\.beginTime) == [began, began, began])
    }

    @Test("the menu tracker tells the beam once when the menu opens and once when it closes (the button's highlight)")
    func trackerReportsOpenChanges() {
        let menu = NSMenu(title: "Offstage")
        let tracker = MenuOpenTracker()
        var changes = 0
        tracker.onOpenChanged = { changes += 1 }
        tracker.menuWillOpen(menu)
        tracker.menuWillOpen(menu)
        #expect(changes == 1)
        tracker.menuDidClose(menu)
        tracker.menuDidClose(menu)
        #expect(changes == 2)
    }

    @Test("stop takes down the hold and the wave")
    func stopClears() throws {
        let h = try IconHarness()
        h.presenter.show(.acting)
        h.presenter.show(.waiting)
        h.presenter.stop()
        #expect(h.scheduler.live == 0 && h.rays.isEmpty && h.beam.style == .none)
    }

    @Test("without the glyphs only the label follows, with no beam")
    func noRenderer() {
        let button = NSStatusBarButton(frame: NSRect(x: 0, y: 0, width: 24, height: 22))
        let scheduler = ManualBeamScheduler()
        let presenter = StatusIconPresenter(button: button, renderer: nil, scheduler: scheduler)
        presenter.show(.acting)
        #expect(presenter.beam == nil && button.subviews.isEmpty && button.image == nil)
        #expect(button.accessibilityLabel() == StatusIconState.acting.accessibilityDescription)
    }

    @Test("the accessibility descriptions are unchanged")
    func descriptionUnchanged() {
        #expect(StatusIconState.allCases.map(\.accessibilityDescription) == [
            "Offstage, no sessions", "Offstage, sessions are waiting", "Offstage, an agent is acting",
            "Offstage, a session needs you", "Offstage, paused or needs attention",
        ])
    }
}

@Suite("Status beam fallback frames (ofs-ml8.23)")
@MainActor
struct StatusBeamFallbackTests {
    @Test("frames: a timer at 20 a second sets the frames in order, and is gone when acting ends")
    func framesAdvance() throws {
        let h = try IconHarness(drawing: .frames)
        h.presenter.show(.acting)
        #expect(h.beam.style == .frames && h.rays.isEmpty)
        #expect(h.scheduler.intervals == [.milliseconds(50)])
        let frames = 34
        h.scheduler.advance(by: .milliseconds(50 * frames))
        #expect(h.beam.framesSet == frames && h.beam.frameIndex == (frames - 1) % 32)
        h.presenter.show(.waiting)
        h.scheduler.advance(by: .seconds(1))
        #expect(h.beam.style == .none && h.scheduler.live == 0 && !h.beam.isTimerRunning)
        let set = h.beam.framesSet
        h.scheduler.advance(by: .seconds(1))
        #expect(h.beam.framesSet == set)
    }

    @Test("frames: a tick that finds Reduce Motion on stops the timer and shows the static image")
    func framesSeeReduceMotion() throws {
        let h = try IconHarness(drawing: .frames)
        h.presenter.show(.acting)
        h.scheduler.advance(by: .milliseconds(50))
        h.reducesMotion = true
        h.scheduler.advance(by: .milliseconds(50))
        #expect(h.beam.style == .still && h.scheduler.live == 0 && h.beam.framesSet == 1)
    }

    @Test("the real frame timer has no tolerance and runs in the common modes; the hold's one-shot fires once")
    func realTimers() throws {
        let scheduler = RunLoopBeamScheduler()
        let frame = try #require(scheduler.schedule(every: .milliseconds(50)) {} as? RunLoopBeamScheduler.Handle)
        #expect(frame.timer.tolerance == 0 && frame.timer.timeInterval == 0.05 && frame.timer.isValid)
        frame.cancel()
        #expect(!frame.timer.isValid)
        let hold = try #require(scheduler.schedule(after: .seconds(1)) {} as? RunLoopBeamScheduler.Handle)
        #expect(hold.timer.timeInterval == 0 || hold.timer.timeInterval == 1, "a one-shot")
        #expect(abs(hold.timer.tolerance - 0.1) < 1e-9)
        hold.cancel()
        #expect(!hold.timer.isValid)
    }
}

@Suite("Status beam images (ofs-ml8.23)")
@MainActor
struct StatusBeamImageTests {
    /// The filled glyph's body path alone, from the asset: the subpath that starts at "M8 1", before the top ray's "m".
    private func bodyAlone() throws -> NSImage {
        let url = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().appendingPathComponent("assets/menubar/lucide-extended-spotlight-filled.svg")
        let svg = try String(contentsOf: url, encoding: .utf8)
        let start = try #require(svg.range(of: "M8 1"))
        let end = try #require(svg.range(of: "m", range: start.upperBound..<svg.endIndex))
        let body = String(svg[start.lowerBound..<end.lowerBound])
        let document = """
            <svg xmlns="http://www.w3.org/2000/svg" width="24" height="24" viewBox="0 0 24 24"><path d="\(body)" fill="black"/></svg>
            """
        let image = try #require(NSImage(data: Data(document.utf8)))
        image.size = StatusIconRenderer.pointSize
        return image
    }

    @Test("the body is the glyph's body path, whole, with none of the rays")
    func bodyIsWhole() throws {
        let renderer = try beamTestRenderer()
        let body = try alphas(renderer.beamBody())
        let expected = try alphas(bodyAlone())
        let worst = zip(body, expected).map { abs(Int($0) - Int($1)) }.max() ?? 255
        #expect(worst <= 3, "differs by \(worst) of 255")
        #expect(renderer.beamBody().isTemplate)
    }

    @Test("body and rays add up to the acting glyph, each ray's ink stays in its region, and the regions do not overlap")
    func piecesAddUp() throws {
        let renderer = try beamTestRenderer()
        let full = try alphas(renderer.icon(for: .acting).image)
        let body = try alphas(renderer.beamBody())
        let rays = try (0..<3).map { try alphas(renderer.beamRay($0)) }
        var worst = 0
        for index in full.indices {
            let sum = Int(body[index]) + rays.reduce(0) { $0 + Int($1[index]) }
            worst = max(worst, abs(sum - Int(full[index])))
        }
        #expect(worst <= 3, "the pieces differ from the glyph by \(worst) of 255")
        let regions = StatusIconRenderer.beamRayRegions
        for (ray, pixels) in rays.enumerated() {
            #expect(renderer.beamRay(ray).isTemplate)
            let inside = regions[ray].reduce(0) { $0 + ink(pixels, in: $1) }
            let total = pixels.reduce(0) { $0 + Int($1) }
            #expect(total > 0 && inside == total, "ray \(ray): \(inside) of \(total) inside its region")
        }
        for (a, first) in regions.enumerated() {
            for second in regions[(a + 1)...].joined() {
                #expect(first.allSatisfy { !$0.intersects(second) }, "region \(a) overlaps \(second)")
            }
        }
        // The ink of the rays is the glyph's ink outside the body.
        let bodyAloneInk = try alphas(bodyAlone()).reduce(0) { $0 + Int($1) }
        let rayInk = rays.joined().reduce(0) { $0 + Int($1) }
        let fullInk = full.reduce(0) { $0 + Int($1) }
        #expect(abs(fullInk - bodyAloneInk - rayInk) < fullInk / 200, "\(fullInk) - \(bodyAloneInk) vs \(rayInk)")
    }

    @Test("the fallback's frames: template images the icon's size, one per 50 ms of the period")
    func frameShape() throws {
        let frames = try beamTestRenderer().actingFrames()
        #expect(frames.count == 32)
        for frame in frames {
            #expect(frame.image.isTemplate && frame.image.size == StatusIconRenderer.pointSize && !frame.appearsDisabled)
        }
    }

    @Test("each fallback frame's rays carry their levels, and the body is the same in every frame")
    func framesFollowLevels() throws {
        let renderer = try beamTestRenderer()
        let full = try alphas(renderer.icon(for: .acting).image)
        let regions = StatusIconRenderer.beamRayRegions
        let fullInk = regions.map { $0.reduce(0) { $0 + ink(full, in: $1) } }
        let side = 18 * 8
        let bodyColumns = 0..<Int(14.0 * Double(side) / 24)
        for (frame, levels) in zip(renderer.actingFrames(), StatusIconRenderer.beamFrameLevels) {
            let pixels = try alphas(frame.image)
            for (ray, level) in levels.enumerated() {
                let ratio = Double(regions[ray].reduce(0) { $0 + ink(pixels, in: $1) }) / Double(fullInk[ray])
                #expect(abs(ratio - Double(level)) < 0.06, "ray \(ray): \(ratio) vs \(level)")
            }
            let differing = (0..<side).reduce(0) { total, row in
                total + bodyColumns.filter { pixels[row * side + $0] != full[row * side + $0] }.count
            }
            #expect(differing == 0)
        }
    }
}

