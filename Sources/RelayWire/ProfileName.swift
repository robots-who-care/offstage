import Foundation

/// A browser profile name a person gives Offstage: `offstage-mcp --profile`, `OFFSTAGE_PROFILE`, or a value in the
/// profile map (docs/architecture.md, "Profile selection").
///
/// The rule: 1 to 64 ASCII letters, digits, `-`, `_` and `.`, starting with a letter or digit. Names compare without
/// regard to case, so the value is kept in lowercase: `Work` and `work` are one profile.
///
/// A folder's own profile (the last precedence step) is not a `ProfileName`: its name holds a `~`, which this rule
/// never allows, so no name a person gives can ever be a folder's profile by accident.
///
/// The type lives in `RelayWire` so the helper can warn about a bad value on its stderr with the app's own rule; the
/// app alone decides which profile a session gets.
public struct ProfileName: Hashable, Sendable, Codable, CustomStringConvertible {
    public static let maximumLength = 64

    /// The rule in words, for refusals and usage text.
    public static let rule = "a profile name is 1 to 64 ASCII letters, digits, '-', '_' or '.', starting with a letter or digit"

    /// The name in lowercase.
    public let value: String

    /// The name, or nil when `text` breaks the rule. An empty text is nil too; callers that treat an empty value as
    /// unset check for it first.
    public init?(_ text: String) {
        let scalars = Array(text.unicodeScalars)
        guard (1...Self.maximumLength).contains(scalars.count),
              let first = scalars.first, Self.isLetterOrDigit(first),
              scalars.allSatisfy({ Self.isLetterOrDigit($0) || $0 == "-" || $0 == "_" || $0 == "." })
        else { return nil }
        value = text.lowercased()
    }

    public var description: String { value }

    public init(from decoder: any Decoder) throws {
        let text = try decoder.singleValueContainer().decode(String.self)
        guard let name = ProfileName(text) else {
            throw DecodingError.dataCorrupted(.init(codingPath: decoder.codingPath, debugDescription: Self.rule))
        }
        self = name
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(value)
    }

    private static func isLetterOrDigit(_ scalar: Unicode.Scalar) -> Bool {
        ("a"..."z").contains(scalar) || ("A"..."Z").contains(scalar) || ("0"..."9").contains(scalar)
    }

    /// A value from the person's configuration, quoted for a message: control and format characters are shown as
    /// `\u{...}` escapes and the text is cut at `limit` characters (80 for a value; map keys, which are paths, pass
    /// more), so a stray newline or a bidirectional override cannot reshape Offstage's own line.
    public static func quoted(_ text: String, limit: Int = 80) -> String {
        var shown = ""
        var count = 0
        for scalar in text.unicodeScalars {
            if count == limit {
                shown += "…"
                break
            }
            switch scalar.properties.generalCategory {
            case .control, .format, .lineSeparator, .paragraphSeparator, .unassigned, .privateUse, .surrogate:
                shown += "\\u{" + String(scalar.value, radix: 16) + "}"
            default:
                shown.unicodeScalars.append(scalar)
            }
            count += 1
        }
        return "\"" + shown.replacingOccurrences(of: "\"", with: "\\\"") + "\""
    }
}
