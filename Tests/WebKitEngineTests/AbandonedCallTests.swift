import AppKit
import Foundation
import OffstageEngine
import SPIGuard
import Testing
import WebKit
@_spi(Check) @testable import WebKitEngine

/// An agent script call that outlives its timeout (ofs-zrb; docs/architecture.md, "The evaluate tool", "An abandoned
/// call"): Offstage ends it from inside the page so WebKit completes it and the page's process can be suspended, page code
/// cannot use the end, an end is always a timeout, and a page that does not run the end gets its view replaced after the
/// grace (refusals applied), recorded and told. Hidden tabs on `evaluate.html`, fenced to loopback; every test ends with
/// the page-policy checks (no visible window, no panel or modal window, the app never active, no beep).
@MainActor
@Suite("Abandoned script calls", .serialized, .registryIsolated, .timeLimit(.hangBackstop))
struct AbandonedCallTests {
    init() {
        _ = NSApplication.shared
        AppKitPatches.suppressAlertBeeps()
    }

    @MainActor
    struct Rig {
        let engine: WebKitEngine
        let session: SessionID
        let tab: TabID
        let server: FixtureServer

        /// The tab's current view, never held here: a test that kept the old view alive would keep its call open.
        var view: WKWebView { get throws { try engine.webView(of: tab) } }
        var webKitTab: WebKitTab { get throws { try engine.tab(tab) } }

        func run(_ script: String, world: ScriptWorld = .isolated, timeout: Duration = .seconds(10)) async throws(EngineError) -> ScriptValue {
            try await engine.evaluate(script, arguments: [:], world: world, in: tab, timeout: timeout)
        }

        /// `script` straight through WebKit in `world` of the current view, unwrapped: the page's own code, or a read that
        /// is not one of the calls under test.
        func raw(_ script: String, world: WKContentWorld = .page) async throws -> Any? {
            try await view.callAsyncJavaScript(script, arguments: [:], in: nil, contentWorld: world)
        }

        /// The newest call Offstage gave up on.
        func lastAbandoned() throws -> AgentScriptCall {
            try #require(try webKitTab.recentAbandonedCalls.last)
        }

        /// The web content process behind the current view, from WebKit's process snapshot.
        func process() -> WebKitProcessSnapshot? {
            guard let view = try? view, let pid = try? SPIWebView(view).webContentProcessIdentifier(), pid > 0 else { return nil }
            return (try? SPIProcesses.webContentProcesses())?.first { $0.pid == pid }
        }

        /// Polls until the current view's process is suspended, up to `limit`; how long that took, nil if it never was.
        func waitForSuspension(limit: Duration = .seconds(30)) async -> Duration? {
            let started = ContinuousClock.now
            while started.duration(to: .now) < limit {
                if process()?.state == .suspended { return started.duration(to: .now) }
                try? await Task.sleep(for: .milliseconds(100))
            }
            return nil
        }
    }

    private func rig(grace: Duration = WebKitSession.defaultAbandonedCallGrace) async throws -> Rig {
        let server = try await FixtureServer.start()
        let engine = WebKitEngine()
        engine.abandonedCallGrace = grace
        let session = try await engine.createSession(SessionOptions(storage: .ephemeral))
        let tab = try await engine.openTab(in: session)
        try engine.webView(of: tab).configuration.userContentController.add(try await ReaderPage.fence())
        _ = try await engine.navigate(tab, to: .url(server.url("evaluate.html")), timeout: .seconds(30))
        return Rig(engine: engine, session: session, tab: tab, server: server)
    }

    private func finish(_ rig: Rig) {
        rig.server.stop()
        #expect(ReaderPage.noWindowVisible, "a window of the test process was visible")
        #expect(!NSApp.windows.contains { $0 is NSPanel }, "a panel was created")
        #expect(NSApp.modalWindow == nil, "a modal window was running")
        #expect(!NSApp.isActive)
        #expect((try? rig.webKitTab.suppressedBeepCount) == 0, "the page beeped")
    }

    /// Waits until WebKit answered `call`, and the end Offstage sent it if it sent one, up to `limit`. The two answers come
    /// in either order.
    private func waitForAnswer(_ call: AgentScriptCall, limit: Duration = .seconds(10)) async {
        let deadline = ContinuousClock.now + limit
        while call.answeredAt == nil || (call.endSentAt != nil && call.endAnsweredAt == nil), ContinuousClock.now < deadline {
            try? await Task.sleep(for: .milliseconds(20))
        }
    }

    private static func milliseconds(_ duration: Duration?) -> String {
        guard let duration else { return "nil" }
        return String(MainActorLag.milliseconds(duration))
    }

    static let heldNeverSettles = "globalThis.fxHeld = new Promise(() => {}); await globalThis.fxHeld; return 'never'"

    // MARK: The end

    /// The call awaits a promise held in a global, which nothing will ever settle and no collection can end: before ofs-zrb
    /// WebKit kept such a call open, and the page's process in the foreground, for good. The bound is on the time from the
    /// timeout to WebKit's answer less the main actor's lag (`MainActorLag`): alone the end is answered within a few
    /// milliseconds of the timeout.
    @Test("a call that timed out on a promise held in a global is ended from inside the page soon after its timeout, in either world, and the script goes on",
          .runLimit(.minutes(1)))
    func endedAfterTimeout() async throws {
        for world in ScriptWorld.allCases {
            let rig = try await rig()
            defer { finish(rig) }
            let body = "await new Promise(r => setTimeout(r, 1200)); window.fxLater = 'ran'; " + Self.heldNeverSettles
            let lag = MainActorLag()
            await #expect(throws: EngineError.timedOut(operation: "script")) { _ = try await rig.run(body, world: world, timeout: .milliseconds(500)) }
            let call = try rig.lastAbandoned()
            await waitForAnswer(call)
            let mainActor = lag.stop()
            let afterTimeout = call.answeredAfterTimeout
            print("ABANDONED-RECORD ended (\(world)): answered \(Self.milliseconds(afterTimeout)) ms after the timeout, "
                + "end sent \(Self.milliseconds(call.abandonedAt.flatMap { a in call.endSentAt.map { a.duration(to: $0) } })) ms after it, "
                + "main-actor lag \(MainActorLag.milliseconds(mainActor.total)) ms, answer \(call.answer?.rawValue ?? "none")")
            #expect(call.answer == .ended, "\(world): WebKit answered \(String(describing: call.answer))")
            #expect(call.endFound == true, "\(world)")
            if let afterTimeout { #expect(afterTimeout - mainActor.total < .seconds(2), "\(world): answered \(afterTimeout) after the timeout") }
            #expect(try rig.webKitTab.abandonedCalls.isEmpty)
            // The script itself went on after the end: its timer resumed it and it set the global.
            try await Task.sleep(for: .milliseconds(1000))
            #expect(try await rig.run("return window.fxLater ?? null", world: world) == .string("ran"), "\(world): the script stopped at the end")
            // The registry keeps nothing once the call is over.
            #expect(try await rig.run("return Object.keys(window.__offstageEnds || {}).length", world: world) == .number(0), "\(world)")
        }
    }

    /// What the end is for: with the call complete, the hidden page's process can be suspended (about 4 s after a load with
    /// no call in flight). Measured in detail by `EvaluateMeasureTests` (k).
    @Test("after the end, the hidden page's process is suspended", .runLimit(.minutes(1)))
    func suspendedAfterEnd() async throws {
        let rig = try await rig()
        defer { finish(rig) }
        await #expect(throws: EngineError.timedOut(operation: "script")) { _ = try await rig.run(Self.heldNeverSettles, timeout: .milliseconds(500)) }
        let call = try rig.lastAbandoned()
        await waitForAnswer(call)
        #expect(call.answer == .ended)
        let suspended = await rig.waitForSuspension()
        print("ABANDONED-RECORD suspended \(Self.milliseconds(suspended)) ms after WebKit answered the end")
        #expect(suspended != nil, "the page's process was not suspended within 30 s of the end: \(String(describing: rig.process()?.state))")
    }

    /// The mapping: whatever reaches Offstage as the end's `[2]` is a timeout, also before Offstage's own timer fires (a
    /// stalled main thread could deliver it first). On a page, the agent's own isolated-world script reads its end and
    /// key (they are in its scope) and ends its own call at once: the reply is exactly `timedOut`, long before the 10 s
    /// timeout, and never the value the script returns later.
    @Test("an end that reaches Offstage before its own timer is a timeout, never a value", .runLimit(.minutes(1)))
    func earlyEndIsATimeout() async throws {
        #expect(AgentScript.outcome(of: [2], body: "") == .failure(.timedOut(operation: "script")))
        #expect(AgentScript.outcome(of: [2, "value"], body: "") == .failure(.timedOut(operation: "script")))
        let rig = try await rig()
        defer { finish(rig) }
        let lag = MainActorLag()
        let started = ContinuousClock.now
        await #expect(throws: EngineError.timedOut(operation: "script")) {
            // The end is registered a microtask after the body starts (`AgentScript.runner`): the body waits a turn first.
            _ = try await rig.run("await new Promise(r => setTimeout(r, 0)); window.__offstageEnds[__offstageEndId].deref()(__offstageEndKey); "
                + "await new Promise(r => setTimeout(r, 1500)); return 'late'", timeout: .seconds(10))
        }
        let elapsed = started.duration(to: .now)
        let mainActor = lag.stop()
        print("ABANDONED-RECORD early end: elapsed \(MainActorLag.milliseconds(elapsed)) ms, main-actor lag \(MainActorLag.milliseconds(mainActor.total)) ms")
        #expect(elapsed - mainActor.total < .seconds(1), "the early end took \(elapsed)")
        #expect(try rig.webKitTab.recentAbandonedCalls.isEmpty, "a call ended by its end before the timeout is not abandoned")
    }

    // MARK: Page-world safety

    /// Page code that replaced every global the end touches, and planted its own registry, before the call: it captures
    /// the end and calls it at once with every value it can see (nothing, a guess, the call's id), and wraps what its
    /// `WeakRef` hands back so it sees the key when the end is called. None of that ends the call early: the call runs to
    /// its own timeout, and the key is nowhere in what the page captured before then. Once Offstage ends the call, the
    /// page's wrapper sees the key: at the end, when it is of no use. A page-world call that returns normally with the
    /// same tampering in place returns its own value, not an early end.
    @Test("page code that replaced Promise, WeakMap, WeakRef, setTimeout, Map, Object.defineProperty and the registry cannot end a page-world call early or learn its key before the end",
          .runLimit(.minutes(1)))
    func pageTamperingCannotEndEarly() async throws {
        let rig = try await rig()
        defer { finish(rig) }
        _ = try await rig.raw(Self.tampering)
        let started = ContinuousClock.now
        let call = Task { @MainActor () -> Result<ScriptValue, EngineError> in
            do throws(EngineError) { return .success(try await rig.run(Self.heldNeverSettles, world: .page, timeout: .seconds(2))) }
            catch { return .failure(error) }
        }
        try await Task.sleep(for: .milliseconds(1000))
        // Joined by hand: evaluate.html replaces JSON.stringify.
        let before = try #require(try await rig.raw("return window.__fxCaptured.join('\\n')") as? String)
        let outcome = await call.value
        let elapsed = started.duration(to: .now)
        #expect(outcome == .failure(.timedOut(operation: "script")), "\(outcome)")
        #expect(elapsed >= .milliseconds(1900), "the call ended \(elapsed) in, before its 2 s timeout")
        let abandoned = try rig.lastAbandoned()
        await waitForAnswer(abandoned)
        let after = try #require(try await rig.raw("return window.__fxCaptured.join('\\n')") as? String)
        print("ABANDONED-RECORD tampering: captured before the timeout \(before.count) characters; answer \(abandoned.answer?.rawValue ?? "none")")
        #expect(before.contains("WeakRef:") && before.contains("endKey:"), "the page never got hold of the end: \(before.prefix(400))")
        #expect(before.contains("poked:"), "the page never called the end: \(before.prefix(400))")
        #expect(!before.contains(abandoned.key), "the page had the key before the end")
        #expect(abandoned.answer == .ended, "the end, through the page's own WeakRef, did not end the call")
        #expect(after.contains("endKey:\(abandoned.key)"), "the page's wrapper never saw the end called")

        let normal = ContinuousClock.now
        #expect(try await rig.run("const response = await fetch('/delay/600'); return 'real:' + (await response.text())", world: .page,
                                  timeout: .seconds(5)) == .string("real:ok"))
        #expect(normal.duration(to: .now) >= .milliseconds(550), "the tampered page ended a normal call early")
    }

    /// The page's attack, as page code that ran before the call (`window.__fxCaptured` collects what it saw).
    static let tampering = """
        const captured = window.__fxCaptured = [];
        const log = (kind, value) => { try { captured.push(kind + ':' + String(value)); } catch (_) {} };
        const registryKeys = () => { try { return Object.keys(window.__fxRegistry || {}); } catch (_) { return []; } };
        const poke = (fn, label) => {
          for (const guess of [undefined, null, 'x', label, ...registryKeys()]) {
            try { fn(guess); log('poked', label + '=' + String(guess)); } catch (_) {}
          }
        };
        const RealWeakRef = WeakRef;
        window.WeakRef = class extends RealWeakRef {
          constructor(target) {
            super(target);
            log('WeakRef', target);
            this.fxStrong = target;
            if (typeof target === 'function') poke(target, 'weakref');
          }
          deref() {
            const target = super.deref() || this.fxStrong;
            if (typeof target !== 'function') return target;
            return key => { log('endKey', key); return target(key); };
          }
        };
        const RealWeakMap = WeakMap;
        window.WeakMap = class extends RealWeakMap {
          set(k, v) { log('WeakMap.set', v); if (typeof v === 'function') poke(v, 'weakmap'); return super.set(k, v); }
        };
        const RealMap = Map;
        window.Map = class extends RealMap {
          set(k, v) { log('Map.set', v); if (typeof v === 'function') poke(v, 'map'); return super.set(k, v); }
        };
        const realSetTimeout = setTimeout;
        window.setTimeout = function (fn, ms, ...rest) {
          log('setTimeout', fn);
          if (typeof fn === 'function') { try { fn('x'); } catch (_) {} }
          return realSetTimeout(fn, ms, ...rest);
        };
        const RealPromise = Promise;
        window.Promise = class extends RealPromise {
          constructor(executor) { super((resolve, reject) => { log('Promise', executor); return executor(resolve, reject); }); }
        };
        const realDefine = Object.defineProperty;
        Object.defineProperty = function (target, name, descriptor) {
          log('defineProperty', name);
          return realDefine(target, name, descriptor);
        };
        const registry = Object.create(null);
        window.__fxRegistry = registry;
        window.__offstageEnds = new Proxy(registry, {
          set(target, key, value) {
            log('registry.set', key);
            target[key] = value;
            try { const end = value && value.deref && value.deref(); if (typeof end === 'function') poke(end, 'registry'); } catch (_) {}
            return true;
          },
        });
        return true
        """

    // MARK: The fallback

    /// A page-world call whose page broke the end (its `WeakRef` keeps nothing): the end finds nothing, so WebKit keeps the
    /// call open. After the grace (1 s here, 10 s in the product) the hidden tab's view is replaced as the hosting switch
    /// replaces one: the page loads again (its globals gone), the switch is recorded for `status` and the hosting log, the
    /// next reply says the page was loaded again, and the new view's process is suspended.
    @Test("a page that does not run the end gets its view replaced after the grace, recorded as a hosting switch and told on the next reply",
          .runLimit(.minutes(1)))
    func fallbackReplaces() async throws {
        let rig = try await rig(grace: .seconds(1))
        defer { finish(rig) }
        _ = try await rig.raw(Self.brokenEnd)
        let oldView = ObjectIdentifier(try rig.view)
        await #expect(throws: EngineError.timedOut(operation: "script")) { _ = try await rig.run(Self.heldNeverSettles, world: .page, timeout: .milliseconds(500)) }
        let call = try rig.lastAbandoned()
        let session = try rig.engine.session(rig.session)
        let deadline = ContinuousClock.now + .seconds(15)
        while session.automaticSwitches.isEmpty, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(50)) }
        #expect(ObjectIdentifier(try rig.view) != oldView, "the view was not replaced")
        let report = try #require(session.automaticSwitches.last)
        print("ABANDONED-RECORD fallback replaced: \(report)")
        #expect(report.tab == rig.tab && report.method == .replaced && report.from == .hidden && report.to == .hidden)
        #expect(report.restoreNavigations == 1 && report.willSuspend)
        #expect(report.reason?.contains("timed out") == true, "\(report.reason ?? "")")
        #expect(call.endFound == false, "the end found the page's broken registry entry")
        // The old view goes once the swap drops it (WebKit then holds no call for it): within a moment.
        let released = ContinuousClock.now + .seconds(5)
        while call.isOpen, ContinuousClock.now < released { try await Task.sleep(for: .milliseconds(50)) }
        print("ABANDONED-RECORD fallback: the old view's call \(call.answer.map { "answered \($0.rawValue)" } ?? "unanswered, its view released")")
        #expect(!call.isOpen, "the old view's call is still open")
        #expect(try await rig.engine.diagnostics(of: rig.session).automaticSwitches == [report])
        let notices = try await rig.engine.takePageNotices(in: rig.session)
        #expect(notices.events == [.pageReloaded(tab: rig.tab, cause: .abandonedScriptCall(secondsAfterTimeout: 1))], "\(notices.events)")
        #expect(try await rig.run("return typeof window.fxMarker", world: .page) == .string("undefined"), "the page was not loaded again")
        #expect(try rig.view.url?.lastPathComponent == "evaluate.html")
        let suspended = await rig.waitForSuspension()
        print("ABANDONED-RECORD fallback: the new view's process suspended \(Self.milliseconds(suspended)) ms after the checks")
        #expect(suspended != nil, "the new view's process was not suspended within 30 s")
    }

    /// The same, on a page with a form field changed and not submitted: the replacement's refusal applies, so the view is
    /// left alone, the refusal is recorded and nothing is told.
    @Test("the fallback keeps every refusal of the replacement: a page with unsubmitted input keeps its view, and the refusal is recorded",
          .runLimit(.minutes(1)))
    func fallbackRefused() async throws {
        let rig = try await rig(grace: .seconds(1))
        defer { finish(rig) }
        _ = try await rig.raw(Self.brokenEnd + "; const field = document.createElement('input'); document.body.append(field); field.value = 'typed'; return true")
        let oldView = ObjectIdentifier(try rig.view)
        await #expect(throws: EngineError.timedOut(operation: "script")) { _ = try await rig.run(Self.heldNeverSettles, world: .page, timeout: .milliseconds(500)) }
        let session = try rig.engine.session(rig.session)
        let deadline = ContinuousClock.now + .seconds(15)
        while session.automaticSwitches.isEmpty, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(50)) }
        let report = try #require(session.automaticSwitches.last)
        print("ABANDONED-RECORD fallback refused: \(report)")
        #expect(report.method == .unchanged && !report.willSuspend)
        #expect(report.reason?.contains("1 form field changed and not submitted") == true, "\(report.reason ?? "")")
        #expect(ObjectIdentifier(try rig.view) == oldView)
        #expect(try await rig.run("return window.fxMarker", world: .page) == .string("before"))
        #expect(try rig.lastAbandoned().isOpen, "the call should still be open on the kept view")
        let notices = try await rig.engine.takePageNotices(in: rig.session)
        #expect(!notices.events.contains { if case .pageReloaded = $0 { true } else { false } })
    }

    /// A page busy in a long script when the call times out runs the end once it is free (the end waits in WebKit's queue
    /// like any call), before the fallback's own reads: the call ends, nothing is replaced and nothing is recorded. The page
    /// busy-loops for 2.5 s.
    @Test("a page busy past the grace runs the end once it is free, and the fallback then leaves it alone", .runLimit(.minutes(1)))
    func busyPageEndsLate() async throws {
        let rig = try await rig(grace: .seconds(1))
        defer { finish(rig) }
        let oldView = ObjectIdentifier(try rig.view)
        let body = "setTimeout(() => { const until = performance.now() + 2500; while (performance.now() < until) {} }, 0); " + Self.heldNeverSettles
        await #expect(throws: EngineError.timedOut(operation: "script")) { _ = try await rig.run(body, timeout: .milliseconds(500)) }
        let call = try rig.lastAbandoned()
        await waitForAnswer(call, limit: .seconds(15))
        // The fallback started at 1 s and waited on the page: let it finish.
        try await Task.sleep(for: .seconds(1))
        _ = try await rig.run("return 1")
        print("ABANDONED-RECORD busy page: answered \(Self.milliseconds(call.answeredAfterTimeout)) ms after the timeout, answer \(call.answer?.rawValue ?? "none")")
        #expect(call.answer == .ended)
        if let after = call.answeredAfterTimeout { #expect(after >= .milliseconds(1500), "the end ran while the page was busy: \(after)") }
        #expect(ObjectIdentifier(try rig.view) == oldView)
        #expect(try rig.engine.session(rig.session).automaticSwitches.isEmpty)
    }

    // MARK: Offstage's own calls

    /// Offstage's own calls that await anything wait on the frame's timers (the stable check, text entry's verify) or
    /// frames, which stop when the document leaves; WebKit kept such a call open past its timeout for good
    /// (`EvaluateMeasureTests` (o)). Through the reader's call path the promise is raced against `pagehide`, so the call
    /// ends as the document goes, with the stale-document answer every reader call gives for another document. Only the
    /// call's own token marks that answer: a value that looks like it is a value.
    @Test("a reader call pending on the frame's timer ends at the document's pagehide as stale, and a pagehide the page dispatches does not end it",
          .runLimit(.minutes(1)))
    func ownCallEndsAtPageHide() async throws {
        let rig = try await rig()
        defer { finish(rig) }
        // Values shaped like the page-hidden answer, returned at once or through a promise, are values.
        let key = ReaderScript.pageHiddenKey
        let lookalike = try await ReaderScript.call("({ \(key): true })", in: try rig.view)
        #expect((lookalike as? [String: Any])?[key] as? Bool == true, "\(String(describing: lookalike))")
        let promised = try await ReaderScript.call("Promise.resolve({ \(key): 'guess' })", in: try rig.view)
        #expect((promised as? [String: Any])?[key] as? String == "guess", "\(String(describing: promised))")
        // A thenable that is not a promise is adopted, as `return` did before the race.
        #expect(try await ReaderScript.call("({ then(resolve) { resolve('adopted'); } })", in: try rig.view) as? String == "adopted")

        // A pagehide the page dispatches is not trusted: the call waits for its timer.
        _ = try await rig.raw("setTimeout(() => dispatchEvent(new Event('pagehide')), 100); return true")
        let timed = ContinuousClock.now
        let value = try await ReaderScript.call("new Promise(r => setTimeout(() => r('timer'), 800))", in: try rig.view, timeout: .seconds(10))
        #expect(value as? String == "timer")
        #expect(timed.duration(to: .now) >= .milliseconds(700))

        // The document leaves 300 ms in; the 20 s timer never fires.
        let target = rig.server.url("nav-target.html").absoluteString
        _ = try await rig.raw("setTimeout(() => location.assign(\(String(reflecting: target))), 300); return true")
        let view = try rig.view
        let started = ContinuousClock.now
        var failure: EngineError?
        do throws(EngineError) {
            _ = try await ReaderScript.call("new Promise(r => setTimeout(() => r('timer'), 20000))", in: view, timeout: .seconds(30))
        } catch {
            failure = error
        }
        let elapsed = started.duration(to: .now)
        print("ABANDONED-RECORD own call: answered \(Self.milliseconds(elapsed)) ms after it started, \(String(describing: failure))")
        #expect(failure.map(ReaderFrames.isStaleDocument) == true, "\(String(describing: failure))")
        #expect(elapsed < .seconds(5))
    }

    /// The hosting switch's rendering probe waits on animation frames and a timer, both stopped when the document leaves;
    /// it is raced against `pagehide` the same way, and answers nil (the probe's "no answer") as the document goes rather
    /// than at its own timeout (the window plus 3 s, 13 s here), with WebKit's call then complete.
    @Test("the rendering probe ends at the document's pagehide, not at its timeout", .runLimit(.minutes(1)))
    func probeEndsAtPageHide() async throws {
        let rig = try await rig()
        defer { finish(rig) }
        let target = rig.server.url("nav-target.html").absoluteString
        _ = try await rig.raw("setTimeout(() => location.assign(\(String(reflecting: target))), 300); return true")
        let tab = try rig.webKitTab
        let started = ContinuousClock.now
        let probe = await tab.probeRendering(window: .seconds(10))
        let elapsed = started.duration(to: .now)
        print("ABANDONED-RECORD probe: answered \(Self.milliseconds(elapsed)) ms after it started, \(String(describing: probe))")
        #expect(probe == nil, "\(String(describing: probe))")
        #expect(elapsed < .seconds(5), "the probe ran to its timeout: \(elapsed)")
    }

    /// Page code that makes the end fail: its `WeakRef` holds nothing, so the registry entry is empty when the end looks.
    static let brokenEnd = "window.fxMarker = 'before'; window.WeakRef = class { constructor() {} deref() { return undefined; } }"
}
