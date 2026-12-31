import AppKit
import Foundation
import OffstageEngine
import SPIGuard
import Testing
import WebKit
@_spi(Check) @testable import WebKitEngine

/// Pages that wait on rendering (ofs-od0; docs/architecture.md, "Pages that wait on rendering") on the loopback fixture
/// `frame-callbacks.html`, whose code input is added only from one kind of callback. A hidden tab runs no animation frames
/// and holds animations at their start, so a read and a timed-out wait on such a page report the rendering it waits on
/// (`RenderingWait`): the frames it asked for and the animations held. A page whose input comes from a timer or an
/// observer gets it hidden and reports nothing; a live tab renders every variant and reports nothing. The rendering read
/// leaves the process free to suspend.
///
/// Safety: hidden tabs have no window; the live tests use the engine's parked session window (alpha 0, off every display,
/// never key) and run alone; a sentinel samples this process's on-screen windows every 10 ms (`HostingModeRig`).
@MainActor
@Suite("Frame callbacks and rendering waits", .serialized, .registryIsolated, .timeLimit(.hangBackstop))
struct FrameCallbackTests {
    init() {
        _ = NSApplication.shared
        AppKitPatches.suppressAlertBeeps()
    }

    /// Polls the page's own record until the input is there or `wait` passes; whether it came.
    private static func inputArrives(_ rig: HostingModeRig, within wait: Duration) async throws -> Bool {
        let started = ContinuousClock.now
        repeat {
            if try await rig.page("return !!document.querySelector('input[name=otc]')") as? Bool == true { return true }
            try await Task.sleep(for: .milliseconds(100))
        } while ContinuousClock.now - started < wait
        return false
    }

    @Test("hidden: a read reports the frames asked for and the animations held, and lacks the input; timer and observer pages get the input and report nothing; the process still suspends",
          .runLimit(.minutes(2)))
    func hiddenReads() async throws {
        let rig = try await HostingModeRig.open(.hidden, label: "rendering-hidden", firstPage: "frame-callbacks.html?variant=raf")
        let expected: [(variant: String, wait: RenderingWait?)] = [
            ("raf", RenderingWait(framesAsked: 1, heldAnimations: 0)),
            ("raf-after-fetch", RenderingWait(framesAsked: 1, heldAnimations: 0)),
            ("animationend", RenderingWait(framesAsked: 0, heldAnimations: 1)),
            ("transitionend", RenderingWait(framesAsked: 0, heldAnimations: 1)),
            ("waapi", RenderingWait(framesAsked: 0, heldAnimations: 1)),
            ("timer", nil),
            ("intersection", nil),
            ("resize", nil),
        ]
        for (variant, wait) in expected {
            try await rig.navigate("frame-callbacks.html?variant=\(variant)")
            let arrives = try await Self.inputArrives(rig, within: .milliseconds(wait == nil ? 2_000 : 600))
            #expect(arrives == (wait == nil), "\(variant): the input \(arrives ? "came" : "never came") in a hidden tab")
            let read = try await rig.engine.read(rig.tab, as: .text, timeout: .seconds(10))
            #expect(read.renderingWait == wait, "\(variant): \(String(describing: read.renderingWait))")
            #expect(read.body.contains("Security digits") == (wait == nil), "\(variant): \(read.body)")
            if variant == "raf" {
                // A second read: the counter counts the page's requests, never the reader's own.
                #expect(try await rig.engine.read(rig.tab, as: .snapshot, timeout: .seconds(10)).renderingWait == wait, "raf again")
                #expect(try await rig.page("return !!document.querySelector('input[name=otc]')") as? Bool == false,
                        "the reading ran no frame")
            }
        }
        // One page asking for two frames, in a frame-callbacks page that has a loop and the raf variant.
        try await rig.navigate("frame-callbacks.html?variant=raf&loop=1")
        #expect(try await rig.engine.read(rig.tab, as: .text, timeout: .seconds(10)).renderingWait == RenderingWait(framesAsked: 2, heldAnimations: 0))

        // The rendering read asks for no frame it leaves pending: the hidden page's process suspends as any page's does.
        try await rig.navigate("frame-callbacks.html?variant=raf")
        _ = try await rig.engine.read(rig.tab, as: .text, timeout: .seconds(10))
        let suspended = try await rig.waitForSuspension(limit: .seconds(30))
        #expect(suspended != nil, "the page's process did not suspend within 30 s after a rendering read")
        print("FRAME-CALLBACKS suspended-after-rendering-read=\(suspended.map { "\($0)" } ?? "never")")
        rig.checkUnseen("hidden")
        await rig.stop()
    }

    @Test("hidden: a wait for the code that times out reports the rendering the page waits on; one that is met reports nothing",
          .runLimit(.minutes(1)))
    func hiddenWait() async throws {
        let rig = try await HostingModeRig.open(.hidden, label: "rendering-wait", firstPage: "frame-callbacks.html?variant=animationend")
        let unmet = try await rig.engine.waitForCondition(PageCondition(text: "Security digits"), in: rig.tab, timeout: .milliseconds(800))
        #expect(unmet.end == .timedOut && unmet.renderingWait == RenderingWait(framesAsked: 0, heldAnimations: 1), "\(unmet)")
        try await rig.navigate("frame-callbacks.html?variant=timer")
        let met = try await rig.engine.waitForCondition(PageCondition(text: "Security digits"), in: rig.tab, timeout: .seconds(5))
        #expect(met.end == .met && met.renderingWait == nil, "\(met)")
        // A fixed-time wait reads nothing.
        try await rig.navigate("frame-callbacks.html?variant=raf")
        let fixed = try await rig.engine.waitForCondition(PageCondition(), in: rig.tab, timeout: .milliseconds(200))
        #expect(fixed.renderingWait == nil)
        await rig.stop()
    }

    @Test("live: every variant adds its input and nothing is reported; a hidden page that goes live in place gets its input; frames asked while visible are not counted after it goes hidden in place",
          .runLimit(.minutes(2)), .runsAlone)
    func live() async throws {
        let rig = try await HostingModeRig.open(.live, label: "rendering-live", firstPage: "frame-callbacks.html?variant=timer")
        for variant in ["raf", "raf-after-fetch", "animationend", "transitionend", "waapi"] {
            try await rig.navigate("frame-callbacks.html?variant=\(variant)")
            #expect(try await Self.inputArrives(rig, within: .seconds(3)), "\(variant): the input never came in a live tab")
            #expect(try await rig.engine.read(rig.tab, as: .text, timeout: .seconds(10)).renderingWait == nil, "\(variant)")
        }

        // A live page with a frame loop: once it goes hidden in place (a changed field keeps its view), the frames it asked
        // for while visible are not counted, and one it asks for after is.
        try await rig.navigate("frame-callbacks.html?variant=timer&loop=1")
        #expect(try await rig.page("return window.__fc.loopFrames") as? Int ?? 0 > 0, "the loop runs live")
        _ = try await rig.page("document.getElementById('note').value = 'changed'; return true")
        let hidden = try await rig.engine.switchHosting(.hidden, ofTab: rig.tab)
        #expect(hidden.map(\.method) == [.inPlace], "\(hidden)")
        // The page hears of it a moment after the view leaves the window.
        var visibility = ""
        for _ in 0..<20 {
            visibility = try await rig.page("return document.visibilityState") as? String ?? "?"
            if visibility == "hidden" { break }
            try await Task.sleep(for: .milliseconds(50))
        }
        #expect(visibility == "hidden")
        #expect(try await rig.engine.read(rig.tab, as: .text, timeout: .seconds(10)).renderingWait == nil,
                "frames asked while the page was visible are not counted")
        _ = try await rig.page("requestAnimationFrame(() => {}); return true")
        #expect(try await rig.engine.read(rig.tab, as: .text, timeout: .seconds(10)).renderingWait == RenderingWait(framesAsked: 1, heldAnimations: 0))
        rig.checkUnseen("live")
        await rig.stop()

        // Hidden, then live in place: the waiting callbacks run (ofs-57v.15 builds on this).
        for variant in ["raf", "animationend"] {
            let hiddenRig = try await HostingModeRig.open(.hidden, label: "rendering-then-live", firstPage: "frame-callbacks.html?variant=\(variant)")
            #expect(try await hiddenRig.engine.read(hiddenRig.tab, as: .text, timeout: .seconds(10)).renderingWait != nil, "\(variant)")
            let switched = try await hiddenRig.engine.switchHosting(.live, ofTab: hiddenRig.tab)
            #expect(switched.map(\.method) == [.inPlace], "\(switched)")
            #expect(try await Self.inputArrives(hiddenRig, within: .seconds(2)), "\(variant): live in place did not run the waiting callback")
            #expect(try await hiddenRig.engine.read(hiddenRig.tab, as: .text, timeout: .seconds(10)).renderingWait == nil, "\(variant)")
            hiddenRig.checkUnseen("then live \(variant)")
            await hiddenRig.stop()
        }
    }
}
