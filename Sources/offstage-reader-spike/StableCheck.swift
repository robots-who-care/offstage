import Foundation

/// `stable`: can an agent tell a still element from a moving one on a hidden page? Playwright's
/// own check counts animation frames, which a hidden page barely renders. Timer-based checks
/// stand in: one timed by the page's own timers (Playwright's two-sample rule, 100 ms apart), and
/// three timed by the host between script calls, which call the element stable once its rect
/// has not changed for 200, 600 or 1,000 ms.
@MainActor
struct StableCheck {
    let source: String
    let fixtureBase: URL

    /// Motion for the timer and rAF targets lasts this long after the start event.
    static let motionMs = 1500
    /// A check gives up and says "moving" after this long.
    static let limitMs = 4000
    /// The host checks' windows: how long the rect must hold still.
    static let hostWindowsMs = [200, 600, 1000]

    func run() async throws -> [String: Any] {
        var report: [String: Any] = ["motionMs": Self.motionMs, "limitMs": Self.limitMs,
                                     "hostWindowsMs": Self.hostWindowsMs,
                                     "pageTimerRule": "unchanged over 2 consecutive samples 100 ms apart (page setTimeout)"]
        for view in [ViewState.hidden, .suspended] {
            report[view.rawValue] = try await PageHost.with { page in
                try await measure(view, page: page)
            }
        }
        return report
    }

    private func measure(_ view: ViewState, page: PageHost) async throws -> [String: Any] {
        var record: [String: Any] = ["load": try await page.load(fixtureBase.appendingPathComponent("stable.html"))]
        _ = try await PlaywrightReader(page: page, source: source).install()
        record["processAtStart"] = page.processState()
        record["cadence"] = try await cadence(page)
        record["cssMotionObserved"] = try await observeMotion(page, id: "css")
        var targets: [String: Any] = [:]
        for target in ["static", "css", "timer", "raf"] {
            var methods: [String: Any] = [:]
            for method in ["page-timer"] + Self.hostWindowsMs.map({ "host-\($0)" }) {
                methods[method] = try await checkOnce(method, target: target, view: view, page: page)
            }
            targets[target] = methods
        }
        // Last, because a frame request the hidden page never serves may change how the process
        // idles: whether it suspends again afterwards is measured below.
        for target in ["static", "timer"] {
            var methods = targets[target] as? [String: Any] ?? [:]
            methods["playwright-raf"] = try await checkOnce("playwright-raf", target: target, view: view, page: page)
            targets[target] = methods
        }
        record["targets"] = targets
        record["suspendsAfterPendingFrameRequest"] = await page.waitUntilSuspended(timeout: .seconds(20)) as Any
        return record
    }

    /// One check from the view's starting state, with the motion it needs and what the page's
    /// own motion counter says about the verdict.
    private func checkOnce(_ method: String, target: String, view: ViewState, page: PageHost) async throws -> [String: Any] {
        var suspendWait: Double?
        if view == .suspended { suspendWait = await page.waitUntilSuspended(timeout: .seconds(20)) }
        let stateBefore = page.processState()
        let moves = target == "timer" || target == "raf"
        if moves { try await startMotion(page, kind: target) }
        var result = try await check(method, target: target, page: page)
        result["stateBefore"] = stateBefore
        result["suspendWaitSeconds"] = suspendWait as Any
        if moves {
            let atVerdict = try await motion(page, id: target)
            try? await Task.sleep(for: .milliseconds(Self.motionMs + 300))
            let after = try await motion(page, id: target)
            result["motionStepsAtVerdict"] = atVerdict["steps"]
            result["motionStepsTotal"] = after["steps"]
            let stepsAtVerdict = atVerdict["steps"] as? Int ?? 0
            let stepsTotal = after["steps"] as? Int ?? 0
            result["falseStable"] = (result["verdict"] as? String) == "stable" && stepsTotal > stepsAtVerdict
        }
        return result
    }

    private func motion(_ page: PageHost, id: String) async throws -> [String: Any] {
        try await page.scripts.json(StableScripts.motionState, ["id": id], in: ReaderWorld.world) as? [String: Any] ?? [:]
    }

    // MARK: Checks

    private func check(_ method: String, target: String, page: PageHost) async throws -> [String: Any] {
        let started = ContinuousClock.now
        switch method {
        case "playwright-raf":
            do {
                let reply = try await page.scripts.json(StableScripts.playwrightStable, ["id": target], in: ReaderWorld.world,
                                                        timeout: .milliseconds(Self.limitMs))
                return ["verdict": reply, "ms": started.duration(to: .now).milliseconds]
            } catch SpikeError.timedOut {
                return ["verdict": "no answer (timed out)", "ms": started.duration(to: .now).milliseconds]
            }
        case "page-timer":
            // The page's timers stop if WebKit suspends the process mid-check, so this can hang.
            do {
                let reply = try await page.scripts.json(StableScripts.pageTimerStable, ["id": target, "limit": Self.limitMs],
                                                        in: ReaderWorld.world, timeout: .seconds(15))
                var result = reply as? [String: Any] ?? [:]
                result["wallMs"] = started.duration(to: .now).milliseconds
                return result
            } catch SpikeError.timedOut {
                return ["verdict": "no answer (timed out)", "ms": started.duration(to: .now).milliseconds]
            }
        default:
            return try await hostTimerStable(page, target: target, windowMs: Int(method.dropFirst("host-".count)) ?? 200)
        }
    }

    /// Samples the rect from the host every 100 ms (the host's clock, not the page's timers) and
    /// calls it stable once it has not changed for `windowMs`.
    private func hostTimerStable(_ page: PageHost, target: String, windowMs: Int) async throws -> [String: Any] {
        let started = ContinuousClock.now
        var last: String?
        var lastChange = started
        var samples = 0
        while started.duration(to: .now) < .milliseconds(Self.limitMs) {
            let rect = try await page.scripts.json(StableScripts.rect, ["id": target], in: ReaderWorld.world) as? String
            samples += 1
            if rect != last {
                last = rect
                lastChange = .now
            } else if lastChange.duration(to: .now) >= .milliseconds(windowMs) {
                return ["verdict": "stable", "ms": started.duration(to: .now).milliseconds, "samples": samples]
            }
            try await Task.sleep(for: .milliseconds(100))
        }
        return ["verdict": "moving", "ms": started.duration(to: .now).milliseconds, "samples": samples]
    }

    // MARK: Page facts

    /// Animation frames and 10 ms timer ticks in one second of host time, counted in the page.
    private func cadence(_ page: PageHost) async throws -> Any {
        _ = try await page.scripts.json(StableScripts.startCadence, in: ReaderWorld.world)
        try await Task.sleep(for: .seconds(1))
        return try await page.scripts.json(StableScripts.readCadence, in: ReaderWorld.world)
    }

    /// The CSS-animated element's rect, sampled by the host 10 times over a second.
    private func observeMotion(_ page: PageHost, id: String) async throws -> [String: Any] {
        var rects: [String] = []
        for _ in 0..<10 {
            if let rect = try await page.scripts.json(StableScripts.rect, ["id": id], in: ReaderWorld.world) as? String { rects.append(rect) }
            try await Task.sleep(for: .milliseconds(100))
        }
        return ["distinctRects": Set(rects).count, "samples": rects.count]
    }

    private func startMotion(_ page: PageHost, kind: String) async throws {
        _ = try await page.scripts.json(StableScripts.startMotion, ["kind": kind, "duration": Self.motionMs], in: ReaderWorld.world)
    }
}

enum StableScripts {
    static let rect = """
        const r = document.getElementById(id).getBoundingClientRect();
        return JSON.stringify([r.x, r.y, r.width, r.height].join(','));
        """

    /// Playwright's own check: `checkElementStates(['stable'])`, which counts animation frames.
    static let playwrightStable = """
        const reader = globalThis.__ofsReader;
        const result = await reader.checkElementStates(document.getElementById(id), ['stable'], true);
        return JSON.stringify(result === undefined ? 'stable' : result);
        """

    /// The same rule as the host check, timed by the page's own `setTimeout`.
    static let pageTimerStable = """
        const element = document.getElementById(id);
        const started = performance.now();
        const delays = [];
        return await new Promise(resolve => {
          let last = null, same = 0, samples = 0, previous = started;
          const tick = () => {
            const now = performance.now();
            if (samples > 0) delays.push(Math.round(now - previous));
            previous = now;
            samples += 1;
            const r = element.getBoundingClientRect();
            const key = [r.x, r.y, r.width, r.height].join(',');
            if (key === last) {
              same += 1;
              if (same >= 2) return resolve(JSON.stringify({ verdict: 'stable', ms: Math.round(now - started), samples, delays }));
            } else {
              same = 0;
              last = key;
            }
            if (now - started > limit) return resolve(JSON.stringify({ verdict: 'moving', ms: Math.round(now - started), samples, delays }));
            setTimeout(tick, 100);
          };
          tick();
        });
        """

    static let startCadence = """
        const counts = { frames: 0, ticks: 0, stopped: false };
        globalThis.__ofsCadence = counts;
        const frame = () => { if (counts.stopped) return; counts.frames += 1; requestAnimationFrame(frame); };
        const tick = () => { if (counts.stopped) return; counts.ticks += 1; setTimeout(tick, 10); };
        requestAnimationFrame(frame);
        setTimeout(tick, 10);
        return JSON.stringify(true);
        """

    static let readCadence = """
        const counts = globalThis.__ofsCadence;
        counts.stopped = true;
        return JSON.stringify({ framesPerSecond: counts.frames, ticksPerSecond: counts.ticks, visibilityState: document.visibilityState });
        """

    /// How many steps the page's own motion made, from the counter the fixture keeps.
    static let motionState = """
        const element = document.getElementById(id);
        return JSON.stringify({ steps: Number(element.dataset.steps || 0),
                                msSinceLastStep: Date.now() - Number(element.dataset.lastStep || 0) });
        """

    /// Fires the fixture's start event from this world; the page's own script moves the element.
    static let startMotion = """
        document.body.dataset.duration = String(duration);
        document.dispatchEvent(new Event(kind === 'timer' ? 'fixture-timer' : 'fixture-raf'));
        return JSON.stringify(true);
        """
}
