import AppKit
import Foundation
import OffstageEngine
import SPIGuard
import Testing
import WebKit
@_spi(Check) @testable import WebKitEngine

/// The measurements behind the stable check's design (ofs-vhe.4; docs/architecture.md, "Stable check"): what a hidden
/// page's timers, frames and animations do, in one script call and across separate calls, fresh and after the page's
/// process has been suspended. Opt-in, because it takes about six minutes and asserts nothing about the product:
/// `OFFSTAGE_MEASURE_STABLE=1 scripts/swiftpm.zsh test --filter StableMeasureTests`. It prints one JSON line per
/// measurement, prefixed `stable-measure:`.
@MainActor
@Suite("Stable check measurements", .serialized, .enabled(if: ProcessInfo.processInfo.environment["OFFSTAGE_MEASURE_STABLE"] == "1"), .registryIsolated, .timeLimit(.hangBackstop))
struct StableMeasureTests {
    init() {
        _ = NSApplication.shared
        AppKitPatches.suppressAlertBeeps()
    }

    @MainActor
    struct Page {
        let engine: WebKitEngine
        let tab: TabID
        let view: WKWebView
        let server: FixtureServer

        static func open(_ query: String = "") async throws -> Page {
            let server = try await FixtureServer.start()
            let engine = WebKitEngine()
            let session = try await engine.createSession(SessionOptions(storage: .ephemeral))
            let tab = try await engine.openTab(in: session)
            let view = try engine.webView(of: tab)
            view.configuration.userContentController.add(try await ReaderPage.fence())
            _ = try await engine.navigate(tab, to: .url(server.url("stable.html" + query)), timeout: .seconds(30))
            return Page(engine: engine, tab: tab, view: view, server: server)
        }

        func close() async {
            try? await engine.closeTab(tab)
            server.stop()
            #expect(ReaderPage.noWindowVisible, "a window of the test process was visible")
            #expect(!NSApp.isActive)
            #expect(BeepAttribution.suppressedBeepCount(for: view) == 0, "the page beeped")
        }

        func state() -> String {
            guard let pid = try? SPIWebView(view).webContentProcessIdentifier(), pid > 0,
                  let snapshot = (try? SPIProcesses.webContentProcesses())?.first(where: { $0.pid == pid }) else { return "none" }
            switch snapshot.state {
            case .foreground: return "fg"
            case .background: return "bg"
            case .suspended: return "susp"
            case .unknown(let raw): return "unknown\(raw)"
            }
        }

        func waitUntilSuspended(timeout: Duration = .seconds(40)) async -> Double? {
            let start = ContinuousClock.now
            while start.duration(to: .now) < timeout {
                if state() == "susp" { return Double(StableMeasureTests.ms(start.duration(to: .now))) / 1000 }
                try? await Task.sleep(for: .milliseconds(100))
            }
            return nil
        }

        /// A function body in the page world.
        func page(_ body: String) async throws -> Any? {
            try await view.callAsyncJavaScript(body, arguments: [:], in: nil, contentWorld: .page)
        }

        /// A function body in the agent world, with the host polling the process state every 100 ms meanwhile.
        func agent(_ body: String, _ arguments: [String: Any] = [:]) async throws -> (value: Any?, states: [String]) {
            let view = self.view
            let poller = Task { @MainActor in
                var states: [String] = []
                while !Task.isCancelled {
                    states.append(state())
                    try? await Task.sleep(for: .milliseconds(100))
                }
                return states
            }
            let value = try await view.callAsyncJavaScript(body, arguments: arguments, in: nil, contentWorld: WebViewFactory.agentWorld)
            poller.cancel()
            return (value, await poller.value)
        }

        func rect(_ id: String) async throws -> String {
            try await view.callAsyncJavaScript("const r = document.getElementById(id).getBoundingClientRect(); return [r.x, r.y, r.width, r.height].join(',')",
                                               arguments: ["id": id], in: nil, contentWorld: WebViewFactory.agentWorld) as? String ?? ""
        }

        func steps() async throws -> Int { try await page("return window.fixture.state.steps") as? Int ?? -1 }
    }

    /// In one call: a setTimeout chain every `every` ms for `duration` ms, sampling the element's box each tick, with
    /// the document timeline and the element's animations' times at both ends. Optionally counts animation frames.
    static let inCall = """
        const el = document.getElementById(id);
        const t0 = performance.now();
        let frames = 0;
        if (withFrames) {
          const frame = () => { frames++; if (performance.now() - t0 < duration) requestAnimationFrame(frame); };
          requestAnimationFrame(frame);
        }
        const timeline0 = document.timeline.currentTime;
        const anim0 = el.getAnimations().map(a => a.currentTime);
        const gaps = [];
        const boxes = [];
        let prev = t0;
        await new Promise(resolve => {
          const tick = () => {
            const now = performance.now();
            if (boxes.length) gaps.push(Math.round(now - prev));
            prev = now;
            const r = el.getBoundingClientRect();
            const key = [Math.round(r.x), Math.round(r.y)].join(',');
            if (!boxes.length || boxes[boxes.length - 1] !== key) boxes.push(key);
            if (now - t0 >= duration) return resolve();
            setTimeout(tick, every);
          };
          tick();
        });
        const r = el.getBoundingClientRect();
        const hit = document.elementFromPoint(r.x + r.width / 2, r.y + r.height / 2);
        return JSON.stringify({ frames, gaps, boxChanges: boxes.length - 1, firstBoxes: boxes.slice(0, 4),
                                timeline: [timeline0, document.timeline.currentTime], anim: [anim0, el.getAnimations().map(a => a.currentTime)],
                                running: el.getAnimations().map(a => a.playState), hitIsElement: hit === el,
                                visibility: document.visibilityState, wallMs: Math.round(performance.now() - t0) });
        """

    static func ms(_ duration: Duration) -> Int {
        Int(duration.components.seconds * 1000 + duration.components.attoseconds / 1_000_000_000_000_000)
    }

    private func emit(_ name: String, _ values: [String: Any]) {
        var record = values
        record["name"] = name
        let data = (try? JSONSerialization.data(withJSONObject: record, options: [.sortedKeys])) ?? Data()
        print("stable-measure: " + (String(data: data, encoding: .utf8) ?? "?"))
    }

    private func summarize(_ states: [String]) -> String {
        var out: [String] = []
        var last: String?
        var count = 0
        for state in states {
            if state == last { count += 1; continue }
            if let last { out.append("\(last)x\(count)") }
            last = state
            count = 1
        }
        if let last { out.append("\(last)x\(count)") }
        return out.joined(separator: " ")
    }

    private func gapSummary(_ json: [String: Any]) -> String {
        let gaps = (json["gaps"] as? [Int]) ?? []
        guard !gaps.isEmpty else { return "none" }
        let sorted = gaps.sorted()
        return "n=\(gaps.count) min=\(sorted.first!) p50=\(sorted[sorted.count / 2]) max=\(sorted.last!)"
    }

    private func runInCall(_ page: Page, id: String, duration: Int, every: Int = 50, withFrames: Bool = false) async throws -> [String: Any] {
        let (value, states) = try await page.agent(Self.inCall, ["id": id, "duration": duration, "every": every, "withFrames": withFrames])
        var json = (try? JSONSerialization.jsonObject(with: Data((value as? String ?? "{}").utf8))) as? [String: Any] ?? [:]
        json["gapSummary"] = gapSummary(json)
        json["states"] = summarize(states)
        json.removeValue(forKey: "gaps")
        return json
    }

    /// Host-side sampling: `count` separate calls, `every` ms apart, counting how often the box changed.
    private func hostSamples(_ page: Page, id: String, count: Int, every: Int) async throws -> [String: Any] {
        var boxes: [String] = []
        var states: [String] = []
        let start = ContinuousClock.now
        for _ in 0..<count {
            states.append(page.state())
            boxes.append(try await page.rect(id))
            try await Task.sleep(for: .milliseconds(every))
        }
        var changes = 0
        for index in boxes.indices.dropFirst() where boxes[index] != boxes[index - 1] { changes += 1 }
        return ["samples": count, "everyMs": every, "boxChanges": changes, "statesBefore": summarize(states),
                "wallMs": Self.ms(start.duration(to: .now))]
    }

    @Test("cadence, movers and suspension on a hidden page", .runLimit(.minutes(6)))
    func measure() async throws {
        for leased in [false, true] {
            let label = leased ? "unthrottled" : "throttled"
            let page = try await Page.open("?run=interval,transition,keyframes")
            let preferences = page.view.configuration.preferences
            if leased { #expect(TimerThrottlingLeases.acquire(preferences)) }
            try await Task.sleep(for: .milliseconds(300))
            emit("\(label) fresh state", ["state": page.state()])
            for id in ["interval", "transition", "keyframes", "still"] {
                emit("\(label) fresh in-call 2s \(id)", try await runInCall(page, id: id, duration: 2000))
            }
            for id in ["interval", "transition", "keyframes"] {
                emit("\(label) fresh host 100ms x20 \(id)", try await hostSamples(page, id: id, count: 20, every: 100))
            }
            // Page timers between calls: the interval's own step count across 3 s with no call.
            let before = try await page.steps()
            try await Task.sleep(for: .seconds(3))
            let after = try await page.steps()
            emit("\(label) steps during 3s with no call", ["steps": after - before, "stateAtEnd": page.state()])
            // One long call: does a pending call keep the process running?
            emit("\(label) fresh in-call 10s interval every 100", try await runInCall(page, id: "interval", duration: 10000, every: 100))

            // Suspended.
            let waited = await page.waitUntilSuspended()
            emit("\(label) suspension", ["secondsToSuspend": waited as Any, "state": page.state()])
            let stepsSuspendedStart = try await page.steps()
            _ = await page.waitUntilSuspended()
            try await Task.sleep(for: .seconds(3))
            let stepsSuspendedEnd = try await page.steps()
            emit("\(label) steps during 3s suspended (from a page call that woke it)", ["steps": stepsSuspendedEnd - stepsSuspendedStart])
            for id in ["interval", "transition", "keyframes"] {
                _ = await page.waitUntilSuspended()
                emit("\(label) suspended in-call 2s \(id)", try await runInCall(page, id: id, duration: 2000))
            }
            for id in ["interval", "transition", "keyframes"] {
                _ = await page.waitUntilSuspended()
                emit("\(label) suspended host 100ms x20 \(id)", try await hostSamples(page, id: id, count: 20, every: 100))
            }
            _ = await page.waitUntilSuspended()
            emit("\(label) suspended host 1000ms x6 interval", try await hostSamples(page, id: "interval", count: 6, every: 1000))
            _ = await page.waitUntilSuspended()
            emit("\(label) suspended in-call 10s interval every 100", try await runInCall(page, id: "interval", duration: 10000, every: 100))
            if leased { TimerThrottlingLeases.release(preferences) }
            await page.close()
        }
        // Frames last, in their own page: a frame request a hidden page never serves keeps it awake (spike 06).
        let page = try await Page.open("?run=interval")
        emit("frames in-call 2s", try await runInCall(page, id: "interval", duration: 2000, withFrames: true))
        await page.close()
    }

    @Test("after a suspension: page timers while suspended, cadence over consecutive calls, two quick host samples", .runLimit(.minutes(6)))
    func afterSuspension() async throws {
        for (leased, query) in [(true, "?run=interval"), (false, "?run=interval"), (true, "?run=interval,transition,keyframes"),
                                (true, "?run=interval,keyframes"), (true, "?run=interval,transition")] {
            let label = (leased ? "unthrottled" : "throttled") + " " + query
            let page = try await Page.open(query)
            let preferences = page.view.configuration.preferences
            if leased { #expect(TimerThrottlingLeases.acquire(preferences)) }
            // Page timers while suspended: the interval's own step times around a 4 s suspension with no call.
            for trial in 0..<2 {
                _ = await page.waitUntilSuspended()
                let suspendedAt = Date().timeIntervalSince1970 * 1000
                var states: [String] = []
                for _ in 0..<40 {
                    states.append(page.state())
                    try await Task.sleep(for: .milliseconds(100))
                }
                let wokeAt = Date().timeIntervalSince1970 * 1000
                let times = try await page.page("return window.fixture.state.stepTimes") as? [Double] ?? []
                let during = times.filter { $0 > suspendedAt + 50 && $0 < wokeAt }.count
                let before = times.filter { $0 <= suspendedAt }.last.map { suspendedAt - $0 } ?? -1
                emit("\(label) steps while suspended \(trial)", ["stepsDuring4s": during, "statesDuring": summarize(states),
                                                               "msFromLastStepToSuspendedReading": Int(before)])
            }
            // Cadence across consecutive calls after a wake.
            _ = await page.waitUntilSuspended()
            for index in 0..<5 {
                emit("\(label) consecutive in-call 2s #\(index) after a wake", try await runInCall(page, id: "interval", duration: 2000))
            }
            try await Task.sleep(for: .seconds(1))
            emit("\(label) in-call 2s after 1s bg", try await runInCall(page, id: "interval", duration: 2000))
            // Two host samples back to back right after a wake.
            var same = 0
            var tried = 0
            for _ in 0..<5 {
                guard await page.waitUntilSuspended() != nil else { continue }
                tried += 1
                let first = try await page.rect("interval")
                let second = try await page.rect("interval")
                if first == second { same += 1 }
            }
            emit("\(label) two quick host samples after a wake", ["tries": tried, "identical": same])
            if leased { TimerThrottlingLeases.release(preferences) }
            await page.close()
        }
    }
}
