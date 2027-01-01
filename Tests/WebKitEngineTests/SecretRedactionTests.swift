import AppKit
import Credentials
import FixtureCredentials
import Foundation
import MCP
import OSLog
import OffstageEngine
import RelayWire
import SPIGuard
import Testing
import WebKit
@testable import MCPHost
@testable import MCPTools
@_spi(Check) @testable import WebKitEngine

/// The process-wide redaction set end to end (ofs-57v.6): a value the app's provider resolves for a fill in one Claude
/// session is replaced with `[redacted]` in every reply of another session that echoes it (an evaluate error, the value a
/// script returns, the page's title, address and text), in the status report, and nowhere in this process's unified log.
///
/// The real session registry over the real engine, every call through the router and the contract handler, as
/// `StepsToolPageTests` builds them, with a redaction set of the test's own standing in for `RedactionSet.shared` (the app
/// wires the same pieces to the shared one: `AppCredentials`, `AppController`). The value is made for the run and served by
/// the fixture provider from a temporary fixture file (loopback websites only); it reaches the second session's page only
/// as a call argument, never in a script's source, and is never printed: failures give lengths. Nothing contacts a
/// password manager. No test clicks a `<select>`, date or color control. Every test ends with the page-policy checks.
@MainActor
@Suite("Resolved secrets redacted everywhere", .serialized, .registryIsolated, .timeLimit(.hangBackstop))
struct SecretRedactionTests {
    init() {
        _ = NSApplication.shared
        AppKitPatches.suppressAlertBeeps()
        FixtureServer.inlinePages.withLock {
            $0["redaction-login.html"] = """
                <!doctype html><meta charset="utf-8"><title>Redaction login</title>
                <form><input id="pass" type="password" name="password" aria-label="Password" style="width:300px"></form>
                """
            $0["redaction-echo.html"] = """
                <!doctype html><meta charset="utf-8"><title>Redaction echo</title><p id="echo">fx-echo none</p><button>fx-echo button</button>
                """
        }
    }

    /// A fixture file with one loopback login whose password is made for this run.
    private static func fixtureFile(password: String) throws -> URL {
        let url = FileManager.default.temporaryDirectory.appending(path: "offstage-redaction-\(UUID().uuidString).json")
        let document: [String: Any] = [
            "marker": FixtureCredentialProvider.marker, "version": 1,
            "items": [["id": "unique", "title": "Fixture login made for one run (127.0.0.1)",
                       "websites": [["url": "http://127.0.0.1:*", "autofill": "anywhereOnWebsite"]],
                       "username": "fx-redaction-user", "password": password]],
        ]
        try JSONSerialization.data(withJSONObject: document).write(to: url, options: .atomic)
        return url
    }

    @MainActor
    private struct Caller {
        let identity: CallerIdentity
        let handler: ContractToolHandler

        func call(_ tool: V1Tool, _ arguments: [String: MCP.Value]) async throws -> (text: String, isError: Bool) {
            let result = try await handler.handle(ToolCall(tool: tool, arguments: arguments, caller: identity))
            return (result.content.compactMap { if case .text(let text, _, _) = $0 { text } else { nil } }.joined(separator: "\n"), result.isError)
        }

        /// A blank tab, fenced to loopback, with `url` loaded by naming the tab.
        func openTab(_ url: URL, engine: WebKitEngine) async throws -> TabID {
            let (opened, failed) = try await call(.tabs, ["action": "new"])
            #expect(!failed, "\(opened)")
            let tab = TabID(String(opened.prefix { $0 != ":" }))
            try engine.webView(of: tab).configuration.userContentController.add(try await ReaderPage.fence())
            let (loaded, loadFailed) = try await call(.navigate, ["url": .string(url.absoluteString), "tab": .string(tab.rawValue)])
            #expect(!loadFailed, "\(loaded)")
            return tab
        }
    }

    @Test("a value resolved for one session's fill is [redacted] in another session's evaluate error, script result, read and status, and absent from this process's unified log",
          .runLimit(.minutes(3)))
    func resolvedValueRedactedEverywhere() async throws {
        // The page work holds unstubbed's turn; the log read below does not, since it runs off the main actor and takes
        // seconds in a full run (18 to 121 s measured), which the other page tests waited out in turn (ofs-6e7).
        let (started, value, marker) = try await RegistrySwap.unstubbed { () async throws -> (Date, String, String) in
            try #require(SPIRegistry.isUsable(.interactionByNode))
            let started = Date()
            let value = "OfsRedact-\(UUID().uuidString.prefix(13))&<x>"
            let fixture = try Self.fixtureFile(password: value)
            defer { try? FileManager.default.removeItem(at: fixture) }

            // The app's arrangement, with the test's own set: the engine's redactor, the contract and the provider's registrar.
            let redaction = RedactionSet()
            let provider = RegisteringCredentialProvider(FixtureCredentialProvider(fixtureURL: fixture)) { resolved, retention in
                redaction.registerResolved(resolved.revealedString(), keptFor: retention.duration)
            }
            let server = try await FixtureServer.start()
            let engine = WebKitEngine(redactingWith: redaction.redact)
            let registry = SessionRegistry(engine: engine)
            let spills = MemorySpill()
            let handler = ContractToolHandler(runner: ToolRouter.standard(engine: engine, tabs: registry),
                                              contract: ResponseContract(redaction: redaction, spillStore: spills), gate: registry)
            func attach(_ id: String, pid: Int) -> Caller {
                let attachment = registry.ledger.attach(HelperHello(
                    claudeSessionID: id, claudeProjectDirectory: "/work/project", currentDirectory: "/work/project",
                    parentProcessID: pid, helperProcessID: pid + 1, isReconnect: false, profileFlag: nil, profileEnvironment: nil))
                return Caller(identity: CallerIdentity(claudeSessionID: id, projectDirectory: "/work/project", connectionID: attachment.connectionID),
                              handler: handler)
            }
            let suffix = UUID().uuidString.prefix(8)
            let signingIn = attach("redaction-fill-\(suffix)", pid: 4100)
            let echoing = attach("redaction-echo-\(suffix)", pid: 4200)
            #expect(redaction.isEmpty)

            // Session one: the provider's value goes into its page's password field, and the set learns it there.
            let loginTab = try await signingIn.openTab(server.url("redaction-login.html"), engine: engine)
            _ = try await engine.read(loginTab, as: .snapshot, timeout: .seconds(20))
            let held = try #require(try engine.readerBridge(for: loginTab).held)
            let ref = try #require(held.lines.first { $0.name == "Password" && $0.ref != nil }?.ref)
            _ = try await engine.fillSecret(SecretFillRequest(target: .ref(ref), item: CredentialItemID(rawValue: "fixture/unique"), field: .password),
                                            from: provider, in: loginTab, timeout: .seconds(30))
            let filled = try await engine.webView(of: loginTab).callAsyncJavaScript(
                "return document.getElementById('pass').value === expected", arguments: ["expected": value], in: nil, contentWorld: .page) as? Bool
            #expect(filled == true, "the page holds the value")
            #expect(!redaction.isEmpty, "the provider registered what it resolved")

            // Session two, which holds no lock: a page that learned the value puts it in its title, address and text.
            let echoTab = try await echoing.openTab(server.url("redaction-echo.html"), engine: engine)
            let echoView = try engine.webView(of: echoTab)
            _ = try await echoView.callAsyncJavaScript("""
                window.__echo = leaked;
                document.title = leaked;
                document.getElementById('echo').textContent = 'fx-echo ' + leaked;
                history.replaceState(null, '', '?p=' + encodeURIComponent(leaked));
                return true;
                """, arguments: ["leaked": value], in: nil, contentWorld: .page)

            var replies: [(String, String)] = []
            let thrown = try await echoing.call(.evaluate, ["script": "throw new Error(window.__echo)", "world": "page", "tab": .string(echoTab.rawValue)])
            #expect(thrown.isError, "the script's error is an error reply")
            #expect(thrown.text.contains("exception: Error: \(RedactionSet.replacement)"), "\(thrown.text.count) characters")
            replies.append(("evaluate error", thrown.text))
            let returned = try await echoing.call(.evaluate, ["script": "return {echo: window.__echo}", "world": "page", "tab": .string(echoTab.rawValue)])
            #expect(!returned.isError && returned.text.contains(RedactionSet.replacement), "\(returned.text.count) characters")
            replies.append(("evaluate result", returned.text))
            for mode in ["snapshot", "text", "markdown"] {
                let read = try await echoing.call(.read, ["mode": .string(mode), "tab": .string(echoTab.rawValue)])
                #expect(!read.isError, "\(mode): \(read.text.count) characters")
                #expect(read.text.contains("title: \(RedactionSet.replacement)"), "\(mode): the title is not redacted")
                replies.append(("\(mode) read", read.text))
            }
            for (index, text) in spills.texts.enumerated() { replies.append(("spill file \(index + 1)", text)) }
            for (label, text) in replies {
                let leaked = ToolReply.spellings(of: value).contains { text.contains($0) }
                #expect(!leaked, "the \(label) reply holds a spelling of the value (\(text.count) characters)")
            }

            // The status report, which leaves the app through the helper, carries the tab's title and address.
            let reporter = StatusReporter(ledger: registry.ledger, registry: registry, commands: nil, redaction: redaction)
            var statusTabs: [SessionStatus.Tab] = []
            for _ in 0..<50 {
                statusTabs = await reporter.report(includeWindows: false).sessions.flatMap(\.tabs)
                if statusTabs.contains(where: { $0.title == RedactionSet.replacement }) { break }
                try await Task.sleep(for: .milliseconds(100))
            }
            #expect(statusTabs.contains { $0.title == RedactionSet.replacement }, "the echoing tab's title is not redacted in the status")
            let statusLeaked = statusTabs.contains { tab in ToolReply.spellings(of: value).contains { (tab.title ?? "").contains($0) || (tab.url ?? "").contains($0) } }
            #expect(!statusLeaked, "the status report holds a spelling of the value")

            // A line of our own for the log check below.
            let marker = "fx-redaction-log-control-\(suffix)"
            Logger(subsystem: "offstage.tests", category: "redaction").notice("\(marker, privacy: .public)")

            for id in [signingIn, echoing].compactMap(\.identity.claudeSessionID) { await registry.end(claudeSessionID: id) }
            server.stop()
            #expect(NSApp.windows.allSatisfy { !$0.isVisible }, "a window of the test process was visible")
            #expect(!NSApp.windows.contains { $0 is NSPanel }, "a panel was created")
            #expect(NSApp.modalWindow == nil, "a modal window was running")
            #expect(!NSApp.isActive)
            for view in [echoView] { #expect(BeepAttribution.suppressedBeepCount(for: view) == 0, "a page beeped") }
            return (started, value, marker)
        }

        // This process's unified log since the test began: a line of our own is found (the store is readable), the value
        // in none of its spellings. Debug lines are not stored, so they are not read here; the e2e check reads the app's.
        let log = try await Self.scanLog(since: started, marker: marker, spellings: ToolReply.spellings(of: value))
        #expect(log.markerFound, "the log store did not give back this process's own line (\(log.lines) lines)")
        #expect(log.holdingValue == 0, "\(log.holdingValue) of \(log.lines) log lines hold a spelling of the value")
    }

    /// This process's unified log since `date`, read and searched off the main actor: how many lines, whether one holds
    /// `marker`, and how many hold any of `spellings`. In a full run the store holds every test's lines: reading it takes
    /// seconds, and so does searching it (8.85 s on the main actor in one run, which stalled every page test in the
    /// process: the opt-in stall recorder's samples, `MainThreadStalls.swift`), and the page tests running alongside need
    /// the main thread for WebKit's callbacks and their timing.
    nonisolated static func scanLog(since date: Date, marker: String, spellings: [String]) async throws
        -> (lines: Int, markerFound: Bool, holdingValue: Int) {
        try await Task.detached {
            let store = try OSLogStore(scope: .currentProcessIdentifier)
            let messages = try store.getEntries(at: store.position(date: date)).compactMap { ($0 as? OSLogEntryLog)?.composedMessage }
            let holding = messages.filter { message in spellings.contains { message.contains($0) } }.count
            return (messages.count, messages.contains { $0.contains(marker) }, holding)
        }.value
    }

    /// Off the main actor (`@concurrent`), like the other scans of the sources: the scan takes seconds (3.4 s measured in a
    /// full run), and the page tests that run alongside it need the main thread for WebKit's callbacks and their timing. A
    /// synchronous `nonisolated` test in this `@MainActor` suite still runs on the main thread.
    @Test("no log call in the sources interpolates or passes a revealed secret, a SecretValue or a password")
    @concurrent nonisolated func noLogInterpolatesASecret() async throws {
        let sources = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appending(path: "Sources")
        var offenders: [String] = []
        var scanned = 0
        var calls = 0
        var credentialsCalls = 0
        let files = FileManager.default.enumerator(at: sources, includingPropertiesForKeys: nil)
        while let file = files?.nextObject() as? URL {
            guard file.pathExtension == "swift" else { continue }
            scanned += 1
            let source = try String(contentsOf: file, encoding: .utf8)
            let lines = source.components(separatedBy: "\n")
            for call in Self.logCalls(in: source) {
                calls += 1
                if lines[call.line - 1].contains("HostLog.credentials.") { credentialsCalls += 1 }
                if call.namesASecret { offenders.append("\(file.lastPathComponent):\(call.line)") }
            }
        }
        #expect(scanned > 100, "\(scanned) source files")
        #expect(calls > 100, "\(calls) log calls found")
        #expect(credentialsCalls > 0, "no call to the credentials log was found, so the scan misses the app's own log calls")
        #expect(offenders.isEmpty, "log calls interpolating or passing a secret-like name: \(offenders)")
    }

    /// Off the main actor too: each case runs the scan's regular expressions.
    @Test("the log-call scan flags a secret in the app's log calls, across lines and nested interpolations, and not in comments or literal text")
    @concurrent nonisolated func logScanControls() async {
        let flagged = [
            #"HostLog.credentials.info("\(password)")"#,
            #"HostLog.host.error("resolve failed for \(request.item): \(String(describing: value.revealedString()))")"#,
            #"unloadLog.notice("unloaded \(tab, privacy: .public) \(secret, privacy: .private)")"#,
            #"logger?.fault("code \(answer.oneTimeCode)")"#,
            #"Self.log(item.password)"#,
            #"steps.log("step \(n): \(fill.secretValue)", false)"#,
            #"log("settings: \(String(describing: field).count) \(entry.revealed)")"#,
            #"print(secret)"#,
            #"FileHandle.standardError.write(Data("\(token.revealedString())\n".utf8))"#,
            #"let address = "http://127.0.0.1/"; HostLog.host.info("\(password)")"#,
            #"""
            HostLog.credentials.notice("""
                resolved \(count, privacy: .public) items for \(origin, privacy: .public),
                the first \(first.password, privacy: .private)
                """)
            """#,
            #"""
            Logger(subsystem: "s", category: "c")
                .notice("filled \(field, privacy: .public) with \(
                    value.revealedString(), privacy: .private)")
            """#,
        ]
        for source in flagged {
            let offending = Self.logCalls(in: source).filter { $0.namesASecret }.count
            #expect(offending == 1, "not flagged once: \(source)")
        }
        let clean = [
            #"HostLog.credentials.info("resolved \(count, privacy: .public) items in \(ms, privacy: .public) ms")"#,
            #"HostLog.host.notice("the password field was filled, the secret not logged")"#,
            #"log.info("a (b"); let password = value.revealedString()"#,
            #"// HostLog.host.error("\(password)")"#,
            #"/* print(secret) */ let x = 1"#,
            #"let text = "print(\(password))""#,
            #"let pattern = #/log\.info\(password\)/#"#,
            #"func log(_ message: String) { Self.sink(message) }"#,
        ]
        for source in clean {
            let offending = Self.logCalls(in: source).filter { $0.namesASecret }.count
            #expect(offending == 0, "flagged: \(source)")
        }
        #expect(Self.logCalls(in: "let a = 1\n\nHostLog.host.info(\"\\(password)\")").map(\.line) == [3], "the call's line")
    }

    /// A call the scan found: the line where it starts, and whether its code (its interpolations and other arguments, not
    /// its literal text) names a secret-like value.
    struct LogCall: Equatable {
        let line: Int
        let namesASecret: Bool
    }

    /// The calls in `source` that may write to a log or the console, each read from its opening parenthesis to the one
    /// that closes it, across lines: `<name>.<level>(` (`log.info`, `HostLog.credentials.notice`, `unloadLog.error`,
    /// `logger?.fault`, `Logger(...).notice`, a type's own `log`), a bare `log(`, `print(`, `debugPrint(`, `NSLog(`,
    /// `os_log(` or `fputs(`, and a write to standard error or output. Comments and literal text are not read
    /// (`codeOnly`), so a call named in either is not one, and a parenthesis in literal text does not end a call. A word
    /// boundary is a change between a word character and another: the default, Unicode's, finds none between
    /// `FileHandle.` and `standardError`.
    nonisolated static func logCalls(in source: String) -> [LogCall] {
        let call = #/(?:[\w)\]?!]\s*\.(?:debug|info|notice|error|fault|warning|critical|trace|log)|(?:^|[^.\w])(?:log|print|debugPrint|NSLog|os_log|fputs)|\bstandard(?:Error|Output)\.write)\(/#
            .wordBoundaryKind(.simple)
        let secretWord = #/revealedString|revealed\b|password|secret|SecretValue|oneTimeCode|\.code\b/#.ignoresCase().wordBoundaryKind(.simple)
        let code = codeOnly(source)
        let scalars = code.unicodeScalars
        var found: [LogCall] = []
        var line = 1
        var counted = code.startIndex
        for match in code.matches(of: call) {
            guard !code[..<match.range.lowerBound].hasSuffix("func") else { continue }
            line += code[counted..<match.range.lowerBound].count(where: { $0 == "\n" })
            counted = match.range.lowerBound
            var depth = 1
            var end = match.range.upperBound
            while end < scalars.endIndex, depth > 0 {
                if scalars[end] == "(" { depth += 1 } else if scalars[end] == ")" { depth -= 1 }
                end = scalars.index(after: end)
            }
            found.append(LogCall(line: line, namesASecret: code[match.range.upperBound..<end].contains(secretWord)))
        }
        return found
    }

    /// `source` with the text of every comment, string literal and regex literal replaced by spaces, line breaks kept, so
    /// only code is left, at the same places. A string's interpolations stay, as the code they are, with their parentheses.
    nonisolated static func codeOnly(_ source: String) -> String {
        let scalars = Array(source.unicodeScalars)
        var out = scalars
        let count = scalars.count
        enum Context {
            case code(depth: Int)
            case string(hashes: Int, multiline: Bool)
        }
        var stack: [Context] = [.code(depth: 0)]
        func blank(_ range: Range<Int>) {
            for index in range.clamped(to: 0..<count) where scalars[index] != "\n" { out[index] = " " }
        }
        func starts(_ text: String, at index: Int) -> Bool {
            var index = index
            for scalar in text.unicodeScalars {
                guard index < count, scalars[index] == scalar else { return false }
                index += 1
            }
            return true
        }
        var index = 0
        while index < count {
            let top = stack.count - 1
            switch stack[top] {
            case .string(let hashes, let multiline):
                let pounds = String(repeating: "#", count: hashes)
                let close = (multiline ? "\"\"\"" : "\"") + pounds
                if starts(close, at: index) {
                    blank(index..<index + close.unicodeScalars.count)
                    index += close.unicodeScalars.count
                    stack.removeLast()
                } else if starts("\\" + pounds + "(", at: index) {
                    // An interpolation: its parenthesis stays, and what it holds is code.
                    blank(index..<index + 1 + hashes)
                    index += 2 + hashes
                    stack.append(.code(depth: 0))
                } else if scalars[index] == "\\", hashes == 0 {
                    blank(index..<index + 2)
                    index += 2
                } else if scalars[index] == "\n", !multiline {
                    // A one-line literal cannot go on past its line: whatever opened it was not one.
                    stack.removeLast()
                    index += 1
                } else {
                    blank(index..<index + 1)
                    index += 1
                }
            case .code(let depth):
                if starts("//", at: index) {
                    var end = index
                    while end < count, scalars[end] != "\n" { end += 1 }
                    blank(index..<end)
                    index = end
                } else if starts("/*", at: index) {
                    var end = index + 2
                    var nesting = 1
                    while end < count, nesting > 0 {
                        if starts("/*", at: end) {
                            nesting += 1
                            end += 2
                        } else if starts("*/", at: end) {
                            nesting -= 1
                            end += 2
                        } else {
                            end += 1
                        }
                    }
                    blank(index..<end)
                    index = end
                } else if scalars[index] == "#" || scalars[index] == "\"" {
                    var after = index
                    while after < count, scalars[after] == "#" { after += 1 }
                    let hashes = after - index
                    if starts("\"", at: after) {
                        let multiline = starts("\"\"\"", at: after)
                        let open = after + (multiline ? 3 : 1)
                        blank(index..<open)
                        stack.append(.string(hashes: hashes, multiline: multiline))
                        index = open
                    } else if hashes > 0, starts("/", at: after) {
                        // An extended regex literal: #/.../#.
                        let close = "/" + String(repeating: "#", count: hashes)
                        var end = after + 1
                        while end < count, !starts(close, at: end) { end += 1 }
                        end = min(count, end + close.unicodeScalars.count)
                        blank(index..<end)
                        index = end
                    } else {
                        index = max(after, index + 1)
                    }
                } else if scalars[index] == "(" {
                    stack[top] = .code(depth: depth + 1)
                    index += 1
                } else if scalars[index] == ")" {
                    if depth == 0, stack.count > 1 {
                        stack.removeLast()
                    } else {
                        stack[top] = .code(depth: max(0, depth - 1))
                    }
                    index += 1
                } else {
                    index += 1
                }
            }
        }
        var view = String.UnicodeScalarView()
        view.append(contentsOf: out)
        return String(view)
    }
}
