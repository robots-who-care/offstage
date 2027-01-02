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
/// times its solo p95 here. After it, no step of Offstage's own holds the main actor for more than about 1 ms; what
/// still holds it is WebKit's own main-thread work for A's read, per read of this page: about 15 ms for the extraction's
/// reply, 3.5 ms to send the extraction its 3,900 tagged candidates, 2 ms to free their handles and about 1 ms for each
/// slice of handles (`ReaderJoin.handleSlice`). Against B's solo p95 of about 3 ms in-process that leaves B's loaded p95
/// at about 2.5 to 3.5 times solo. The app's solo p95 includes the helper's few milliseconds, against which the same
/// waits would be smaller in proportion; that is a projection, not measured in the app.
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
            return Reply(milliseconds: Self.milliseconds(elapsed), text: text, isError: result?["isError"] as? Bool ?? (result == nil))
        }

        static func milliseconds(_ duration: Duration) -> Double {
            Double(duration.components.seconds) * 1000 + Double(duration.components.attoseconds) / 1e15
        }
    }

    /// The longest the main thread left a job waiting, sampled from a thread of its own every 0.3 ms.
    final class MainThreadProbe: Sendable {
        private let state = Mutex((worst: 0.0, running: true))

        init() {
            let thread = Thread { [self] in
                while state.withLock({ $0.running }) {
                    let sent = ContinuousClock.now
                    let done = DispatchSemaphore(value: 0)
                    DispatchQueue.main.async { done.signal() }
                    done.wait()
                    let waited = Client.milliseconds(sent.duration(to: .now))
                    state.withLock { $0.worst = max($0.worst, waited) }
                    usleep(300)
                }
            }
            thread.qualityOfService = .userInteractive
            thread.start()
        }

        /// The worst wait since the last call.
        func take() -> Double {
            state.withLock { value in
                defer { value.worst = 0 }
                return value.worst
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
    nonisolated static func readText(_ b: Client) async throws -> (times: [Double], texts: Set<String>, errors: Int) {
        var times: [Double] = []
        var texts: Set<String> = []
        var errors = 0
        for _ in 0..<calls {
            let reply = try await b.call("read", ["mode": "text"])
            if reply.isError { errors += 1 }
            times.append(reply.milliseconds)
            texts.insert(reply.text)
            try await Task.sleep(for: pause)
        }
        return (times, texts, errors)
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
                times.append(reply.milliseconds)
                contents.insert(Self.contents(reply))
                started.set()
            }
            return (times, contents)
        }
        while !started.isSet { try await Task.sleep(for: .milliseconds(5)) }
        _ = probe.take()
        let loaded = try await Task.detached { try await Self.readText(b) }.value
        let loadedWorstHold = probe.take()
        stop.set()
        let aRun = await loop.value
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

    /// A flag one task sets and another reads.
    final class Flag: Sendable {
        private let state = Atomic(false)
        var isSet: Bool { state.load(ordering: .relaxed) }
        func set() { state.store(true, ordering: .relaxed) }
    }
}
