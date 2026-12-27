import AppKit
import Foundation
import OffstageEngine
import SPIGuard
import Testing
import WebKit
@_spi(Check) @testable import WebKitEngine

/// The measurements behind how `evaluate` ends a script that awaits a promise nothing can settle (ofs-5uz.23) and a call
/// Offstage gave up on (ofs-zrb; docs/architecture.md, "The evaluate tool" and "An abandoned call"): what WebKit does with
/// such a call in a hidden tab, when, and with what error, next to the tab's process state (foreground, background,
/// suspended) over time. (a) to (i) and (g) are ofs-5uz.23's; (j) the product's end through the engine, (k) the two end
/// designs side by side, (k2) a call that simply returns at the same moment, (m) a page busy past the timeout, (n) the
/// fallback after the product's 10 s grace, (o) Offstage's own timer-bound calls across a navigation. Opt-in, because it
/// asserts almost nothing about the product and takes about nine minutes:
/// `OFFSTAGE_MEASURE_EVALUATE=1 scripts/swiftpm.zsh test --filter EvaluateMeasureTests`. It prints one JSON line per
/// measurement, prefixed `evaluate-measure:`. Every call goes straight to `callAsyncJavaScript` with the agent script's
/// wrapper (so the raw NSError is seen), unless the line says `engine`.
@MainActor
@Suite("Evaluate measurements", .serialized,
       .enabled(if: ProcessInfo.processInfo.environment["OFFSTAGE_MEASURE_EVALUATE"] == "1"), .registryIsolated, .timeLimit(.hangBackstop))
struct EvaluateMeasureTests {
    init() {
        _ = NSApplication.shared
        AppKitPatches.suppressAlertBeeps()
    }

    @MainActor
    struct Page {
        let engine: WebKitEngine
        let session: SessionID
        let tab: TabID
        let server: FixtureServer
        let loaded: ContinuousClock.Instant
        /// The tab's current view, never held here: the abandoned-call fallback (ofs-zrb) can replace it, and holding the
        /// old one would keep its call open.
        var view: WKWebView { try! engine.webView(of: tab) }

        static func open(_ page: String = "evaluate.html") async throws -> Page {
            let server = try await FixtureServer.start()
            let engine = WebKitEngine()
            let session = try await engine.createSession(SessionOptions(storage: .ephemeral))
            let tab = try await engine.openTab(in: session)
            try engine.webView(of: tab).configuration.userContentController.add(try await ReaderPage.fence())
            _ = try await engine.navigate(tab, to: .url(server.url(page)), timeout: .seconds(30))
            return Page(engine: engine, session: session, tab: tab, server: server, loaded: .now)
        }

        func close() async {
            let beeps = (try? engine.tab(tab).suppressedBeepCount) ?? 0
            for summary in (try? await engine.tabs(in: session)) ?? [] { try? await engine.closeTab(summary.tab) }
            server.stop()
            #expect(ReaderPage.noWindowVisible, "a window of the test process was visible")
            #expect(!NSApp.windows.contains { $0 is NSPanel }, "a panel was created")
            #expect(!NSApp.isActive)
            #expect(beeps == 0, "the page beeped")
        }

        func state() -> String {
            guard let current = try? engine.webView(of: tab), let pid = try? SPIWebView(current).webContentProcessIdentifier(), pid > 0,
                  let snapshot = (try? SPIProcesses.webContentProcesses())?.first(where: { $0.pid == pid }) else { return "none" }
            switch snapshot.state {
            case .foreground: return "fg"
            case .background: return "bg"
            case .suspended: return "susp"
            case .unknown(let raw): return "unknown\(raw)"
            }
        }

        /// Seconds from `since` until the process is suspended, nil if it is not within `limit`.
        func waitUntilSuspended(since: ContinuousClock.Instant, limit: Duration = .seconds(30)) async -> Double? {
            while since.duration(to: .now) < limit {
                if state() == "susp" { return EvaluateMeasureTests.seconds(since.duration(to: .now)) }
                try? await Task.sleep(for: .milliseconds(50))
            }
            return nil
        }

        var target: String { server.url("nav-target.html").absoluteString }
    }

    /// The process state every 50 ms from `started`, as its transitions (`"1.23s:susp"`).
    @MainActor
    final class StateTrace {
        private let page: Page
        private let started: ContinuousClock.Instant
        private var transitions: [String] = []
        /// The same transitions as seconds from `started` and the state.
        private var changes: [(seconds: Double, state: String)] = []
        private var last: String?
        private var task: Task<Void, Never>?

        /// Seconds from `instant` until the process was first in `state` at or after it; nil if it never was (so far).
        func first(_ state: String, after instant: ContinuousClock.Instant) -> Double? {
            let offset = EvaluateMeasureTests.seconds(started.duration(to: instant))
            var current = changes.last { $0.seconds <= offset }?.state
            if current == state { return 0 }
            for change in changes where change.seconds > offset {
                current = change.state
                if current == state { return ((change.seconds - offset) * 1000).rounded() / 1000 }
            }
            return nil
        }

        init(_ page: Page, from started: ContinuousClock.Instant) {
            self.page = page
            self.started = started
            sample()
            task = Task { @MainActor [weak self] in
                while !Task.isCancelled {
                    try? await Task.sleep(for: .milliseconds(50))
                    self?.sample()
                }
            }
        }

        private func sample() {
            let state = page.state()
            guard state != last else { return }
            last = state
            let seconds = EvaluateMeasureTests.seconds(started.duration(to: .now))
            changes.append((seconds, state))
            transitions.append(String(format: "%.2fs:%@", seconds, state))
        }

        func stop() -> [String] {
            task?.cancel()
            sample()
            return transitions
        }
    }

    /// What one raw call came back with.
    struct Outcome: Sendable {
        var seconds = 0.0
        var kind = "timeout"
        var value: String?
        var domain: String?
        var code: Int?
        var userInfo: [String: String] = [:]
        /// WebKit's exception message as the product reads it (`SPIScriptErrors`), to compare with the raw userInfo.
        var spiMessage: String?

        var record: [String: Any] {
            var record: [String: Any] = ["seconds": (seconds * 1000).rounded() / 1000, "kind": kind]
            if let value { record["value"] = value }
            if let domain { record["domain"] = domain }
            if let code { record["code"] = code }
            if !userInfo.isEmpty { record["userInfo"] = userInfo }
            if let spiMessage { record["spiMessage"] = spiMessage }
            return record
        }
    }

    static func seconds(_ duration: Duration) -> Double {
        let (seconds, attoseconds) = duration.components
        return Double(seconds) + Double(attoseconds) / 1e18
    }

    /// Every userInfo key with its value's type and text, nested errors spelled out.
    nonisolated static func describe(_ userInfo: [String: Any]) -> [String: String] {
        userInfo.reduce(into: [:]) { result, entry in
            let value = entry.value
            if let nested = value as? NSError {
                result[entry.key] = "NSError(\(nested.domain) \(nested.code)) \(describe(nested.userInfo))"
            } else {
                result[entry.key] = "\(type(of: value)): \(value)"
            }
        }
    }

    /// `body` through `callAsyncJavaScript`, wrapped as the agent's script is unless `wrapped` is false.
    func raw(_ body: String, on page: Page, world: WKContentWorld = WebViewFactory.evaluateWorld, wrapped: Bool = true,
             source given: String? = nil, timeout: Duration = .seconds(30)) async -> Outcome {
        let started = ContinuousClock.now
        let source = given ?? (wrapped ? AgentScript.wrapped(body) : body)
        // The wrapper's end needs its id and key (ofs-zrb); nothing here sends the end.
        let arguments: [String: Any] = wrapped || given != nil
            ? [AgentScript.endIdName: AgentScript.newEndToken(), AgentScript.endKeyName: AgentScript.newEndToken()] : [:]
        var outcome = (try? await awaitCallback("measure", timeout: timeout) { (done: @escaping @Sendable (Outcome) -> Void) in
            page.view.callAsyncJavaScript(source, arguments: arguments, in: nil, in: world) { result in
                var outcome = Outcome()
                switch result {
                case .success(let reply):
                    outcome.kind = "value"
                    outcome.value = String(String(describing: reply).prefix(300))
                case .failure(let error):
                    let error = error as NSError
                    outcome.kind = "error"
                    outcome.domain = error.domain
                    outcome.code = error.code
                    outcome.userInfo = Self.describe(error.userInfo)
                    outcome.spiMessage = SPIScriptErrors.exceptionMessage(of: error)
                }
                done(outcome)
            }
        }) ?? Outcome()
        outcome.seconds = Self.seconds(started.duration(to: .now))
        return outcome
    }

    private func emit(_ name: String, _ values: [String: Any]) {
        var record = values
        record["name"] = name
        let data = (try? JSONSerialization.data(withJSONObject: record, options: [.sortedKeys])) ?? Data()
        print("evaluate-measure: " + (String(data: data, encoding: .utf8) ?? "?"))
    }

    static let neverSettles = "await new Promise(() => {}); return 1"
    static let heldNeverSettles = "globalThis.__fxHeld = new Promise(() => {}); await globalThis.__fxHeld; return 1"

    /// Allocates about 4 million small objects in rounds, enough for several collections, and says how long it took.
    static let allocate = """
        const started = performance.now(); let kept = 0;
        for (let round = 0; round < 20; round += 1) {
          const list = new Array(200000);
          for (let i = 0; i < list.length; i += 1) list[i] = { i, text: 'x' + i };
          kept += list.length;
        }
        return [kept, Math.round(performance.now() - started)];
        """

    // MARK: (c) Baseline

    @Test("(c0) baseline: a hidden tab's process suspends after its load with no call in flight", .runLimit(.minutes(2)))
    func baseline() async throws {
        for rep in 1...2 {
            let page = try await Page.open()
            let trace = StateTrace(page, from: page.loaded)
            let suspended = await page.waitUntilSuspended(since: page.loaded)
            try await Task.sleep(for: .seconds(1))
            emit("c0-baseline", ["rep": rep, "suspendedAfterLoad": suspended ?? -1, "states": trace.stop()])
            await page.close()
        }
    }

    // MARK: (a) Never settles, unreferenced

    @Test("(a, c, e) a never-settling, unreferenced promise right after the load, 30 s timeout, both worlds", .runLimit(.minutes(4)))
    func unreferencedAfterLoad() async throws {
        for (world, label) in [(WebViewFactory.evaluateWorld, "isolated"), (WKContentWorld.page, "page")] {
            for rep in 1...2 {
                let page = try await Page.open()
                let started = ContinuousClock.now
                let trace = StateTrace(page, from: started)
                let outcome = await raw(Self.neverSettles, on: page, world: world)
                try await Task.sleep(for: .seconds(1))
                var record = outcome.record
                record["world"] = label
                record["rep"] = rep
                record["sinceLoad"] = Self.seconds(page.loaded.duration(to: started))
                record["states"] = trace.stop()
                emit("a-unreferenced-after-load", record)
                await page.close()
            }
        }
    }

    @Test("(a2) the same call on a page whose process is already suspended", .runLimit(.minutes(3)))
    func unreferencedAfterSuspension() async throws {
        for rep in 1...2 {
            let page = try await Page.open()
            let suspended = await page.waitUntilSuspended(since: page.loaded)
            let started = ContinuousClock.now
            let trace = StateTrace(page, from: started)
            let outcome = await raw(Self.neverSettles, on: page)
            try await Task.sleep(for: .seconds(1))
            var record = outcome.record
            record["rep"] = rep
            record["suspendedAfterLoad"] = suspended ?? -1
            record["states"] = trace.stop()
            emit("a2-unreferenced-after-suspension", record)
            await page.close()
        }
    }

    // MARK: (b) Collections forced from the page

    @Test("(b) the same while another call allocates enough for full collections; and a referenced promise under the same load",
          .runLimit(.minutes(3)))
    func underCollection() async throws {
        for (body, label) in [(Self.neverSettles, "unreferenced"), (Self.heldNeverSettles, "referenced")] {
            let page = try await Page.open()
            let started = ContinuousClock.now
            let trace = StateTrace(page, from: started)
            let pending = Task { @MainActor in await raw(body, on: page) }
            try await Task.sleep(for: .milliseconds(300))
            let allocationStarted = ContinuousClock.now
            let allocation = await raw(Self.allocate, on: page, world: .page, wrapped: false)
            let allocationEnded = Self.seconds(started.duration(to: .now))
            let outcome = await pending.value
            try await Task.sleep(for: .seconds(1))
            var record = outcome.record
            record["promise"] = label
            record["allocation"] = allocation.value ?? allocation.kind
            record["allocationStarted"] = Self.seconds(started.duration(to: allocationStarted))
            record["allocationEnded"] = allocationEnded
            record["states"] = trace.stop()
            emit("b-under-collection", record)
            await page.close()
        }
    }

    @Test("(b2) the forced collection, repeated: how soon after the allocation the unreferenced call ends", .runLimit(.minutes(3)))
    func collectionRepeated() async throws {
        for rep in 1...4 {
            let page = try await Page.open()
            let started = ContinuousClock.now
            let pending = Task { @MainActor in await raw(Self.neverSettles, on: page) }
            try await Task.sleep(for: .milliseconds(100))
            let allocation = await raw(Self.allocate, on: page, world: .page, wrapped: false)
            let allocationEnded = Self.seconds(started.duration(to: .now))
            let outcome = await pending.value
            var record = outcome.record
            record["rep"] = rep
            record["allocation"] = allocation.value ?? allocation.kind
            record["allocationEnded"] = allocationEnded
            emit("b2-collection-repeated", record)
            await page.close()
        }
    }

    // MARK: (d) Something legitimate that settles later

    @Test("(d) a referenced promise, a timer-held promise and a fetch that settle at 8 s, on a hidden tab", .runLimit(.minutes(4)))
    func settlesLater() async throws {
        let cases = [
            ("referenced", "window.__p = new Promise(r => setTimeout(() => r(7), 8000)); return await window.__p"),
            ("timer-held", "return await new Promise(r => setTimeout(() => r(7), 8000))"),
            ("fetch", "const response = await fetch('/delay/8000'); return (await response.text()) + ':7'"),
        ]
        for (label, body) in cases {
            let page = try await Page.open()
            let started = ContinuousClock.now
            let trace = StateTrace(page, from: started)
            let outcome = await raw(body, on: page)
            try await Task.sleep(for: .seconds(1))
            var record = outcome.record
            record["case"] = label
            record["states"] = trace.stop()
            emit("d-settles-later", record)
            await page.close()
        }
    }

    @Test("(d2) the referenced 8 s promise started on a page whose process is already suspended", .runLimit(.minutes(2)))
    func settlesLaterAfterSuspension() async throws {
        let page = try await Page.open()
        let suspended = await page.waitUntilSuspended(since: page.loaded)
        let started = ContinuousClock.now
        let trace = StateTrace(page, from: started)
        let outcome = await raw("window.__p = new Promise(r => setTimeout(() => r(7), 8000)); return await window.__p", on: page)
        try await Task.sleep(for: .seconds(1))
        var record = outcome.record
        record["suspendedAfterLoad"] = suspended ?? -1
        record["states"] = trace.stop()
        emit("d2-settles-later-after-suspension", record)
        await page.close()
    }

    // MARK: Other ends

    @Test("(f) the page navigates away while the call awaits a promise, unreferenced and referenced", .runLimit(.minutes(2)))
    func navigationDuringCall() async throws {
        for (label, body) in [("unreferenced", "setTimeout(() => location.assign(target), 300); await new Promise(() => {}); return 1"),
                              ("referenced", "setTimeout(() => location.assign(target), 300); globalThis.__fxHeld = new Promise(() => {}); "
                                + "await globalThis.__fxHeld; return 1")] {
            let page = try await Page.open()
            let started = ContinuousClock.now
            let trace = StateTrace(page, from: started)
            let source = "const target = \(String(reflecting: page.target));\n" + body
            let outcome = await raw(source, on: page)
            try await Task.sleep(for: .seconds(1))
            var record = outcome.record
            record["promise"] = label
            record["url"] = page.view.url?.lastPathComponent ?? "nil"
            record["states"] = trace.stop()
            emit("f-navigation", record)
            await page.close()
        }
    }

    @Test("(h) when the collection comes: the unreferenced call started 0, 0.5, 1.5 and 2.5 s after the load", .runLimit(.minutes(2)))
    func collectionTiming() async throws {
        for delay in [0, 500, 1500, 2500] {
            let page = try await Page.open()
            try await Task.sleep(until: page.loaded + .milliseconds(delay))
            let started = ContinuousClock.now
            let trace = StateTrace(page, from: started)
            let outcome = await raw(Self.neverSettles, on: page)
            var record = outcome.record
            record["startedAfterLoad"] = Self.seconds(page.loaded.duration(to: started))
            record["endedAfterLoad"] = Self.seconds(page.loaded.duration(to: .now))
            record["states"] = trace.stop()
            emit("h-collection-timing", record)
            await page.close()
        }
    }

    @Test("(i) a page that replaced Promise.prototype.then with a no-op, then return 1 in each world", .runLimit(.minutes(2)))
    func pageReplacedThen() async throws {
        for (world, label) in [(WKContentWorld.page, "page"), (WebViewFactory.evaluateWorld, "isolated")] {
            let page = try await Page.open()
            _ = await raw("Promise.prototype.then = function () { return this }; return true", on: page, world: .page, wrapped: false)
            let outcome = await raw("return 1", on: page, world: world, timeout: .seconds(10))
            let plain = await raw("return 2", on: page, world: world, wrapped: false, timeout: .seconds(10))
            var record = outcome.record
            record["world"] = label
            record["unwrapped"] = plain.record
            emit("i-page-replaced-then", record)
            await page.close()
        }
    }

    @Test("(f2) a navigation the script starts before it awaits: the main frame's commits when WebKit ends the call", .runLimit(.minutes(2)))
    func navigationCommitOrder() async throws {
        for rep in 1...4 {
            let page = try await Page.open()
            let tab = try page.engine.tab(page.tab)
            let before = tab.mainFrameCommits
            let started = ContinuousClock.now
            let source = AgentScript.wrapped("location.assign(\(String(reflecting: page.target))); await new Promise(() => {}); return 1")
            let reply: (seconds: Double, commits: Int, kind: String) = (try? await awaitCallback("measure", timeout: .seconds(30)) {
                (done: @escaping @Sendable ((seconds: Double, commits: Int, kind: String)) -> Void) in
                page.view.callAsyncJavaScript(source, arguments: [:], in: nil, in: WebViewFactory.evaluateWorld) { [weak tab] result in
                    let kind = switch result { case .success: "value"; case .failure(let error): "error \((error as NSError).code)" }
                    done((Self.seconds(started.duration(to: .now)), (tab?.mainFrameCommits ?? before) - before, kind))
                }
            }) ?? (30, -1, "timeout")
            emit("f2-navigation-commit-order", ["rep": rep, "seconds": reply.seconds, "commitsAtEnd": reply.commits, "kind": reply.kind,
                                                "url": page.view.url?.lastPathComponent ?? "nil"])
            await page.close()
        }
    }

    // MARK: Abandoned calls (ofs-zrb)

    /// One timed-out call's record: when WebKit answered after the timeout, and when the page's process was first
    /// background and suspended at or after it (seconds from the timeout; nil: not within the watch).
    private func abandonedRecord(trace: StateTrace, timedOutAt: ContinuousClock.Instant, call: AgentScriptCall?) -> [String: Any] {
        var record: [String: Any] = [
            "backgroundAfterTimeout": trace.first("bg", after: timedOutAt) ?? -1,
            "suspendedAfterTimeout": trace.first("susp", after: timedOutAt) ?? -1,
        ]
        if let call {
            record["answer"] = call.answer?.rawValue ?? "open"
            record["answeredAfterTimeout"] = call.answeredAfterTimeout.map { (Self.seconds($0) * 1000).rounded() / 1000 } ?? -1
            record["endFound"] = call.endFound.map { $0 ? "yes" : "no" } ?? "not answered"
            record["endSentAfterTimeout"] = call.abandonedAt.flatMap { a in call.endSentAt.map { Self.seconds(a.duration(to: $0)) } } ?? -1
        }
        return record
    }

    /// The agent script call through the engine (with the end), returning when it ended and the call's record.
    private func engineCall(_ body: String, on page: Page, world: ScriptWorld, timeout: Duration)
        async throws -> (answer: String, endedAt: ContinuousClock.Instant, call: AgentScriptCall?) {
        var answer = "returned"
        do {
            _ = try await page.engine.evaluate(body, arguments: [:], world: world, in: page.tab, timeout: timeout)
        } catch {
            answer = "\(error)"
        }
        let endedAt = ContinuousClock.now
        return (answer, endedAt, try page.engine.tab(page.tab).recentAbandonedCalls.last)
    }

    @Test("(j) through the engine, with the end: a 2 s timeout on a held promise and on a promise a 30 s timer settles, both worlds",
          .runLimit(.minutes(4)))
    func processAfterTimeout() async throws {
        for (world, label) in [(ScriptWorld.isolated, "isolated"), (.page, "page")] {
            for (promise, body) in [("held", Self.heldNeverSettles), ("timer-held 30 s", "await new Promise(r => setTimeout(r, 30000)); return 1")] {
                let page = try await Page.open()
                let started = ContinuousClock.now
                let trace = StateTrace(page, from: started)
                let (answer, timedOutAt, call) = try await engineCall(body, on: page, world: world, timeout: .seconds(2))
                try await Task.sleep(for: .seconds(12))
                var record = abandonedRecord(trace: trace, timedOutAt: timedOutAt, call: call)
                record["world"] = label
                record["promise"] = promise
                record["answer"] = answer + " / WebKit: " + (call?.answer?.rawValue ?? "open")
                record["timedOutAt"] = Self.seconds(started.duration(to: timedOutAt))
                record["states"] = trace.stop()
                emit("j-process-after-timeout", record)
                await page.close()
            }
        }
    }

    /// Design (a) of ofs-zrb, for the comparison only: the wrapper races the body against a page timer that ends the call
    /// `milliseconds` after it starts (the timer holds the end through a `WeakRef`, like the product's registry).
    static func timerWrapped(_ body: String, endAfter milliseconds: Int) -> String {
        let runner = "const __offstageRun = (body) => (async () => await { then(settle, fail) { const end = () => settle([2]); "
            + "const ref = new WeakRef(end); setTimeout(() => { const e = ref.deref(); if (e) e(); }, \(milliseconds)); "
            + "(async () => { void end; try { settle([0, await body]); } catch (error) { fail(error); } })(); } })();"
        return AgentScript.prefix.replacingOccurrences(of: AgentScript.runner, with: runner) + body + AgentScript.suffix
    }

    @Test("(k) a 2 s timeout on a held promise, both worlds: no end (as before ofs-zrb), (a) an in-page timer, (b) the product's end",
          .runLimit(.minutes(6)))
    func designComparison() async throws {
        for (world, contentWorld, label) in [(ScriptWorld.isolated, WebViewFactory.evaluateWorld, "isolated"), (.page, WKContentWorld.page, "page")] {
            for design in ["none", "a-timer", "b-end", "a-timer", "b-end"] {
                let page = try await Page.open()
                let started = ContinuousClock.now
                let trace = StateTrace(page, from: started)
                var record: [String: Any]
                let timedOutAt: ContinuousClock.Instant
                switch design {
                case "b-end":
                    let (answer, at, call) = try await engineCall(Self.heldNeverSettles, on: page, world: world, timeout: .seconds(2))
                    timedOutAt = at
                    try await Task.sleep(for: .seconds(10))
                    record = abandonedRecord(trace: trace, timedOutAt: at, call: call)
                    record["engine"] = answer
                default:
                    // Straight through WebKit: the completion keeps running after the 2 s wait gives up.
                    let source = design == "none" ? AgentScript.wrapped(Self.heldNeverSettles)
                        : Self.timerWrapped(Self.heldNeverSettles, endAfter: 2000)
                    let answered = AnswerBox()
                    let arguments: [String: Any] = [AgentScript.endIdName: AgentScript.newEndToken(), AgentScript.endKeyName: AgentScript.newEndToken()]
                    page.view.callAsyncJavaScript(source, arguments: arguments, in: nil, in: contentWorld) { result in
                        answered.at = .now
                        answered.kind = (try? result.get()).map { "\($0)" } ?? "error"
                    }
                    try await Task.sleep(for: .seconds(2))
                    timedOutAt = .now
                    try await Task.sleep(for: .seconds(design == "none" ? 12 : 10))
                    record = abandonedRecord(trace: trace, timedOutAt: timedOutAt, call: nil)
                    record["answeredAfterTimeout"] = answered.at.map { (Self.seconds(timedOutAt.duration(to: $0)) * 1000).rounded() / 1000 } ?? -1
                    record["answer"] = answered.kind ?? "open"
                }
                record["design"] = design
                record["world"] = label
                record["timedOutAt"] = Self.seconds(started.duration(to: timedOutAt))
                record["states"] = trace.stop()
                emit("k-design", record)
                await page.close()
            }
        }
    }

    @MainActor
    final class AnswerBox {
        var at: ContinuousClock.Instant?
        var kind: String?
    }

    @Test("(k2) the reference: a call that ends by itself at 2 s (a timer-held promise), both worlds", .runLimit(.minutes(3)))
    func normalEnd() async throws {
        for (world, label) in [(ScriptWorld.isolated, "isolated"), (.page, "page")] {
            for rep in 1...2 {
                let page = try await Page.open()
                let started = ContinuousClock.now
                let trace = StateTrace(page, from: started)
                let (answer, endedAt, _) = try await engineCall("await new Promise(r => setTimeout(r, 2000)); return 1", on: page, world: world,
                                                                timeout: .seconds(30))
                try await Task.sleep(for: .seconds(10))
                var record = abandonedRecord(trace: trace, timedOutAt: endedAt, call: nil)
                record["world"] = label
                record["rep"] = rep
                record["answer"] = answer
                record["endedAt"] = Self.seconds(started.duration(to: endedAt))
                record["states"] = trace.stop()
                emit("k2-normal-end", record)
                await page.close()
            }
        }
    }

    @Test("(m) a page whose main thread is busy when the call times out (a 4 s loop from the call's start), both worlds", .runLimit(.minutes(2)))
    func busyPage() async throws {
        for (world, label) in [(ScriptWorld.isolated, "isolated"), (.page, "page")] {
            let page = try await Page.open()
            let started = ContinuousClock.now
            let trace = StateTrace(page, from: started)
            let body = "setTimeout(() => { const until = performance.now() + 4000; while (performance.now() < until) {} }, 0); " + Self.heldNeverSettles
            let (answer, timedOutAt, call) = try await engineCall(body, on: page, world: world, timeout: .seconds(2))
            try await Task.sleep(for: .seconds(14))
            var record = abandonedRecord(trace: trace, timedOutAt: timedOutAt, call: call)
            record["world"] = label
            record["engine"] = answer
            record["automaticSwitches"] = (try? page.engine.session(page.session).automaticSwitches.count) ?? -1
            record["states"] = trace.stop()
            emit("m-busy-page", record)
            await page.close()
        }
    }

    @Test("(n) a page-world call whose page broke the end, and one whose document was replaced while the old one held the promise: the fallback after the product's 10 s grace",
          .runLimit(.minutes(3)))
    func fallbackAfterGrace() async throws {
        let cases = [
            ("broken end", "window.WeakRef = class { constructor() {} deref() { return undefined; } }; return true", Self.heldNeverSettles, ScriptWorld.page),
            ("navigated", "return true", "setTimeout(() => location.assign(target), 300); " + Self.heldNeverSettles, ScriptWorld.isolated),
        ]
        for (label, prelude, body, world) in cases {
            let page = try await Page.open()
            _ = await raw(prelude, on: page, world: .page, wrapped: false)
            let started = ContinuousClock.now
            let trace = StateTrace(page, from: started)
            let source = "const target = \(String(reflecting: page.target));\n" + body
            let (answer, timedOutAt, call) = try await engineCall(source, on: page, world: world, timeout: .seconds(2))
            try await Task.sleep(for: .seconds(24))
            var record = abandonedRecord(trace: trace, timedOutAt: timedOutAt, call: call)
            record["case"] = label
            record["engine"] = answer
            let switches = (try? page.engine.session(page.session).automaticSwitches) ?? []
            record["automaticSwitches"] = switches.map { "\($0.method.rawValue) in \(Int($0.elapsedMilliseconds)) ms: \($0.reason ?? "-")" }
            record["notices"] = ((try? await page.engine.takePageNotices(in: page.session))?.events ?? []).map { "\($0)" }
            record["url"] = (try? page.engine.webView(of: page.tab))?.url?.lastPathComponent ?? "nil"
            record["states"] = trace.stop()
            emit("n-fallback", record)
            await page.close()
        }
    }

    /// For the audit of Offstage's own calls (ofs-zrb): the only ones that await anything are bounded by page timers (the
    /// stable check's ticks, text entry's two turns, the rendering probe's fallback timer). Such a call is held open only
    /// while its timer can still fire: this checks what WebKit does with one when the page loads another document
    /// meanwhile, which stops the old document's timers.
    @Test("(o) an agent-world call bound by its own 1.5 s page timer, with and without a navigation at 300 ms", .runLimit(.minutes(2)))
    func ownTimerCallAcrossNavigation() async throws {
        for navigates in [false, true] {
            let page = try await Page.open()
            if navigates {
                _ = await raw("setTimeout(() => location.assign(\(String(reflecting: page.target))), 300); return true", on: page,
                              world: .page, wrapped: false)
            }
            let started = ContinuousClock.now
            let trace = StateTrace(page, from: started)
            let outcome = await raw("await new Promise(r => setTimeout(r, 1500)); return 1", on: page, world: WebViewFactory.agentWorld,
                                    wrapped: false, timeout: .seconds(20))
            try await Task.sleep(for: .seconds(6))
            var record = outcome.record
            record["navigates"] = navigates
            record["url"] = page.view.url?.lastPathComponent ?? "nil"
            record["states"] = trace.stop()
            emit("o-own-timer-call", record)
            await page.close()
        }
        // The same through the reader's call path, as the stable check and text entry's verify run: its promise is raced
        // against the frame's pagehide (`ReaderScript.pageHideRace`).
        for navigates in [false, true] {
            let page = try await Page.open()
            if navigates {
                _ = await raw("setTimeout(() => location.assign(\(String(reflecting: page.target))), 300); return true", on: page,
                              world: .page, wrapped: false)
            }
            let started = ContinuousClock.now
            let trace = StateTrace(page, from: started)
            var answer: String
            do {
                answer = "\(try await ReaderScript.call("new Promise(r => setTimeout(() => r(1), 1500))", in: page.view, timeout: .seconds(20)) ?? "nil")"
            } catch {
                answer = "\(error)"
            }
            let seconds = Self.seconds(started.duration(to: .now))
            try await Task.sleep(for: .seconds(6))
            emit("o-own-timer-call", ["path": "reader", "navigates": navigates, "seconds": seconds, "answer": answer,
                                      "url": page.view.url?.lastPathComponent ?? "nil", "states": trace.stop()])
            await page.close()
        }
    }

    @Test("(g) what the engine answers for the unreferenced promise with a 30 s timeout", .runLimit(.minutes(2)))
    func engineAnswer() async throws {
        let page = try await Page.open()
        let started = ContinuousClock.now
        let trace = StateTrace(page, from: started)
        var answer = "returned"
        do {
            _ = try await page.engine.evaluate(Self.neverSettles, arguments: [:], world: .isolated, in: page.tab, timeout: .seconds(30))
        } catch {
            answer = "\(error)"
        }
        let elapsed = Self.seconds(started.duration(to: .now))
        emit("g-engine", ["seconds": elapsed, "answer": answer, "states": trace.stop()])
        await page.close()
    }
}
