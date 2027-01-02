import Foundation

/// The one definition of the Claude Code `SessionStart` hook that tells Offstage about `/clear` (ofs-faf.25).
/// `offstage-mcp register` installs it and `scripts/print-session-hook.zsh` prints it (through
/// `offstage-mcp hook-stanza`), so the two can never differ.
public enum SessionHook {
    /// Every start that can bring a new session id.
    public static let matcher = "startup|resume|clear|fork"

    /// A ceiling in seconds; the command itself gives up after about a second and always exits 0.
    public static let timeout = 5

    /// The subcommand the hook runs.
    public static let subcommand = "session-event"

    /// The shell command line of the hook for a helper at `helperPath`.
    public static func command(helperPath: String) -> String {
        shellQuoted(helperPath) + " " + subcommand
    }

    /// One hook entry, as it sits in a matcher group's `hooks` array.
    static func hookEntry(helperPath: String) -> [String: Any] {
        ["type": "command", "command": command(helperPath: helperPath), "timeout": timeout]
    }

    /// One matcher group of `hooks.SessionStart`.
    static func group(helperPath: String) -> [String: Any] {
        ["matcher": matcher, "hooks": [hookEntry(helperPath: helperPath)]]
    }

    /// The stanza to merge into a settings file: `{"hooks": {"SessionStart": [...]}}`.
    public static func stanza(helperPath: String) -> [String: Any] {
        ["hooks": ["SessionStart": [group(helperPath: helperPath)]]]
    }

    /// The stanza as indented JSON with sorted keys.
    public static func stanzaJSON(helperPath: String) -> String {
        let data = (try? JSONSerialization.data(
            withJSONObject: stanza(helperPath: helperPath),
            options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes])) ?? Data()
        return String(decoding: data, as: UTF8.self)
    }

    /// The helper path a hook command runs, when the command is an Offstage helper's `session-event` line (in any
    /// location), else nil. It reads the quoting `command(helperPath:)` writes.
    static func helperPath(ofCommand command: String) -> String? {
        let suffix = " " + subcommand
        guard command.hasSuffix(suffix) else { return nil }
        let head = String(command.dropLast(suffix.count))
        var path = head
        if head.hasPrefix("'"), head.hasSuffix("'"), head.count >= 2 {
            path = String(head.dropFirst().dropLast()).replacingOccurrences(of: "'\"'\"'", with: "'")
        }
        return (path as NSString).lastPathComponent == "offstage-mcp" ? path : nil
    }

    /// Python's `shlex.quote`: safe words stay bare, anything else goes in single quotes.
    static func shellQuoted(_ text: String) -> String {
        let safe = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789@%+=:,./-_")
        if !text.isEmpty, text.unicodeScalars.allSatisfy({ safe.contains($0) }) { return text }
        return "'" + text.replacingOccurrences(of: "'", with: "'\"'\"'") + "'"
    }
}
