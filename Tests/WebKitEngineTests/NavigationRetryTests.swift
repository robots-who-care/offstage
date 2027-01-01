import AppKit
import Foundation
import MCP
import MCPTools
import OffstageEngine
import SPIGuard
import Testing
import WebKit
@_spi(Check) @testable import WebKitEngine

/// Calls lost to a navigation (ofs-5uz.4; docs/architecture.md, "Calls lost to a navigation") in hidden tabs on
/// `nav-retry.html`, a page that loads its next document by itself, on a timer or when its `__navRetry.go()` is called. A
/// read the page interrupts is read again, once, in the new document and says so; a page that loads yet another during the
/// second read fails the read as one that kept navigating; the agent's script runs twice only when the call says it is
/// repeatable, and then once per document.
///
/// The navigation is always the page's own (`location.assign`, a form or a meta refresh). A read's test hook
/// (`ReaderBridge.stepHook`, `WebKitTab.readAttemptHook`) has the page start it, by `__navRetry.go()`, where the hook holds
/// the read, and holds the read there until the commit, so the commit lands inside the read every run: a timer started at
/// the page's load raced the read, which under full-run load reached its held step after the timer's commit (ofs-5sb). A
/// script's witness request to the server says when it began, so `__navRetry.go()` can be called while it awaits; a
/// script sent while the next load is uncommitted uses the page's timer with no delay, and the server's late answer keeps
/// that load uncommitted for seconds. Fenced to loopback; every test ends with no window of this process visible, no
/// panel, the app never active and no beep.
@MainActor
@Suite("Calls lost to a navigation", .serialized, .registryIsolated, .timeLimit(.hangBackstop))
struct NavigationRetryTests {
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
        var view: WKWebView { try! engine.webView(of: tab) }
        var webKitTab: WebKitTab { try! engine.tab(tab) }
        var bridge: ReaderBridge { try! engine.readerBridge(for: tab) }

        /// Waits up to `limit` for the main frame to commit a document after `commits` (the tab's count): true when it did.
        func waitForCommit(after commits: Int, limit: Duration = .seconds(6)) async -> Bool {
            await Self.poll(for: limit) { webKitTab.mainFrameCommits > commits }
        }

        /// Polls `condition` every 10 ms until it holds or `limit` has passed, less the main actor's lag meanwhile
        /// (`MainActorLag`): true when it held. The commit, the witness request and the load each reach this test through
        /// main-actor callbacks, and in full runs other tests held the main actor for seconds; a wait counted in wall time
        /// then ended with the commit still queued behind the hold (ofs-w0s: NavigationRetryTests.swift:529 in a full run,
        /// passing alone). A page that never commits still fails after `limit` of the test's own time.
        static func poll(for limit: Duration, _ condition: () -> Bool) async -> Bool {
            let started = ContinuousClock.now
            let lag = MainActorLag()
            defer { _ = lag.stop() }
            while !condition(), started.duration(to: .now) - lag.soFar < limit {
                try? await Task.sleep(for: .milliseconds(10))
            }
            return condition()
        }

        /// Has the page load its next document by its own `__navRetry.go()` (`location.assign`, a form or a meta refresh, as
        /// the page's `via` says), then waits for that document to commit: true when it did.
        /// A document's commit is seen before its script has run, so a call made at once (the text mode's second attempt,
        /// right after a commit) can find no `__navRetry` yet or a page being replaced: it is repeated until the page took
        /// it, as `go()` loads only once per call that ran (ofs-mnb).
        func loadNext(limit: Duration = .seconds(6)) async -> Bool {
            let started = ContinuousClock.now
            let commits = webKitTab.mainFrameCommits
            var called = false
            while !called, started.duration(to: .now) < limit {
                do {
                    _ = try await pageScript("return window.__navRetry.go()")
                    called = true
                } catch {
                    try? await Task.sleep(for: .milliseconds(20))
                }
            }
            guard called else { return false }
            return await waitForCommit(after: commits, limit: max(.milliseconds(500), limit - started.duration(to: .now)))
        }

        /// Waits up to `limit` for a main-frame load that has begun and not committed: true when there is one.
        func waitForUncommittedLoad(limit: Duration = .seconds(3)) async -> Bool {
            await Self.poll(for: limit) { webKitTab.hasUncommittedLoad }
        }

        /// The values of `?fxmark=` the server saw, with each request's `doc`.
        var marks: [(mark: String, doc: String?)] {
            server.served.compactMap { served in
                let items = URLComponents(string: served.target)?.queryItems ?? []
                guard let mark = items.first(where: { $0.name == "fxmark" })?.value else { return nil }
                return (mark, items.first { $0.name == "doc" }?.value)
            }
        }

        /// The witness requests of `mark` so far, each with its document.
        func witnesses(_ mark: String) -> [String?] {
            marks.filter { $0.mark == mark }.map(\.doc)
        }

        /// Waits up to `limit` for `count` witness requests of `mark`: true when they came.
        func waitForWitnesses(_ mark: String, count: Int, limit: Duration = .seconds(6)) async -> Bool {
            await Self.poll(for: limit) { witnesses(mark).count >= count }
        }

        /// Runs `script` through the engine's repeatable evaluate in a task of its own, so the test can move the page on
        /// while it runs.
        func evaluating(_ script: String, arguments: [String: ScriptValue], repeatable: Bool,
                        timeout: Duration = .seconds(20)) -> Task<Result<ScriptResult, EngineError>, Never> {
            Task { @MainActor () -> Result<ScriptResult, EngineError> in
                do throws(EngineError) {
                    return .success(try await engine.evaluate(script, arguments: arguments, world: .isolated, repeatable: repeatable,
                                                              in: tab, timeout: timeout))
                } catch {
                    return .failure(error)
                }
            }
        }

        /// Allocates in the page until a call has ended (`ended`, at most 40 rounds), so its collector discards a promise
        /// nothing holds, as `startedScriptNotRunAgain` does.
        func collect(until ended: CallEnd) async {
            let allocate = "let kept = 0; for (let round = 0; round < 20; round += 1) { const list = new Array(200000); "
                + "for (let i = 0; i < list.length; i += 1) list[i] = { i, text: 'x' + i }; kept += list.length; } return kept"
            var rounds = 0
            while !ended.done, rounds < 40 {
                _ = try? await pageScript(allocate)
                rounds += 1
                try? await Task.sleep(for: .milliseconds(100))
            }
        }

        func pageScript(_ body: String) async throws -> Any? {
            try await view.callAsyncJavaScript(body, arguments: [:], in: nil, contentWorld: .page)
        }

        func finish() {
            let beeps = webKitTab.suppressedBeepCount
            bridge.stepHook = nil
            webKitTab.readAttemptHook = nil
            server.stop()
            #expect(ReaderPage.noWindowVisible, "a window of the test process was visible")
            #expect(!NSApp.windows.contains { $0 is NSPanel }, "a panel was created")
            #expect(NSApp.modalWindow == nil, "a modal window was running")
            #expect(!NSApp.isActive)
            #expect(beeps == 0, "the page beeped")
        }
    }

    private func rig(_ page: String) async throws -> Rig {
        let server = try await FixtureServer.start()
        let engine = WebKitEngine()
        let session = try await engine.createSession(SessionOptions(storage: .ephemeral))
        let tab = try await engine.openTab(in: session)
        try engine.webView(of: tab).configuration.userContentController.add(try await ReaderPage.fence())
        _ = try await engine.navigate(tab, to: .url(server.url(page)), timeout: .seconds(30))
        return Rig(engine: engine, session: session, tab: tab, server: server)
    }

    /// Counts a hook's calls and the commits it waited for.
    @MainActor
    final class HookLog {
        var calls = 0
        var commitsSeen = 0
        var attemptErrors: [EngineError?] = []
    }

    /// A step hook that counts the reads reaching `step` and, at that step of each read in `reads` (counted from 1), has the
    /// page load its next document and holds the read until it commits (`Rig.loadNext`), so the commit lands at that step
    /// however late the read reaches it.
    private func navigateAt(_ rig: Rig, step: ReaderReadStep = .tagged, reads: Set<Int> = [1],
                            log: HookLog) -> @MainActor (ReaderReadStep, String) async throws(EngineError) -> Void {
        { at, _ in
            guard at == step else { return }
            log.calls += 1
            guard reads.contains(log.calls) else { return }
            if await rig.loadNext() { log.commitsSeen += 1 }
        }
    }

    /// A read attempt hook that counts the attempts and, after each attempt in `attempts`, has the page load its next
    /// document and holds the read until it commits (`Rig.loadNext`), so that attempt is judged lost to the commit.
    private func navigateAfter(_ rig: Rig, attempts: Set<Int> = [1], log: HookLog) -> @MainActor (Int, EngineError?) async -> Void {
        { attempt, _ in
            log.calls += 1
            if attempts.contains(attempt), await rig.loadNext() { log.commitsSeen += 1 }
        }
    }

    // MARK: Reads

    /// Held before its per-frame calls, the first read meets the new document there, checked against the old one, and
    /// fails as a lost document; held after the tagging instead, its extraction meets the new document just begun, with
    /// nothing in it to check, and the read returns: the commit during it is what marks it lost then.
    @Test("a snapshot read the page interrupts by loading another document (location.assign, a form, a meta refresh) is read again in the new one, says so, and its refs resolve",
          .runLimit(.minutes(2)))
    func snapshotReadAgain() async throws {
        for (via, step) in [("assign", ReaderReadStep.frameCalls), ("form", .frameCalls), ("meta", .frameCalls), ("assign", .tagged)] {
            let label = "\(via), held at \(step)"
            let rig = try await rig("nav-retry.html?via=\(via)")
            defer { rig.finish() }
            let log = HookLog()
            rig.bridge.stepHook = navigateAt(rig, step: step, log: log)
            rig.webKitTab.readAttemptHook = { _, error in log.attemptErrors.append(error) }
            let commits = rig.webKitTab.mainFrameCommits

            let content = try await rig.engine.read(rig.tab, as: .snapshot, timeout: .seconds(15))
            let snapshot = try #require(content.snapshot)

            #expect(log.commitsSeen == 1, "\(label): the page did not load its next document during the first read")
            #expect(log.calls == 2, "\(label): the page was read \(log.calls) times")
            #expect(log.attemptErrors.count == 2 && log.attemptErrors.last! == nil, "\(label): \(log.attemptErrors)")
            if step == .frameCalls {
                #expect(log.attemptErrors.first!.map(WebKitTab.isLostDocument) == true, "\(label): \(log.attemptErrors)")
            }
            #expect(rig.webKitTab.mainFrameCommits == commits + 1, "\(label)")
            #expect(content.readAgainAfterNavigation, "\(label)")
            #expect(content.title == "Fixture nav retry 2", "\(label): \(content.title ?? "nil")")
            #expect(content.body.contains("Doc 2 first") && !content.body.contains("Doc 1"), "\(label): \(content.body)")
            let button = try #require(snapshot.lines.first { $0.role == "button" && $0.name == "Doc 2 second" }, "\(label)")
            let ref = try #require(button.ref)
            _ = try await rig.engine.checkedResolve(ref, in: rig.tab)
            // The read is the new document's, read through its own reader script.
            let held = try #require(rig.bridge.held)
            let live = try await ReaderScript.call("offstageReader.documentId", in: rig.view, timeout: .seconds(5)) as? String
            #expect(held.frames.first?.key == live, "\(label)")
        }
    }

    @Test("text and markdown reads during which the page commits another document are read again in the new one and say so",
          .runLimit(.minutes(1)))
    func textReadAgain() async throws {
        for mode in [ReadMode.text, .markdown] {
            let rig = try await rig("nav-retry.html")
            defer { rig.finish() }
            let log = HookLog()
            rig.webKitTab.readAttemptHook = navigateAfter(rig, log: log)

            let content = try await rig.engine.read(rig.tab, as: mode, timeout: .seconds(15))

            #expect(log.commitsSeen == 1 && log.calls == 2, "\(mode): \(log.commitsSeen) commits, \(log.calls) attempts")
            #expect(content.readAgainAfterNavigation, "\(mode)")
            #expect(content.body.contains("Navigation retry document 2") && !content.body.contains("document 1"), "\(mode): \(content.body)")
            #expect(content.url?.query?.contains("doc=2") == true, "\(mode)")
        }
    }

    @Test("a read the page does not interrupt is read once and says nothing of a retry", .runLimit(.minutes(1)))
    func uninterruptedRead() async throws {
        let rig = try await rig("nav-retry.html")
        defer { rig.finish() }
        let log = HookLog()
        rig.webKitTab.readAttemptHook = { _, _ in log.calls += 1 }
        for mode in [ReadMode.snapshot, .text, .markdown] {
            let content = try await rig.engine.read(rig.tab, as: mode, timeout: .seconds(15))
            #expect(!content.readAgainAfterNavigation, "\(mode)")
            #expect(content.body.contains("Doc 1 first") || content.body.contains("document 1"), "\(mode)")
        }
        #expect(log.calls == 3)
    }

    @Test("a page that loads another document during the second read too fails the read as one that kept navigating, through the engine and the read tool",
          .runLimit(.minutes(2)))
    func keptNavigating() async throws {
        let rig = try await rig("nav-retry.html")
        defer { rig.finish() }
        let log = HookLog()
        rig.bridge.stepHook = navigateAt(rig, reads: Set(1...20), log: log)

        await #expect(throws: EngineError.pageKeptNavigating(operation: "read")) {
            _ = try await rig.engine.read(rig.tab, as: .snapshot, timeout: .seconds(15))
        }
        #expect(log.calls == 2 && log.commitsSeen == 2, "\(log.calls) reads, \(log.commitsSeen) commits")

        let reply = try await ReadTool(engine: rig.engine, tabs: OneTab(target: TabTarget(session: rig.session, tab: rig.tab)))
            .run(ToolCall(tool: .read, arguments: ["mode": "snapshot"], caller: Self.caller))
        let text = Self.text(ResponseContract(redaction: RedactionSet(), spillStore: MemorySpill()).render(reply, tool: .read, caller: Self.caller))
        #expect(reply.isError, "\(text)")
        #expect(text.contains("the page kept navigating: it loaded another document during the read, and again during a second read"), "\(text)")
        #expect(text.contains("Wait for the page it is going to"), "\(text)")
        #expect(log.calls == 4 && log.commitsSeen == 4, "\(log.calls) reads, \(log.commitsSeen) commits")

        // Text mode, the page loading another document after each attempt instead.
        rig.bridge.stepHook = nil
        let textLog = HookLog()
        rig.webKitTab.readAttemptHook = navigateAfter(rig, attempts: [1, 2], log: textLog)
        await #expect(throws: EngineError.pageKeptNavigating(operation: "read")) {
            _ = try await rig.engine.read(rig.tab, as: .text, timeout: .seconds(15))
        }
        #expect(textLog.calls == 2 && textLog.commitsSeen == 2, "\(textLog.calls) attempts, \(textLog.commitsSeen) commits")
    }

    @Test("the read tool's reply says the page was read again, first among its details, and shows the new document", .runLimit(.minutes(1)))
    func toolSaysReadAgain() async throws {
        for mode in ["snapshot", "text", "markdown"] {
            let rig = try await rig("nav-retry.html")
            defer { rig.finish() }
            let log = HookLog()
            rig.webKitTab.readAttemptHook = navigateAfter(rig, log: log)
            let reply = try await ReadTool(engine: rig.engine, tabs: OneTab(target: TabTarget(session: rig.session, tab: rig.tab)))
                .run(ToolCall(tool: .read, arguments: ["mode": .string(mode)], caller: Self.caller))
            let text = Self.text(ResponseContract(redaction: RedactionSet(), spillStore: MemorySpill()).render(reply, tool: .read, caller: Self.caller))

            #expect(log.commitsSeen == 1, "\(mode)")
            #expect(!reply.isError, "\(mode): \(text)")
            #expect(reply.details.first == ReadTool.readAgainLine, "\(mode): \(reply.details)")
            let lines = text.components(separatedBy: "\n")
            let block = try #require(lines.firstIndex(of: "<untrusted-page-content>"), "\(mode): \(text)")
            #expect(lines[..<block].contains(ReadTool.readAgainLine), "\(mode): Offstage's line is outside the untrusted block")
            #expect(text.contains("Doc 2 first") || text.contains("document 2"), "\(mode): \(text)")
            #expect(!text.contains("Doc 1 first") && !text.contains("document 1"), "\(mode): \(text)")
        }
    }

    // MARK: Actions

    @Test("a click at a role target whose read the page interrupts finds the target in the new document, says so, and clicks once there",
          .runLimit(.minutes(1)))
    func roleTargetFoundAgain() async throws {
        let rig = try await rig("nav-retry.html")
        defer { rig.finish() }
        let log = HookLog()
        rig.bridge.stepHook = navigateAt(rig, log: log)

        let outcome = try await rig.engine.perform(.click(.role("button", name: "second")), in: rig.tab, timeout: .seconds(20))
        let resolved = try #require(outcome.resolvedTarget)

        #expect(log.commitsSeen == 1 && log.calls == 2, "\(log.commitsSeen) commits, \(log.calls) reads")
        #expect(resolved.readAgainAfterNavigation)
        #expect(resolved.element.name == "Doc 2 second")
        #expect(TargetArgument.resolvedDetails(resolved).contains(TargetArgument.readAgainLine))
        let clicks = try await rig.pageScript("return [__fixture.get('doc'), __fixture.report().events.click?.count ?? 0]") as? [Any]
        #expect((clicks?.first as? NSNumber)?.intValue == 2 && (clicks?.last as? NSNumber)?.intValue == 1, "\(String(describing: clicks))")
    }

    // MARK: The agent's script

    /// WebKit gives no answer that proves a script never began (`NavigationRetryMeasureTests` (e)), so `evaluate` is not
    /// sent again unless the call says it is repeatable. A script that began in the old document and was awaiting when it
    /// went keeps today's answer. The page
    /// begins its next document's load at once, and the server answers it 1.5 s late, so the script is sent while that load
    /// is uncommitted, runs in the old document (as every such call measured did), and then awaits a promise nothing holds;
    /// the page's collector ends the call, forced from the page as in `EvaluateTests.documentReplacedDuringAwait`, before or
    /// after the commit, and either way the answer names the new document.
    @Test("an evaluate whose script began and then lost its document fails with today's answer, and its first request reached the server once",
          .runLimit(.minutes(1)))
    func startedScriptNotRunAgain() async throws {
        let rig = try await rig("nav-retry.html?doc=1&hops=1&after=0&serverDelayMs=1500")
        defer { rig.finish() }
        let mark = "started-\(UInt32.random(in: 0...UInt32.max))"
        let commits = rig.webKitTab.mainFrameCommits
        #expect(await rig.waitForUncommittedLoad(), "the page's next document was not on its way")
        let script = """
            const witness = new XMLHttpRequest();
            witness.open('GET', '/delay/0?fxmark=' + mark + '&doc=' + new URLSearchParams(location.search).get('doc'), false);
            witness.send();
            await new Promise(() => {});
            return 1;
            """
        let ended = CallEnd()
        let call = Task { @MainActor () -> Result<ScriptValue, EngineError> in
            defer { ended.done = true }
            do throws(EngineError) {
                return .success(try await rig.engine.evaluate(script, arguments: ["mark": .string(mark)], world: .isolated, in: rig.tab,
                                                              timeout: .seconds(30)))
            } catch {
                return .failure(error)
            }
        }
        // Allocations in the page until the call ends, so its collector discards the promise.
        let allocate = "let kept = 0; for (let round = 0; round < 20; round += 1) { const list = new Array(200000); "
            + "for (let i = 0; i < list.length; i += 1) list[i] = { i, text: 'x' + i }; kept += list.length; } return kept"
        var rounds = 0
        try await Task.sleep(for: .milliseconds(200))
        while !ended.done, rounds < 40 {
            _ = try? await rig.pageScript(allocate)
            rounds += 1
            try await Task.sleep(for: .milliseconds(100))
        }
        let outcome = await call.value
        #expect(await rig.waitForCommit(after: commits))
        try await Task.sleep(for: .seconds(1))

        #expect(outcome == .failure(.scriptFailed(AgentScript.documentReplacedMessage)), "\(outcome)")
        let seen = rig.marks.filter { $0.mark == mark }
        #expect(seen.count == 1 && seen.first?.doc == "1", "the script's request reached the server \(seen.count) times: \(seen)")
        #expect(rig.webKitTab.mainFrameCommits == commits + 1)
    }

    @Test("an evaluate sent while the page's next document is still on its way runs once, in the old document, and is not sent again",
          .runLimit(.minutes(1)))
    func provisionalScriptRunsOnce() async throws {
        let rig = try await rig("nav-retry.html?doc=1&hops=1&after=0&serverDelayMs=1500")
        defer { rig.finish() }
        let mark = "provisional-\(UInt32.random(in: 0...UInt32.max))"
        let commits = rig.webKitTab.mainFrameCommits
        #expect(await rig.waitForUncommittedLoad(), "the page's next document was not on its way")
        let script = """
            const doc = new URLSearchParams(location.search).get('doc');
            const witness = new XMLHttpRequest(); witness.open('GET', '/delay/0?fxmark=' + mark + '&doc=' + doc, false); witness.send();
            return doc;
            """

        let value = try await rig.engine.evaluate(script, arguments: ["mark": .string(mark)], world: .isolated, in: rig.tab, timeout: .seconds(10))
        #expect(await rig.waitForCommit(after: commits))
        try await Task.sleep(for: .milliseconds(500))

        #expect(value == .string("1"))
        let seen = rig.marks.filter { $0.mark == mark }
        #expect(seen.count == 1 && seen.first?.doc == "1", "\(seen)")
        #expect(try await rig.engine.evaluate("return new URLSearchParams(location.search).get('doc')", arguments: [:], world: .isolated,
                                              in: rig.tab, timeout: .seconds(10)) == .string("2"))
    }

    // MARK: A repeatable script (the opt-in)

    /// The agent's script for the repeatable tests: its first statement is a synchronous witness request naming its
    /// document (`?fxmark=` and `doc`), then it waits 15 s in the documents `waitIn` names (a timer, or with `forever`, a
    /// promise nothing holds), then returns its document's number.
    static func witnessed(forever: Bool = false) -> String {
        """
        const doc = new URLSearchParams(location.search).get('doc') || '1';
        const witness = new XMLHttpRequest();
        witness.open('GET', '/delay/0?fxmark=' + mark + '&doc=' + doc, false);
        witness.send();
        if (waitIn.includes(doc)) await new Promise(\(forever ? "() => {}" : "(resolve) => setTimeout(resolve, 15000)"));
        return doc;
        """
    }

    @Test("a repeatable evaluate whose page loads another document while it awaits runs once more in the new one and returns that value; it began once in each document",
          .runLimit(.minutes(1)))
    func repeatableRunsAgain() async throws {
        let rig = try await rig("nav-retry.html")
        defer { rig.finish() }
        let mark = "repeat-\(UInt32.random(in: 0...UInt32.max))"
        let commits = rig.webKitTab.mainFrameCommits
        let abandoned = rig.webKitTab.recentAbandonedCalls.count

        let call = rig.evaluating(Self.witnessed(), arguments: ["mark": .string(mark), "waitIn": .array([.string("1")])], repeatable: true)
        #expect(await rig.waitForWitnesses(mark, count: 1), "the script did not begin")
        _ = try await rig.pageScript("window.__navRetry.go()")
        let outcome = await call.value

        #expect(outcome == .success(ScriptResult(value: .string("2"), ranAgainAfterNavigation: true)), "\(outcome)")
        #expect(rig.witnesses(mark) == ["1", "2"], "\(rig.witnesses(mark))")
        #expect(rig.webKitTab.mainFrameCommits == commits + 1)
        // The first run's call, if its old document still holds it open, is handed to the abandoned-call path.
        #expect(rig.webKitTab.recentAbandonedCalls.count - abandoned <= 1)
        // ... and it is recorded as left by the navigation, not as a call that timed out (ofs-fm3).
        #expect(rig.webKitTab.recentAbandonedCalls.dropFirst(abandoned).allSatisfy { $0.abandonment == .navigation })
        #expect(rig.webKitTab.abandonedCalls.allSatisfy { $0.abandonedAt != nil })
    }

    /// The page begins its next document's load at once, and the server answers it 3 s late; the script begins in the old
    /// document and awaits a promise nothing holds, which the page's collector discards, before or after the commit: WebKit
    /// then ends the call with `documentReplacedMessage`, or the commit comes first. Either way the call lost its document.
    @Test("a repeatable evaluate that WebKit ends because its document is being replaced runs once more in the new one",
          .runLimit(.minutes(1)))
    func repeatableRunsAgainAfterCollectedPromise() async throws {
        let rig = try await rig("nav-retry.html?doc=1&hops=1&after=0&serverDelayMs=3000")
        defer { rig.finish() }
        let mark = "collected-\(UInt32.random(in: 0...UInt32.max))"
        #expect(await rig.waitForUncommittedLoad(), "the page's next document was not on its way")
        let commits = rig.webKitTab.mainFrameCommits
        let abandoned = rig.webKitTab.recentAbandonedCalls.count

        let ended = CallEnd()
        let run = rig.evaluating(Self.witnessed(forever: true), arguments: ["mark": .string(mark), "waitIn": .array([.string("1")])],
                                 repeatable: true)
        let call = Task { @MainActor in
            defer { ended.done = true }
            return await run.value
        }
        #expect(await rig.waitForWitnesses(mark, count: 1), "the script did not begin")
        await rig.collect(until: ended)
        let outcome = await call.value

        // A first call the collector ended is answered; one the commit left open is abandoned when the call ends.
        print("NAV-RETRY-RECORD collected promise: first call \(rig.webKitTab.recentAbandonedCalls.count == abandoned ? "ended by WebKit" : "left open by the commit")")
        #expect(outcome == .success(ScriptResult(value: .string("2"), ranAgainAfterNavigation: true)), "\(outcome)")
        #expect(rig.witnesses(mark) == ["1", "2"], "\(rig.witnesses(mark))")
        #expect(rig.webKitTab.mainFrameCommits == commits + 1)
    }

    @Test("without repeatable, the same script whose page loads another document while it awaits fails with today's answer and began once",
          .runLimit(.minutes(1)))
    func notRepeatableUnchanged() async throws {
        let rig = try await rig("nav-retry.html")
        defer { rig.finish() }
        let mark = "once-\(UInt32.random(in: 0...UInt32.max))"
        let commits = rig.webKitTab.mainFrameCommits

        let ended = CallEnd()
        let run = rig.evaluating(Self.witnessed(forever: true), arguments: ["mark": .string(mark), "waitIn": .array([.string("1")])],
                                 repeatable: false)
        let call = Task { @MainActor in
            defer { ended.done = true }
            return await run.value
        }
        #expect(await rig.waitForWitnesses(mark, count: 1), "the script did not begin")
        _ = try await rig.pageScript("window.__navRetry.go()")
        #expect(await rig.waitForCommit(after: commits))
        await rig.collect(until: ended)
        let outcome = await call.value
        try await Task.sleep(for: .milliseconds(500))

        #expect(outcome == .failure(.scriptFailed(AgentScript.documentReplacedMessage)), "\(outcome)")
        #expect(rig.witnesses(mark) == ["1"], "\(rig.witnesses(mark))")
    }

    @Test("a repeatable script that threw, or returned, while the page was loading another document keeps its answer and is not run again; nor is one that timed out",
          .runLimit(.minutes(1)))
    func repeatableNotRunAgain() async throws {
        let rig = try await rig("nav-retry.html?doc=1&hops=1&after=0&serverDelayMs=1500")
        defer { rig.finish() }
        let thrown = "thrown-\(UInt32.random(in: 0...UInt32.max))"
        let returned = "returned-\(UInt32.random(in: 0...UInt32.max))"
        let commits = rig.webKitTab.mainFrameCommits
        #expect(await rig.waitForUncommittedLoad(), "the page's next document was not on its way")
        let throwing = """
            const doc = new URLSearchParams(location.search).get('doc');
            const witness = new XMLHttpRequest(); witness.open('GET', '/delay/0?fxmark=' + mark + '&doc=' + doc, false); witness.send();
            throw new TypeError('fx-thrown-' + doc);
            """
        let returning = """
            const doc = new URLSearchParams(location.search).get('doc');
            const witness = new XMLHttpRequest(); witness.open('GET', '/delay/0?fxmark=' + mark + '&doc=' + doc, false); witness.send();
            return doc;
            """

        let threw = await rig.evaluating(throwing, arguments: ["mark": .string(thrown)], repeatable: true).value
        let value = await rig.evaluating(returning, arguments: ["mark": .string(returned)], repeatable: true).value
        #expect(await rig.waitForCommit(after: commits))
        try await Task.sleep(for: .seconds(1))

        guard case .failure(.scriptException(let exception)) = threw else {
            Issue.record("\(threw)")
            return
        }
        #expect(exception.didRun && exception.name == "TypeError" && exception.message == "fx-thrown-1", "\(exception)")
        #expect(rig.witnesses(thrown) == ["1"], "\(rig.witnesses(thrown))")
        #expect(value == .success(ScriptResult(value: .string("1"))), "\(value)")
        #expect(rig.witnesses(returned) == ["1"], "\(rig.witnesses(returned))")

        // A timeout, with no navigation, is thrown as it is, and the call is abandoned as always.
        let timedOut = "timed-out-\(UInt32.random(in: 0...UInt32.max))"
        let abandoned = rig.webKitTab.recentAbandonedCalls.count
        let outcome = await rig.evaluating(Self.witnessed(), arguments: ["mark": .string(timedOut), "waitIn": .array([.string("2")])],
                                           repeatable: true, timeout: .milliseconds(1500)).value
        #expect(outcome == .failure(.timedOut(operation: "script")), "\(outcome)")
        #expect(rig.witnesses(timedOut) == ["2"], "\(rig.witnesses(timedOut))")
        #expect(rig.webKitTab.recentAbandonedCalls.count == abandoned + 1)
    }

    @Test("a repeatable evaluate whose page loads yet another document during the second run fails as one that kept navigating; it began once in each of the two documents",
          .runLimit(.minutes(1)))
    func repeatableKeptNavigating() async throws {
        let rig = try await rig("nav-retry.html")
        defer { rig.finish() }
        let mark = "kept-\(UInt32.random(in: 0...UInt32.max))"
        let commits = rig.webKitTab.mainFrameCommits

        let call = rig.evaluating(Self.witnessed(), arguments: ["mark": .string(mark), "waitIn": .array([.string("1"), .string("2")])],
                                  repeatable: true)
        #expect(await rig.waitForWitnesses(mark, count: 1), "the script did not begin")
        _ = try await rig.pageScript("window.__navRetry.go()")
        #expect(await rig.waitForWitnesses(mark, count: 2, limit: .seconds(12)), "the script was not run again")
        _ = try await rig.pageScript("window.__navRetry.go()")
        let outcome = await call.value

        #expect(outcome == .failure(.scriptKeptNavigating), "\(outcome)")
        #expect(rig.witnesses(mark) == ["1", "2"], "\(rig.witnesses(mark))")
        #expect(rig.webKitTab.mainFrameCommits == commits + 2)
        #expect(EngineError.scriptKeptNavigating.description == "the page kept navigating: it loaded another document while the script "
            + "ran, and again while it ran a second time in the new one, so no result came back; what the script did in each document stays done")
    }

    /// The fill lock is checked again before the second run (`WebKitEngine.evaluate`'s `mayRunAgain`): a fill that engages
    /// after the first run lost its document, while the new one is awaited, refuses the second run (ofs-fm3).
    @Test("a fill that engages between the two runs of a repeatable evaluate refuses the second run with the fill-lock reply; the script began once",
          .runLimit(.minutes(1)))
    func repeatableSecondRunRefusedByFillLock() async throws {
        let rig = try await rig("nav-retry.html")
        defer { rig.finish() }
        let mark = "locked-\(UInt32.random(in: 0...UInt32.max))"

        let call = rig.evaluating(Self.witnessed(), arguments: ["mark": .string(mark), "waitIn": .array([.string("1")])], repeatable: true)
        #expect(await rig.waitForWitnesses(mark, count: 1), "the script did not begin")
        let commits = rig.webKitTab.mainFrameCommits
        _ = try await rig.pageScript("window.__navRetry.go()")
        // The commit releases any lock, so the fill engages after it, while the evaluate awaits the new document.
        #expect(await rig.waitForCommit(after: commits), "the page did not load its next document")
        try rig.engine.engageFillLock(on: rig.tab)
        let outcome = await call.value

        let lock = FillLock(tab: rig.tab)
        #expect(outcome == .failure(.fillLocked(lock)), "\(outcome)")
        #expect(rig.witnesses(mark) == ["1"], "the second run began: \(rig.witnesses(mark))")
        #expect(try await rig.engine.fillLock(blocking: rig.tab) == lock, "the lock is still engaged")
        try rig.engine.releaseFillLock(on: rig.tab)
        #expect(EngineError.fillLocked(lock).description.hasPrefix("fill-locked: "))
    }

    // MARK: Signs of a lost document

    @Test("the signs of a lost document: the reader's document check and a frame that is gone; nothing else")
    func lostDocumentSigns() {
        #expect(WebKitTab.isLostDocument(.scriptFailed(ReaderScript.staleDocumentMessage)))
        #expect(WebKitTab.isLostDocument(.scriptFailed("Error: " + ReaderScript.staleDocumentMessage)))
        #expect(WebKitTab.isLostDocument(.scriptFailed(ReaderScript.frameGoneMessage)))
        #expect(!WebKitTab.isLostDocument(.scriptFailed("the reader script's frame description was not an object")))
        #expect(!WebKitTab.isLostDocument(.timedOut(operation: "reader script")))
        #expect(!WebKitTab.isLostDocument(.staleRef("12", reason: .documentChanged)))
        #expect(EngineError.pageKeptNavigating(operation: "read").description
            == "the page kept navigating: it loaded another document during the read, and again during a second read in the new one, so nothing was read")
        #expect(SecretActionFailure.category(of: .pageKeptNavigating(operation: "read for the target")) == .timedOut)
    }

    @Test("a script call lost its document only when WebKit failed it without the script's answer while the document changed")
    func scriptLostDocumentSigns() {
        let replaced = EngineError.scriptFailed(AgentScript.documentReplacedMessage)
        #expect(AgentScript.lostItsDocument(replaced, documentChanged: true))
        #expect(AgentScript.lostItsDocument(.scriptFailed("the script could not run in the page (fx)"), documentChanged: true))
        #expect(!AgentScript.lostItsDocument(.scriptFailed(AgentScript.outsideExceptionMessage("fx", world: .page)), documentChanged: true))
        #expect(!AgentScript.lostItsDocument(replaced, documentChanged: false))
        #expect(!AgentScript.lostItsDocument(.scriptFailed(AgentScript.unsupportedResultMessage), documentChanged: true))
        let syntax = ScriptException(name: "SyntaxError", message: "fx", line: 1, column: 1, didRun: false)
        #expect(!AgentScript.lostItsDocument(.scriptException(syntax), documentChanged: true))
        #expect(!AgentScript.lostItsDocument(.timedOut(operation: "script"), documentChanged: true))
    }

    // MARK: Helpers

    @MainActor
    final class CallEnd {
        var done = false
    }

    static let caller = CallerIdentity(claudeSessionID: "navigation-retry-tests", projectDirectory: nil, connectionID: 1)

    static func text(_ result: CallTool.Result) -> String {
        result.content.compactMap { if case .text(let text, _, _) = $0 { text } else { nil } }.joined(separator: "\n")
    }
}

/// The caller's tab, always the same one.
private struct OneTab: TabResolving {
    let target: TabTarget
    func resolveTab(for caller: CallerIdentity, requested: String?) async throws(EngineError) -> TabTarget { target }
}
