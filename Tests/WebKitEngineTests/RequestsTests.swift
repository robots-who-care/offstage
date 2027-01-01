import AppKit
import Foundation
import MCP
import MCPTools
import OffstageEngine
import os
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
/// The header replay (ofs-5uz.35): a page's GET that carries an `Authorization` header, a custom header and an API key set
/// by its script is fetched again with them (the store's cookies gone first, so a cookie on the re-fetch could only be a
/// replayed one, and none comes); the token and the key are in no reply, file or log line, an echo of the token in the
/// fetched body included; the headers are dropped when the tab's page goes to another site and when the tab closes; and
/// the copied-cookie route sends a replayed Authorization header too, and follows a redirect with it on the target's origin
/// only: never to another port or scheme on the host, so an https request's token never follows a redirect to http.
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

    /// The token the bearer page sends in its Authorization header, which the server's `/bearer` wants.
    static let bearer = "fxBearer" + UUID().uuidString.replacingOccurrences(of: "-", with: "")
    /// An API key the bearer page sends in a header whose name marks it secret.
    static let apiKey = "fxApiKey" + UUID().uuidString.replacingOccurrences(of: "-", with: "")
    /// A cookie the bearer page sets, so its request carries one from the store.
    static let pageCookie = "fxPageCookie0123456789"

    /// A page whose script sets a cookie, then calls `/bearer` with `Authorization`, `X-Fx-Client`, `X-Api-Key` and `Accept`.
    static let bearerPage = """
        <!doctype html><meta charset="utf-8"><title>Bearer fixture</title><p>Bearer fixture</p>
        <script>
        document.cookie = 'fx_page=\(pageCookie); path=/';
        window.fxDone = fetch('/bearer?step=api', { headers: { 'Authorization': 'Bearer \(bearer)', 'X-Fx-Client': 'fx-client-7',
          'X-Api-Key': '\(apiKey)', 'Accept': 'application/json' } }).then((answer) => answer.status);
        </script>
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
        let server = try await FetchServer.start(cookieNames: ["fx_a"], pages: ["/requests": Self.page, "/requests-frame": Self.frame,
                                                                                "/requests-bearer": Self.bearerPage],
                                                 bearerToken: Self.bearer)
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
        // The page sends a copy in a query once a held answer comes, which the server gives only once the lock is engaged
        // and the mark taken, so the request is sent under the lock and listed after the mark (a network answer, which a
        // hidden page's timer throttling does not delay). It used to come 800 ms after the script: in full runs other
        // tests held the main actor past that, the request was sent before the lock and listed with its query (ofs-w0s).
        _ = try await rig.engine.evaluate("fetch('/held?gate=lock').then(() => fetch('/whoami?step=locked&copy=\(Self.lockedCopy)')); return 1",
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
        rig.server.open(gate: "lock")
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

    // MARK: Header replay (ofs-5uz.35)

    /// The bearer page's call to `/bearer` has answered.
    private static func bearerDone(_ log: RequestLog) -> Bool {
        log.requests.contains { $0.url.path() == "/bearer" && $0.state == .finished && !$0.sentByOffstage }
    }

    /// The header `name` (any case) of `headers`.
    private static func header(_ name: String, in headers: [RequestHeader]?) -> RequestHeader? {
        headers?.first { $0.name.caseInsensitiveCompare(name) == .orderedSame }
    }

    /// Deletes every cookie of the tab's store.
    private func deleteCookies(of tab: TabID, in rig: Rig) async throws {
        let store = try rig.engine.webView(of: tab).configuration.websiteDataStore.httpCookieStore
        for cookie in await store.allCookies() { await store.deleteCookie(cookie) }
        #expect(await store.allCookies().isEmpty)
    }

    @Test("a GET's detail sends the page's headers again, Authorization included, never a cookie; no reply, file, status or log line holds a secret value",
          .runLimit(.minutes(5)))
    func headerReplay() async throws {
        let started = Date()
        let rig = try await rig()
        let tab = try await rig.openTab()
        try #require(SPIFeatures.of(try rig.engine.webView(of: tab)).isUsable(.resourceLoads), "this macOS has no resource-load observer")
        try await rig.load(rig.server.url("/requests-bearer"))
        let log = try await rig.log(of: tab, until: Self.bearerDone)
        let original = try #require(rig.seen("/bearer", "step=api").first)
        #expect(original.headers["authorization"] == "Bearer \(Self.bearer)" && original.headers["cookie"]?.contains("fx_page=") == true,
                "the page's own request: \(original.headers.keys.sorted())")

        // What WebKit reported sent: the page's Authorization, custom header and key; no cookie, though one went.
        let headers = try #require(log.requests.first { $0.url.path() == "/bearer" }?.headers, "no headers were captured")
        #expect(Self.header("Authorization", in: headers)?.value == "Bearer \(Self.bearer)", "captured: \(headers.map(\.name))")
        #expect(Self.header("Authorization", in: headers)?.isSecret == true && Self.header("X-Api-Key", in: headers)?.isSecret == true)
        #expect(Self.header("X-Fx-Client", in: headers)?.value == "fx-client-7" && Self.header("X-Fx-Client", in: headers)?.isSecret == false)
        #expect(Self.header("Accept", in: headers)?.value == "application/json")
        #expect(Self.header("Cookie", in: headers) == nil && Self.header("Cookie2", in: headers) == nil, "a cookie was captured")
        #expect(!"\(headers)".contains(Self.bearer) && !"\(headers)".contains(Self.apiKey), "a description printed a secret value")

        // With the store's cookies gone, a cookie on the re-fetch could only be a replayed one.
        try await deleteCookies(of: tab, in: rig)
        let list = try await rig.requests()
        let number = try #require(Self.number(Self.line(list, containing: "/bearer")), "\(list)")
        let detail = try await rig.requests(["detail": .int(number)])
        #expect(detail.contains(" fetched again with GET: status 200, "), "\(detail)")
        let seen = rig.seen("/bearer", "step=api")
        #expect(seen.count == 2, "the GET was not sent again")
        let refetch = try #require(seen.last?.headers)
        #expect(refetch["authorization"] == "Bearer \(Self.bearer)", "the Authorization header was not sent again")
        #expect(refetch["x-fx-client"] == "fx-client-7" && refetch["x-api-key"] == Self.apiKey && refetch["accept"] == "application/json",
                "\(refetch.keys.sorted())")
        #expect(refetch["cookie"] == nil, "a cookie went with the re-fetch")

        let lower = detail.lowercased()
        #expect(lower.contains("\nreplayed: accept, authorization (redacted), x-api-key (redacted), x-fx-client\n"), "\(detail)")
        #expect(lower.contains("\n  authorization: [redacted]\n") && lower.contains("\n  x-api-key: [redacted]\n")
                && lower.contains("\n  x-fx-client: fx-client-7\n"), "\(detail)")
        #expect(!Self.replayedNames(detail).contains { ["user-agent", "referer", "origin", "cookie"].contains($0) }, "\(detail)")
        // The server's echo of the token is redacted in the preview and the file.
        #expect(detail.contains("seen credentials: [redacted]; client: fx-client-7"), "\(detail)")
        #expect(rig.files.texts.contains { $0.contains("seen credentials: [redacted]") }, "\(rig.files.texts)")

        // Nowhere: the replies (this detail, the list, the list after the re-fetch), the files, the log.
        _ = try await rig.log(of: tab) { $0.requests.contains { $0.sentByOffstage && $0.state == .finished } }
        let after = try await rig.requests(["since": "all"])
        let replies = [list, detail, after] + rig.files.texts
        for secret in [Self.bearer, Self.apiKey] {
            #expect(!replies.contains { $0.contains(secret) }, "a reply or file holds a secret header's value")
        }
        // The status report, which leaves the app through the helper, names the tab's address and title.
        let reporter = StatusReporter(ledger: rig.registry.ledger, registry: rig.registry, commands: nil, redaction: RedactionSet())
        let status = String(decoding: try JSONEncoder().encode(await reporter.report(includeWindows: false)), as: UTF8.self)
        #expect(status.contains("requests-bearer") && !status.contains(Self.bearer) && !status.contains(Self.apiKey),
                "the status report holds a secret header's value, or not the tab (\(status.count) characters)")
        let marker = "fx-requests-headers-log-control-\(UUID().uuidString.prefix(8))"
        Logger(subsystem: "offstage.tests", category: "requests").notice("\(marker, privacy: .public)")
        await finish(rig, tabs: [tab])

        // This process's unified log since the test began: a line of our own is found (the store is readable), neither
        // value is. The read takes a while (the store is scanned from the start time), so it comes last.
        let scan = try await SecretRedactionTests.scanLog(since: started, marker: marker, spellings: [Self.bearer, Self.apiKey])
        #expect(scan.markerFound, "the log store did not give back this process's own line (\(scan.lines) lines)")
        #expect(scan.holdingValue == 0, "\(scan.holdingValue) of \(scan.lines) log lines hold a secret header's value")
    }

    /// The names of a detail's replayed line, lowercased.
    private static func replayedNames(_ detail: String) -> [String] {
        let line = detail.components(separatedBy: "\n").first { $0.hasPrefix("replayed: ") } ?? ""
        return line.dropFirst("replayed: ".count).components(separatedBy: ", ").map {
            $0.replacingOccurrences(of: " (redacted)", with: "").lowercased()
        }
    }

    @Test("the headers are dropped when the tab's page goes to another site and when the tab closes, kept on the same site",
          .runLimit(.minutes(2)))
    func headersDropped() async throws {
        let rig = try await rig()
        let tab = try await rig.openTab()
        try #require(SPIFeatures.of(try rig.engine.webView(of: tab)).isUsable(.resourceLoads), "this macOS has no resource-load observer")
        try await rig.load(rig.server.url("/requests-bearer"))
        _ = try await rig.log(of: tab, until: Self.bearerDone)
        let tracker = try rig.engine.tab(tab).settle.requests
        func bearerRecord() -> LoggedRequest? { tracker.requestLog(at: .now).first { $0.url.path() == "/bearer" } }
        #expect(Self.header("Authorization", in: bearerRecord()?.headers) != nil)

        // Another page of the same site keeps them.
        try await rig.load(rig.server.url("/page"))
        #expect(Self.header("Authorization", in: bearerRecord()?.headers) != nil, "a same-site navigation dropped the headers")

        // Another site (localhost is not 127.0.0.1) drops every older record's; the new document's own are kept.
        try await rig.load(rig.server.url("/page", host: "localhost"))
        let record = try #require(bearerRecord())
        #expect(record.headers == nil && record.headersDropped, "the headers outlived a change of site")
        let newDocument = tracker.requestLog(at: .now).last { $0.url.host() == "localhost" && $0.type == .document }
        #expect(newDocument?.headers?.isEmpty == false, "the new site's document lost its own headers")
        let detail = try await rig.requests(["detail": .int(record.id)])
        #expect(detail.contains("\nrequest headers: no longer held: a tab drops them when its page goes to another site.\n"), "\(detail)")
        // Accept is the one header a record keeps apart from the rest (ofs-xqd.3), so it alone is sent again.
        #expect(detail.contains(" fetched again with GET: status 401") && detail.contains("\nreplayed: Accept\n"), "\(detail)")
        #expect(rig.seen("/bearer", "step=api").last?.headers["authorization"] == nil, "a dropped Authorization header was sent")

        // Closing the tab drops the rest.
        let (closed, failed) = try await rig.call(.tabs, ["action": "close", "tab": .string(tab.rawValue)])
        #expect(!failed, "\(closed)")
        let left = tracker.requestLog(at: .now)
        #expect(!left.isEmpty && left.allSatisfy { $0.headers == nil }, "a closed tab's records still hold headers")
        await finish(rig, tabs: [])
    }

    @Test("the copied-cookie route sends a replayed Authorization header to another origin, and follows a redirect with it on that origin only",
          .runLimit(.minutes(2)))
    func replayedAuthorizationOnCopiedCookies() async throws {
        let rig = try await rig()
        let other = try await FetchServer.start(cookieNames: [], bearerToken: Self.bearer)
        defer { other.stop() }
        let tab = try await rig.openTab()
        try await rig.load(rig.server.url("/page"))
        let target = rig.server.url("/bearer?step=copied", host: "localhost")
        let denied = try await rig.engine.fetch(FetchRequest(url: target), in: tab, timeout: .seconds(10))
        #expect(denied.route == .copiedCookies && denied.status == 401)
        let answered = try await rig.engine.fetch(FetchRequest(url: target, replayedAuthorization: "Bearer \(Self.bearer)"), in: tab,
                                                  timeout: .seconds(10))
        #expect(answered.route == .copiedCookies && answered.status == 200, "\(answered.status)")
        #expect(rig.seen("/bearer", "step=copied").last?.headers["authorization"] == "Bearer \(Self.bearer)")

        func redirect(to location: String) -> URL {
            rig.server.url("/redirect?to=" + (location.addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? ""), host: "localhost")
        }
        func fetch(_ url: URL, authorization: Bool) async throws -> FetchResponse {
            try await rig.engine.fetch(FetchRequest(url: url, replayedAuthorization: authorization ? "Bearer \(Self.bearer)" : nil),
                                       in: tab, timeout: .seconds(10))
        }

        // A redirect on the target's origin is followed, with the header set again on the hop (URLSession drops it).
        let sameOrigin = try await fetch(redirect(to: "/bearer?step=same-origin"), authorization: true)
        #expect(sameOrigin.status == 200 && sameOrigin.redirectCount == 1 && sameOrigin.stoppedRedirect == nil, "\(sameOrigin)")
        #expect(rig.seen("/bearer", "step=same-origin").last?.headers["authorization"] == "Bearer \(Self.bearer)")

        // One to another port on the host is not: the reply is the redirect with its location, and that port saw nothing.
        let otherPort = other.url("/bearer?step=other-port", host: "localhost")
        let toPort = try await fetch(redirect(to: otherPort.absoluteString), authorization: true)
        #expect(toPort.status == 302 && toPort.redirectCount == 0, "\(toPort)")
        #expect(toPort.stoppedRedirect?.reason == .anotherOrigin, "\(toPort)")
        #expect(toPort.stoppedRedirect?.location?.absoluteString == otherPort.absoluteString, "\(toPort)")
        #expect(other.seen.isEmpty, "the Authorization header followed a redirect to another port")

        // Nor one to another scheme on the host.
        let secure = "https://localhost:\(rig.server.port)/bearer?step=https"
        let toSecure = try await fetch(redirect(to: secure), authorization: true)
        #expect(toSecure.status == 302 && toSecure.stoppedRedirect?.reason == .anotherOrigin, "\(toSecure)")
        #expect(toSecure.stoppedRedirect?.location?.absoluteString == secure, "\(toSecure)")

        // Without the header the route still follows a redirect on the host to another port, with no Authorization.
        let plain = try await fetch(redirect(to: otherPort.absoluteString), authorization: false)
        #expect(plain.status == 401 && plain.redirectCount == 1 && plain.stoppedRedirect == nil, "\(plain)")
        #expect(other.seen.count == 1 && other.seen.first?.headers["authorization"] == nil)
        await finish(rig, tabs: [tab])
    }

    @Test("an https request that carries a page's Authorization header never follows a redirect to http on its host; one on its origin carries the header")
    func replayedAuthorizationNeverDowngrades() async throws {
        let original = URL(string: "https://api.a.test/v1/items")!
        let downgrade = URL(string: "http://api.a.test/v1/items")!
        let sameOrigin = URL(string: "https://api.a.test/v1/items/")!
        let token = "Bearer fx-replayed"
        let session = URLSession(configuration: .ephemeral)
        defer { session.invalidateAndCancel() }
        // Never resumed: the delegate is driven directly, and nothing goes out.
        let task = session.dataTask(with: original)
        func redirect(to location: URL) -> HTTPURLResponse {
            HTTPURLResponse(url: original, statusCode: 302, httpVersion: "HTTP/1.1", headerFields: ["Location": location.absoluteString])!
        }
        func decide(_ fetch: CopiedCookieFetch, _ next: URLRequest) -> [URLRequest?] {
            let decided = Mutex<[URLRequest?]>([])
            fetch.urlSession(session, task: task, willPerformHTTPRedirection: redirect(to: next.url!), newRequest: next) { request in
                decided.withLock { $0.append(request) }
            }
            return decided.withLock { $0 }
        }

        // To http on the host, even handed over with the header still on it: not followed, and the reply is the redirect.
        var kept = URLRequest(url: downgrade)
        kept.setValue(token, forHTTPHeaderField: "Authorization")
        let stopping = CopiedCookieFetch(original: original, limit: 1_000, copiedCookieCount: 0, authorization: token)
        #expect(decide(stopping, kept) == [nil], "the Authorization header followed a redirect to http")
        stopping.urlSession(session, dataTask: task, didReceive: redirect(to: downgrade)) { _ in }
        stopping.urlSession(session, task: task, didCompleteWithError: nil)
        let result = await withCheckedContinuation { stopping.arm($0) }
        if case .success(let response) = result {
            #expect(response.status == 302 && response.redirectCount == 0 && !response.redirected)
            #expect(response.stoppedRedirect == FetchStoppedRedirect(location: downgrade, reason: .anotherOrigin))
        } else {
            Issue.record("the stopped redirect was not a response: \(result)")
        }

        // On its origin: followed, with the header set on the hop.
        let following = CopiedCookieFetch(original: original, limit: 1_000, copiedCookieCount: 0, authorization: token)
        let followed = decide(following, URLRequest(url: sameOrigin))
        #expect(followed.count == 1 && followed.first??.url == sameOrigin)
        #expect(followed.first??.value(forHTTPHeaderField: "Authorization") == token)

        // Without the header, the redirect to http on the host is followed as before, with nothing added (the cookie storage
        // sends no Secure cookie over http).
        let plain = CopiedCookieFetch(original: original, limit: 1_000, copiedCookieCount: 0, authorization: nil)
        #expect(decide(plain, URLRequest(url: downgrade)) == [URLRequest(url: downgrade)])
    }
}
