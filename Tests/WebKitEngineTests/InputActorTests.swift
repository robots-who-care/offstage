import AppKit
import Foundation
import OffstageEngine
import os
import SPIGuard
import Testing
import WebKit
@_spi(Check) @testable import WebKitEngine

/// The input actor against real, hidden web views and the repository's fixture pages. No window is
/// ever created; each test ends by checking that no window of this process is visible, and that
/// the app never became active. Every engine is pinned to the SPI route (`InputRouter.spiOnly`,
/// ofs-vhe.10): these tests are about trusted-only behaviour (the trusted sequence, WebKit's own
/// focusing click, key presses, node-id targets, WebKit's summaries and failures), which the script
/// route cannot give, so a fallthrough must never stand in for the actor here. The route-agnostic
/// input suite runs on each route in `InputRouterTests`.
@MainActor
@Suite("Input actor", .serialized, .registryIsolated, .timeLimit(.hangBackstop))
struct InputActorTests {
    init() { _ = NSApplication.shared }

    // MARK: Rig

    private struct Rig {
        let engine: WebKitEngine
        let server: FixtureServer
        let tab: TabID
        let view: WKWebView
    }

    private func rig(page: String, engine: WebKitEngine = WebKitEngine()) async throws -> Rig {
        AppKitPatches.suppressAlertBeeps()
        engine.inputRouter = .spiOnly
        let server = try await FixtureServer.start()
        let session = try await engine.createSession(SessionOptions(storage: .ephemeral))
        let tab = try await engine.openTab(in: session)
        _ = try await engine.navigate(tab, to: .url(server.url(page)), timeout: .seconds(15))
        return Rig(engine: engine, server: server, tab: tab, view: try engine.webView(of: tab))
    }

    /// The fixture's own report, read from the page's world (the agent world cannot see it).
    private func report(_ view: WKWebView) async throws -> [String: Any] {
        let json = try await view.callAsyncJavaScript("return JSON.stringify(__fixture.report())", arguments: [:], in: nil, contentWorld: .page)
        let text = try #require(json as? String)
        return try #require(try JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any])
    }

    private func events(_ report: [String: Any]) -> [String: [String: Any]] { report["events"] as? [String: [String: Any]] ?? [:] }
    private func state(_ report: [String: Any]) -> [String: Any] { report["state"] as? [String: Any] ?? [:] }
    private func log(_ report: [String: Any]) -> [[String: Any]] { report["log"] as? [[String: Any]] ?? [] }

    /// The node id WebKit's extraction gives the element with this accessible label.
    private func node(labeled label: String, in view: WKWebView) async throws -> String {
        let extraction = try await SPIWebView(view).extractText(ExtractionRequest())
        let line = try #require(extraction.text.split(separator: "\n").first { $0.contains(label) && $0.contains("uid=") })
        let range = try #require(line.range(of: #"uid=([^\s,\]\)"']+)"#, options: .regularExpression))
        return String(line[range].dropFirst("uid=".count))
    }

    private func center(of selector: String, in view: WKWebView) async throws -> ElementTarget {
        let value = try await view.callAsyncJavaScript(
            "const r = document.querySelector(s).getBoundingClientRect(); return [r.left + r.width / 2, r.top + r.height / 2]",
            arguments: ["s": selector], in: nil, contentWorld: .page)
        let point = try #require(value as? [Double])
        return .point(x: point[0], y: point[1])
    }

    private func finish(_ rig: Rig) {
        rig.server.stop()
        #expect(NSApp.windows.allSatisfy { !$0.isVisible }, "a window of the test process was visible")
        #expect(!NSApp.isActive)
    }

    // MARK: Pointer

    @Test("a click yields the full trusted pointer sequence")
    func clickSequence() async throws {
        let rig = try await rig(page: "inputs.html")
        defer { finish(rig) }
        _ = try await rig.engine.perform(.click(try await center(of: "#text", in: rig.view)), in: rig.tab, timeout: .seconds(10))

        let seen = events(try await report(rig.view))
        for type in ["pointerover", "mouseover", "pointermove", "mousemove", "pointerdown", "mousedown", "pointerup", "mouseup", "click", "focusin"] {
            #expect(seen[type]?["count"] as? Int == 1, "\(type) count")
            #expect(seen[type]?["isTrusted"] as? Bool == true, "\(type) trusted")
        }
        #expect(seen["click"]?["target"] as? String == "text")
    }

    @Test("a click by node id lands on that element with the same trusted sequence")
    func clickByNode() async throws {
        let rig = try await rig(page: "inputs.html")
        defer { finish(rig) }
        let uid = try await node(labeled: "FxSingleOtp", in: rig.view)
        _ = try await rig.engine.perform(.click(.node(uid)), in: rig.tab, timeout: .seconds(10))

        let seen = events(try await report(rig.view))
        #expect(seen["click"]?["target"] as? String == "single")
        #expect(seen["click"]?["isTrusted"] as? Bool == true)
        #expect(state(try await report(rig.view))["active"] as? String == "single")
    }

    @Test("hover is trusted pointer movement with no click")
    func hover() async throws {
        let rig = try await rig(page: "inputs.html")
        defer { finish(rig) }
        _ = try await rig.engine.perform(.hover(try await center(of: "#text", in: rig.view)), in: rig.tab, timeout: .seconds(10))

        let seen = events(try await report(rig.view))
        #expect(seen["mousemove"]?["isTrusted"] as? Bool == true)
        #expect(seen["mouseover"]?["target"] as? String == "text")
        #expect(seen["click"] == nil && seen["mousedown"] == nil)
    }

    // MARK: Text and keys

    @Test("key presses fill the six-box one-time code, one trusted key per interaction, with no click")
    func oneTimeCode() async throws {
        let rig = try await rig(page: "inputs.html")
        defer { finish(rig) }
        let first = try await node(labeled: "FxOtp1", in: rig.view)
        _ = try await rig.engine.perform(.press(keys: "123456", target: .node(first)), in: rig.tab, timeout: .seconds(20))

        let result = try await report(rig.view)
        #expect(state(result)["otp"] as? String == "123456")
        #expect(events(result)["keydown"]?["count"] as? Int == 6)
        #expect(events(result)["keydown"]?["isTrusted"] as? Bool == true)
        #expect(events(result)["click"] == nil, "a node target needs no focusing click")
    }

    @Test("fill puts exactly one click before beforeinput, and no keydown")
    func fillHasOneClick() async throws {
        let rig = try await rig(page: "inputs.html")
        defer { finish(rig) }
        let uid = try await node(labeled: "FxText", in: rig.view)
        let outcome = try await rig.engine.perform(.fill(.node(uid), text: "hello", replacing: true), in: rig.tab, timeout: .seconds(10))

        let result = try await report(rig.view)
        let types = log(result).compactMap { $0["type"] as? String }
        let beforeInput = try #require(types.firstIndex(of: "beforeinput"))
        #expect(types[..<beforeInput].filter { $0 == "click" }.count == 1)
        #expect(events(result)["keydown"] == nil)
        #expect(state(result)["text"] as? String == "hello")
        #expect(outcome.summary?.contains("FxText") == true)
    }

    @Test("a fill into a field that is already focused adds no second click")
    func noRedundantFocusingClick() async throws {
        let rig = try await rig(page: "inputs.html")
        defer { finish(rig) }
        let uid = try await node(labeled: "FxText", in: rig.view)
        _ = try await rig.engine.perform(.fill(.node(uid), text: "one", replacing: true), in: rig.tab, timeout: .seconds(10))
        _ = try await rig.engine.perform(.fill(.node(uid), text: "two", replacing: true), in: rig.tab, timeout: .seconds(10))

        let result = try await report(rig.view)
        // One click per fill is WebKit's own focusing click inside the interaction: the actor adds none.
        #expect(events(result)["click"]?["count"] as? Int == 2)
        #expect(state(result)["text"] as? String == "two")
    }

    @Test("a key press with a point target clicks it once, then types")
    func pressAtPoint() async throws {
        let rig = try await rig(page: "inputs.html")
        defer { finish(rig) }
        _ = try await rig.engine.perform(.press(keys: "12", target: try await center(of: "#validated", in: rig.view)),
                                         in: rig.tab, timeout: .seconds(10))

        let result = try await report(rig.view)
        #expect(events(result)["click"]?["count"] as? Int == 1)
        #expect(state(result)["validated"] as? String == "12")
    }

    /// Which app activations seen during a test are focus steals (ofs-n38): those of this test process or of a process it
    /// is responsible for (WebKit's helpers). Another app becoming frontmost is the user's doing, who often works on this
    /// Mac while tests run, so it is only logged; comparing the frontmost app before and after failed on ordinary use.
    enum FocusSteals {
        static func of(activated: [pid_t], own: pid_t, responsible: (pid_t) -> pid_t?) -> [pid_t] {
            activated.filter { $0 == own || responsible($0) == own }
        }
    }

    @Test("the focus-steal check counts only the test process's own activations, not the user switching apps")
    func focusStealRule() {
        let own: pid_t = 500
        let parents: [pid_t: pid_t] = [600: 500, 700: 1]
        let responsible: (pid_t) -> pid_t? = { parents[$0] }
        #expect(FocusSteals.of(activated: [], own: own, responsible: responsible).isEmpty)
        #expect(FocusSteals.of(activated: [700, 800], own: own, responsible: responsible).isEmpty, "other apps are the user's")
        #expect(FocusSteals.of(activated: [700, 500], own: own, responsible: responsible) == [500])
        #expect(FocusSteals.of(activated: [600], own: own, responsible: responsible) == [600], "a helper of this process")
    }

    @Test("no focus is stolen: the test process never becomes active and no process of it is activated")
    func noFocusSteal() async throws {
        let rig = try await rig(page: "inputs.html")
        defer { finish(rig) }
        var activations = 0
        let tokens = [NSApplication.didBecomeActiveNotification, NSApplication.didResignActiveNotification].map {
            NotificationCenter.default.addObserver(forName: $0, object: nil, queue: .main) { _ in activations += 1 }
        }
        defer { tokens.forEach(NotificationCenter.default.removeObserver) }
        var activated: [(pid: pid_t, name: String)] = []
        let workspace = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main) { note in
            guard let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication else { return }
            let entry = (app.processIdentifier, app.localizedName ?? app.bundleIdentifier ?? "?")
            MainActor.assumeIsolated { activated.append(entry) }
        }
        defer { NSWorkspace.shared.notificationCenter.removeObserver(workspace) }
        let uid = try await node(labeled: "FxOtp1", in: rig.view)

        _ = try await rig.engine.perform(.click(try await center(of: "#text", in: rig.view)), in: rig.tab, timeout: .seconds(10))
        _ = try await rig.engine.perform(.press(keys: "123456", target: .node(uid)), in: rig.tab, timeout: .seconds(20))
        _ = try await rig.engine.perform(.fill(.node(try await node(labeled: "FxText", in: rig.view)), text: "x", replacing: true),
                                         in: rig.tab, timeout: .seconds(10))

        let own = getpid()
        let steals = FocusSteals.of(activated: activated.map(\.pid), own: own,
                                    responsible: { try? SPIProcesses.responsibleProcess(for: $0) })
        if !activated.isEmpty, steals.isEmpty {
            print("FOCUS-CHECK other apps became frontmost during the test (the user's doing, not counted): \(activated.map { "\($0.name) \($0.pid)" })")
        }
        #expect(activations == 0)
        #expect(steals.isEmpty, "activated during the test: \(activated.map { "\($0.name) \($0.pid)" }); this process is \(own)")
        #expect(NSWorkspace.shared.frontmostApplication?.processIdentifier != own, "the test process is frontmost")
        #expect(!NSRunningApplication.current.isActive, "the test process is active")
    }

    // MARK: Select and scroll

    @Test("select chooses by value or label and the page sees input and change once, from an isolated world")
    func selectOption() async throws {
        let rig = try await rig(page: "select.html")
        defer { finish(rig) }
        let uid = try await node(labeled: "FxCoded", in: rig.view)

        _ = try await rig.engine.perform(.select(.node(uid), value: "Banana"), in: rig.tab, timeout: .seconds(10))

        let result = try await report(rig.view)
        #expect(state(result)["handler_coded_change"] as? Int == 1)
        #expect(events(result)["input"]?["count"] as? Int == 1)
        #expect(events(result)["click"] == nil, "a select is never clicked")
        let value = try await rig.view.callAsyncJavaScript("return document.getElementById('coded').value", arguments: [:], in: nil, contentWorld: .page)
        #expect(value as? String == "b2")
        let leftover = try await rig.view.callAsyncJavaScript("return document.querySelectorAll('[data-offstage-ref]').length", arguments: [:], in: nil, contentWorld: .page)
        #expect(leftover as? Int == 0, "the select's temporary marker was removed")

        _ = try await rig.engine.perform(.select(.node(uid), value: "c3"), in: rig.tab, timeout: .seconds(10))
        #expect(state(try await report(rig.view))["handler_coded_change"] as? Int == 2)
    }

    @Test("selecting an option that does not exist fails and changes nothing")
    func selectMissingOption() async throws {
        let rig = try await rig(page: "select.html")
        defer { finish(rig) }
        let uid = try await node(labeled: "FxCoded", in: rig.view)
        let error = await #expect(throws: EngineError.self) {
            try await rig.engine.perform(.select(.node(uid), value: "Durian"), in: rig.tab, timeout: .seconds(10))
        }
        // The node path matches by the reader's rule too (ofs-6kw): the error lists the select's options.
        guard case .optionMismatch(let miss)? = error else { Issue.record("\(String(describing: error))"); return }
        #expect(miss.reason == .noMatch && miss.wanted == "Durian" && miss.pool == .all, "\(miss)")
        #expect(miss.listed.map(\.value) == ["a1", "b2", "c3"] && miss.optionCount == 3, "\(miss)")
        #expect(state(try await report(rig.view))["handler_coded_change"] == nil)
    }

    @Test("scroll moves the page by a viewport in the asked direction")
    func scroll() async throws {
        FixtureServer.inlinePages.withLock {
            $0["tall.html"] = "<!doctype html><body style='margin:0'><div style='height:5000px'>tall</div></body>"
        }
        let rig = try await rig(page: "tall.html")
        defer { finish(rig) }
        let scrollY = { () async throws -> Double in
            let value = try await rig.view.callAsyncJavaScript("return scrollY", arguments: [:], in: nil, contentWorld: .page)
            return try #require(value as? Double)
        }
        let target = ElementTarget.point(x: 100, y: 100)

        _ = try await rig.engine.perform(.scroll(target, direction: .down), in: rig.tab, timeout: .seconds(10))
        let first = try await scrollY()
        #expect(first == 800, "first \(first)")
        _ = try await rig.engine.perform(.scroll(target, direction: .down), in: rig.tab, timeout: .seconds(10))
        #expect(try await scrollY() == 1600)
        _ = try await rig.engine.perform(.scroll(target, direction: .up), in: rig.tab, timeout: .seconds(10))
        #expect(try await scrollY() == 800)
    }

    // MARK: Secrets and redaction

    @Test("a secret-flagged success reports only 'filled'")
    func secretSuccess() async throws {
        let rig = try await rig(page: "inputs.html")
        defer { finish(rig) }
        let uid = try await node(labeled: "FxText", in: rig.view)
        let outcome = try await rig.engine.perform(.fill(.node(uid), text: "s3cret-fill", replacing: true), sensitivity: .carriesSecret,
                                                   in: rig.tab, timeout: .seconds(10))
        #expect(outcome.summary == "filled")
        #expect(state(try await report(rig.view))["text"] as? String == "s3cret-fill")
    }

    @Test("a secret-flagged call with an invalid key returns only the fixed outcome, and the log has no trace of the text")
    func secretInvalidKey() async throws {
        let marker = "ZQ" + UUID().uuidString.prefix(8)
        let rig = try await rig(page: "inputs.html")
        defer { finish(rig) }

        let invalid = await #expect(throws: EngineError.self) {
            try await rig.engine.perform(.press(keys: "\(marker)€", target: nil), sensitivity: .carriesSecret, in: rig.tab, timeout: .seconds(10))
        }
        #expect(invalid == .actionFailed("fill failed: invalid request"))
        // A failure that reaches WebKit (an unknown node) is just as fixed.
        let rejected = await #expect(throws: EngineError.self) {
            try await rig.engine.perform(.fill(.node("no-such-\(marker)"), text: marker, replacing: true), sensitivity: .carriesSecret,
                                         in: rig.tab, timeout: .seconds(10))
        }
        #expect(rejected == .actionFailed("fill failed: page rejected the input"))
        #expect(!"\(String(describing: invalid))\(String(describing: rejected))".contains(marker))

        // A positive control: the same query finds a line that was logged on purpose.
        let control = "CTL" + UUID().uuidString.prefix(8)
        Logger(subsystem: "offstage.tests.input", category: "control").notice("\(control, privacy: .public)")
        var found = false
        for _ in 0..<10 where !found {
            found = !(try await Self.unifiedLog(containing: control)).isEmpty
            if !found { try await Task.sleep(for: .milliseconds(500)) }
        }
        #expect(found, "log show could not find a line this test logged, so its silence proves nothing")
        let lines = try await Self.unifiedLog(containing: marker)
        #expect(lines.isEmpty, "the unified log mentions the secret: \(lines.map { String($0.prefix(400)) })")
    }

    @Test("an ordinary action's summary and error go through the redaction closure")
    func ordinaryRedaction() async throws {
        let rig = try await rig(page: "inputs.html", engine: WebKitEngine(redactingWith: { $0.replacingOccurrences(of: "FxText", with: "[redacted]") }))
        defer { finish(rig) }
        let uid = try await node(labeled: "FxText", in: rig.view)

        let outcome = try await rig.engine.perform(.fill(.node(uid), text: "x", replacing: true), in: rig.tab, timeout: .seconds(10))
        #expect(outcome.summary?.contains("[redacted]") == true)
        #expect(outcome.summary?.contains("FxText") == false)
    }

    @Test("an ordinary action failure keeps its own wording")
    func ordinaryFailure() async throws {
        let rig = try await rig(page: "inputs.html")
        defer { finish(rig) }
        let error = await #expect(throws: EngineError.self) {
            try await rig.engine.perform(.click(.node("no-such-node")), in: rig.tab, timeout: .seconds(10))
        }
        guard case .actionFailed(let message)? = error else { Issue.record("not actionFailed: \(String(describing: error))"); return }
        #expect(!message.hasPrefix("fill failed"))
    }

    // MARK: Configuration

    @Test("text extraction is switched on explicitly in every web view's configuration")
    func textExtractionIsExplicit() {
        let configuration = WebViewFactory.makeConfiguration(dataStore: .nonPersistent(), startsMuted: true)
        #expect(SPIConfiguration.isTextExtractionEnabled(in: configuration.preferences))
    }

    // MARK: Unified log

    /// The unified log's lines from the last few minutes whose message contains `text`.
    ///
    /// `log show` takes seconds, and this suite runs on the main actor. Run and read here, synchronously, the two
    /// queries of `secretInvalidKey` held the main thread of the whole test process for 3.5 s, about 5.6 s into every
    /// full run, while the first test of every other suite was running: the stall `MainActorLag` measured in
    /// EvaluateTests' timeout case, and StableCheckTests' 3.3 to 4 s excess (ofs-faf.39), found by the main-thread stall
    /// recorder (`MainThreadStalls.swift`). So `log show` runs and is read on a GCD thread: not the main thread, and not
    /// one of Swift's cooperative threads, which a blocking read would take from every other test.
    private nonisolated static func unifiedLog(containing text: String) async throws -> [String] {
        try await withCheckedThrowingContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                continuation.resume(with: Result { try unifiedLogBlocking(containing: text) })
            }
        }
    }

    /// Runs `log show` and waits for it. Blocks the calling thread for as long as `log show` runs.
    ///
    /// The predicate asks for the text's two halves, never the whole: a Mac may run an agent that logs every process's
    /// arguments, and `log show`'s own predicate would otherwise put the text into the log it searches. The lines are
    /// matched on the whole text here.
    private nonisolated static func unifiedLogBlocking(containing text: String) throws -> [String] {
        let middle = text.index(text.startIndex, offsetBy: text.count / 2)
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/log")
        process.arguments = ["show", "--last", "3m", "--info", "--debug", "--style", "compact", "--predicate",
                             "eventMessage CONTAINS \"\(text[..<middle])\" AND eventMessage CONTAINS \"\(text[middle...])\""]
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice
        try process.run()
        let output = String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        process.waitUntilExit()
        return output.split(separator: "\n").map(String.init).filter { $0.contains(text) && !$0.contains("/usr/bin/log") }
    }
}
