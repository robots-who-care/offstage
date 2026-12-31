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

/// The fetch tool (ofs-5uz.9) end to end in hidden product tabs: the real session registry over the real engine, every call
/// through the router and the contract with an in-memory spill store, against a loopback server reached as `127.0.0.1` and as
/// `localhost` (two origins, two cookie hosts). Same origin: an HttpOnly cookie the page cannot read goes with the request
/// from the page, and its value is nowhere in the reply, the saved file or its name. Cross origin: the copied cookies reach
/// the other host only when their domain matches it. Redirects on one host are followed with the login, one to another host is
/// not. A big body goes to the file whole, and past the limit is cut. Read-only refuses POST in the tool and the engine, with
/// nothing sent. Token headers, Set-Cookie and token fields are hidden; a slow server times out; the fill lock refuses it.
///
/// No test touches a `<select>`, a date, color or datalist control, or writes the clipboard. Every test ends with no visible
/// window, no panel, the app never active and no beep.
@MainActor
@Suite("The fetch tool in hidden tabs", .serialized, .registryIsolated, .timeLimit(.hangBackstop))
struct FetchTests {
    init() {
        _ = NSApplication.shared
        AppKitPatches.suppressAlertBeeps()
    }

    /// Keeps every file the contract saves, with the path it was given.
    final class Files: SpillStoring, Sendable {
        struct File: Sendable {
            var path: String
            var text: String?
            var data: Data?
        }

        private let saved = Mutex<[File]>([])
        var files: [File] { saved.withLock { $0 } }

        func spill(_ text: String, session: String, label: String) throws -> SpillRecord {
            let path = saved.withLock { files in
                let path = "/private/tmp/offstage-fetch-tests/\(session)/\(label)-\(files.count + 1).txt"
                files.append(File(path: path, text: text))
                return path
            }
            return SpillRecord(path: path, characters: text.unicodeScalars.count, bytes: text.utf8.count)
        }

        func saveFile(_ data: Data, session: String, label: String, fileExtension: String) throws -> SpillRecord {
            let path = saved.withLock { files in
                let path = "/private/tmp/offstage-fetch-tests/\(session)/\(label)-\(files.count + 1).\(fileExtension)"
                files.append(File(path: path, data: data))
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

        func fetch(_ arguments: [String: MCP.Value], sourceLocation: SourceLocation = #_sourceLocation) async throws -> String {
            let (text, isError) = try await call(.fetch, arguments)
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

        func load(_ url: URL, readOnly: Bool = false) async throws {
            var arguments: [String: MCP.Value] = ["url": .string(url.absoluteString)]
            if readOnly { arguments["read_only"] = true }
            let (text, failed) = try await call(.navigate, arguments)
            #expect(!failed, "\(text)")
        }

        /// The requests the server saw for `path`.
        func seen(_ path: String) -> [FetchServer.Seen] { server.seen.filter { $0.path == path } }

        /// Every secret the server gave out, and its token.
        var secrets: [String] { Array(server.secrets.values) + [server.tokenValue] }

        /// None of the server's secrets in `texts`, the saved files or their paths.
        func expectNoSecret(in texts: [String], sourceLocation: SourceLocation = #_sourceLocation) {
            for secret in secrets {
                for (index, text) in texts.enumerated() {
                    #expect(!text.contains(secret), "reply \(index + 1) holds a cookie or token value", sourceLocation: sourceLocation)
                }
                for file in files.files {
                    #expect(!file.path.contains(secret), "a file name holds a secret", sourceLocation: sourceLocation)
                    #expect(file.text?.contains(secret) != true, "\(file.path) holds a secret", sourceLocation: sourceLocation)
                    #expect(file.data.map { $0.range(of: Data(secret.utf8)) == nil } ?? true, "\(file.path) holds a secret",
                            sourceLocation: sourceLocation)
                }
            }
        }
    }

    private func rig() async throws -> Rig {
        let server = try await FetchServer.start(cookieNames: ["fx_a", "fx_b"])
        let engine = WebKitEngine()
        let registry = SessionRegistry(engine: engine)
        let id = "fetch-page-tests-\(UUID().uuidString.prefix(8))"
        let attachment = registry.ledger.attach(HelperHello(
            claudeSessionID: id, claudeProjectDirectory: "/work/project", currentDirectory: "/work/project",
            parentProcessID: 4000, helperProcessID: 5000, isReconnect: false, profileFlag: nil, profileEnvironment: nil))
        let identity = CallerIdentity(claudeSessionID: id, projectDirectory: "/work/project", connectionID: attachment.connectionID)
        let files = Files()
        let handler = ContractToolHandler(runner: ToolRouter.standard(engine: engine, tabs: registry),
                                          contract: ResponseContract(redaction: RedactionSet(), spillStore: files), gate: registry)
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

    /// The JSON body of a `/whoami` reply's preview.
    private static func whoami(_ text: String) throws -> [String: Any] {
        let lines = text.components(separatedBy: "\n")
        let start = try #require(lines.firstIndex { $0.hasPrefix("body (all ") }, "no body preview: \(text)")
        let json = lines[start + 1]
        return try #require(try JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: Any], "\(json)")
    }

    // MARK: Same origin

    @Test("same origin: the page's HttpOnly cookie goes with the request from the page, and its value is nowhere in the reply or file",
          .runLimit(.minutes(2)))
    func sameOrigin() async throws {
        let rig = try await rig()
        let tab = try await rig.openTab()
        try await rig.load(rig.server.url("/login?name=fx_a"))
        let script = try await rig.engine.evaluate("return document.cookie", arguments: [:], world: .page, in: tab, timeout: .seconds(10))
        #expect(script == .string(""), "the page's script can see the HttpOnly cookie: \(script)")

        let get = try await rig.fetch(["url": "/whoami"])
        #expect(get.hasPrefix("Fetched with GET: status 200, "), "\(get)")
        #expect(get.contains("\nroute: from the tab's page, which has the target's origin"), "\(get)")
        let answer = try Self.whoami(get)
        #expect(answer["valid"] as? [String] == ["fx_a"] && answer["names"] as? [String] == ["fx_a"], "\(answer)")

        let post = try await rig.fetch(["url": .string(rig.server.url("/whoami").absoluteString), "method": "POST",
                                        "body": "{\"hello\":1}", "headers": ["Content-Type": "application/json", "X-Fx-Test": "fx-header"]])
        let posted = try #require(rig.seen("/whoami").last)
        #expect(posted.method == "POST" && posted.validNames == ["fx_a"] && posted.bodyLength == 11, "\(posted)")
        #expect(posted.contentType == "application/json" && posted.testHeader == "fx-header", "\(posted)")
        #expect(rig.seen("/whoami").allSatisfy { $0.host == "127.0.0.1:\(rig.server.port)" })

        #expect(rig.files.files.count == 2 && rig.files.files.allSatisfy { $0.text?.contains("\"valid\":[\"fx_a\"]") == true })
        rig.expectNoSecret(in: [get, post])
        await finish(rig, tabs: [tab])
    }

    // MARK: Cross origin

    @Test("cross origin: the copied cookies reach the other loopback host only when their domain matches it", .runLimit(.minutes(2)))
    func crossOrigin() async throws {
        let rig = try await rig()
        let other = try await FetchServer.start(cookieNames: [])
        defer { other.stop() }
        let tab = try await rig.openTab()
        try await rig.load(rig.server.url("/login?name=fx_b", host: "localhost"))
        try await rig.load(rig.server.url("/login?name=fx_a"))

        // localhost: only its own cookie.
        let local = try await rig.fetch(["url": .string(rig.server.url("/whoami", host: "localhost").absoluteString)])
        #expect(local.contains("\nroute: Offstage's own connection, since the target is not the tab's page's origin; it carried the "
            + "session's one cookie for the target's host"), "\(local)")
        let atLocalhost = try #require(rig.seen("/whoami").last)
        #expect(atLocalhost.host == "localhost:\(rig.server.port)" && atLocalhost.cookieNames == ["fx_b"] && atLocalhost.validNames == ["fx_b"],
                "\(atLocalhost)")
        #expect(try Self.whoami(local)["valid"] as? [String] == ["fx_b"])

        // 127.0.0.1 on another port: another origin, the same cookie host, so 127.0.0.1's cookie and not localhost's.
        let otherPort = try await rig.fetch(["url": .string(other.url("/whoami").absoluteString), "method": "POST", "body": "x"])
        let atOtherPort = try #require(other.seen.last)
        #expect(atOtherPort.cookieNames == ["fx_a"] && atOtherPort.method == "POST" && atOtherPort.contentType == "text/plain;charset=UTF-8",
                "\(atOtherPort)")
        #expect(otherPort.contains("it carried the session's one cookie for"), "\(otherPort)")

        // A blank tab has no origin: the same route, the same cookies.
        let blank = try await rig.openTab()
        let fromBlank = try await rig.fetch(["url": .string(rig.server.url("/whoami", host: "localhost").absoluteString),
                                             "tab": .string(blank.rawValue)])
        #expect(rig.seen("/whoami").last?.validNames == ["fx_b"] && fromBlank.contains("route: Offstage's own connection"), "\(fromBlank)")

        rig.expectNoSecret(in: [local, otherPort, fromBlank])
        await finish(rig, tabs: [tab, blank])
    }

    // MARK: Redirects

    @Test("redirects on one host are followed with the login; a redirect to another host is not, and its location is given",
          .runLimit(.minutes(2)))
    func redirects() async throws {
        let rig = try await rig()
        let tab = try await rig.openTab()
        try await rig.load(rig.server.url("/login?name=fx_b", host: "localhost"))
        try await rig.load(rig.server.url("/login?name=fx_a"))

        let inPage = try await rig.fetch(["url": "/redirect?to=/whoami"])
        #expect(inPage.contains("\nredirects: the page followed the server's redirect; the final address is in the page block."), "\(inPage)")
        #expect(inPage.contains("url: \(rig.server.url("/whoami").absoluteString)\n"), "\(inPage)")
        #expect(rig.seen("/whoami").last?.validNames == ["fx_a"])

        let local = rig.server.url("/redirect?to=%2Fwhoami&status=307", host: "localhost")
        let sameHost = try await rig.fetch(["url": .string(local.absoluteString)])
        #expect(sameHost.contains("\nredirects: followed 1 on the target's host;"), "\(sameHost)")
        #expect(rig.seen("/whoami").last.map { $0.host.hasPrefix("localhost:") && $0.validNames == ["fx_b"] } == true)

        let before = rig.seen("/whoami").count
        let away = rig.server.url("/whoami").absoluteString
        let target = rig.server.url("/redirect?to=\(away.addingPercentEncoding(withAllowedCharacters: .alphanumerics)!)", host: "localhost")
        let stopped = try await rig.fetch(["url": .string(target.absoluteString)])
        #expect(stopped.hasPrefix("Fetched with GET: status 302, no body."), "\(stopped)")
        #expect(stopped.contains("\nnot followed: the server redirected to another host"), "\(stopped)")
        #expect(stopped.contains("redirect not followed, location: \(away)"), "\(stopped)")
        #expect(rig.seen("/whoami").count == before, "the redirect to another host was followed")

        rig.expectNoSecret(in: [inPage, sameHost, stopped])
        await finish(rig, tabs: [tab])
    }

    // MARK: Bodies

    @Test("a big body goes to the file whole with a short preview; past the limit it is cut on both routes; bytes stay bytes",
          .runLimit(.minutes(2)))
    func bigBodies() async throws {
        let rig = try await rig()
        let tab = try await rig.openTab()
        try await rig.load(rig.server.url("/page"))

        let big = try await rig.fetch(["url": "/big?bytes=300000"])
        #expect(big.hasPrefix("Fetched with GET: status 200, 300000 bytes of text/plain."), "\(big.prefix(300))")
        #expect(big.contains("\nsize: 300000 characters, 300000 bytes\n") && big.contains("body (first \(FetchTool.previewLength) of 300000"),
                "\(big.prefix(600))")
        #expect(big.unicodeScalars.count < ResponseContract.defaultSpillLimit)
        #expect(rig.files.files.last?.text?.count == 300_000)

        for host in ["127.0.0.1", "localhost"] {
            let request = FetchRequest(url: rig.server.url("/big?bytes=200000", host: host), maximumBodyBytes: 50_000)
            let response = try await rig.engine.fetch(request, in: tab, timeout: .seconds(30))
            #expect(response.isBodyCut && response.body.count == 50_000 && response.status == 200, "\(host): \(response.body.count)")
            #expect(response.route == (host == "localhost" ? .copiedCookies : .page))
        }

        let binary = try await rig.fetch(["url": "/binary"])
        #expect(binary.contains("\nbody: not text, so there is no preview;") && binary.contains(".bin\nsize: application/octet-stream, 7 bytes"),
                "\(binary)")
        #expect(rig.files.files.last?.data == Data([0x00, 0xFF, 0x10, 0x80, 0x41, 0x00, 0x42]))
        await finish(rig, tabs: [tab])
    }

    @Test("token headers, Set-Cookie values and token fields are hidden on both routes", .runLimit(.minutes(2)))
    func tokens() async throws {
        let rig = try await rig()
        let tab = try await rig.openTab()
        try await rig.load(rig.server.url("/page"))
        let inPage = try await rig.fetch(["url": "/token"])
        let copied = try await rig.fetch(["url": .string(rig.server.url("/token", host: "localhost").absoluteString)])
        for text in [inPage, copied] {
            #expect(text.contains("x-auth-token: [redacted]") && text.contains(#""access_token":"[redacted]""#), "\(text)")
        }
        // Only the connection of Offstage's own sees Set-Cookie (a page's fetch never does), and shows names and attributes.
        #expect(copied.contains("set-cookie: fx_set=[redacted]; Path=/; HttpOnly"), "\(copied)")
        #expect(!inPage.contains("set-cookie"), "\(inPage)")
        rig.expectNoSecret(in: [inPage, copied])
        await finish(rig, tabs: [tab])
    }

    // MARK: Guards

    @Test("read-only refuses POST in the tool and in the engine on both routes, with nothing sent; GET still runs",
          .runLimit(.minutes(2)))
    func readOnly() async throws {
        let rig = try await rig()
        let tab = try await rig.openTab()
        try await rig.load(rig.server.url("/page"), readOnly: true)

        for address in [rig.server.url("/whoami"), rig.server.url("/whoami", host: "localhost")] {
            let (text, isError) = try await rig.call(.fetch, ["url": .string(address.absoluteString), "method": "POST", "body": "x"])
            #expect(isError && text.hasPrefix("read-only: this session is read-only, and read-only refuses fetch requests that write"), "\(text)")
            do throws(EngineError) {
                _ = try await rig.engine.fetch(FetchRequest(method: "DELETE", url: address), in: tab, timeout: .seconds(10))
                Issue.record("the engine sent a DELETE in a read-only session")
            } catch {
                #expect(error == .readOnly(.writeFetch), "\(error)")
            }
        }
        #expect(rig.server.seen.allSatisfy { $0.method == "GET" }, "\(rig.server.seen.map(\.method))")
        _ = try await rig.fetch(["url": "/whoami"])
        _ = try await rig.fetch(["url": .string(rig.server.url("/whoami", host: "localhost").absoluteString), "method": "HEAD"])
        #expect(rig.seen("/whoami").map(\.method) == ["GET", "HEAD"])
        await finish(rig, tabs: [tab])
    }

    @Test("a slow server times out on both routes; the fill lock refuses a fetch until it is released", .runLimit(.minutes(2)))
    func timeoutAndFillLock() async throws {
        let rig = try await rig()
        let tab = try await rig.openTab()
        try await rig.load(rig.server.url("/page"))

        for host in ["127.0.0.1", "localhost"] {
            let started = ContinuousClock.now
            do throws(EngineError) {
                _ = try await rig.engine.fetch(FetchRequest(url: rig.server.url("/slow?ms=6000", host: host)), in: tab, timeout: .seconds(1))
                Issue.record("\(host): the slow request did not time out")
            } catch {
                #expect(error == .timedOut(operation: "fetch"), "\(host): \(error)")
            }
            #expect(ContinuousClock.now - started < .seconds(5), "\(host): the timeout took too long")
        }

        try rig.engine.engageFillLock(on: tab)
        let (locked, isError) = try await rig.call(.fetch, ["url": "/whoami"])
        #expect(isError && locked.hasPrefix("Nothing was fetched: fill-locked: a secret filled on tab \(tab.rawValue)"), "\(locked)")
        let before = rig.seen("/whoami").count
        #expect(before == 0, "a locked fetch reached the server")
        try rig.engine.releaseFillLock(on: tab)
        _ = try await rig.fetch(["url": "/whoami"])
        #expect(rig.seen("/whoami").count == 1)
        await finish(rig, tabs: [tab])
    }
}
