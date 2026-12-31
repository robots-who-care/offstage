import AppKit
import Foundation
import OffstageEngine
import SPIGuard
import Testing
import WebKit
@_spi(Check) @testable import WebKitEngine

/// The measurement behind ofs-od0 (docs/architecture.md, "Pages that wait on rendering"): which callbacks a page adds its
/// next control from fire in each hosting mode, on the loopback fixture `frame-callbacks.html`. Opt-in, because it mostly
/// records WebKit's behavior: `OFFSTAGE_MEASURE_FRAME_CALLBACKS=1 scripts/swiftpm.zsh test --filter FrameCallbackMeasureTests`.
/// It prints one line per cell, prefixed `FRAME-CALLBACKS-MEASURE`. Every window stays off every display (`HostingModeRig`).
@MainActor
@Suite("Frame callback measurements", .serialized,
       .enabled(if: ProcessInfo.processInfo.environment["OFFSTAGE_MEASURE_FRAME_CALLBACKS"] == "1"), .registryIsolated,
       .timeLimit(.hangBackstop))
struct FrameCallbackMeasureTests {
    init() {
        _ = NSApplication.shared
        AppKitPatches.suppressAlertBeeps()
    }

    static let variants = ["timer", "raf", "raf-after-fetch", "animationend", "transitionend", "waapi", "intersection",
                           "intersection-early", "resize"]

    /// How long a cell waits for the input after the load.
    static let wait: Duration = .milliseconds(2500)

    /// Polls the page's own record until the input is there or `wait` passes.
    private static func waitForInput(_ rig: HostingModeRig, wait: Duration = wait) async throws -> [String: Any] {
        let started = ContinuousClock.now
        var state: [String: Any] = [:]
        while ContinuousClock.now - started < wait {
            state = try await rig.page("return Object.assign({ present: !!document.querySelector('input[name=otc]') }, window.__fc)")
                as? [String: Any] ?? [:]
            if state["present"] as? Bool == true { break }
            try await Task.sleep(for: .milliseconds(100))
        }
        return state
    }

    /// What Offstage's own world can see of the page's waits without touching the page: the document's frame-request
    /// counter (a request made and canceled at once returns the next id) and the animations `getAnimations()` lists.
    private static func agentView(_ rig: HostingModeRig) async throws -> [String: Any] {
        try await rig.agent("""
            const id = requestAnimationFrame(() => {});
            cancelAnimationFrame(id);
            const animations = document.getAnimations().map(a => {
              const timing = a.effect && a.effect.getComputedTiming ? a.effect.getComputedTiming() : {};
              return { kind: a.constructor.name, playState: a.playState, pending: a.pending,
                       currentTime: a.currentTime, endTime: timing.endTime };
            });
            return { frameId: id, animations, visibility: document.visibilityState,
                     timeline: document.timeline ? document.timeline.currentTime : null };
            """) as? [String: Any] ?? [:]
    }

    private static func line(_ values: [String: Any]) -> String {
        let data = (try? JSONSerialization.data(withJSONObject: values, options: [.sortedKeys])) ?? Data()
        return String(data: data, encoding: .utf8) ?? "?"
    }

    @Test("measure: which callbacks add the code input in a hidden, a parked (occluded) and a live tab, and after a hidden tab goes live in place",
          .runLimit(.minutes(6)), .runsAlone)
    func measure() async throws {
        for mode in HostingModeRig.Mode.allCases {
            let rig = try await HostingModeRig.open(mode, label: "frame-callbacks-\(mode.rawValue)",
                                                    firstPage: "frame-callbacks.html?variant=timer")
            for variant in Self.variants {
                try await rig.navigate("frame-callbacks.html?variant=\(variant)")
                let loaded = ContinuousClock.now
                let state = try await Self.waitForInput(rig)
                let agent = try await Self.agentView(rig)
                let elapsed = ContinuousClock.now - loaded
                print("FRAME-CALLBACKS-MEASURE mode=\(mode.rawValue) variant=\(variant) present=\(state["present"] as? Bool ?? false) "
                    + "after-ms=\(Int(elapsed.components.seconds * 1000 + elapsed.components.attoseconds / 1_000_000_000_000_000)) "
                    + "page=\(Self.line(state)) agent=\(Self.line(agent))")
            }
            rig.checkUnseen(mode.rawValue)
            await rig.stop()
        }

        // Hidden, then live in place: does a callback the hidden page never ran fire once the tab goes live?
        for variant in Self.variants where variant != "timer" {
            let rig = try await HostingModeRig.open(.hidden, label: "frame-callbacks-then-live", firstPage: "frame-callbacks.html?variant=\(variant)")
            let before = try await Self.waitForInput(rig, wait: .milliseconds(1500))
            let agentBefore = try await Self.agentView(rig)
            let switched = try await rig.engine.switchHosting(.live, ofTab: rig.tab)
            let after = try await Self.waitForInput(rig, wait: .milliseconds(1500))
            print("FRAME-CALLBACKS-MEASURE mode=hidden-then-live variant=\(variant) present-hidden=\(before["present"] as? Bool ?? false) "
                + "present-live=\(after["present"] as? Bool ?? false) switch=\(switched.map { "\($0.method.rawValue) \(Int($0.elapsedMilliseconds)) ms" }) "
                + "page=\(Self.line(after)) agent-before=\(Self.line(agentBefore))")
            rig.checkUnseen("then-live \(variant)")
            await rig.stop()
        }

        // Does a frame request the hidden page never serves keep its process awake? The control (a timer page) against the
        // page that asked for one frame, and against the agent world's own request made and canceled at once.
        for variant in ["timer", "raf"] {
            let rig = try await HostingModeRig.open(.hidden, label: "frame-callbacks-suspend", firstPage: "frame-callbacks.html?variant=\(variant)")
            _ = try await Self.agentView(rig)
            let suspended = try await rig.waitForSuspension(limit: .seconds(20))
            print("FRAME-CALLBACKS-MEASURE suspension variant=\(variant) suspended-after=\(suspended.map { "\($0)" } ?? "never within 20 s") "
                + "state=\(String(describing: try await rig.processState()?.state))")
            await rig.stop()
        }
    }
}
