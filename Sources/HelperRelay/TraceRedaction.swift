import Foundation

/// What the debug trace (`OFFSTAGE_MCP_TRACE`) writes in place of values it must not keep.
///
/// The dialog tool's `prompt_text` (ofs-vhe.27) is the agent's answer to a page's `prompt()`, and a
/// page can prompt for anything, a password included. The trace keeps only its length, as
/// `[prompt_text: N characters]`.
///
/// A frame is parsed only when its bytes contain `"prompt_text"` or a `\u` escape (JSON may spell
/// any character of the key, the tool's name or the method that way). Every frame without a dialog
/// call's `prompt_text` is written byte for byte. A frame with one is written re-serialised, with
/// sorted keys, so its other values are kept but not its key order or spacing.
enum TraceRedaction {
    private static let markers = [Data(#""prompt_text""#.utf8), Data(#"\u"#.utf8)]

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

    /// A `tools/call` of `dialog` with its `prompt_text` replaced by its length.
    private static func redactingCall(_ message: [String: Any], changed: inout Bool) -> [String: Any] {
        guard message["method"] as? String == "tools/call",
              var params = message["params"] as? [String: Any], params["name"] as? String == "dialog",
              var arguments = params["arguments"] as? [String: Any], let value = arguments["prompt_text"], !(value is NSNull)
        else { return message }
        arguments["prompt_text"] = (value as? String).map { "[prompt_text: \($0.count) characters]" } ?? "[prompt_text: not a string]"
        params["arguments"] = arguments
        var redacted = message
        redacted["params"] = params
        changed = true
        return redacted
    }
}
