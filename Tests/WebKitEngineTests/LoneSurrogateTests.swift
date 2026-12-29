import AppKit
import Foundation
import MCP
import MCPTools
import OffstageEngine
import SPIGuard
import Testing
import WebKit
@_spi(Check) @testable import WebKitEngine

/// Page text with lone UTF-16 surrogates (ofs-285.17), read and acted on through real hidden product tabs (windowless
/// views from `WebViewFactory`, fenced to a loopback `FixtureServer`) on `lone-surrogates.html`, whose script writes a
/// lone high and a lone low surrogate into body text, a heading, a button's name, an input's value, a link and the title.
/// Every read mode and an action's reply must succeed with each lone surrogate replaced by U+FFFD (the snapshot from
/// WebKit's text extraction, not the DOM reader's fallback), plain text, an accented letter and an emoji (a valid pair)
/// must come through unchanged, and the MCP frame each reply becomes must be valid UTF-8 JSON. Each page test ends with
/// the no-window and not-active checks.
@MainActor
@Suite("Lone surrogates in page text", .serialized, .registryIsolated, .timeLimit(.hangBackstop))
struct LoneSurrogateTests {
    init() { _ = NSApplication.shared }

    static let caller = CallerIdentity(claudeSessionID: "lone-surrogate-tests", projectDirectory: nil, connectionID: 1)
    static let replacement = "\u{FFFD}"
    /// What the page's strings must read as: each lone surrogate one U+FFFD.
    static let repaired = [
        "fx-high \u{FFFD} fx-high-end", "fx-low \u{FFFD} fx-low-end", "fx-reversed \u{FFFD}\u{FFFD} fx-reversed-end",
    ]
    static let plain = "fx-plain-text caf\u{E9} \u{1F600} fx-plain-end"

    @MainActor
    struct Rig {
        let engine: WebKitEngine
        let session: SessionID
        let tab: TabID
        let view: WKWebView
        let server: FixtureServer

        var tabs: SurrogateTestTab { SurrogateTestTab(target: TabTarget(session: session, tab: tab)) }

        func stop(sourceLocation: SourceLocation = #_sourceLocation) async {
            try? await engine.closeTab(tab)
            server.stop()
            #expect(ReaderPage.noWindowVisible, "a window of the test process was visible", sourceLocation: sourceLocation)
            #expect(!NSApp.windows.contains { $0 is NSPanel }, "a panel was created", sourceLocation: sourceLocation)
            #expect(!NSApp.isActive, sourceLocation: sourceLocation)
            #expect(BeepAttribution.suppressedBeepCount(for: view) == 0, "the page beeped", sourceLocation: sourceLocation)
        }
    }

    private func rig() async throws -> Rig {
        AppKitPatches.suppressAlertBeeps()
        let server = try await FixtureServer.start()
        let engine = WebKitEngine()
        let session = try await engine.createSession(SessionOptions(storage: .ephemeral))
        let tab = try await engine.openTab(in: session)
        let view = try engine.webView(of: tab)
        view.configuration.userContentController.add(try await ReaderPage.fence())
        _ = try await engine.navigate(tab, to: .url(server.url("lone-surrogates.html")), timeout: .seconds(30))
        return Rig(engine: engine, session: session, tab: tab, view: view, server: server)
    }

    /// The JSON-RPC frame the MCP server sends for `result`, encoded as the SDK encodes its messages (`JSONEncoder` with
    /// sorted keys and unescaped slashes); checked to be valid UTF-8 that JSON parsing takes back, holding no `\u` escape
    /// of a surrogate (a lone one is invalid for many decoders: the API rejects such a request). Returns the text the
    /// frame carries.
    private static func checkedFrame(_ result: CallTool.Result, _ label: String, sourceLocation: SourceLocation = #_sourceLocation) throws -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        let frame = try encoder.encode(CallTool.response(id: .number(7), result: result))
        let text = try #require(String(validating: frame, as: UTF8.self), "\(label): the frame is not valid UTF-8", sourceLocation: sourceLocation)
        #expect(text.range(of: #"\\u[dD][89a-fA-F][0-9a-fA-F]{2}"#, options: .regularExpression) == nil,
                "\(label): the frame escapes a surrogate", sourceLocation: sourceLocation)
        let parsed = try JSONSerialization.jsonObject(with: frame) as? [String: Any]
        let content = (parsed?["result"] as? [String: Any])?["content"] as? [[String: Any]] ?? []
        return content.compactMap { $0["text"] as? String }.joined(separator: "\n")
    }

    private static func text(_ result: CallTool.Result) -> String {
        result.content.compactMap { if case .text(let text, _, _) = $0 { text } else { nil } }.joined(separator: "\n")
    }

    // MARK: The repair

    @Test("the repair: lone escapes and raw lone units become U+FFFD; pairs, escaped backslashes and other text are kept")
    func repair() throws {
        let fffd = #"\uFFFD"#
        let cases: [(json: String, repaired: String)] = [
            (#"{"t":"a \uD83D b"}"#, #"{"t":"a "# + fffd + #" b"}"#),
            (#"{"t":"a \ude00 b"}"#, #"{"t":"a "# + fffd + #" b"}"#),
            (#"{"t":"pair \uD83D\uDE00 kept"}"#, #"{"t":"pair \uD83D\uDE00 kept"}"#),
            (#"{"t":"reversed \uDE00\uD83D"}"#, #"{"t":"reversed "# + fffd + fffd + #""}"#),
            (#"{"t":"high at the end \uD83D"}"#, #"{"t":"high at the end "# + fffd + #""}"#),
            (#"{"t":"high then text \uD83Dx"}"#, #"{"t":"high then text "# + fffd + #"x"}"#),
            (#"{"t":"escaped backslash \\uD83D stays"}"#, #"{"t":"escaped backslash \\uD83D stays"}"#),
            (#"{"t":"other escapes \n \" \u00e9 \u0041"}"#, #"{"t":"other escapes \n \" \u00e9 \u0041"}"#),
            ("{\"t\":\"caf\u{E9} \u{1F600} plain\"}", "{\"t\":\"caf\u{E9} \u{1F600} plain\"}"),
        ]
        for (json, wanted) in cases {
            let repaired = LoneSurrogates.repairedJSON(json)
            #expect(repaired == wanted, "\(json) -> \(repaired)")
            #expect((try? JSONSerialization.jsonObject(with: Data(repaired.utf8))) != nil, "\(repaired) does not parse")
        }
        // Foundation's parser rejects the escape the repair takes out.
        #expect((try? JSONSerialization.jsonObject(with: Data(#"{"t":"\uD83D"}"#.utf8))) == nil)

        // A string bridged from UTF-16 (as WebKit hands back JavaScript strings) keeps a lone surrogate: Swift's own views
        // correct it to U+FFFD, Foundation's NSString-backed search does not, until the repair copies it into a native string.
        let units: [UInt16] = Array("fx-bridged ".utf16) + [0xD83D, 0x62, 0xDE00, 0xD83D, 0xDE00, 0xDE00] + Array(" caf\u{E9} end".utf16)
        let bridged = NSString(characters: units, length: units.count) as String
        #expect(!bridged.isContiguousUTF8, "the test string was not bridged lazily")
        #expect(!bridged.contains("fx-bridged \u{FFFD}b"), "Foundation saw U+FFFD in the raw string")
        let repaired = LoneSurrogates.repaired(bridged)
        #expect(repaired.isContiguousUTF8 && repaired.contains("fx-bridged \u{FFFD}b\u{FFFD}\u{1F600}\u{FFFD} caf\u{E9} end"),
                "\(repaired.unicodeScalars.map { String($0.value, radix: 16) })")
        let rawJSON = NSString(characters: Array("{\"t\":\"".utf16) + units + Array("\"}".utf16), length: units.count + 8) as String
        let parsed = try JSONSerialization.jsonObject(with: Data(LoneSurrogates.repairedJSON(rawJSON).utf8)) as? [String: String]
        #expect(parsed?["t"] == "fx-bridged \u{FFFD}b\u{FFFD}\u{1F600}\u{FFFD} caf\u{E9} end", "\(String(describing: parsed))")
        // Native text is returned as it is.
        let plain = "caf\u{E9} \u{1F600} \u{1F1EB}\u{1F1F7} plain"
        #expect(LoneSurrogates.repaired(plain) == plain && LoneSurrogates.repairedJSON(plain) == plain)
    }

    // MARK: Through the engine

    @Test("text, snapshot and markdown reads succeed: each lone surrogate becomes U+FFFD, the snapshot is the extraction's, other text is unchanged")
    func reads() async throws {
        try await RegistrySwap.unstubbed {
            let rig = try await rig()
            // Whether WebKit's extraction JSON escapes the lone surrogates (`\uD83D`), recorded.
            let extracted = ExtractedTexts()
            try rig.engine.readerBridge(for: rig.tab).extractionTextHook = { text in extracted.texts.append(text); return text }
            let text = try await rig.engine.read(rig.tab, as: .text, timeout: .seconds(20))
            for wanted in Self.repaired + [Self.plain] { #expect(text.body.contains(wanted), "text: no \(wanted.debugDescription) in \(text.body.debugDescription)") }
            #expect(text.title == "fx-title \u{FFFD} fx-title-end", "\(String(describing: text.title?.debugDescription))")

            let content = try await rig.engine.read(rig.tab, as: .snapshot, timeout: .seconds(20))
            let snapshot = try #require(content.snapshot)
            try rig.engine.readerBridge(for: rig.tab).extractionTextHook = nil
            for json in extracted.texts {
                let escaped = json.range(of: #"\\u[dD][89a-fA-F][0-9a-fA-F]{2}"#, options: .regularExpression) != nil
                print("LONE-SURROGATE extraction JSON: escaped surrogate \(escaped)")
            }
            #expect(snapshot.reader == .extraction, "the read fell back to the DOM reader: \(snapshot.reader), \(snapshot.degraded)")
            let names = snapshot.lines.map { "\($0.role) \($0.name)" }
            for (role, name) in [("heading", "fx-heading \u{FFFD} fx-heading-end"), ("button", "fx-save \u{FFFD} fx-save-end"),
                                 ("link", "fx-link \u{FFFD} fx-link-end")] {
                #expect(snapshot.lines.contains { $0.role == role && $0.name == name && ($0.ref != nil || role == "heading") },
                        "snapshot: no \(role) \(name.debugDescription) in \(names)")
            }
            let field = snapshot.lines.first { $0.role == "textbox" }
            #expect(field?.ref != nil, "snapshot: the field has no line with a ref: \(names)")
            let lineText = snapshot.lines.map { "\($0.name) \($0.inline)" }.joined(separator: "\n")
            for wanted in Self.repaired + [Self.plain] { #expect(lineText.contains(wanted), "snapshot: no \(wanted.debugDescription)") }

            let markdown = try await rig.engine.read(rig.tab, as: .markdown, timeout: .seconds(20))
            for wanted in Self.repaired + [Self.plain, "fx-heading \u{FFFD} fx-heading-end"] {
                #expect(markdown.body.contains(wanted), "markdown: no \(wanted.debugDescription) in \(markdown.body.debugDescription)")
            }
            await rig.stop()
        }
    }

    @Test("the read tool's three modes and a click's reply become valid UTF-8 JSON frames, U+FFFD for each lone surrogate")
    func replies() async throws {
        try await RegistrySwap.unstubbed {
            let rig = try await rig()
            let contract = ResponseContract(redaction: RedactionSet(), spillStore: MemorySpill())
            let read = ReadTool(engine: rig.engine, tabs: rig.tabs)
            for mode in ["text", "markdown", "snapshot"] {
                let reply = try await read.run(ToolCall(tool: .read, arguments: ["mode": .string(mode)], caller: Self.caller))
                #expect(!reply.isError, "\(mode): \(reply)")
                let carried = try Self.checkedFrame(contract.render(reply, tool: .read, caller: Self.caller), mode)
                #expect(carried.contains("title: fx-title \u{FFFD} fx-title-end"), "\(mode): the title in \(carried.debugDescription)")
                if mode != "snapshot" {
                    for wanted in Self.repaired + [Self.plain] { #expect(carried.contains(wanted), "\(mode): no \(wanted.debugDescription)") }
                } else {
                    #expect(carried.contains("button \"fx-save \u{FFFD} fx-save-end\" [ref="), "snapshot: \(carried.debugDescription)")
                }
            }

            // An action: a click by role and name (the target resolves in a new read, its uid checked by WebKit's identity
            // check, a targeted extraction of the button), whose page block names the element and the title, both page
            // text with lone surrogates.
            let click = ClickTool(engine: rig.engine, tabs: rig.tabs)
            let reply = try await click.run(ToolCall(tool: .click, arguments: ["role": "button", "name": "fx-save"], caller: Self.caller))
            #expect(!reply.isError, "\(reply)")
            let carried = try Self.checkedFrame(contract.render(reply, tool: .click, caller: Self.caller), "click")
            #expect(carried.contains("clicked: button \"fx-save \u{FFFD} fx-save-end\" [ref="), "click: \(carried.debugDescription)")
            let held = try #require(try rig.engine.readerBridge(for: rig.tab).held)
            #expect(held.lines.contains { $0.uid != nil && $0.name.hasPrefix("fx-save") }, "the button has no WebKit uid: the read was not the extraction's")
            #expect(carried.contains("title: fx-title \u{FFFD} fx-title-end"), "click: \(carried.debugDescription)")
            let clicks = try await rig.view.callAsyncJavaScript("return window.__ls.clicks", arguments: [:], in: nil, contentWorld: .page)
            #expect((clicks as? NSNumber)?.intValue == 1, "the page counted \(String(describing: clicks)) clicks")
            await rig.stop()
        }
    }
}

/// The extraction texts a read saw, for the record.
@MainActor
final class ExtractedTexts {
    var texts: [String] = []
}

/// The caller's tab, always the same one.
struct SurrogateTestTab: TabResolving {
    let target: TabTarget
    func resolveTab(for caller: CallerIdentity, requested: String?) async throws(EngineError) -> TabTarget { target }
}
