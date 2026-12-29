import Foundation
import Testing
@testable import HelperRelay

/// The debug trace keeps the dialog tool's prompt_text by its length only (ofs-vhe.27): a page can
/// prompt for anything, a password included; and a fill field marked secret the same (ofs-vhe.19). Every other frame stays
/// byte for byte.
@Suite("Trace redaction")
struct TraceRedactionTests {
    private let secret = "fx-typed-hunter2"

    private func call(_ name: String, _ arguments: String, id: Int = 7) -> Data {
        Data(#"{"jsonrpc":"2.0","id":\#(id),"method":"tools/call","params":{"name":"\#(name)","arguments":\#(arguments)}}"#.utf8)
    }

    private func arguments(in frame: Data) throws -> [String: Any] {
        let object = try #require(try JSONSerialization.jsonObject(with: frame) as? [String: Any])
        let params = try #require(object["params"] as? [String: Any])
        return try #require(params["arguments"] as? [String: Any])
    }

    @Test("a dialog call's prompt_text becomes its length; the rest of the call is kept")
    func dialogPromptText() throws {
        let frame = call("dialog", #"{"action":"accept","prompt_text":"\#(secret)","tab":"t-1"}"#)
        let traced = TraceRedaction.redacting(frame)
        #expect(String(decoding: traced, as: UTF8.self).range(of: "hunter2") == nil)
        let kept = try arguments(in: traced)
        #expect(kept["prompt_text"] as? String == "[prompt_text: 16 characters]")
        #expect(kept["action"] as? String == "accept" && kept["tab"] as? String == "t-1")
        let object = try #require(try JSONSerialization.jsonObject(with: traced) as? [String: Any])
        #expect(object["id"] as? Int == 7 && object["method"] as? String == "tools/call")
    }

    @Test("a key, tool name or method spelled with JSON escapes is still redacted")
    func escapedSpelling() throws {
        let frame = Data(#"{"jsonrpc":"2.0","id":8,"method":"tools\/c\u0061ll","params":{"name":"di\u0061log","arguments":{"action":"accept","prompt\u005ftext":"\#(secret)"}}}"#.utf8)
        let traced = TraceRedaction.redacting(frame)
        #expect(String(decoding: traced, as: UTF8.self).range(of: "hunter2") == nil)
        #expect(try arguments(in: traced)["prompt_text"] as? String == "[prompt_text: 16 characters]")
    }

    @Test("a batch is redacted message by message, and a non-string prompt_text is not written either")
    func batchAndOddValues() throws {
        let batch = Data(("[" + String(decoding: call("dialog", #"{"action":"accept","prompt_text":"\#(secret)"}"#, id: 1), as: UTF8.self)
            + "," + String(decoding: call("dialog", #"{"action":"accept","prompt_text":{"nested":"\#(secret)"}}"#, id: 2), as: UTF8.self)
            + "," + String(decoding: call("read", #"{"mode":"text"}"#, id: 3), as: UTF8.self) + "]").utf8)
        let traced = TraceRedaction.redacting(batch)
        #expect(String(decoding: traced, as: UTF8.self).range(of: "hunter2") == nil)
        let messages = try #require(try JSONSerialization.jsonObject(with: traced) as? [[String: Any]])
        #expect(messages.count == 3)
        #expect(((messages[1]["params"] as? [String: Any])?["arguments"] as? [String: Any])?["prompt_text"] as? String == "[prompt_text: not a string]")
    }

    /// ofs-vhe.19: a fill field marked secret keeps its value out of the trace; the call's other fields and arguments stay.
    @Test("a fill call's secret field values become their lengths; ordinary fields, targets and flags are kept")
    func fillSecretFields() throws {
        let frame = call("fill", #"{"fields":[{"role":"textbox","name":"Email","value":"fx-ordinary-text"},"#
            + #"{"ref":"14","value":"\#(secret)","secret":true},{"text":"Code","value":"\#(secret)-2","secret":"yes","perKey":true}],"submit":true}"#)
        let traced = TraceRedaction.redacting(frame)
        #expect(String(decoding: traced, as: UTF8.self).range(of: "hunter2") == nil)
        let kept = try arguments(in: traced)
        let fields = try #require(kept["fields"] as? [[String: Any]])
        #expect(fields.count == 3)
        #expect(fields[0]["value"] as? String == "fx-ordinary-text", "an ordinary field is kept")
        #expect(fields[1]["value"] as? String == "[value: 16 characters]" && fields[1]["ref"] as? String == "14")
        #expect(fields[2]["value"] as? String == "[value: 18 characters]", "a malformed secret flag still keeps the value out")
        #expect(fields[2]["perKey"] as? Bool == true)
        #expect(kept["submit"] as? Bool == true)
    }

    @Test("a fill call with no secret field, or secret false, is written byte for byte")
    func fillWithoutSecrets() {
        let frames = [
            call("fill", #"{"fields":[{"ref":"12","value":"fx-plain"}]}"#),
            call("fill", #"{"fields":[{"ref":"12","value":"fx-plain","secret":false}]}"#),
            call("fill", #"{"fields":[{"ref":"12","value":"fx-plain","secret":null}]}"#),
            // Another tool's "secret" argument is not a fill field's.
            call("evaluate", #"{"script":"return secret","arguments":{"secret":"x"}}"#),
        ]
        for frame in frames {
            #expect(TraceRedaction.redacting(frame) == frame, "\(String(decoding: frame, as: UTF8.self))")
        }
    }

    /// ofs-5uz.10: a steps call carries its steps' arguments, so each is redacted as its own tool's call would be.
    @Test("a steps call's fill steps keep their secret values out, as fill calls do; its other steps and the order are kept")
    func stepsSecretFields() throws {
        let frame = call("steps", #"{"tab":"t-2","steps":[{"tool":"navigate","arguments":{"url":"http:\/\/127.0.0.1:18461\/a"}},"#
            + #"{"tool":"fill","arguments":{"fields":[{"ref":"3","value":"fx-plain"},{"ref":"4","value":"\#(secret)","secret":true}]}},"#
            + #"{"tool":"dialog","arguments":{"action":"accept","prompt_text":"\#(secret)"}},{"tool":"read"}]}"#)
        let traced = TraceRedaction.redacting(frame)
        #expect(String(decoding: traced, as: UTF8.self).range(of: "hunter2") == nil)
        let kept = try arguments(in: traced)
        #expect(kept["tab"] as? String == "t-2")
        let steps = try #require(kept["steps"] as? [[String: Any]])
        #expect(steps.map { $0["tool"] as? String } == ["navigate", "fill", "dialog", "read"])
        #expect((steps[0]["arguments"] as? [String: Any])?["url"] as? String == "http://127.0.0.1:18461/a")
        let fields = try #require((steps[1]["arguments"] as? [String: Any])?["fields"] as? [[String: Any]])
        #expect(fields[0]["value"] as? String == "fx-plain" && fields[1]["value"] as? String == "[value: 16 characters]")
        // dialog is not a step tool, so the app refuses the call; the trace still keeps the answer out.
        #expect((steps[2]["arguments"] as? [String: Any])?["prompt_text"] as? String == "[prompt_text: 16 characters]")
        #expect(steps[3]["arguments"] == nil)
    }

    @Test("a steps call with no secret in any step is written byte for byte")
    func stepsWithoutSecrets() {
        let frames = [
            call("steps", #"{"steps":[{"tool":"fill","arguments":{"fields":[{"ref":"1","value":"fx-plain","secret":false}]}},{"tool":"read"}]}"#),
            call("steps", #"{"steps":[{"tool":"evaluate","arguments":{"script":"return 1","arguments":{"secret":"x"}}}]}"#),
            call("steps", #"{"steps":"not a list","secret":true}"#),
        ]
        for frame in frames {
            #expect(TraceRedaction.redacting(frame) == frame, "\(String(decoding: frame, as: UTF8.self))")
        }
    }

    @Test("frames without a dialog prompt_text are written byte for byte")
    func othersUntouched() {
        let frames = [
            call("navigate", #"{"url":"http:\/\/127.0.0.1:18461\/a","session_name":"fx"}"#),
            call("dialog", #"{"action":"dismiss"}"#),
            call("dialog", #"{"action":"accept","prompt_text":null}"#),
            // Another tool whose argument happens to be called prompt_text is not the dialog tool's.
            call("evaluate", #"{"script":"return 1","arguments":{"prompt_text":"x"}}"#),
            Data(#"{"jsonrpc":"2.0","id":1,"result":{"content":[{"type":"text","text":"\"prompt_text\" in page text"}]}}"#.utf8),
            // Parsed for its escape, and written as it came: it holds no dialog call.
            Data(#"{"jsonrpc":"2.0","id":2,"result":{"content":[{"type":"text","text":"caf\u00e9 \u001b[0m"}]}}"#.utf8),
            Data("not json \"prompt_text\"".utf8),
        ]
        for frame in frames {
            #expect(TraceRedaction.redacting(frame) == frame, "\(String(decoding: frame, as: UTF8.self))")
        }
    }

    @Test("the trace file never holds the prompt text; the event log never holds frames")
    func traceFile() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("offstage-trace-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let trace = folder.appendingPathComponent("trace.jsonl").path
        let log = FileRelayLog(environment: ["OFFSTAGE_MCP_TRACE": trace])
        log.trace("c2a", call("dialog", #"{"action":"accept","prompt_text":"\#(secret)"}"#))
        log.trace("c2a", call("read", "{}"))
        let written = try String(contentsOfFile: trace, encoding: .utf8)
        #expect(!written.contains("hunter2"))
        #expect(written.contains("[prompt_text: 16 characters]"))
        #expect(written.split(separator: "\n").count == 2)
    }
}
