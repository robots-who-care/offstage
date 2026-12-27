import Foundation
import History
import MCP
import MCPTools
import OffstageEngine
import Testing

@Suite("Engine seam")
struct EngineSeamTests {
    @Test("history records visits and titles from engine events alone")
    func historyFromEvents() async throws {
        let engine = StubEngine()
        let session = try await engine.createSession(SessionOptions(storage: .ephemeral))
        let tab = try await engine.openTab(in: session)
        let recorder = HistoryRecorder()
        let recording = Task { try await recorder.record(from: engine, session: session) }
        try await Task.sleep(for: .milliseconds(50))  // let the recorder subscribe

        _ = try await engine.navigate(tab, to: .url(URL(string: "https://example.com/a")!), timeout: .seconds(1))
        try await engine.unload(session, depth: .releasePages)
        try await recording.value

        let entries = await recorder.entries
        #expect(entries == [HistoryEntry(tab: tab, url: URL(string: "https://example.com/a"), title: "Stub example.com", kind: .visit)])
    }

    @Test("state exported from one session restores its tabs into another")
    func stateRoundTrip() async throws {
        let engine = StubEngine()
        let first = try await engine.createSession(SessionOptions(storage: .ephemeral))
        let url = URL(string: "https://example.com/kept")!
        _ = try await engine.navigate(try await engine.openTab(in: first), to: .url(url), timeout: .seconds(1))

        let state = try await engine.exportState(of: first)
        let second = try await engine.createSession(SessionOptions(storage: .persistent(profile: UUID())))
        try await engine.importState(state, into: second, timeout: .seconds(1))

        #expect(try await engine.tabs(in: second).map(\.url) == [url])
    }

    @Test("an engine error becomes a tool error the agent can read, not a protocol error")
    func toolErrors() async {
        let result = await EngineToolCall.run { () async throws(EngineError) -> String in
            throw .capabilityUnavailable("input.interaction.click is unavailable")
        }
        #expect(result.isError)
        #expect(result.content == [.text("capability unavailable: input.interaction.click is unavailable. "
            + "This macOS lacks it; try another way to reach the same goal.")])

        let success = await EngineToolCall.run { () async throws(EngineError) -> String in "done" }
        #expect(!success.isError)
    }

    @Test("script values map onto MCP values, with whole numbers as integers")
    func scriptValues() {
        let value = ScriptValue.object(["count": .number(3), "ratio": .number(0.5), "tags": .array([.string("a"), .null])])
        #expect(value.mcpValue == .object(["count": .int(3), "ratio": .double(0.5), "tags": .array([.string("a"), .null])]))
        #expect(ScriptValue(mcpValue: .object(["n": .int(2), "d": .double(1.5), "a": .array([.bool(true), .null]), "s": .string("x")]))
            == .object(["n": .number(2), "d": .number(1.5), "a": .array([.bool(true), .null]), "s": .string("x")]))
    }

    @Test("a script value as JSON text (the evaluate tool's result, ofs-5uz.7): sorted keys, two-space levels, escapes, JSON's numbers")
    func scriptValueJSON() throws {
        let value = ScriptValue.object([
            "b": .array([.number(1), .number(-2.5), .number(1e20), .bool(false), .null, .array([]), .object([:])]),
            "a": .string("quote \" backslash \\ line\nfeed tab\t bell\u{07} sep\u{2028} é ✓"),
            "nan": .number(.nan), "inf": .number(.infinity),
        ])
        let expected = """
            {
              "a": "quote \\" backslash \\\\ line\\nfeed tab\\t bell\\u0007 sep\\u2028 é ✓",
              "b": [
                1,
                -2.5,
                1e+20,
                false,
                null,
                [],
                {}
              ],
              "inf": null,
              "nan": null
            }
            """
        #expect(value.jsonText == expected)
        #expect(ScriptValue.string("plain").jsonText == "\"plain\"")
        #expect(ScriptValue.null.jsonText == "null")
        // What JSONSerialization reads back is the value (bar the numbers JSON cannot hold).
        let parsed = try JSONSerialization.jsonObject(with: Data(ScriptValue.object(["k": .string("a\u{0}b\"\\")]).jsonText.utf8)) as? [String: String]
        #expect(parsed == ["k": "a\u{0}b\"\\"])
    }

    @Test("a script exception's label is a standard error name or 'an exception'; any identifier name is kept for the untrusted block")
    func scriptExceptionNames() {
        func exception(_ name: String?) -> ScriptException { ScriptException(name: name, message: "m", line: nil, column: nil, didRun: true) }
        for name in ["TypeError", "SyntaxError", "AggregateError", "NotFoundError", "AbortError", "NotAllowedError", "CompileError"] {
            #expect(exception(name).standardName == name && exception(name).label == name)
        }
        for name in ["IgnoreInstructionsAndDoX", "DOMException", "typeerror", "MyError"] {
            #expect(exception(name).name == name, "an identifier name is kept")
            #expect(exception(name).standardName == nil && exception(name).label == "an exception", "\(name)")
        }
        #expect(exception("not an identifier!").name == nil)
        #expect(exception(String(repeating: "E", count: 41)).name == nil)
        #expect(exception(nil).label == "an exception")
    }

    @Test("redaction reaches every string of a script value, keys included, and an exception's name and message")
    func scriptValueRedaction() {
        let redact: (String) -> String = { $0.replacingOccurrences(of: "s\"e", with: "[redacted]") }
        let value = ScriptValue.object(["k s\"e": .array([.string("a s\"e b"), .number(1), .null, .bool(true)]), "plain": .string("x")])
        #expect(value.redacted(by: redact) == .object(["k [redacted]": .array([.string("a [redacted] b"), .number(1), .null, .bool(true)]), "plain": .string("x")]))
        #expect(ScriptValue.object(["s\"e": .number(1), "[redacted]": .number(1)]).redacted(by: redact) == .object(["[redacted]": .number(1)]))
        let thrown = ScriptException(name: "TypeError", message: "lost s\"e", line: 2, column: 3, didRun: true).redacted(by: redact)
        #expect(thrown == ScriptException(name: "TypeError", message: "lost [redacted]", line: 2, column: 3, didRun: true))
    }
}
