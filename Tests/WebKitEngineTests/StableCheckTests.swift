import AppKit
import Foundation
import OffstageEngine
import SPIGuard
import Testing
import WebKit
@_spi(Check) @testable import WebKitEngine

/// The stable check (ofs-vhe.4) on `stable.html`, in hidden product tabs (`WebKitEngine`, windowless views from
/// `WebViewFactory` with beep and native popup suppression) fenced to loopback. The page moves its own elements (a
/// `setInterval`, a CSS transition, a CSS keyframe animation); the tests start and stop them from the page's world and
/// check what the stable check reports, fresh and after the page's process has been suspended. Each test ends by checking
/// that no window of this process is visible, no panel or modal window appeared, the app never became active, the page
/// swallowed no beep and no timer-throttling lease is left.
@MainActor
@Suite("Stable check", .serialized, .registryIsolated, .timeLimit(.hangBackstop))
struct StableCheckTests {
    init() {
        _ = NSApplication.shared
        AppKitPatches.suppressAlertBeeps()
    }

    // MARK: Rig

    @MainActor
    struct Rig {
        let engine: WebKitEngine
        let tab: TabID
        let view: WKWebView
        let bridge: ReaderBridge
        let server: FixtureServer

        @discardableResult
        func read() async throws -> ReaderRead {
            _ = try await engine.read(tab, as: .snapshot, timeout: .seconds(20))
            return try #require(bridge.held)
        }

        func ref(_ name: String, sourceLocation: SourceLocation = #_sourceLocation) throws -> String {
            let held = try #require(bridge.held, sourceLocation: sourceLocation)
            let line = try #require(held.lines.first { $0.role == "button" && $0.name == name && $0.ref != nil },
                                    "no button \"\(name)\" with a ref", sourceLocation: sourceLocation)
            return try #require(line.ref, sourceLocation: sourceLocation)
        }

        func stability(_ ref: String, bound: Duration = StableCheck.defaultBound, timeout: Duration = StableCheck.defaultTimeout,
                       unthrottlesTimers: Bool = true) async throws(EngineError) -> ReaderStability {
            try await engine.stability(of: ref, in: tab, bound: bound, timeout: timeout, unthrottlesTimers: unthrottlesTimers)
        }

        /// Keeps the page's main thread busy for `milliseconds` from when the page next takes a call, without waiting for
        /// it: every world's script, the check's included, waits behind it.
        func busy(milliseconds: Int) {
            view.callAsyncJavaScript("const end = performance.now() + \(milliseconds); while (performance.now() < end) {} return true",
                                     arguments: [:], in: nil, in: .page, completionHandler: nil)
        }

        /// Waits until the page answers a call (in Offstage's world, where the reader already is) again.
        func waitUntilFree(timeout: Duration = .seconds(15)) async throws {
            let deadline = ContinuousClock.now + timeout
            while ContinuousClock.now < deadline {
                do throws(EngineError) {
                    _ = try await ReaderScript.call("1", in: view, timeout: .seconds(1))
                    return
                } catch {
                    try await Task.sleep(for: .milliseconds(100))
                }
            }
            Issue.record("the page stayed busy")
        }

        /// A function body in the page's own world.
        @discardableResult
        func page(_ body: String) async throws -> Any? {
            try await view.callAsyncJavaScript(body, arguments: [:], in: nil, contentWorld: .page)
        }

        func steps() async throws -> Int { try #require(try await page("return window.fixture.state.steps") as? Int) }

        /// The page's WebContent process state as WebKit reports it; reading it never touches the page.
        func processState() -> WebKitProcessSnapshot.State? {
            guard let pid = try? SPIWebView(view).webContentProcessIdentifier(), pid > 0 else { return nil }
            return (try? SPIProcesses.webContentProcesses())?.first { $0.pid == pid }?.state
        }

        /// Waits, without touching the page, until WebKit suspends its process; true when it did within `timeout`. A hidden
        /// page is suspended a few seconds after its last activity (the idle-transition spike: 3.8 to 8.1 s).
        func waitUntilSuspended(timeout: Duration = .seconds(45)) async throws -> Bool {
            let deadline = ContinuousClock.now + timeout
            while ContinuousClock.now < deadline {
                if processState() == .suspended { return true }
                try await Task.sleep(for: .milliseconds(100))
            }
            return processState() == .suspended
        }

        /// Timer-throttling leases held on this tab's preferences (other suites' tabs hold their own).
        var leases: Int { TimerThrottlingLeases.activeCount(for: view.configuration.preferences) }

        func finish() async {
            try? await engine.closeTab(tab)
            server.stop()
            #expect(ReaderPage.noWindowVisible, "a window of the test process was visible")
            #expect(!NSApp.windows.contains { $0 is NSPanel }, "a panel was created")
            #expect(NSApp.modalWindow == nil, "a modal window was running")
            #expect(!NSApp.isActive)
            #expect(BeepAttribution.suppressedBeepCount(for: view) == 0, "the page beeped")
            #expect(leases == 0, "a timer-throttling lease outlived its check")
        }
    }

    private func rig(_ query: String = "", page: String = "stable.html", features: SPIFeatures = .processWide) async throws -> Rig {
        let server = try await FixtureServer.start()
        let engine = WebKitEngine(spiFeatures: features)
        let session = try await engine.createSession(SessionOptions(storage: .ephemeral))
        let tab = try await engine.openTab(in: session)
        let view = try engine.webView(of: tab)
        view.configuration.userContentController.add(try await ReaderPage.fence())
        _ = try await engine.navigate(tab, to: .url(server.url(page + query)), timeout: .seconds(60))
        let rig = Rig(engine: engine, tab: tab, view: view, bridge: try engine.readerBridge(for: tab), server: server)
        try await rig.read()
        return rig
    }

    /// Runs a test's body once the registry is checked to be the environment's: reads join with it, and the suite's
    /// `.registryIsolated` trait keeps other suites' stubs away (ofs-faf.34).
    private func unstubbed(_ body: () async throws -> Void) async throws {
        try await RegistrySwap.unstubbed(body)
    }

    // MARK: Still and moving

    @Test("a still element is stable quickly, with timers unthrottled for the check and given back after", .runLimit(.minutes(1)))
    func stillIsStable() async throws {
        try await unstubbed {
            let rig = try await rig()
            let started = ContinuousClock.now
            let result = try await rig.stability(try rig.ref("Still"))
            let wall = ContinuousClock.now - started
            #expect(result.verdict == .stable, "\(result)")
            #expect(result.timersUnthrottled && result.minimumSpan == StableCheck.minimumSpan, "\(result)")
            #expect(result.changes == 0 && result.largestDelta == 0 && result.pausedAnimations == 0, "\(result)")
            #expect(result.finalRunSamples >= StableCheck.samplesNeeded && result.finalRun >= StableCheck.minimumSpan, "\(result)")
            #expect(wall < .milliseconds(1500), "a still element took \(wall): \(result)") // the result shows the sample gaps when it fails (ofs-faf.39)
            #expect(rig.leases == 0)
            await rig.finish()
        }
    }

    @Test("an element the page moves with setInterval is unstable, naming how far it moved; stable once the page stops it",
          .runLimit(.minutes(1)))
    func intervalMover() async throws {
        try await unstubbed {
            let rig = try await rig()
            let ref = try rig.ref("Interval mover")
            try await rig.page("return window.fixture.startInterval()")
            let moving = try await rig.stability(ref, bound: .seconds(1))
            #expect(moving.verdict == .unstable, "\(moving)")
            #expect(moving.changes >= 5 && moving.largestDelta >= 6, "it moved 6 px a step: \(moving)")
            #expect((moving.sinceLastChange ?? .seconds(9)) < .milliseconds(300), "still moving at the verdict: \(moving)")
            #expect(moving.largestGap < .milliseconds(300), "timers ran near the sample interval: \(moving)")

            try await rig.page("return window.fixture.stopInterval()")
            let before = try await rig.steps()
            let stopped = try await rig.stability(ref)
            let after = try await rig.steps()
            #expect(stopped.verdict == .stable && stopped.changes == 0, "\(stopped)")
            #expect(before == after, "the page stopped moving it")
            await rig.finish()
        }
    }

    // MARK: Suspended pages (the bead's acceptance)

    @Test("on a suspended page an animating element is unstable, then stable once it stops, with no page call in between",
          .runLimit(.minutes(1)))
    func suspendedMoverStops() async throws {
        try await unstubbed {
            let rig = try await rig()
            let ref = try rig.ref("Interval mover")
            // 40 steps of 6 px, 50 ms apart: the page's own timers move it only while they run, which on a hidden page is
            // mostly during a check.
            let total = 40
            try await rig.page("return window.fixture.startInterval({ steps: \(total) })")
            var verdicts: [ReaderStability] = []
            var stepsAfter: [Int] = []
            for _ in 0..<10 {
                let suspended = try await rig.waitUntilSuspended()
                try #require(suspended, "the page's process was never suspended")
                let result = try await rig.stability(ref, bound: .seconds(1))
                verdicts.append(result)
                stepsAfter.append(try await rig.steps())
                if result.verdict == .stable { break }
            }
            print("stable-check suspended mover: \(verdicts.map { "\($0.verdict) changes=\($0.changes) delta=\($0.largestDelta) gap=\($0.largestGap)" }) steps \(stepsAfter)")
            let first = try #require(verdicts.first)
            #expect(first.verdict == .unstable && first.largestDelta >= 6, "woken from suspension, the page moved it during the check: \(first)")
            let last = try #require(verdicts.last)
            #expect(last.verdict == .stable, "it ended stable: \(verdicts)")
            for (result, steps) in zip(verdicts, stepsAfter) where result.verdict == .stable {
                #expect(steps == total, "stable only once the page had stopped it: \(steps) of \(total) steps")
            }
            // And it stays stable: the page no longer moves it.
            let suspended = try await rig.waitUntilSuspended()
            try #require(suspended)
            let again = try await rig.stability(ref)
            #expect(again.verdict == .stable && again.changes == 0, "\(again)")
            await rig.finish()
        }
    }

    @Test("a page suspended while its interval runs: the check wakes it and reports the element unstable; stopped, it is stable",
          .runLimit(.minutes(1)))
    func suspendedPerpetualMover() async throws {
        try await unstubbed {
            let rig = try await rig("?run=interval")
            let ref = try rig.ref("Interval mover")
            let suspended = try await rig.waitUntilSuspended()
            try #require(suspended, "the page's process was never suspended")
            let moving = try await rig.stability(ref)
            #expect(moving.verdict == .unstable && moving.changes >= 5, "\(moving)")
            try await rig.page("return window.fixture.stopInterval()")
            let resuspended = try await rig.waitUntilSuspended()
            try #require(resuspended)
            let still = try await rig.stability(ref)
            #expect(still.verdict == .stable, "\(still)")
            await rig.finish()
        }
    }

    // MARK: CSS animations

    /// A CSS mover: stable on a hidden page, because its timeline stands still, with the animation counted as paused; the
    /// animation's time is the same before and after; and a click at the ref lands on it, because the hit test sees the
    /// same frozen geometry.
    private func checkFrozen(_ rig: Rig, name: String, id: String, start: String, suspendFirst: Bool) async throws {
        let ref = try rig.ref(name)
        try await rig.page("return window.fixture.\(start)()")
        if suspendFirst {
            let suspended = try await rig.waitUntilSuspended()
            try #require(suspended, "the page's process was never suspended")
        }
        let timeBefore = try await rig.page("return document.getElementById('\(id)').getAnimations().map(a => a.currentTime).join(',')") as? String
        let result = try await rig.stability(ref)
        let timeAfter = try await rig.page("return document.getElementById('\(id)').getAnimations().map(a => a.currentTime).join(',')") as? String
        let visibility = try await rig.page("return document.visibilityState") as? String
        #expect(visibility == "hidden")
        #expect(timeBefore != nil && timeBefore != "" && timeBefore == timeAfter, "the animation's time stood still: \(String(describing: timeBefore)) -> \(String(describing: timeAfter))")
        #expect(result.verdict == .stable && result.changes == 0, "\(result)")
        #expect(result.pausedAnimations >= 1, "the running animation was counted as paused: \(result)")
        _ = try await rig.page("window.fixtureHits = []; return true")
        _ = try await rig.engine.perform(.click(.ref(ref)), in: rig.tab, timeout: .seconds(15))
        let hits = try await rig.page("return JSON.stringify(window.fixtureHits)") as? String
        #expect(hits == "[{\"id\":\"\(id)\",\"trusted\":true}]", "the click landed on the element: \(String(describing: hits))")
    }

    @Test("a CSS transition does not advance on a hidden page: stable with a paused animation, and a click at it lands",
          .runLimit(.minutes(1)))
    func cssTransition() async throws {
        try await unstubbed {
            let rig = try await rig()
            try await checkFrozen(rig, name: "Transition mover", id: "transition", start: "startTransition", suspendFirst: false)
            await rig.finish()
        }
    }

    @Test("a CSS keyframe animation does not advance on a hidden page: stable with a paused animation, and a click at it lands",
          .runLimit(.minutes(1)))
    func cssKeyframes() async throws {
        try await unstubbed {
            let rig = try await rig()
            try await checkFrozen(rig, name: "Keyframe mover", id: "keyframes", start: "startKeyframes", suspendFirst: false)
            await rig.finish()
        }
    }

    @Test("CSS animations on a suspended page: the check wakes it, the timeline still stands still, and a click lands",
          .runLimit(.minutes(1)))
    func cssSuspended() async throws {
        try await unstubbed {
            let rig = try await rig()
            try await checkFrozen(rig, name: "Keyframe mover", id: "keyframes", start: "startKeyframes", suspendFirst: true)
            try await checkFrozen(rig, name: "Transition mover", id: "transition", start: "startTransition", suspendFirst: true)
            await rig.finish()
        }
    }

    // MARK: Typed outcomes

    @Test("an element replaced or removed mid-check is detached, not stable, and its ref is stale after", .runLimit(.minutes(1)))
    func detachedMidCheck() async throws {
        try await unstubbed {
            let rig = try await rig()
            // The test holds its own lease so the page's creep runs at 50 ms from the start, and the check stays unstable
            // until the element goes.
            let preferences = rig.view.configuration.preferences
            #expect(TimerThrottlingLeases.acquire(preferences))
            for (name, id, change) in [("Replaceable", "replaceable", "replaceNow"), ("Vanishing", "vanishing", "removeNow")] {
                let ref = try rig.ref(name)
                try await rig.page("return window.fixture.creep('\(id)')")
                let running = Task { @MainActor in try await rig.stability(ref, bound: .seconds(3)) }
                try await Task.sleep(for: .milliseconds(150))
                try await rig.page("return window.fixture.\(change)()")
                let result = try await running.value
                #expect(result.verdict == .detached, "\(name): \(result)")
                #expect(result.elapsed < .seconds(2), "\(name) ended when the element went: \(result)")
                do throws(EngineError) {
                    _ = try await rig.bridge.resolve(ref)
                    Issue.record("\(name)'s ref still resolved")
                } catch {
                    #expect(error == .staleRef(ref, reason: .elementGone), "\(name): \(error)")
                }
            }
            TimerThrottlingLeases.release(preferences)
            await rig.finish()
        }
    }

    @Test("refs that do not resolve fail typed, before any sampling, and take no lease", .runLimit(.minutes(1)))
    func unresolvedRefs() async throws {
        try await unstubbed {
            let rig = try await rig()
            let still = try rig.ref("Still")
            for (ref, expected) in [("999999", EngineError.staleRef("999999", reason: .unknown)),
                                    ("s0zz.1", .staleRef("s0zz.1", reason: .unknown))] {
                do throws(EngineError) {
                    _ = try await rig.stability(ref)
                    Issue.record("\(ref) was checked")
                } catch {
                    #expect(error == expected, "\(ref): \(error)")
                }
            }
            do throws(EngineError) {
                _ = try await rig.stability("not a ref")
                Issue.record("text that is not a ref was checked")
            } catch {
                guard case .invalidRequest = error else { Issue.record("not invalidRequest: \(error)"); return }
            }
            // A ref of the document before a reload.
            _ = try await rig.engine.navigate(rig.tab, to: .url(rig.server.url("stable.html?again=1")), timeout: .seconds(30))
            do throws(EngineError) {
                _ = try await rig.stability(still)
                Issue.record("a ref of the previous document was checked")
            } catch {
                #expect(error == .staleRef(still, reason: .documentChanged), "\(error)")
            }
            #expect(rig.leases == 0)
            await rig.finish()
        }
    }

    @Test("a line with no script ref (a subframe's uid line in a read without client attributes, which the join cannot reach) is refused unreachable, with no lease",
          .runLimit(.minutes(1)))
    func unreachableLine() async throws {
        // A file input's own button was such a line until ofs-vhe.29 left it out of the read. Now the line comes from a read
        // with client attributes stubbed out in this test's own engine, as `ActionabilityFromReadTests` makes it: the
        // selector path joins the main frame only, so a subframe's uid line has no script ref.
        try await unstubbed {
            FixtureServer.inlinePages.withLock {
                $0["sc-unjoined.html"] = """
                    <!doctype html><html><head><meta charset="utf-8"><title>Unjoined</title></head>
                    <body><p>Main</p><iframe src="sc-unjoined-child.html" width="400" height="200" title="Child"></iframe></body></html>
                    """
                $0["sc-unjoined-child.html"] = """
                    <!doctype html><html><head><meta charset="utf-8"><title>Child</title></head>
                    <body><button id="go">Frame button</button></body></html>
                    """
            }
            let features = RegistrySwap.ownFeatures()
            let rig = try await rig(page: "sc-unjoined.html", features: features)
            let shared = Set(SPIFeature.textExtraction.requiredSymbols + SPIFeature.interactionClick.requiredSymbols)
            let extras = SPIFeature.clientAttributes.requiredSymbols.filter { !shared.contains($0) }
            try #require(!extras.isEmpty)
            RegistrySwap.stub(entries: extras, in: features)
            let held: ReaderRead
            do {
                defer { RegistrySwap.restore(features) }
                #expect(!features.isUsable(.clientAttributes))
                held = try await rig.read()
            }
            try #require(features.isUsable(.clientAttributes), "the engine's view reads the registry again")
            let line = try #require(held.lines.first { $0.role == "button" && $0.name == "Frame button" },
                                    "no frame button: \(held.lines.map { "\($0.role) \($0.name) \($0.ref ?? "-") \($0.scriptRef ?? "-")" })")
            try #require(line.uid != nil && line.scriptRef == nil, "the frame button was joined, so this would not test an unreachable line")
            let ref = try #require(line.ref)
            do throws(EngineError) {
                _ = try await rig.stability(ref)
                Issue.record("a line with no script ref was checked")
            } catch {
                #expect(error == .targetRefused(ref, reason: .unreachable), "\(error)")
            }
            #expect(rig.leases == 0)
            await rig.finish()
        }
    }

    @Test("an element with no box is no-box at once, not stable", .runLimit(.minutes(1)))
    func noBox() async throws {
        try await unstubbed {
            let rig = try await rig()
            let ref = try rig.ref("Still")
            try await rig.page("return window.fixture.hideStill()")
            let result = try await rig.stability(ref)
            #expect(result.verdict == .noBox && result.samples == 1, "\(result)")
            await rig.finish()
        }
    }

    @Test("a dialog that opens during the check ends it at once, and the timers are given back", .runLimit(.minutes(1)))
    func dialogDuringCheck() async throws {
        try await unstubbed {
            let rig = try await rig()
            let ref = try rig.ref("Interval mover")
            try await rig.page("return window.fixture.startInterval()")
            let started = ContinuousClock.now
            let running = Task { @MainActor in try await rig.stability(ref, bound: .seconds(4)) }
            try await Task.sleep(for: .milliseconds(300))
            rig.view.callAsyncJavaScript("setTimeout(() => confirm('fx-stable'), 0); return true", arguments: [:], in: nil, in: .page,
                                         completionHandler: nil)
            do {
                let result = try await running.value
                Issue.record("not ended by the dialog: \(result)")
            } catch {
                guard case .blockedByDialog(let dialog)? = error as? EngineError else { Issue.record("not blockedByDialog: \(error)"); return }
                #expect(dialog.kind == .confirm && dialog.message == "fx-stable")
            }
            #expect(ContinuousClock.now - started < .seconds(3), "the dialog ended the check before its bound")
            let deadline = ContinuousClock.now + .seconds(1)
            while rig.leases > 0, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(20)) }
            #expect(rig.leases == 0, "the lease was given back while WebKit still held the call")
            await rig.finish()
        }
    }

    // MARK: No animation frames

    @Test("the check never asks for an animation frame: counters in the agent world and the page world stay at 0, and the script has no such call",
          .runLimit(.minutes(1)))
    func noAnimationFrames() async throws {
        #expect(!ReaderScript.source.contains("AnimationFrame"), "the reader script mentions an animation-frame call")
        #expect(!ReaderScript.body(returning: "offstageReader.stable(ref, options)", documentId: "abc").contains("AnimationFrame"))
        try await unstubbed {
            let rig = try await rig()
            let counter = """
                const counts = { request: 0, cancel: 0 };
                const request = window.requestAnimationFrame, cancel = window.cancelAnimationFrame;
                window.requestAnimationFrame = function (callback) { counts.request += 1; return request.call(window, callback); };
                window.cancelAnimationFrame = function (id) { counts.cancel += 1; return cancel.call(window, id); };
                globalThis.__stableFrameCounts = counts;
                return true;
                """
            _ = try await rig.view.callAsyncJavaScript(counter, arguments: [:], in: nil, contentWorld: WebViewFactory.agentWorld)
            try await rig.page(counter)
            try await rig.page("return window.fixture.startInterval({ steps: 20 })")
            let moving = try await rig.stability(try rig.ref("Interval mover"), bound: .milliseconds(600))
            let still = try await rig.stability(try rig.ref("Still"))
            #expect(moving.samples > 3 && still.verdict == .stable)
            let read = "return JSON.stringify(globalThis.__stableFrameCounts)"
            let agent = try await rig.view.callAsyncJavaScript(read, arguments: [:], in: nil, contentWorld: WebViewFactory.agentWorld) as? String
            let page = try await rig.page(read) as? String
            #expect(agent == "{\"request\":0,\"cancel\":0}", "agent world: \(String(describing: agent))")
            #expect(page == "{\"request\":0,\"cancel\":0}", "page world: \(String(describing: page))")
            await rig.finish()
        }
    }

    // MARK: The bound

    @Test("the bound is respected: a moving element is reported at the bound, and out-of-range bounds are clamped", .runLimit(.minutes(1)))
    func boundRespected() async throws {
        let span = StableCheck.minimumSpan, margin = StableCheck.answerMargin
        let least = span + StableCheck.sampleInterval
        #expect(StableCheck.clampedBound(.seconds(20), span: span, margin: margin, available: .seconds(30)) == StableCheck.maximumBound)
        #expect(StableCheck.clampedBound(.milliseconds(10), span: span, margin: margin, available: .seconds(5)) == least)
        #expect(StableCheck.clampedBound(.seconds(3), span: span, margin: margin, available: .seconds(5)) == .seconds(3))
        // The time limit shortens the bound to leave the answer its margin, and refuses one too short for a still element.
        #expect(StableCheck.clampedBound(.seconds(5), span: span, margin: margin, available: .seconds(5)) == .milliseconds(4500))
        #expect(StableCheck.clampedBound(.seconds(2), span: span, margin: margin, available: least + margin) == least)
        #expect(StableCheck.clampedBound(.seconds(2), span: span, margin: margin, available: least + margin - .milliseconds(1)) == nil)
        let throttledSpan = StableCheck.throttledMinimumSpan, throttledMargin = StableCheck.throttledAnswerMargin
        #expect(StableCheck.clampedBound(.seconds(3), span: throttledSpan, margin: throttledMargin, available: .seconds(5)) == .seconds(3))
        #expect(StableCheck.clampedBound(.seconds(3), span: throttledSpan, margin: throttledMargin, available: .seconds(3)) == nil)
        try await unstubbed {
            let rig = try await rig()
            try await rig.page("return window.fixture.startInterval()")
            let started = ContinuousClock.now
            let result = try await rig.stability(try rig.ref("Interval mover"), bound: .milliseconds(800))
            let wall = ContinuousClock.now - started
            #expect(result.verdict == .unstable && result.bound == .milliseconds(800), "\(result)")
            #expect(result.elapsed >= .milliseconds(800) && result.elapsed < .milliseconds(800) + .milliseconds(300), "page time \(result.elapsed)")
            #expect(wall < .seconds(2), "wall time \(wall)")
            // A bound below the span is raised so a still element can still be called stable.
            let still = try await rig.stability(try rig.ref("Still"), bound: .milliseconds(10))
            #expect(still.verdict == .stable && still.bound == StableCheck.minimumSpan + StableCheck.sampleInterval, "\(still)")
            await rig.finish()
        }
    }

    // MARK: Without the timer switch

    /// The path a system without `hosting.hidden-page-throttling` takes (the lease cannot be had), reached with
    /// `unthrottlesTimers: false` rather than by disabling the feature in the process-wide registry, which would take the
    /// switch from `SettleTests` running alongside (they expect `timersUnthrottled`).
    @Test("with timers left throttled (no hosting.hidden-page-throttling) the check runs with the longer span: still is stable, the throttled mover unstable",
          .runLimit(.minutes(1)))
    func throttledFallback() async throws {
        try await unstubbed {
            let rig = try await rig()
            let still = try await rig.stability(try rig.ref("Still"), unthrottlesTimers: false)
            #expect(still.verdict == .stable && !still.timersUnthrottled && still.minimumSpan == StableCheck.throttledMinimumSpan, "\(still)")
            #expect(still.finalRun >= StableCheck.throttledMinimumSpan, "\(still)")
            #expect(rig.leases == 0, "no lease was taken")
            try await rig.page("return window.fixture.startInterval()")
            let moving = try await rig.stability(try rig.ref("Interval mover"), bound: .seconds(3), unthrottlesTimers: false)
            #expect(moving.verdict == .unstable && moving.changes >= 1 && moving.bound == .seconds(3), "\(moving)")
            await rig.finish()
        }
    }

    // MARK: The time limit

    @Test("the time limit covers the whole check: a page busy in a long script during or before the check costs the limit and no more; a limit too short for a still element is timedOut at once",
          .runLimit(.minutes(1)))
    func timeLimit() async throws {
        try await unstubbed {
            let rig = try await rig()
            let mover = try rig.ref("Interval mover")
            try await rig.page("return window.fixture.startInterval()")
            @MainActor func expectTimedOut(_ label: String, bound: Duration, timeout: Duration, within range: ClosedRange<Duration>,
                                during: (() async throws -> Void)? = nil) async throws {
                let started = ContinuousClock.now
                let running = Task { @MainActor in try await rig.stability(mover, bound: bound, timeout: timeout) }
                try await during?()
                do {
                    let result = try await running.value
                    Issue.record("\(label): not timed out: \(result)")
                } catch {
                    #expect(error as? EngineError == .timedOut(operation: "stable check"), "\(label): \(error)")
                }
                let wall = ContinuousClock.now - started
                #expect(range.contains(wall), "\(label): returned after \(wall)")
                #expect(rig.leases == 0, "\(label): the lease outlived the check")
            }

            // Busy from 300 ms into the sampling: the page cannot answer until it is done (4.3 s), so the check gives up at
            // its 3 s limit, not at the bound plus a slack.
            try await expectTimedOut("busy during", bound: .seconds(2), timeout: .seconds(3), within: .milliseconds(2900)...(.milliseconds(3500))) {
                try await Task.sleep(for: .milliseconds(300))
                rig.busy(milliseconds: 4000)
            }
            try await rig.waitUntilFree()

            // Busy before the check: resolving the ref waits for what is left of the limit and no more.
            rig.busy(milliseconds: 3000)
            try await Task.sleep(for: .milliseconds(100))
            try await expectTimedOut("busy before", bound: .seconds(2), timeout: .milliseconds(1500), within: .milliseconds(1400)...(.milliseconds(2000)))
            try await rig.waitUntilFree()

            // Too little time for a still element to be called stable (span, one sample and the answer's margin): refused
            // without sampling.
            try await expectTimedOut("too short", bound: .seconds(2), timeout: .milliseconds(400), within: .zero...(.milliseconds(400)))
            await rig.finish()
        }
    }
}
