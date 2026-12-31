import Foundation

/// The shape Offstage accepts for a Claude session id (`CLAUDE_CODE_SESSION_ID`, a hook's `session_id`).
///
/// Claude Code's ids are UUIDs, but the harnesses and tests use shorter names, so the check is the conservative
/// superset: 1 to 128 ASCII letters, digits, hyphens, underscores, dots and colons. An id reaches Offstage's own text
/// (the sharing notice other sessions get, the tab and status output, the menu), outside the untrusted block, so
/// nothing that could carry a line break, a quote, a bidi or control character, or a long run of text gets through.
public enum ClaudeSessionID {
    public static let maximumLength = 128

    /// Whether `id` has the accepted shape.
    public static func isAcceptable(_ id: String) -> Bool {
        let bytes = id.utf8
        guard !bytes.isEmpty, bytes.count <= maximumLength else { return false }
        return bytes.allSatisfy { byte in
            switch byte {
            case UInt8(ascii: "a")...UInt8(ascii: "z"), UInt8(ascii: "A")...UInt8(ascii: "Z"), UInt8(ascii: "0")...UInt8(ascii: "9"),
                 UInt8(ascii: "-"), UInt8(ascii: "_"), UInt8(ascii: "."), UInt8(ascii: ":"):
                return true
            default:
                return false
            }
        }
    }

    /// What a log line may say about an id that failed the check: its size, never its text.
    public static func describeRefused(_ id: String) -> String {
        "\(id.utf8.count) bytes"
    }
}

extension HelperHello {
    /// This hello with a session id that fails the check dropped, so the helper attaches as an anonymous session (its
    /// tools work; nothing it supplied reaches another session's text). `refusedIDDescription` says what was dropped,
    /// for the log.
    public func checkingSessionID() -> (hello: HelperHello, refusedIDDescription: String?) {
        guard let id = claudeSessionID, !ClaudeSessionID.isAcceptable(id) else { return (self, nil) }
        var copy = self
        copy.claudeSessionID = nil
        return (copy, ClaudeSessionID.describeRefused(id))
    }
}
