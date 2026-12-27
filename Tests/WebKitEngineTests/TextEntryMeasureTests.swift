import AppKit
import Foundation
import OffstageEngine
import SPIGuard
import Testing
import WebKit
@_spi(Check) @testable import WebKitEngine

/// The measurements behind text entry (ofs-vhe.11; docs/architecture.md, "Text entry"): what WebKit's key-press and text
/// input interactions and the editing commands do to a field, in hidden product tabs on the loopback fixture
/// `text-entry.html`. Opt-in, because it asserts almost nothing about the product: `OFFSTAGE_MEASURE_TEXT_ENTRY=1
/// scripts/swiftpm.zsh test --filter TextEntryMeasureTests`. It prints one JSON line per measurement, prefixed
/// `text-entry-measure:`. It calls the interaction SPI directly (through `SPIWebView`), never the clipboard, and the fixture
/// has no form that submits anywhere.
@MainActor
@Suite("Text entry measurements", .serialized,
       .enabled(if: ProcessInfo.processInfo.environment["OFFSTAGE_MEASURE_TEXT_ENTRY"] == "1"), .registryIsolated, .timeLimit(.hangBackstop))
struct TextEntryMeasureTests {
    init() {
        _ = NSApplication.shared
        AppKitPatches.suppressAlertBeeps()
    }

    @MainActor
    struct Page {
        let engine: WebKitEngine
        let session: SessionID
        let tab: TabID
        let view: WKWebView
        let server: FixtureServer

        static func open() async throws -> Page {
            let server = try await FixtureServer.start()
            let engine = WebKitEngine()
            engine.inputRouter = .spiOnly
            let session = try await engine.createSession(SessionOptions(storage: .ephemeral))
            let tab = try await engine.openTab(in: session)
            let view = try engine.webView(of: tab)
            view.configuration.userContentController.add(try await ReaderPage.fence())
            let page = Page(engine: engine, session: session, tab: tab, view: view, server: server)
            try await page.reload()
            return page
        }

        func reload() async throws {
            _ = try await engine.navigate(tab, to: .url(server.url("text-entry.html")), timeout: .seconds(30))
        }

        func close() async {
            for summary in (try? await engine.tabs(in: session)) ?? [] { try? await engine.closeTab(summary.tab) }
            server.stop()
            #expect(ReaderPage.noWindowVisible, "a window of the test process was visible")
            #expect(!NSApp.windows.contains { $0 is NSPanel }, "a panel was created")
            #expect(!NSApp.isActive)
            #expect(BeepAttribution.suppressedBeepCount(for: view) == 0, "the page beeped")
        }

        func agent(_ body: String, _ arguments: [String: Any] = [:]) async throws -> Any? {
            try await view.callAsyncJavaScript(body, arguments: arguments, in: nil, contentWorld: WebViewFactory.agentWorld)
        }

        func page(_ body: String) async throws -> Any? {
            try await view.callAsyncJavaScript(body, arguments: [:], in: nil, contentWorld: .page)
        }

        func json(_ body: String) async throws -> Any {
            let text = try await page("return JSON.stringify(\(body))") as? String ?? "null"
            return try JSONSerialization.jsonObject(with: Data(text.utf8), options: [.fragmentsAllowed])
        }

        func log() async throws -> [[String: Any]] { try await json("window.__te.log") as? [[String: Any]] ?? [] }
        func values() async throws -> [String: Any] { try await json("window.__te.values()") as? [String: Any] ?? [:] }
        func state() async throws -> [String: Any] { try await json("window.__te.state") as? [String: Any] ?? [:] }
        func reset() async throws { _ = try await page("window.__te.reset(); return true") }

        /// The WebKit node id of the element with this accessible label.
        func node(_ label: String) async throws -> String {
            let extraction = try await SPIWebView(view).extractText(ExtractionRequest())
            let line = try #require(extraction.text.split(separator: "\n").first { $0.contains(label) && $0.contains("uid=") })
            let range = try #require(line.range(of: #"uid=([^\s,\]\)"']+)"#, options: .regularExpression))
            return String(line[range].dropFirst("uid=".count))
        }

        /// Sends one interaction; returns WebKit's summary, or the error's text.
        func send(_ request: InteractionRequest) async -> String {
            do {
                return try await SPIWebView(view).perform(request, timeout: .seconds(10)).summary ?? "nil"
            } catch {
                return "error: \(error)"
            }
        }
    }

    private func emit(_ name: String, _ values: [String: Any]) {
        var record = values
        record["name"] = name
        let data = (try? JSONSerialization.data(withJSONObject: record, options: [.sortedKeys])) ?? Data()
        print("text-entry-measure: " + (String(data: data, encoding: .utf8) ?? "?"))
    }

    /// One line per event: `type@id[inputType]{key}` and `!` for an untrusted one.
    private func compact(_ log: [[String: Any]]) -> [String] {
        log.map { entry in
            var text = "\(entry["type"] as? String ?? "?")@\(entry["id"] as? String ?? "?")"
            if let inputType = entry["inputType"] as? String { text += "[\(inputType)]" }
            if let key = entry["key"] as? String { text += "{\(key)|\(entry["code"] as? String ?? "")}" }
            if let length = entry["dataLength"] as? Int { text += "#\(length)" }
            if entry["dataTransfer"] as? Bool == true { text += "+dt" }
            if entry["trusted"] as? Bool != true { text += "!" }
            return text
        }
    }

    @Test("key press: a whole string in one interaction, or one interaction per character; the six boxes", .runLimit(.minutes(1)))
    func keyPressWholeOrPerCharacter() async throws {
        let page = try await Page.open()
        // One interaction with the whole code, at the first box.
        let first = try await page.node("Digit 1")
        try await page.reset()
        let whole = await page.send(InteractionRequest(action: .keyPress, nodeIdentifier: first, text: "123456"))
        try await Task.sleep(for: .milliseconds(200))
        var values = try await page.values()
        var log = try await page.log()
        emit("keyPress whole string at the first box", ["summary": whole, "otpBoxes": values["otpBoxes"] ?? "?",
                                                         "keydowns": log.filter { $0["type"] as? String == "keydown" }.count,
                                                         "events": compact(log)])
        // One interaction per character.
        try await page.reload()
        let firstAgain = try await page.node("Digit 1")
        try await page.reset()
        var times: [Double] = []
        for (index, character) in "123456".enumerated() {
            let start = ContinuousClock.now
            _ = await page.send(InteractionRequest(action: .keyPress, nodeIdentifier: index == 0 ? firstAgain : nil, text: String(character)))
            let took = start.duration(to: .now)
            times.append(Double(took.components.attoseconds) / 1e15 + Double(took.components.seconds) * 1000)
        }
        values = try await page.values()
        log = try await page.log()
        emit("keyPress per character from the first box", ["otpBoxes": values["otpBoxes"] ?? "?", "ms": times.map { ($0 * 10).rounded() / 10 },
                                                            "events": compact(log)])
        // A whole word into a plain field: as separate keys, or one?
        try await page.reload()
        let plain = try await page.node("Plain field")
        try await page.reset()
        let word = await page.send(InteractionRequest(action: .keyPress, nodeIdentifier: plain, text: "abc"))
        values = try await page.values()
        log = try await page.log()
        emit("keyPress whole word into a plain field", ["summary": word, "plain": values["plain"] ?? "?", "events": compact(log)])
        // A key name as the whole text.
        try await page.reload()
        let plain2 = try await page.node("Plain field")
        try await page.reset()
        let named = await page.send(InteractionRequest(action: .keyPress, nodeIdentifier: plain2, text: "Enter"))
        values = try await page.values()
        log = try await page.log()
        emit("keyPress 'Enter' as the text", ["summary": named, "plain": values["plain"] ?? "?", "events": compact(log)])
        await page.close()
    }

    @Test("key press: Latin-1 letters and symbols per character, a whole accented string, and a character beyond Latin-1",
          .runLimit(.minutes(1)))
    func keyPressLatin1() async throws {
        let page = try await Page.open()
        let text = "éñßÜ¿©ÿ\u{00A0}x"
        let plain = try await page.node("Plain field")
        try await page.reset()
        for (index, character) in text.enumerated() {
            _ = await page.send(InteractionRequest(action: .keyPress, nodeIdentifier: index == 0 ? plain : nil, text: String(character)))
        }
        var values = try await page.values()
        var log = try await page.log()
        let typed = values["plain"] as? String ?? ""
        emit("keyPress per Latin-1 character", ["expected": text.unicodeScalars.map { String(format: "U+%04X", $0.value) },
                                                 "typed": typed.unicodeScalars.map { String(format: "U+%04X", $0.value) },
                                                 "equal": typed == text, "events": compact(log)])
        try await page.reload()
        let plain2 = try await page.node("Plain field")
        try await page.reset()
        let whole = await page.send(InteractionRequest(action: .keyPress, nodeIdentifier: plain2, text: "éñß"))
        values = try await page.values()
        log = try await page.log()
        emit("keyPress whole accented string", ["summary": whole, "typed": (values["plain"] as? String ?? "").unicodeScalars.map { String(format: "U+%04X", $0.value) },
                                                "events": compact(log)])
        try await page.reload()
        let plain3 = try await page.node("Plain field")
        try await page.reset()
        let euro = await page.send(InteractionRequest(action: .keyPress, nodeIdentifier: plain3, text: "€"))
        values = try await page.values()
        log = try await page.log()
        emit("keyPress beyond Latin-1", ["summary": euro, "plain": values["plain"] ?? "?", "events": compact(log)])
        // Control characters: a line break into a text area, a tab into a field (no form on the page).
        try await page.reload()
        let area = try await page.node("Text area")
        try await page.reset()
        let newline = await page.send(InteractionRequest(action: .keyPress, nodeIdentifier: area, text: "\n"))
        let tab = await page.send(InteractionRequest(action: .keyPress, text: "\t"))
        values = try await page.values()
        log = try await page.log()
        emit("keyPress line break and tab", ["newline": newline, "tab": tab, "area": values["area"] ?? "?", "active": values["active"] ?? "?",
                                              "events": compact(log)])
        await page.close()
    }

    @Test("key press: every printable ASCII character and every Latin-1 character above U+00A0, one interaction each",
          .runLimit(.minutes(1)))
    func keyPressEachCharacter() async throws {
        let page = try await Page.open()
        let plain = try await page.node("Plain field")
        var typed: [String] = []
        var refused: [String] = []
        var other: [String] = []
        var keys: [String: String] = [:]
        for value in Array(0x20...0x7E) + Array(0xA0...0xFF) {
            let character = String(UnicodeScalar(UInt8(value)))
            _ = try await page.page("window.__te.setValue('plain', ''); return true")
            try await page.reset()
            let summary = await page.send(InteractionRequest(action: .keyPress, nodeIdentifier: plain, text: character))
            let got = try await page.values()["plain"] as? String ?? "?"
            let label = String(format: "U+%04X", value)
            if summary.hasPrefix("error") { refused.append(label) }
            else if got == character { typed.append(label) }
            else { other.append("\(label)->\(got.unicodeScalars.map { String(format: "U+%04X", $0.value) })") }
            if let down = try await page.log().first(where: { $0["type"] as? String == "keydown" }) {
                keys[label] = "\(down["key"] as? String ?? "?")|\(down["code"] as? String ?? "?")"
            }
        }
        emit("keyPress each character", ["typed": typed, "refused": refused, "typedOtherwise": other, "typedCount": typed.count,
                                          "refusedCount": refused.count])
        emit("keyPress each character: key and code of the keydown", ["keys": keys])
        // Upper case and shifted symbols: the keydown's key and code, and whether shift is reported.
        await page.close()
    }

    @Test("text input: the events, whether it is a paste, appending, and the fixture's special fields", .runLimit(.minutes(1)))
    func textInput() async throws {
        let page = try await Page.open()
        for (label, key, text, replace) in [("Plain field", "plain", "hello", true), ("No paste field", "nopaste", "hello", true),
                                            ("Keyed field", "keyed", "123", true), ("Phone", "phone", "5551234567", true),
                                            ("React field", "react", "tracked", true), ("Limited field", "limited", "abcdefgh", true),
                                            ("Editable", "editable", "hello", true), ("Lexical editor", "lexical", "hello", true),
                                            ("Prefilled field", "prefilled", " world", false), ("Digit 1", "otp", "123456", true),
                                            ("One-time code", "otpField", "123456", true)] {
            try await page.reload()
            let node = try await page.node(label)
            try await page.reset()
            let summary = await page.send(InteractionRequest(action: .textInput, nodeIdentifier: node, text: text, replacesAll: replace))
            try await Task.sleep(for: .milliseconds(100))
            let values = try await page.values()
            let log = try await page.log()
            emit("textInput \(label)", ["summary": summary, "value": values[key] ?? "?", "state": try await page.state(), "events": compact(log)])
        }
        // Appending to a field whose text is wider than half of it: where does the text go?
        try await page.reload()
        _ = try await page.page("window.__te.setValue('prefilled', 'a long value that runs past the middle of the field for sure'); return true")
        let node = try await page.node("Prefilled field")
        try await page.reset()
        _ = await page.send(InteractionRequest(action: .textInput, nodeIdentifier: node, text: "<END>", replacesAll: false))
        emit("textInput append to a long value", ["value": try await page.values()["prefilled"] ?? "?"])
        await page.close()
    }

    @Test("key press per character into the fixture's special fields", .runLimit(.minutes(1)))
    func keyPressFields() async throws {
        let page = try await Page.open()
        for (label, key, text) in [("Keyed field", "keyed", "123"), ("No paste field", "nopaste", "hello"), ("Phone", "phone", "5551234567"),
                                   ("React field", "react", "tracked"), ("Limited field", "limited", "abcdefgh"), ("Editable", "editable", "a b c"),
                                   ("Lexical editor", "lexical", "hello"), ("Jumpy field", "jumpy", "abcd")] {
            try await page.reload()
            let node = try await page.node(label)
            try await page.reset()
            for (index, character) in text.enumerated() {
                _ = await page.send(InteractionRequest(action: .keyPress, nodeIdentifier: index == 0 ? node : nil, text: String(character)))
            }
            try await Task.sleep(for: .milliseconds(100))
            let values = try await page.values()
            let log = try await page.log()
            emit("keyPress per character \(label)", ["value": values[key] ?? "?", "jumpTarget": values["jumpTarget"] ?? "?",
                                                     "state": try await page.state(), "events": compact(log)])
        }
        await page.close()
    }

    @Test("editing commands from the agent world: insertText and delete, their events and focus", .runLimit(.minutes(1)))
    func editingCommands() async throws {
        let page = try await Page.open()
        for (id, key) in [("plain", "plain"), ("nopaste", "nopaste"), ("keyed", "keyed"), ("phone", "phone"), ("react", "react"),
                          ("limited", "limited"), ("editable", "editable"), ("lexical", "lexical")] {
            try await page.reload()
            try await page.reset()
            let inserted = try await page.agent("""
                const el = document.getElementById(id);
                el.focus();
                if (el.select) el.select(); else { const r = document.createRange(); r.selectNodeContents(el); getSelection().removeAllRanges(); getSelection().addRange(r); }
                return document.execCommand('insertText', false, text);
                """, ["id": id, "text": id == "phone" ? "5551234567" : id == "limited" ? "abcdefgh" : "hello"])
            let afterInsert = try await page.values()[key] ?? "?"
            let insertLog = compact(try await page.log())
            try await page.reset()
            let deleted = try await page.agent("""
                const el = document.getElementById(id);
                el.focus();
                if (el.select) el.select(); else { const r = document.createRange(); r.selectNodeContents(el); getSelection().removeAllRanges(); getSelection().addRange(r); }
                return document.execCommand('delete');
                """, ["id": id])
            emit("execCommand \(id)", ["insertReturned": inserted ?? "nil", "afterInsert": afterInsert, "insertEvents": insertLog,
                                       "deleteReturned": deleted ?? "nil", "afterDelete": try await page.values()[key] ?? "?",
                                       "deleteEvents": compact(try await page.log())])
        }
        await page.close()
    }
}
