import AppKit
import Foundation
import MCP
import MCPTools
import OffstageEngine
import RelayWire
import SPIGuard
import Synchronization
import Testing
import WebKit
@testable import MCPHost
@_spi(Check) @testable import WebKitEngine

/// The requests tool (ofs-xqd.3) end to end in hidden product tabs: the real session registry over the real engine, every call
/// through the router and the contract with an in-memory spill store, against a loopback server. A fixture page makes a GET
/// (with a token in its query), a POST, a GET the server redirects, an image that answers 404, and a frame whose page makes a
/// request of its own. The list shows each with its method, status, type, timing, document and frame, the token hidden; a
/// mark limits the next list to later requests; a GET's detail is fetched again from the page into a file, and the list then
/// shows that request as Offstage's; a POST's detail sends nothing; the fill lock refuses the list and the detail with read's
/// words, and a request the page sent while it held is listed without its query and never sent again. The page's `fetch`
/// and `XMLHttpRequest` stay native.
///
/// No test touches a `<select>`, a date, color or datalist control, or writes the clipboard. Every test ends with no visible
/// window, no panel, the app never active and no beep.
@MainActor
@Suite("The requests tool in hidden tabs", .serialized, .registryIsolated, .timeLimit(.hangBackstop))
struct RequestsTests {
    init() {
        _ = NSApplication.shared
        AppKitPatches.suppressAlertBeeps()
    }

    /// A token the page puts in a query, under a name the token redactor hides.
    static let queryToken = "fxQueryToken0123456789abcdef"
    /// What the page copies into a query while the fill lock holds.
    static let lockedCopy = "fxLockedCopy0123456789"

    /// The page: four requests one after another, then a frame whose page makes a fifth; `window.fxDone` resolves when the
    /// four have answered.
    static let page = """
        <!doctype html><meta charset="utf-8"><title>Requests fixture</title><p>Requests fixture</p>
        <script>
        window.fxDone = (async () => {
          await fetch('/whoami?step=get&access_token=\(queryToken)', { headers: { 'Accept': 'application/json' } });
          await fetch('/whoami?step=post', { method: 'POST', body: 'fx-body' });
          await fetch('/redirect?to=%2Fwhoami%3Fstep%3Dredirected');
          await new Promise((done) => { const image = new Image(); image.onload = image.onerror = done; image.src = '/missing.png'; });
          const frame = document.createElement('iframe');
          frame.src = '/requests-frame';
          document.body.append(frame);
          return true;
        })();
        </script>
        """
    static let frame = """
        <!doctype html><meta charset="utf-8"><title>Frame</title><script>fetch('/whoami?step=frame');</script>
        """

    /// Keeps every file the contract saves.
    final class Files: SpillStoring, Sendable {
        private let saved = Mutex<[(path: String, text: String?, data: Data?)]>([])
        var texts: [String] { saved.withLock { $0.compactMap(\.text) } }
        var paths: [String] { saved.withLock { $0.map(\.path) } }

        func spill(_ text: String, session: String, label: String) throws -> SpillRecord {
            let path = saved.withLock { files in
                let path = "/private/tmp/offstage-requests-tests/\(session)/\(label)-\(files.count + 1).txt"
                files.append((path, text, nil))
                return path
            }
            return SpillRecord(path: path, characters: text.unicodeScalars.count, bytes: text.utf8.count)
        }

        func saveFile(_ data: Data, session: String, label: String, fileExtension: String) throws -> SpillRecord {
            let path = saved.withLock { files in
                let path = "/private/tmp/offstage-requests-tests/\(session)/\(label)-\(files.count + 1).\(fileExtension)"
                files.append((path, nil, data))
                return path
            }
            return SpillRecord(path: path, characters: 0, bytes: data.count)
        }
    }

    @MainActor
    private struct Rig {
        let engine: WebKitEngine
        let registry: SessionRegistry
        let handler: ContractToolHandler
        let identity: CallerIdentity
        let server: FetchServer
        let files: Files

        func call(_ tool: V1Tool, _ arguments: [String: MCP.Value]) async throws -> (text: String, isError: Bool) {
            let result = try await handler.handle(ToolCall(tool: tool, arguments: arguments, caller: identity))
            let text = result.content.compactMap { if case .text(let text, _, _) = $0 { text } else { nil } }.joined(separator: "\n")
            return (text, result.isError == true)
        }

        func requests(_ arguments: [String: MCP.Value] = [:], sourceLocation: SourceLocation = #_sourceLocation) async throws -> String {
            let (text, isError) = try await call(.requests, arguments)
            #expect(!isError, "\(text)", sourceLocation: sourceLocation)
            return text
        }

        /// A blank tab opened with tabs new and fenced to loopback.
        func openTab() async throws -> TabID {
            let (opened, failed) = try await call(.tabs, ["action": "new"])
            #expect(!failed, "\(opened)")
            let tab = TabID(String(opened.prefix { $0 != ":" }))
            try engine.webView(of: tab).configuration.userContentController.add(try await ReaderPage.fence())
            return tab
        }

        func load(_ url: URL) async throws {
            let (text, failed) = try await call(.navigate, ["url": .string(url.absoluteString)])
            #expect(!failed, "\(text)")
        }

        /// The engine's log, once `condition` holds of it (within 10 s).
        func log(of tab: TabID, until condition: (RequestLog) -> Bool) async throws -> RequestLog {
            let deadline = ContinuousClock.now + .seconds(10)
            var log = try await engine.requestLog(in: tab, timeout: .seconds(5))
            while !condition(log), ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(50))
                log = try await engine.requestLog(in: tab, timeout: .seconds(5))
            }
            #expect(condition(log), "the log never got there: \(log.requests.map { "\($0.id) \($0.method) \($0.url.path()) \($0.state)" })")
            return log
        }

        /// The requests the server saw for `path` with `query`.
        func seen(_ path: String, _ query: String) -> [FetchServer.Seen] { server.seen.filter { $0.path == path && $0.query == query } }
    }

    private func rig() async throws -> Rig {
        let server = try await FetchServer.start(cookieNames: ["fx_a"], pages: ["/requests": Self.page, "/requests-frame": Self.frame])
        let engine = WebKitEngine()
        let registry = SessionRegistry(engine: engine)
        let id = "requests-page-tests-\(UUID().uuidString.prefix(8))"
        let attachment = registry.ledger.attach(HelperHello(
            claudeSessionID: id, claudeProjectDirectory: "/work/project", currentDirectory: "/work/project",
            parentProcessID: 4000, helperProcessID: 5000, isReconnect: false, profileFlag: nil, profileEnvironment: nil))
        let identity = CallerIdentity(claudeSessionID: id, projectDirectory: "/work/project", connectionID: attachment.connectionID)
        let files = Files()
        let redaction = RedactionSet()
        let handler = ContractToolHandler(runner: ToolRouter.standard(engine: engine, tabs: registry, redaction: redaction),
                                          contract: ResponseContract(redaction: redaction, spillStore: files), gate: registry)
        return Rig(engine: engine, registry: registry, handler: handler, identity: identity, server: server, files: files)
    }

    private func finish(_ rig: Rig, tabs: [TabID]) async {
        let views = tabs.compactMap { try? rig.engine.webView(of: $0) }
        if let id = rig.identity.claudeSessionID { await rig.registry.end(claudeSessionID: id) }
        rig.server.stop()
        #expect(NSApp.windows.allSatisfy { !$0.isVisible }, "a window of the test process was visible")
        #expect(!NSApp.windows.contains { $0 is NSPanel }, "a panel was created")
        #expect(NSApp.modalWindow == nil, "a modal window was running")
        #expect(!NSApp.isActive)
        for view in views { #expect(BeepAttribution.suppressedBeepCount(for: view) == 0, "a page beeped") }
    }

    /// The fixture page's requests are all in and finished.
    private static func pageDone(_ log: RequestLog) -> Bool {
        let paths = log.requests.filter { $0.state != .open }.map { $0.url.path() + "?" + ($0.url.query() ?? "") }
        return paths.contains("/whoami?step=frame") && paths.contains("/missing.png?") && paths.contains { $0.hasPrefix("/redirect?") }
    }

    /// The block's lines for the request whose address contains `part`.
    private static func line(_ text: String, containing part: String) -> String? {
        text.components(separatedBy: "\n").first { $0.hasPrefix("#") && $0.contains(part) }
    }

    /// The number a list line starts with.
    private static func number(_ line: String?) -> Int? {
        line.flatMap { Int($0.dropFirst().prefix { $0.isNumber }) }
    }

    @Test("the list shows GET, POST, a redirect, a 404 and a frame's request with method, status, type, timing, document and frame; a mark limits the next",
          .runLimit(.minutes(2)))
    func list() async throws {
        let rig = try await rig()
        let tab = try await rig.openTab()
        let features = SPIFeatures.of(try rig.engine.webView(of: tab))
        try #require(features.isUsable(.resourceLoads), "this macOS has no resource-load observer")
        try await rig.load(rig.server.url("/requests"))
        _ = try await rig.log(of: tab, until: Self.pageDone)

        let text = try await rig.requests()
        let origin = "http://127.0.0.1:\(rig.server.port)"
        #expect(text.hasPrefix("7 requests since the tab opened (no mark is set) (1 with status 400 or above).\n"), "\(text)")
        let documents = features.isUsable(.resourceLoadDocuments)
        let main = documents ? "d1 main" : "-", inFrame = documents ? "d2 frame" : "-"
        func expectLine(_ part: String, _ prefix: String, _ tail: String, sourceLocation: SourceLocation = #_sourceLocation) {
            guard let line = Self.line(text, containing: part) else {
                Issue.record("no line for \(part): \(text)", sourceLocation: sourceLocation)
                return
            }
            #expect(line.hasPrefix(prefix) && line.hasSuffix(tail), "\(line)", sourceLocation: sourceLocation)
            #expect(line.wholeMatch(of: #/#\d+ [A-Z]+ \S+ \S+ (\d+ms|\d+\.\ds) \+\d+\.\d{3}s .*/#) != nil, "\(line)", sourceLocation: sourceLocation)
        }
        expectLine("#1 ", "#1 GET 200 document ", " \(main) \(origin)/requests")
        expectLine("step=get", "#2 GET 200 fetch ", " \(main) \(origin)/whoami?step=get&access_token=[redacted]")
        expectLine("step=post", "#3 POST 200 fetch ", " \(main) \(origin)/whoami?step=post")
        let redirect = features.isUsable(.resourceLoadRedirects) ? " (redirected 302 to \(origin)/whoami?step=redirected)" : ""
        expectLine("/redirect", "#4 GET 200 fetch ", " \(main) \(origin)/redirect?to=%2Fwhoami%3Fstep%3Dredirected\(redirect)")
        expectLine("/missing.png", "#5 GET 404 image ", " \(main) \(origin)/missing.png")
        expectLine("/requests-frame", "#6 GET 200 document ", " \(inFrame) \(origin)/requests-frame")
        expectLine("step=frame", "#7 GET 200 fetch ", " \(inFrame) \(origin)/whoami?step=frame")
        #expect(text.contains("The start is after #1's") && text.contains("url: \(origin)/requests\ntitle: Requests fixture\n"), "\(text)")
        #expect(!text.contains(Self.queryToken), "the query's token is in the reply")

        // Filters: the POST alone, and the page's API calls (the redirect's line names whoami as its target).
        let posts = try await rig.requests(["method": "POST"])
        #expect(posts.hasPrefix("1 of 7 requests since the tab opened (no mark is set) match method POST.\n"), "\(posts)")
        let api = try await rig.requests(["type": "api", "url": "WHOAMI"])
        #expect(api.hasPrefix("4 of 7 requests since the tab opened (no mark is set) match type api, url \"whoami\"."), "\(api)")

        // A mark, then one more request from the page: the list shows only it.
        let marked = try await rig.requests(["mark": true])
        #expect(marked == "Marked after request #7: the next requests call on this tab lists only the requests after it.", "\(marked)")
        #expect(try await rig.requests().hasPrefix("No requests since the mark (after #7)."))
        _ = try await rig.engine.evaluate("await fetch('/whoami?step=after'); return 1", arguments: [:], world: .page, in: tab,
                                          timeout: .seconds(10))
        _ = try await rig.log(of: tab) { $0.requests.contains { $0.url.query() == "step=after" && $0.state == .finished } }
        let after = try await rig.requests()
        #expect(after.hasPrefix("1 request since the mark (after #7).\n") && Self.line(after, containing: "step=after")?.hasPrefix("#8 GET 200 fetch ") == true,
                "\(after)")
        #expect(try await rig.requests(["since": "all"]).hasPrefix("8 requests that the tab holds"))

        // The page's fetch and XMLHttpRequest are its own.
        let native = try await rig.engine.evaluate(
            "return [fetch, XMLHttpRequest.prototype.open, XMLHttpRequest.prototype.send].every(f => /\\[native code\\]/.test(Function.prototype.toString.call(f)))",
            arguments: [:], world: .page, in: tab, timeout: .seconds(10))
        #expect(native == .bool(true), "the page's fetch or XMLHttpRequest is wrapped: \(native)")
        await finish(rig, tabs: [tab])
    }

    @Test("a GET's detail is fetched again from the page into a file, and listed as Offstage's; a POST's detail sends nothing",
          .runLimit(.minutes(2)))
    func detail() async throws {
        let rig = try await rig()
        let tab = try await rig.openTab()
        try #require(SPIFeatures.of(try rig.engine.webView(of: tab)).isUsable(.resourceLoads), "this macOS has no resource-load observer")
        try await rig.load(rig.server.url("/requests"))
        _ = try await rig.log(of: tab, until: Self.pageDone)
        let list = try await rig.requests()
        let get = try #require(Self.number(Self.line(list, containing: "step=get")))
        let post = try #require(Self.number(Self.line(list, containing: "step=post")))
        let frame = try #require(Self.number(Self.line(list, containing: "step=frame")))
        let missing = try #require(Self.number(Self.line(list, containing: "/missing.png")))
        let getQuery = "step=get&access_token=\(Self.queryToken)"
        #expect(rig.seen("/whoami", getQuery).count == 1)

        let detail = try await rig.requests(["detail": .int(get)])
        #expect(detail.hasPrefix("Request #\(get) (GET, status 200, ") && detail.contains(" fetched again with GET: status 200, "), "\(detail)")
        #expect(detail.contains("\nroute: from the tab's page, which has the target's origin"), "\(detail)")
        #expect(detail.contains("\nfile: /private/tmp/offstage-requests-tests/") && detail.contains("/requests-1.txt\n"), "\(detail)")
        #expect(detail.contains("\nrequest: #\(get) GET 200 fetch "), "\(detail)")
        #expect(rig.seen("/whoami", getQuery).count == 2, "the GET was not sent again")
        #expect(rig.files.texts.first?.contains("\"method\":\"GET\"") == true, "\(rig.files.texts)")
        #expect(!detail.contains(Self.queryToken) && !rig.files.texts.joined().contains(Self.queryToken))

        // The re-fetch went from the page, so the log has it, marked as Offstage's.
        _ = try await rig.log(of: tab) { $0.requests.contains { $0.sentByOffstage && $0.state == .finished } }
        let again = try await rig.requests(["url": "step=get"])
        #expect(again.contains("access_token=[redacted] (sent by Offstage's fetch)"), "\(again)")

        // A POST is never sent again.
        let posts = rig.server.seen.filter { $0.method == "POST" }.count
        let postDetail = try await rig.requests(["detail": .int(post)])
        #expect(postDetail.hasPrefix("Request #\(post) (POST, status 200, ") && postDetail.contains("its request and response bodies are not "
            + "available: Offstage records no bodies, and never sends a POST again, since that could repeat what it did."), "\(postDetail)")
        #expect(rig.server.seen.filter { $0.method == "POST" }.count == posts, "a POST was sent again")

        // A frame's GET and a 404 are fetched again too; the 404 is a reply, not an error.
        let frameDetail = try await rig.requests(["detail": .int(frame)])
        #expect(frameDetail.contains(" fetched again with GET: status 200") && rig.seen("/whoami", "step=frame").count == 2, "\(frameDetail)")
        let missingDetail = try await rig.requests(["detail": .int(missing)])
        #expect(missingDetail.contains(" fetched again with GET: status 404"), "\(missingDetail)")
        await finish(rig, tabs: [tab])
    }

    @Test("the fill lock refuses the list and the detail with read's words; a request sent while it held is listed without its query and never sent again",
          .runLimit(.minutes(2)))
    func fillLock() async throws {
        let rig = try await rig()
        let tab = try await rig.openTab()
        try #require(SPIFeatures.of(try rig.engine.webView(of: tab)).isUsable(.resourceLoads), "this macOS has no resource-load observer")
        try await rig.load(rig.server.url("/requests"))
        _ = try await rig.log(of: tab, until: Self.pageDone)
        // The page sends a copy in a query once a slow answer comes, while the lock holds (a network answer, which a hidden
        // page's timer throttling does not delay).
        _ = try await rig.engine.evaluate("fetch('/slow?ms=800').then(() => fetch('/whoami?step=locked&copy=\(Self.lockedCopy)')); return 1",
                                          arguments: [:], world: .page, in: tab, timeout: .seconds(10))
        try rig.engine.engageFillLock(on: tab)
        let (read, _) = try await rig.call(.read, ["mode": "text"])
        #expect(read.hasPrefix("fill-locked: a secret filled on tab \(tab.rawValue)"), "\(read)")
        for arguments: [String: MCP.Value] in [[:], ["detail": 2], ["type": "api"]] {
            let (text, isError) = try await rig.call(.requests, arguments)
            #expect(isError && text == read, "\(arguments): \(text)")
        }
        let marked = try await rig.requests(["mark": true])
        #expect(marked.hasPrefix("Marked after request #"), "a mark reads nothing of the page, so the lock allows it: \(marked)")
        let deadline = ContinuousClock.now + .seconds(10)
        while rig.seen("/whoami", "step=locked&copy=\(Self.lockedCopy)").isEmpty, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(50))
        }
        #expect(rig.seen("/whoami", "step=locked&copy=\(Self.lockedCopy)").count == 1, "the page's request under the lock never came")
        try rig.engine.releaseFillLock(on: tab)

        _ = try await rig.log(of: tab) { $0.requests.contains { $0.sentWhileFillLocked && $0.state == .finished } }
        let list = try await rig.requests()
        let line = try #require(Self.line(list, containing: "/whoami"), "\(list)")
        #expect(line.hasSuffix("/whoami (sent while a secret was filled: query hidden)"), "\(line)")
        let number = try #require(Self.number(line))
        let detail = try await rig.requests(["detail": .int(number)])
        #expect(detail.contains("not fetched again: the page sent it while a secret filled on it was not yet submitted"), "\(detail)")
        #expect(rig.seen("/whoami", "step=locked&copy=\(Self.lockedCopy)").count == 1, "the request was sent again")
        #expect(![list, detail, marked].contains { $0.contains(Self.lockedCopy) }, "the copy is in a reply")
        await finish(rig, tabs: [tab])
    }
}
