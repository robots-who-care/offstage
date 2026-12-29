import AppKit
import Foundation
import OffstageEngine
import SPIGuard
import Testing
import WebKit
@_spi(Check) @testable import WebKitEngine

/// The measurements behind the retry of calls lost to a navigation (ofs-5uz.4; docs/architecture.md, "Calls lost to a
/// navigation"): what WebKit answers a script call sent while the main frame replaces its document, same-origin and
/// cross-site, with the new document's response at once or 400 ms late, and whether the call's script ran. (e) agent
/// script calls (the evaluate wrapper, both worlds), each one's first statement a synchronous request to the fixture server
/// that names the call, so the server's log says which calls began; (r) the reader's calls checked against the old
/// document, and the extraction; (s) whole snapshot reads through the engine as they were before the retry. Opt-in, since
/// it asserts nothing about the product and takes about two minutes:
/// `OFFSTAGE_MEASURE_NAV_RETRY=1 scripts/swiftpm.zsh test --filter NavigationRetryMeasureTests`. It prints one JSON line
/// per measurement, prefixed `nav-retry-measure:`.
@MainActor
@Suite("Navigation retry measurements", .serialized,
       .enabled(if: ProcessInfo.processInfo.environment["OFFSTAGE_MEASURE_NAV_RETRY"] == "1"), .registryIsolated, .timeLimit(.hangBackstop))
struct NavigationRetryMeasureTests {
    init() {
        _ = NSApplication.shared
        AppKitPatches.suppressAlertBeeps()
    }

    /// One navigation case: where the next document is and how late its response comes.
    struct Case {
        let label: String
        let crossSite: Bool
        let serverDelay: Int
    }

    static let cases = [
        Case(label: "same-origin", crossSite: false, serverDelay: 0),
        Case(label: "same-origin, response 400 ms late", crossSite: false, serverDelay: 400),
        Case(label: "cross-site", crossSite: true, serverDelay: 0),
        Case(label: "cross-site, response 400 ms late", crossSite: true, serverDelay: 400),
    ]

    @MainActor
    struct Page {
        let engine: WebKitEngine
        let session: SessionID
        let tab: TabID
        let servers: [FixtureServer]
        var view: WKWebView { try! engine.webView(of: tab) }
        var webKitTab: WebKitTab { try! engine.tab(tab) }

        static func open(_ page: String = "nav-retry.html") async throws -> Page {
            let (first, second) = try await FixtureServer.startPair()
            let engine = WebKitEngine()
            let session = try await engine.createSession(SessionOptions(storage: .ephemeral))
            let tab = try await engine.openTab(in: session)
            try engine.webView(of: tab).configuration.userContentController.add(try await ReaderPage.fence())
            _ = try await engine.navigate(tab, to: .url(first.url(page)), timeout: .seconds(30))
            return Page(engine: engine, session: session, tab: tab, servers: [first, second])
        }

        /// The next document's address for `testCase`.
        func target(_ testCase: Case) -> String {
            let origin = testCase.crossSite ? "http://localhost:\(servers[1].port)" : "http://127.0.0.1:\(servers[0].port)"
            return "\(origin)/nav-retry.html?doc=2&serverDelayMs=\(testCase.serverDelay)"
        }

        /// Starts the navigation from the page's own world and returns once the page's script has called it.
        func startNavigation(_ testCase: Case) async throws {
            _ = try await view.callAsyncJavaScript("location.assign(target); return true", arguments: ["target": target(testCase)],
                                                   in: nil, contentWorld: .page)
        }

        /// The marks (`?fxmark=`) both servers saw.
        var marks: Set<String> {
            Set(servers.flatMap(\.served).compactMap { URLComponents(string: $0.target)?.queryItems?.first { $0.name == "fxmark" }?.value })
        }

        func close() async {
            let beeps = webKitTab.suppressedBeepCount
            for summary in (try? await engine.tabs(in: session)) ?? [] { try? await engine.closeTab(summary.tab) }
            for server in servers { server.stop() }
            #expect(ReaderPage.noWindowVisible, "a window of the test process was visible")
            #expect(!NSApp.windows.contains { $0 is NSPanel }, "a panel was created")
            #expect(!NSApp.isActive)
            #expect(beeps == 0, "the page beeped")
        }
    }

    /// One call's record.
    @MainActor
    final class CallRecord {
        let id: Int
        let sentAt: Double
        let commitsAtSend: Int
        let uncommittedAtSend: Bool
        var answeredAt: Double?
        var commitsAtAnswer: Int?
        var kind = "open"
        var document: String?
        var code: Int?
        var message: String?

        init(id: Int, sentAt: Double, commitsAtSend: Int, uncommittedAtSend: Bool) {
            self.id = id
            self.sentAt = sentAt
            self.commitsAtSend = commitsAtSend
            self.uncommittedAtSend = uncommittedAtSend
        }

        /// The outcome's class: what a classifier would see (no timings).
        func outcomeClass(witnessed: Bool) -> String {
            var parts = [kind]
            if let code { parts.append("code \(code)") }
            if let message { parts.append(String(message.prefix(120))) }
            if let document { parts.append("in " + document) }
            parts.append(witnessed ? "script began" : "script did not begin")
            parts.append(commitsAtSend == 0 ? (uncommittedAtSend ? "sent before the commit, load provisional" : "sent before the load began")
                         : "sent after the commit")
            return parts.joined(separator: "; ")
        }
    }

    static func seconds(_ duration: Duration) -> Double {
        let (seconds, attoseconds) = duration.components
        return ((Double(seconds) + Double(attoseconds) / 1e18) * 1000).rounded() / 1000
    }

    private func emit(_ name: String, _ values: [String: Any]) {
        var record = values
        record["name"] = name
        let data = (try? JSONSerialization.data(withJSONObject: record, options: [.sortedKeys])) ?? Data()
        print("nav-retry-measure: " + (String(data: data, encoding: .utf8) ?? "?"))
    }

    /// Sends calls every `interval` from the navigation's start until `after` past its commit (at most `limit`), each
    /// made by `send`, which answers through the record. Then waits up to 10 s for every answer.
    private func spray(on page: Page, _ testCase: Case, interval: Duration = .milliseconds(4), after: Duration = .milliseconds(300),
                       limit: Duration = .seconds(4),
                       send: @escaping @MainActor (Int, CallRecord) -> Void) async throws -> (records: [CallRecord], committedAt: Double?) {
        let tab = page.webKitTab
        let commitsBefore = tab.mainFrameCommits
        let started = ContinuousClock.now
        try await page.startNavigation(testCase)
        var records: [CallRecord] = []
        var committedAt: ContinuousClock.Instant?
        var id = 0
        while started.duration(to: .now) < limit {
            let commits = tab.mainFrameCommits - commitsBefore
            if commits > 0, committedAt == nil { committedAt = .now }
            if let committedAt, committedAt.duration(to: .now) > after { break }
            id += 1
            let record = CallRecord(id: id, sentAt: Self.seconds(started.duration(to: .now)), commitsAtSend: commits,
                                    uncommittedAtSend: tab.hasUncommittedLoad)
            records.append(record)
            send(id, record)
            try await Task.sleep(for: interval)
        }
        let waitStarted = ContinuousClock.now
        while records.contains(where: { $0.answeredAt == nil }), waitStarted.duration(to: .now) < .seconds(10) {
            try await Task.sleep(for: .milliseconds(20))
        }
        return (records, committedAt.map { Self.seconds(started.duration(to: $0)) })
    }

    /// The records grouped by outcome class, with counts.
    private func summary(_ records: [CallRecord], marks: Set<String>, prefix: String) -> [String: Int] {
        records.reduce(into: [:]) { counts, record in
            counts[record.outcomeClass(witnessed: marks.contains("\(prefix)-\(record.id)")), default: 0] += 1
        }
    }

    // MARK: (e) Agent script calls

    @Test("(e) evaluate calls every 4 ms across a navigation, both worlds, synchronous and awaiting 50 ms after the witness",
          .runLimit(.minutes(6)))
    func evaluateAcrossNavigation() async throws {
        for testCase in Self.cases {
            for (world, worldLabel) in [(WebViewFactory.evaluateWorld, "isolated"), (WKContentWorld.page, "page")] {
                for awaits in [false, true] {
                    let page = try await Page.open()
                    let prefix = "e\(UInt32.random(in: 0...UInt32.max))"
                    let tab = page.webKitTab
                    let commitsBefore = tab.mainFrameCommits
                    let started = ContinuousClock.now
                    let body = """
                        const witness = new XMLHttpRequest(); witness.open('GET', '/delay/0?fxmark=' + prefix + '-' + id, false); witness.send();
                        \(awaits ? "await new Promise(r => setTimeout(r, 50));" : "")
                        return location.host + location.pathname + location.search.replace(/&serverDelayMs=\\d+/, '');
                        """
                    let source = AgentScript.wrapped(body)
                    let (records, committedAt) = try await spray(on: page, testCase) { id, record in
                        let arguments: [String: Any] = ["id": id, "prefix": prefix, AgentScript.endIdName: AgentScript.newEndToken(),
                                                        AgentScript.endKeyName: AgentScript.newEndToken()]
                        page.view.callAsyncJavaScript(source, arguments: arguments, in: nil, in: world) { [weak tab] result in
                            record.answeredAt = Self.seconds(started.duration(to: .now))
                            record.commitsAtAnswer = (tab?.mainFrameCommits ?? commitsBefore) - commitsBefore
                            switch result {
                            case .success(let reply):
                                let parts = reply as? [Any]
                                record.kind = "value \((parts?.first as? NSNumber)?.intValue ?? -1)"
                                record.document = (parts?.count ?? 0) > 1 ? (parts?[1] as? String).map { String($0.split(separator: "/").last ?? "") } : nil
                            case .failure(let error):
                                let error = error as NSError
                                record.kind = "error \(error.domain)"
                                record.code = error.code
                                record.message = SPIScriptErrors.exceptionMessage(of: error) ?? error.localizedDescription
                            }
                        }
                    }
                    let marks = page.marks
                    emit("e-evaluate", ["case": testCase.label, "world": worldLabel, "awaits": awaits, "calls": records.count,
                                        "committedAt": committedAt ?? -1, "outcomes": summary(records, marks: marks, prefix: prefix),
                                        "unanswered": records.filter { $0.answeredAt == nil }.count])
                    await page.close()
                }
            }
        }
    }

    // MARK: (r) The reader's calls and the extraction

    @Test("(r) reader calls checked against the old document, unchecked reader calls and extractions, every 4 ms across a navigation",
          .runLimit(.minutes(4)))
    func readerAcrossNavigation() async throws {
        for testCase in Self.cases {
            for kind in ["checked", "unchecked", "extraction"] {
                let page = try await Page.open()
                let key = try await ReaderFrames(webView: page.view).enumerate(timeout: .seconds(10)).frames[0].key
                let tab = page.webKitTab
                let commitsBefore = tab.mainFrameCommits
                let started = ContinuousClock.now
                let (records, committedAt) = try await spray(on: page, testCase) { id, record in
                    let view = page.view
                    Task { @MainActor in
                        do {
                            switch kind {
                            case "extraction":
                                let extraction = try await SPIWebView(view).extractText(ReaderBridge.extractionRequest, timeout: .seconds(8))
                                record.kind = "value"
                                record.document = extraction.text.contains("document 2") ? "doc 2"
                                    : extraction.text.contains("document 1") ? "doc 1" : "neither (\(extraction.text.count) characters)"
                            default:
                                let reply = try await ReaderScript.call("offstageReader.documentId + ' ' + document.title", in: view,
                                                                        documentId: kind == "checked" ? key : nil, timeout: .seconds(8))
                                record.kind = "value"
                                record.document = (reply as? String).map { $0.hasSuffix(" 2") ? "doc 2" : $0.hasSuffix(" 1") ? "doc 1" : "other" }
                            }
                        } catch let error as EngineError {
                            record.kind = "error"
                            record.message = error.description
                        } catch {
                            record.kind = "error"
                            record.message = "\(error)"
                        }
                        record.answeredAt = Self.seconds(started.duration(to: .now))
                        record.commitsAtAnswer = tab.mainFrameCommits - commitsBefore
                    }
                }
                let outcomes = records.reduce(into: [String: Int]()) { counts, record in
                    var parts = [record.kind]
                    if let message = record.message { parts.append(String(message.prefix(120))) }
                    if let document = record.document { parts.append(document) }
                    parts.append(record.commitsAtSend == 0 ? "sent before the commit" : "sent after the commit")
                    counts[parts.joined(separator: "; "), default: 0] += 1
                }
                emit("r-reader", ["case": testCase.label, "kind": kind, "calls": records.count, "committedAt": committedAt ?? -1,
                                  "outcomes": outcomes, "unanswered": records.filter { $0.answeredAt == nil }.count])
                await page.close()
            }
        }
    }

    // MARK: (s) Whole reads

    @Test("(s) snapshot, text and markdown reads through the engine started 0 to 200 ms after the page begins a navigation",
          .runLimit(.minutes(6)))
    func readsAcrossNavigation() async throws {
        for testCase in Self.cases {
            for mode in [ReadMode.snapshot, .text, .markdown] {
                var outcomes: [String: Int] = [:]
                for offset in stride(from: 0, through: 200, by: 25) {
                    let page = try await Page.open()
                    let tab = page.webKitTab
                    let commitsBefore = tab.mainFrameCommits
                    try await page.startNavigation(testCase)
                    try await Task.sleep(for: .milliseconds(offset))
                    let startCommits = tab.mainFrameCommits - commitsBefore
                    var outcome: String
                    do {
                        let content = try await page.engine.read(page.tab, as: mode, timeout: .seconds(15))
                        let body = content.body
                        outcome = "read " + (body.contains("document 2") || body.contains("Doc 2") ? "doc 2"
                                             : body.contains("document 1") || body.contains("Doc 1") ? "doc 1" : "neither")
                    } catch {
                        outcome = "error: \(String(error.description.prefix(140)))"
                    }
                    let endCommits = tab.mainFrameCommits - commitsBefore
                    outcomes["\(outcome); commits at start \(startCommits), at end \(endCommits)", default: 0] += 1
                    await page.close()
                }
                emit("s-read", ["case": testCase.label, "mode": "\(mode)", "outcomes": outcomes])
            }
        }
    }
}
