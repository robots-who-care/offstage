import AppKit
import Foundation
import Testing

@testable import HostShell

/// A scheduler the tests fire by hand.
@MainActor
final class ManualBeamScheduler: BeamScheduling {
    final class Handle: BeamTimerHandle {
        var canceled = false
        let fire: @MainActor () -> Void
        init(_ fire: @escaping @MainActor () -> Void) { self.fire = fire }
        func cancel() { canceled = true }
    }

    private(set) var handles: [Handle] = []
    private(set) var intervals: [Duration] = []
    var live: Int { handles.filter { !$0.canceled }.count }

    func schedule(every interval: Duration, _ fire: @escaping @MainActor () -> Void) -> any BeamTimerHandle {
        let handle = Handle(fire)
        handles.append(handle)
        intervals.append(interval)
        return handle
    }

    /// One clock tick: fires every timer still live (a canceled one never fires).
    func tick() { handles.filter { !$0.canceled }.forEach { $0.fire() } }
}

@MainActor
private final class BeamHarness {
    let scheduler = ManualBeamScheduler()
    var reduce = false
    var applied: [NSImage] = []
    var restores = 0
    var framesBuilt = 0
    let frames = (0..<4).map { _ in NSImage(size: NSSize(width: 18, height: 18)) }
    lazy var animator = StatusBeamAnimator(
        makeFrames: { [self] in framesBuilt += 1; return frames }, apply: { [self] in applied.append($0) },
        restoreStatic: { [self] in restores += 1 }, reducesMotion: { [self] in reduce }, scheduler: scheduler)
}

@Suite("Status beam sweep (ofs-ml8.23)")
@MainActor
struct StatusBeamAnimatorTests {
    @Test("no timer exists until the state is acting, and frames come two a second")
    func idleHasNoTimer() {
        let h = BeamHarness()
        #expect(h.animator.isRunning == false)
        #expect(h.scheduler.handles.isEmpty)
        h.scheduler.tick()
        #expect(h.applied.isEmpty)
        h.animator.setActing(true)
        #expect(h.animator.isRunning)
        #expect(h.scheduler.intervals == [.milliseconds(500)])
        #expect(h.applied.isEmpty, "the static image stays until the first tick")
    }

    @Test("frames advance one per tick, in order, and wrap")
    func advances() {
        let h = BeamHarness()
        h.animator.setActing(true)
        for _ in 0..<6 { h.scheduler.tick() }
        #expect(h.applied.count == 6)
        let expected = [0, 1, 2, 3, 0, 1].map { h.frames[$0] }
        #expect(zip(h.applied, expected).allSatisfy { $0 === $1 })
        #expect(h.framesBuilt == 1)
    }

    @Test("the timer is gone the moment the state leaves acting, and no later tick sets a frame")
    func stopsAtOnce() {
        let h = BeamHarness()
        h.animator.setActing(true)
        h.scheduler.tick()
        h.animator.setActing(false)
        #expect(h.animator.isRunning == false)
        #expect(h.scheduler.live == 0)
        let before = h.applied.count
        h.scheduler.tick()
        h.scheduler.tick()
        #expect(h.applied.count == before)
        #expect(h.restores == 0, "the caller shows the next state's own image")
    }

    @Test("acting again starts a new timer from the first frame; repeated setActing(true) makes one timer")
    func restarts() {
        let h = BeamHarness()
        h.animator.setActing(true)
        h.animator.setActing(true)
        #expect(h.scheduler.handles.count == 1)
        h.scheduler.tick(); h.scheduler.tick()
        h.animator.setActing(false)
        h.animator.setActing(true)
        #expect(h.scheduler.handles.count == 2)
        #expect(h.scheduler.live == 1)
        h.scheduler.tick()
        #expect(h.applied.last === h.frames[0])
    }

    @Test("Reduce Motion on at the start keeps the icon static: no timer, no frames")
    func reduceMotionAtStart() {
        let h = BeamHarness()
        h.reduce = true
        h.animator.setActing(true)
        #expect(h.animator.isRunning == false)
        #expect(h.scheduler.handles.isEmpty)
        #expect(h.framesBuilt == 0)
        h.scheduler.tick()
        #expect(h.applied.isEmpty && h.restores == 0)
    }

    @Test("Reduce Motion turned on mid-sweep stops the timer and restores the static image once")
    func reduceMotionMidSweep() {
        let h = BeamHarness()
        h.animator.setActing(true)
        h.scheduler.tick()
        h.reduce = true
        h.animator.motionSettingChanged()
        #expect(h.animator.isRunning == false)
        #expect(h.restores == 1)
        h.animator.motionSettingChanged()
        h.scheduler.tick()
        #expect(h.restores == 1)
        #expect(h.applied.count == 1)
    }

    @Test("Reduce Motion turned on before the first tick restores nothing, and turned off again resumes the sweep")
    func reduceMotionToggles() {
        let h = BeamHarness()
        h.animator.setActing(true)
        h.reduce = true
        h.animator.motionSettingChanged()
        #expect(h.restores == 0, "no frame was showing")
        h.reduce = false
        h.animator.motionSettingChanged()
        #expect(h.animator.isRunning)
        h.scheduler.tick()
        #expect(h.applied.count == 1)
    }

    @Test("a motion change while idle starts nothing")
    func motionChangeIdle() {
        let h = BeamHarness()
        h.animator.motionSettingChanged()
        h.reduce = true
        h.animator.motionSettingChanged()
        h.reduce = false
        h.animator.motionSettingChanged()
        #expect(h.scheduler.handles.isEmpty)
    }

    @Test("a tick that finds Reduce Motion on before its notification arrived stops the sweep")
    func tickSeesReduceMotion() {
        let h = BeamHarness()
        h.animator.setActing(true)
        h.scheduler.tick()
        h.reduce = true
        h.scheduler.tick()
        #expect(h.animator.isRunning == false)
        #expect(h.applied.count == 1)
        #expect(h.restores == 1)
    }

    @Test("the accessibility description is the state's, whatever the frame")
    func descriptionUnchanged() {
        #expect(StatusIconState.acting.accessibilityDescription == "Offstage, an agent is acting")
        #expect(StatusIconState.allCases.map(\.accessibilityDescription) == [
            "Offstage, no sessions", "Offstage, sessions are waiting", "Offstage, an agent is acting",
            "Offstage, a session needs you", "Offstage, paused or needs attention",
        ])
    }
}

@Suite("Status beam frames (ofs-ml8.23)")
@MainActor
struct StatusBeamFrameTests {
    private static let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()

    private func renderer() throws -> StatusIconRenderer {
        let assets = Self.root.appendingPathComponent("assets/menubar")
        return StatusIconRenderer(
            outline: try #require(StatusGlyph.load(contentsOf: assets.appendingPathComponent("lucide-spotlight.svg"))),
            filled: try #require(StatusGlyph.load(contentsOf: assets.appendingPathComponent("lucide-extended-spotlight-filled.svg"))))
    }

    private func pixels(_ image: NSImage) throws -> [UInt8] {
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

    private func ink(_ alphas: [UInt8], in ray: NSRect) -> Int {
        let side = 18 * 8, scale = Double(side) / 24
        var total = 0
        for row in Int(ray.minY * scale)..<Int(ray.maxY * scale) {
            for column in Int(ray.minX * scale)..<min(side, Int(ray.maxX * scale)) { total += Int(alphas[row * side + column]) }
        }
        return total
    }

    @Test("the sweep has four template frames, sized like the icon, none orange, none disabled")
    func frameShape() throws {
        let frames = try renderer().actingFrames()
        #expect(frames.count == StatusIconRenderer.beamSweep.count)
        #expect(frames.count >= 3)
        for frame in frames {
            #expect(frame.image.isTemplate)
            #expect(frame.image.size == StatusIconRenderer.pointSize)
            #expect(frame.appearsDisabled == false)
        }
    }

    @Test("one ray is fully lit per frame and the others are dimmed; the lit ray travels up and back down")
    func litRayMoves() throws {
        let renderer = try renderer()
        let full = try pixels(renderer.icon(for: .acting).image)
        let rays = StatusIconRenderer.beamRays
        let fullInk = rays.map { ink(full, in: $0) }
        #expect(fullInk.allSatisfy { $0 > 0 })
        var seen: [Int] = []
        for frame in renderer.actingFrames() {
            let alphas = try pixels(frame.image)
            let ratios = zip(rays, fullInk).map { Double(ink(alphas, in: $0.0)) / Double($0.1) }
            let lit = ratios.indices.filter { ratios[$0] > 0.95 }
            #expect(lit.count == 1, "\(ratios)")
            #expect(ratios.enumerated().allSatisfy { lit.contains($0.offset) || $0.element < 0.5 }, "\(ratios)")
            seen += lit
        }
        #expect(seen == StatusIconRenderer.beamSweep)
    }

    @Test("the body of the spotlight is the same in every frame")
    func bodyUnchanged() throws {
        let renderer = try renderer()
        let full = try pixels(renderer.icon(for: .acting).image)
        let side = 18 * 8
        let bodyColumns = 0..<Int(14.0 * Double(side) / 24)
        for frame in renderer.actingFrames() {
            let alphas = try pixels(frame.image)
            let differing = (0..<side).reduce(0) { total, row in
                total + bodyColumns.filter { alphas[row * side + $0] != full[row * side + $0] }.count
            }
            #expect(differing == 0)
        }
    }
}
