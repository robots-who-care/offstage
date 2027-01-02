import AppKit
import Foundation
import MCPTools
import OffstageEngine
import RelayWire
import SPIGuard
import Synchronization
import Testing
import WebKit
import os
@testable import MCPHost
@_spi(Check) @testable import WebKitEngine

/// Two sessions in one engine (ofs-7xb): session B reads text on a small page while session A loops snapshot reads on a
/// page the size of the corpus's Wikipedia article (`contention-large.html`: 6,453 lines, 3,762 of them interactive), as
/// harness/reliability.zsh's contention case does against the app. Every call takes the app's path from the helper's
/// side of XPC on: the listener, the connection's MCP server and its call bookkeeping, the real session registry, router
/// and response contract (spilled files go to a scratch folder), and the real engine with hidden tabs fenced to loopback.
/// `FakeHelper` is shared with MCPHostTests (Tests/Shared, a symbolic link in each target).
///
/// B's calls are timed alone, then while A's reads run, each followed by a 5 ms pause (about what the helper and the
/// client add to a call in the harness's runs), so B's calls span several of A's reads. Before the fix, the parse and
/// render of A's read held the main actor for about 200 ms at a time in a debug build, and B's loaded p95 was 20 to 100
/// times its solo p95 here. After it, no step of Offstage's own holds the main actor for more than about 1 ms, and B's
/// loaded p95 was 2.5 to 3.5 times solo. A repeat read of an unchanged page now reuses the previous read's candidate
/// handles (`ReaderJoin.tags`), handles that are replaced are freed in slices, and the frame call's arguments and reply
/// travel as JSON text: 1.7 to 1.8 times solo (B's solo p95 3.4 ms, loaded 5.7 to 6.1 ms, 3 runs). What still holds the
/// main thread is WebKit's own work for the extraction, per read of this page: about 15 ms in one hold to turn its result
/// into JSON text before the reply (`convertToText`, after decoding the result's message), and about 3.5 ms to send the
/// request with its 3,900 tagged candidates. The app's solo p95 includes the helper's few milliseconds, against which
/// the same waits would be smaller in proportion; that is a projection, not measured in the app.
///
/// Each hold of at least 0.5 ms the probe sees is matched to the step of A's read it overlapped most
/// (`ReaderBridge.timelineHook`): the record has the holds by step during B's loaded calls, the holds inside B's five
/// slowest calls, and, with `OFFSTAGE_MEASURE_CONTENTION=1`, the holds by step of 8 of A's reads alone.
///
/// The default run checks what does not depend on the Mac's load: every call answers without an error, and neither
/// session's reply (nor A's spilled file) changes under load. It records the timings in build/contention/ without
/// judging them, since other builds and test runs on the same Mac move wall-clock numbers. With
/// `OFFSTAGE_MEASURE_CONTENTION=1` (`scripts/swiftpm.zsh test --filter ReadContentionTests`, on a quiet Mac) it also checks
/// the bounds: B's loaded p95 within 5 times solo and at most 250 ms, and the main thread never held for more than 50 ms.
/// The 5 times bound guards against a return of the old 20 to 100 times block; it is not the acceptance check. That check
/// is B's loaded p95 at or under 2 times solo in the app, which harness/reliability.zsh --auto judges; this test only
/// records whether the in-process ratio met 2 times (`meets_2x`).
@MainActor
@Suite("Read contention", .serialized, .registryIsolated, .timeLimit(.hangBackstop))
struct ReadContentionTests {
    init() { _ = NSApplication.shared }

    /// B's calls in each phase.
    nonisolated static let calls = 100
    /// The pause after each of B's calls.
    nonisolated static let pause: Duration = .milliseconds(5)
    /// Whether the run checks the timing bounds (`OFFSTAGE_MEASURE_CONTENTION=1`); otherwise it only records them.
    nonisolated static let checksTiming = ProcessInfo.processInfo.environment["OFFSTAGE_MEASURE_CONTENTION"] == "1"

    /// Writes spilled replies to a scratch folder, as the app's store writes to its state folder.
    final class ScratchSpill: SpillStoring {
        let folder: URL
        private let count = Mutex(0)

        init() throws {
            folder = FileManager.default.temporaryDirectory.appendingPathComponent("offstage-contention-\(UUID().uuidString.prefix(8))")
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        }

        func spill(_ text: String, session: String, label: String) throws -> SpillRecord {
            let number = count.withLock { value in
                value += 1
                return value
            }
            let url = folder.appendingPathComponent("\(label)-\(number).txt")
            let data = Data(text.utf8)
            try data.write(to: url)
            return SpillRecord(path: url.path, characters: text.unicodeScalars.count, bytes: data.count)
        }

        func remove() { try? FileManager.default.removeItem(at: folder) }
    }

    /// One connected helper: its calls go through XPC to the connection's server.
    final class Client: Sendable {
        let helper: FakeHelper
        private let nextID = Mutex(10)

        init(helper: FakeHelper) { self.helper = helper }

        struct Reply: Sendable {
            let milliseconds: Double
            let text: String
            let isError: Bool
            var started: ContinuousClock.Instant = .now
        }

        func call(_ tool: String, _ arguments: [String: String]) async throws -> Reply {
            let id = nextID.withLock { value in
                value += 1
                return value
            }
            let params = try JSONSerialization.data(withJSONObject: ["name": tool, "arguments": arguments] as [String: Any])
            let start = ContinuousClock.now
            helper.send(#"{"jsonrpc":"2.0","id":\#(id),"method":"tools/call","params":\#(String(decoding: params, as: UTF8.self))}"#)
            let frame = try await helper.response(id: id, timeout: .seconds(60))
            let elapsed = start.duration(to: .now)
            let result = frame.object["result"] as? [String: Any]
            let text = (result?["content"] as? [[String: Any]])?.compactMap { $0["text"] as? String }.joined(separator: "\n")
                ?? "no result: \(frame.object)"
            return Reply(milliseconds: Self.milliseconds(elapsed), text: text, isError: result?["isError"] as? Bool ?? (result == nil),
                         started: start)
        }

        static func milliseconds(_ duration: Duration) -> Double {
            Double(duration.components.seconds) * 1000 + Double(duration.components.attoseconds) / 1e15
        }
    }

    /// The longest the main thread left a job waiting, sampled from a thread of its own every 0.3 ms, and each wait of at
    /// least `Hold.threshold`, for the breakdown by read step (`Breakdown`).
    final class MainThreadProbe: Sendable {
        private struct State {
            var worst = 0.0
            var running = true
            var holds: [Hold] = []
        }

        private let state = Mutex(State())

        init() {
            let thread = Thread { [self] in
                while state.withLock({ $0.running }) {
                    let sent = ContinuousClock.now
                    let done = DispatchSemaphore(value: 0)
                    DispatchQueue.main.async { done.signal() }
                    done.wait()
                    let ended = ContinuousClock.now
                    let waited = Client.milliseconds(sent.duration(to: ended))
                    state.withLock { state in
                        state.worst = max(state.worst, waited)
                        if waited >= Hold.threshold { state.holds.append(Hold(sent: sent, done: ended, milliseconds: waited)) }
                    }
                    usleep(300)
                }
            }
            thread.qualityOfService = .userInteractive
            thread.start()
        }

        /// The worst wait since the last call; the holds since then go too.
        func take() -> Double {
            state.withLock { value in
                defer {
                    value.worst = 0
                    value.holds = []
                }
                return value.worst
            }
        }

        /// The holds since the last call to `take` or this.
        func takeHolds() -> [Hold] {
            state.withLock { value in
                defer { value.holds = [] }
                return value.holds
            }
        }

        func stop() { state.withLock { $0.running = false } }
    }

    @MainActor
    struct Rig {
        let engine: WebKitEngine
        let registry: SessionRegistry
        let listener: HelperListener
        let server: FixtureServer
        let spill: ScratchSpill
        let a: Client
        let b: Client
        let ids: [String]

        func stop() async {
            a.helper.disconnect()
            b.helper.disconnect()
            for id in ids { await registry.end(claudeSessionID: id) }
            listener.stop()
            server.stop()
            spill.remove()
            #expect(ReaderPage.noWindowVisible, "a window of the test process was visible")
            #expect(!NSApp.isActive)
        }
    }

    /// The app's host over a real engine, as `MCPHostService` builds it, on an anonymous listener; two helpers attached.
    private func rig() async throws -> Rig {
        AppKitPatches.suppressAlertBeeps()
        let server = try await FixtureServer.start()
        let engine = WebKitEngine()
        let registry = SessionRegistry(engine: engine)
        let spill = try ScratchSpill()
        let handler = StepsToolHandler(around: ContractToolHandler(runner: ToolRouter.standard(engine: engine, tabs: registry),
                                                                   contract: ResponseContract(redaction: RedactionSet(), spillStore: spill),
                                                                   gate: registry))
        let servers = ConnectionServerFactory(handler: handler, ledger: registry.ledger, serverVersion: "test",
                                              hostingMode: { await registry.hostingModeLabel(ofClaudeSession: $0) },
                                              runningCalls: registry.runningCalls)
        var context = HostContext(ledger: registry.ledger, servers: servers,
                                  logger: Logger(subsystem: "io.github.robots-who-care.Offstage.tests", category: "contention"))
        context.connectionEnded = { id in Task { await registry.connectionEnded(id) } }
        let listener = HelperListener(requirement: nil, classify: { _ in .full }, context: context,
                                      queue: DispatchQueue(label: "offstage.mcp.host.contention"))
        let endpoint = try #require(listener.start(on: .anonymous))
        var ids: [String] = []
        func client(_ name: String, helper pid: Int) async throws -> Client {
            let id = "contention-\(name)-\(UUID().uuidString.prefix(8))"
            ids.append(id)
            let helper = FakeHelper(endpoint: endpoint)
            _ = await helper.sayHello(.fake(session: id, helperPID: pid))
            _ = try await helper.request(id: 0, method: "initialize",
                                         params: #"{"protocolVersion":"2025-11-25","capabilities":{},"clientInfo":{"name":"contention","version":"1"}}"#)
            helper.send(#"{"jsonrpc":"2.0","method":"notifications/initialized"}"#)
            return Client(helper: helper)
        }
        let a = try await client("a", helper: 5001)
        let b = try await client("b", helper: 5002)
        return Rig(engine: engine, registry: registry, listener: listener, server: server, spill: spill, a: a, b: b, ids: ids)
    }

    /// Opens the client's first tab, fences it to loopback and loads `url` in it.
    private func load(_ client: Client, _ url: URL, engine: WebKitEngine) async throws -> TabID {
        let opened = try await client.call("tabs", ["action": "new"])
        #expect(!opened.isError, "\(opened.text)")
        let tab = TabID(String(opened.text.prefix { $0 != ":" }))
        try engine.webView(of: tab).configuration.userContentController.add(try await ReaderPage.fence())
        let loaded = try await client.call("navigate", ["url": url.absoluteString])
        #expect(!loaded.isError, "\(loaded.text.prefix(300))")
        return tab
    }

    nonisolated static func percentile(_ values: [Double], _ fraction: Double) -> Double {
        guard !values.isEmpty else { return .nan }
        let sorted = values.sorted()
        let rank = Int((fraction * Double(sorted.count)).rounded(.up)) - 1
        return sorted[max(0, min(sorted.count - 1, rank))]
    }

    nonisolated static func rounded(_ value: Double) -> Double { (value * 10).rounded() / 10 }

    nonisolated static func summary(_ values: [Double]) -> [String: Double] {
        ["p50": rounded(percentile(values, 0.5)), "p95": rounded(percentile(values, 0.95)), "max": rounded(values.max() ?? .nan),
         "count": Double(values.count)]
    }

    /// A reply with its file path taken out: the one part that differs between two reads of the same page.
    nonisolated static func normalized(_ text: String) -> String {
        text.split(separator: "\n", omittingEmptySubsequences: false).map { $0.hasPrefix("file: ") ? "file: <path>" : String($0) }
            .joined(separator: "\n")
    }

    /// The reply, normalized, and the text of the file it names.
    nonisolated static func contents(_ reply: Client.Reply) -> String {
        let file = reply.text.split(separator: "\n").first { $0.hasPrefix("file: ") }.map { String($0.dropFirst(6)) }
        return normalized(reply.text) + "\n" + (file.flatMap { try? String(contentsOfFile: $0, encoding: .utf8) } ?? "")
    }

    /// B's timed calls, each followed by the pause.
    nonisolated static func readText(_ b: Client) async throws -> (times: [Double], texts: Set<String>, errors: Int, replies: [Client.Reply]) {
        var times: [Double] = []
        var texts: Set<String> = []
        var errors = 0
        var replies: [Client.Reply] = []
        for _ in 0..<calls {
            let reply = try await b.call("read", ["mode": "text"])
            if reply.isError { errors += 1 }
            times.append(reply.milliseconds)
            texts.insert(reply.text)
            replies.append(Client.Reply(milliseconds: reply.milliseconds, text: "", isError: reply.isError, started: reply.started))
            try await Task.sleep(for: pause)
        }
        return (times, texts, errors, replies)
    }

    @Test("session B's read text while session A loops snapshot reads of a large page: replies unchanged, timings recorded (bounds with OFFSTAGE_MEASURE_CONTENTION=1)",
          .runLimit(.minutes(4)), .runsAlone)
    func contention() async throws {
        let rig = try await rig()
        let tabA = try await load(rig.a, rig.server.url("contention-large.html"), engine: rig.engine)
        _ = try await load(rig.b, rig.server.url("nav-target.html?client=b"), engine: rig.engine)
        let a = rig.a, b = rig.b
        for _ in 0..<3 {
            _ = try await b.call("read", ["mode": "text"])
            _ = try await a.call("read", ["mode": "snapshot"])
        }
        let firstA = try await a.call("read", ["mode": "snapshot"])
        let firstB = try await b.call("read", ["mode": "text"])
        #expect(!firstA.isError && !firstB.isError, "\(firstA.text.prefix(300)) \(firstB.text.prefix(300))")
        let probe = MainThreadProbe()
        defer { probe.stop() }
        let steps = Steps()
        try rig.engine.readerBridge(for: tabA).timelineHook = { name, start, end in steps.add(name, start, end) }

        _ = probe.take()
        let solo = try await Task.detached { try await Self.readText(b) }.value
        let soloWorstHold = probe.take()

        let stop = Flag()
        let started = Flag()
        let loop = Task.detached { () -> (times: [Double], contents: Set<String>) in
            var times: [Double] = []
            var contents: Set<String> = []
            while !stop.isSet {
                guard let reply = try? await a.call("read", ["mode": "snapshot"]) else { break }
                steps.add(Breakdown.wholeCall, reply.started, reply.started + .microseconds(Int64(reply.milliseconds * 1000)))
                times.append(reply.milliseconds)
                contents.insert(Self.contents(reply))
                started.set()
            }
            return (times, contents)
        }
        while !started.isSet { try await Task.sleep(for: .milliseconds(5)) }
        _ = probe.take()
        _ = steps.take()
        let loaded = try await Task.detached { try await Self.readText(b) }.value
        let loadedHolds = probe.takeHolds()
        let loadedWorstHold = probe.take()
        stop.set()
        let aRun = await loop.value
        let loadedSteps = steps.take()
        let loadedReads = loadedSteps.filter { $0.name == "extraction" }.count
        // A alone, for a breakdown no B call is in (with OFFSTAGE_MEASURE_CONTENTION=1).
        var alone: [String: [String: Double]] = [:]
        var aloneTimes: [Double] = []
        if Self.checksTiming {
            _ = probe.take()
            for _ in 0..<8 {
                let reply = try await Task.detached { try await a.call("read", ["mode": "snapshot"]) }.value
                steps.add(Breakdown.wholeCall, reply.started, reply.started + .microseconds(Int64(reply.milliseconds * 1000)))
                aloneTimes.append(reply.milliseconds)
            }
            alone = Breakdown.table(holds: probe.takeHolds(), steps: steps.take(), reads: 8)
        }
        let held = try rig.engine.readerBridge(for: tabA).held

        let soloP95 = Self.percentile(solo.times, 0.95)
        let loadedP95 = Self.percentile(loaded.times, 0.95)
        let ratio = (loadedP95 / soloP95 * 100).rounded() / 100
        try Self.recordMeasurement([
            "b_solo_ms": Self.summary(solo.times), "b_loaded_ms": Self.summary(loaded.times), "ratio_p95": ratio,
            "meets_2x": ratio <= 2, "b_calls": Self.calls, "b_pause_ms": 5, "a_snapshot_ms": Self.summary(aRun.times),
            "a_lines": held?.stats.lines ?? 0, "a_interactive_lines": held?.stats.interactiveLines ?? 0,
            "a_reply_chars": firstA.text.unicodeScalars.count,
            "main_thread_worst_hold_ms": ["solo": Self.rounded(soloWorstHold), "loaded": Self.rounded(loadedWorstHold)],
            "b_loaded_slowest_ms": loaded.times.sorted().suffix(10).map(Self.rounded), "timing_checked": Self.checksTiming,
            "holds_loaded_by_step": Breakdown.table(holds: loadedHolds, steps: loadedSteps, reads: loadedReads),
            "holds_in_b_slowest": Breakdown.slowest(loaded.replies, holds: loadedHolds, steps: loadedSteps),
            "holds_a_alone_by_step": alone, "a_alone_ms": aloneTimes.isEmpty ? [:] : Self.summary(aloneTimes),
        ])
        if Self.checksTiming {
            // A guard against the old block (20 to 100 times solo), not the 2 times acceptance check, which the app's
            // harness run judges.
            #expect(loadedP95 <= 5 * soloP95, "B's p95 under load \(loadedP95) ms is over 5x its solo p95 \(soloP95) ms")
            #expect(loadedP95 <= 250)
            #expect(loadedWorstHold <= 50, "the main thread was held for \(loadedWorstHold) ms during A's reads")
        }
        #expect(solo.errors == 0 && loaded.errors == 0)
        #expect(solo.texts == [firstB.text] && loaded.texts == [firstB.text], "B's reply changed under load")
        #expect(aRun.contents == [Self.contents(firstA)], "A's reply or file changed between reads")
        #expect(aRun.times.count >= 2, "A's reads did not overlap B's calls")
        await rig.stop()
    }

    @Test("the reader script calls a read's candidates the previous list only when they are: the same elements in order, the latest list, made under the token named",
          .runLimit(.minutes(1)))
    func sameCandidateList() async throws {
        let server = try await FixtureServer.start()
        defer { server.stop() }
        let page = try await ReaderPage.make()
        #expect(try await page.load(server.url("reader-names.html")))
        func enumerate(_ token: String, previous: String? = nil) async throws -> (count: Int, same: Bool, handles: Int) {
            let reply = try #require(try await page.reader("offstageReader.enumerate(token, 3, previous)",
                                                           ["token": token, "previous": previous ?? ""]) as? [String: Any])
            return (try #require(reply["count"] as? Int), reply["same"] as? Bool ?? false, (reply["handles"] as? [Any])?.count ?? -1)
        }
        let first = try await enumerate("r1")
        #expect(first.count > 10 && !first.same && first.handles == 3)
        let again = try await enumerate("r2", previous: "r1")
        #expect(again.count == first.count && again.same && again.handles == 0, "an unchanged list: \(again)")
        #expect(try await page.reader("offstageReader.element(4, 'r2') === offstageReader.element(4, 'r1')") as? Bool == true,
                "the new token holds the same list")
        #expect(try await enumerate("r3", previous: "r1").same == false, "r1 is no longer the latest list")
        _ = try await page.pageScript("document.body.append(Object.assign(document.createElement('button'), { textContent: 'Added' }))")
        let grown = try await enumerate("r4", previous: "r3")
        #expect(grown.count == first.count + 1 && !grown.same && grown.handles == 3, "a new candidate: \(grown)")
        _ = try await page.pageScript("const b = document.querySelector('button'); document.body.append(b)")
        let moved = try await enumerate("r5", previous: "r4")
        #expect(moved.count == grown.count && !moved.same, "the same candidates in another order: \(moved)")
        #expect(try await enumerate("r6", previous: "r5").same)
        #expect(try await enumerate("r7", previous: "").same == false, "no previous token")
        let join = ReaderJoin(webView: page.webView, world: ReaderPage.world)
        for token in ["r1", "r2", "r3", "r4", "r5", "r6", "r7"] { _ = try await join.release(token: token) }
        #expect(ReaderPage.noWindowVisible)
    }

    @Test("a repeat read tags each frame with its previous handles; a frame whose candidates changed, and every frame after a navigation, gets new ones; the reads match",
          .runLimit(.minutes(2)))
    func repeatReadReusesHandles() async throws {
        AppKitPatches.suppressAlertBeeps()
        let (first, second) = try await FixtureServer.startPair()
        defer { first.stop(); second.stop() }
        let engine = WebKitEngine(spiFeatures: RegistrySwap.ownFeatures())
        let session = try await engine.createSession(SessionOptions(storage: .ephemeral))
        let tab = try await engine.openTab(in: session)
        let view = try engine.webView(of: tab)
        view.configuration.userContentController.add(try await ReaderPage.fence())
        let url = first.url("reader-frames.html")
        func loadReady() async throws {
            _ = try await engine.navigate(tab, to: .url(url), timeout: .seconds(60))
            let deadline = ContinuousClock.now + .seconds(20)
            while ContinuousClock.now < deadline, view.title != "ready" { try await Task.sleep(for: .milliseconds(50)) }
            #expect(view.title == "ready", "the fixture never became ready")
        }
        try await loadReady()
        let bridge = try engine.readerBridge(for: tab)

        let fresh = try await bridge.read()
        #expect(fresh.stats.framesReusingTags == 0)
        let tagged = fresh.stats.frames - fresh.stats.framesUnjoined
        #expect(tagged > 3, "frames tagged: \(fresh.stats)")
        let repeated = try await bridge.read()
        #expect(repeated.stats.framesReusingTags == tagged, "\(repeated.stats)")
        #expect(repeated.text == fresh.text, "a repeat read of an unchanged page reads the same")
        #expect(repeated.stats.joinedByTag == fresh.stats.joinedByTag && repeated.stats.unjoined == fresh.stats.unjoined)

        _ = try await view.callAsyncJavaScript("document.body.prepend(Object.assign(document.createElement('button'), { textContent: 'Reuse probe' }))",
                                               arguments: [:], in: nil, contentWorld: .page)
        let changed = try await bridge.read()
        #expect(changed.stats.framesReusingTags == tagged - 1, "only the main frame's candidates changed: \(changed.stats)")
        #expect(changed.stats.joinedByTag == fresh.stats.joinedByTag + 1, "\(changed.stats) against \(fresh.stats)")
        let probe = try #require(changed.lines.first { $0.role == "button" && $0.name == "Reuse probe" })
        let ref = try #require(probe.ref)
        #expect(try await bridge.elementState(ref).source == .page, "the new button is joined")
        let after = try await bridge.read()
        #expect(after.stats.framesReusingTags == tagged && after.text == changed.text)

        try await loadReady()
        #expect(bridge.keptTagFrames == 0, "a main-frame commit released the kept tags")
        let navigated = try await bridge.read()
        #expect(navigated.stats.framesReusingTags == 0, "a new document's candidates get new handles: \(navigated.stats)")
        #expect(navigated.stats.joinedByTag == fresh.stats.joinedByTag)
        #expect(bridge.keptTagFrames > 0, "the new read kept its tags")
        try await engine.closeTab(tab)
        #expect(bridge.keptTagFrames == 0, "closing the tab released the kept tags")
        #expect(ReaderPage.noWindowVisible)
        #expect(!NSApp.isActive)
    }

    /// Counts and timings only, printed and written to build/contention/ (git-ignored).
    private nonisolated static func recordMeasurement(_ values: [String: Any]) throws {
        var record = values
        record["recordedAt"] = ISO8601DateFormatter().string(from: Date())
        let data = try JSONSerialization.data(withJSONObject: record, options: [.sortedKeys])
        print("read-contention: \(String(decoding: data, as: UTF8.self))")
        let directory = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("build/contention", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try data.write(to: directory.appendingPathComponent("read-contention.json"))
    }

    /// One wait of the main thread the probe saw.
    struct Hold: Sendable {
        /// The shortest wait kept.
        static let threshold = 0.5
        let sent: ContinuousClock.Instant
        let done: ContinuousClock.Instant
        let milliseconds: Double
    }

    /// The steps of A's reads (`ReaderBridge.timelineHook`), each with the instants it began and ended.
    final class Steps: Sendable {
        struct Step: Sendable {
            let name: String
            let start: ContinuousClock.Instant
            let end: ContinuousClock.Instant
        }

        private let steps = Mutex<[Step]>([])

        func add(_ name: String, _ start: ContinuousClock.Instant, _ end: ContinuousClock.Instant) {
            steps.withLock { $0.append(Step(name: name, start: start, end: end)) }
        }

        func take() -> [Step] {
            steps.withLock { value in
                defer { value = [] }
                return value
            }
        }
    }

    /// Main-thread holds by the step of A's read they fell in: a hold goes to the step of the read it overlapped most (a
    /// reply WebKit delivers holds the thread just before its step ends; work of a step's own runs on past its end, until
    /// the job's next suspension), else to "A's call" (the whole tool call, for what runs around the read), else to
    /// "outside A's calls" (B's own, or the test's).
    enum Breakdown {
        nonisolated static let wholeCall = "A's call"

        nonisolated static func step(of hold: Hold, in steps: [Steps.Step]) -> String {
            func overlap(_ step: Steps.Step) -> Duration {
                let start = max(step.start, hold.sent), end = min(step.end, hold.done)
                return start < end ? start.duration(to: end) : .zero
            }
            let inner = steps.filter { $0.name != wholeCall }.map { ($0, overlap($0)) }.filter { $0.1 > .zero }
            if let most = inner.max(by: { $0.1 < $1.1 }) { return most.0.name }
            if steps.contains(where: { $0.name == wholeCall && overlap($0) > .zero }) { return wholeCall }
            return "outside A's calls"
        }

        /// Per step: how often it ran, the holds in it, their total and the longest, and the total per read.
        nonisolated static func table(holds: [Hold], steps: [Steps.Step], reads: Int) -> [String: [String: Double]] {
            var table: [String: [String: Double]] = [:]
            for step in steps { table[step.name, default: [:]]["calls", default: 0] += 1 }
            for hold in holds {
                let name = step(of: hold, in: steps)
                table[name, default: [:]]["holds", default: 0] += 1
                table[name, default: [:]]["total_ms", default: 0] += hold.milliseconds
                table[name, default: [:]]["max_ms"] = max(table[name]?["max_ms"] ?? 0, hold.milliseconds)
            }
            for (name, row) in table {
                var row = row
                row["total_ms"] = rounded(row["total_ms"] ?? 0)
                row["max_ms"] = rounded(row["max_ms"] ?? 0)
                row["per_read_ms"] = rounded((row["total_ms"] ?? 0) / Double(max(1, reads)))
                table[name] = row
            }
            return table
        }

        /// For each of B's slowest calls: its time and the holds inside it, longest first, each with its step.
        nonisolated static func slowest(_ calls: [Client.Reply], holds: [Hold], steps: [Steps.Step], count: Int = 5) -> [[String: Any]] {
            calls.sorted { $0.milliseconds > $1.milliseconds }.prefix(count).map { call in
                let end = call.started + .microseconds(Int64(call.milliseconds * 1000))
                let inside = holds.filter { $0.done >= call.started && $0.sent <= end }.sorted { $0.milliseconds > $1.milliseconds }
                return ["b_ms": rounded(call.milliseconds),
                        "holds": inside.prefix(4).map { "\(rounded($0.milliseconds)) ms \(step(of: $0, in: steps))" }]
            }
        }
    }

    /// A flag one task sets and another reads.
    final class Flag: Sendable {
        private let state = Atomic(false)
        var isSet: Bool { state.load(ordering: .relaxed) }
        func set() { state.store(true, ordering: .relaxed) }
    }
}
