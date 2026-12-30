import Foundation

/// What the debug trace (`OFFSTAGE_MCP_TRACE`) writes in place of values it must not keep.
///
/// - The dialog tool's `prompt_text` (ofs-vhe.27) is the agent's answer to a page's `prompt()`, and a page can prompt for
///   anything, a password included. The trace keeps only its length, as `[prompt_text: N characters]`.
/// - The fill tool's secret fields (ofs-vhe.19): a field with `secret: true` carries a password or code, so the trace keeps
///   only its value's length, as `[value: N characters]`. The other fields are kept.
/// - A steps call's steps (ofs-5uz.10): each step's arguments are redacted as its own tool's call would be, so a fill step's
///   secret fields keep only their lengths too. Steps do not nest, so neither does this.
///
/// A frame is parsed only when its bytes contain `"prompt_text"`, `"secret"` or a `\u` escape (JSON may spell any character
/// of the key, the tool's name or the method that way). Every frame without such a value is written byte for byte. A frame
/// with one is written re-serialized, with sorted keys, so its other values are kept but not its key order or spacing.
enum TraceRedaction {
    private static let markers = [Data(#""prompt_text""#.utf8), Data(#""secret""#.utf8), Data(#"\u"#.utf8)]

    /// The frame to write to the trace.
    static func redacting(_ frame: Data) -> Data {
        guard markers.contains(where: { frame.range(of: $0) != nil }),
              let parsed = try? JSONSerialization.jsonObject(with: frame) else { return frame }
        var changed = false
        let redacted: Any
        if let object = parsed as? [String: Any] {
            redacted = redactingCall(object, changed: &changed)
        } else if let batch = parsed as? [Any] {
            redacted = batch.map { ($0 as? [String: Any]).map { redactingCall($0, changed: &changed) } ?? $0 }
        } else {
            return frame
        }
        guard changed, let data = try? JSONSerialization.data(withJSONObject: redacted, options: [.sortedKeys, .withoutEscapingSlashes])
        else { return frame }
        return data
    }

    /// A `tools/call` of `dialog` with its `prompt_text` replaced by its length, of `fill` with each secret field's value
    /// replaced by its length, or of `steps` with each of its steps' arguments redacted as that tool's call would be.
    private static func redactingCall(_ message: [String: Any], changed: inout Bool) -> [String: Any] {
        guard message["method"] as? String == "tools/call",
              var params = message["params"] as? [String: Any],
              let name = params["name"] as? String,
              let arguments = params["arguments"] as? [String: Any],
              let redacted = redactingArguments(arguments, of: name) else { return message }
        params["arguments"] = redacted
        var message = message
        message["params"] = params
        changed = true
        return message
    }

    /// The arguments of a call of `tool` with their secrets replaced, or nil when they hold none. A steps call (ofs-5uz.10)
    /// is redacted step by step, each step's arguments as its own tool's call: the frame carries them all.
    private static func redactingArguments(_ arguments: [String: Any], of tool: String) -> [String: Any]? {
        var arguments = arguments
        switch tool {
        case "dialog":
            guard let value = arguments["prompt_text"], !(value is NSNull) else { return nil }
            arguments["prompt_text"] = (value as? String).map { "[prompt_text: \($0.count) characters]" } ?? "[prompt_text: not a string]"
        case "fill":
            guard let fields = arguments["fields"] as? [Any] else { return nil }
            var touched = false
            arguments["fields"] = fields.map { item -> Any in
                // Any secret marking but false counts: a malformed flag still keeps its value out.
                guard var field = item as? [String: Any], let flag = field["secret"], !(flag is NSNull),
                      (flag as? Bool) != false, let value = field["value"] else { return item }
                field["value"] = (value as? String).map { "[value: \($0.count) characters]" } ?? "[value: not a string]"
                touched = true
                return field
            }
            guard touched else { return nil }
        case "steps":
            guard let steps = arguments["steps"] as? [Any] else { return nil }
            var touched = false
            arguments["steps"] = steps.map { item -> Any in
                guard var step = item as? [String: Any], let stepTool = step["tool"] as? String, stepTool != "steps",
                      let stepArguments = step["arguments"] as? [String: Any],
                      let redacted = redactingArguments(stepArguments, of: stepTool) else { return item }
                step["arguments"] = redacted
                touched = true
                return step
            }
            guard touched else { return nil }
        default:
            return nil
        }
        return arguments
    }
}
