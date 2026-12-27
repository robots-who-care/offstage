import MCP
import OffstageEngine

extension ScriptValue {
    /// The value as JSON text, as the evaluate tool returns it (ofs-5uz.7): arrays and objects across lines with two
    /// spaces per level, object keys sorted (a script's key order does not survive WebKit's conversion anyway), and a
    /// number that is not finite as `null`, as `JSON.stringify` writes it.
    public var jsonText: String {
        var text = ""
        write(into: &text, depth: 0)
        return text
    }

    private func write(into text: inout String, depth: Int) {
        switch self {
        case .null: text += "null"
        case .bool(let value): text += value ? "true" : "false"
        case .number(let value): text += Self.number(value)
        case .string(let value): Self.quote(value, into: &text)
        case .array(let values):
            guard !values.isEmpty else { text += "[]"; return }
            text += "[\n"
            for (index, value) in values.enumerated() {
                text += Self.indent(depth + 1)
                value.write(into: &text, depth: depth + 1)
                text += index < values.count - 1 ? ",\n" : "\n"
            }
            text += Self.indent(depth) + "]"
        case .object(let fields):
            guard !fields.isEmpty else { text += "{}"; return }
            text += "{\n"
            let keys = fields.keys.sorted()
            for (index, key) in keys.enumerated() {
                text += Self.indent(depth + 1)
                Self.quote(key, into: &text)
                text += ": "
                fields[key]!.write(into: &text, depth: depth + 1)
                text += index < keys.count - 1 ? ",\n" : "\n"
            }
            text += Self.indent(depth) + "}"
        }
    }

    private static func indent(_ depth: Int) -> String { String(repeating: "  ", count: depth) }

    private static func number(_ value: Double) -> String {
        guard value.isFinite else { return "null" }
        if value.rounded() == value, abs(value) < 1e15 { return String(Int(value)) }
        return "\(value)"
    }

    /// A JSON string: quote, backslash and control characters escaped, the line and paragraph separators too (so the
    /// text is also a valid JavaScript literal), everything else as it is.
    private static func quote(_ value: String, into text: inout String) {
        text += "\""
        for scalar in value.unicodeScalars {
            switch scalar {
            case "\"": text += "\\\""
            case "\\": text += "\\\\"
            case "\n": text += "\\n"
            case "\r": text += "\\r"
            case "\t": text += "\\t"
            case "\u{08}": text += "\\b"
            case "\u{0C}": text += "\\f"
            case "\u{2028}": text += "\\u2028"
            case "\u{2029}": text += "\\u2029"
            case _ where scalar.value < 0x20 || scalar.value == 0x7F:
                text += "\\u" + String(repeating: "0", count: 4 - String(scalar.value, radix: 16).count) + String(scalar.value, radix: 16)
            default: text.unicodeScalars.append(scalar)
            }
        }
        text += "\""
    }

    /// An MCP argument value as a script value. MCP's values are JSON's, so every one has a counterpart.
    public init(mcpValue: Value) {
        switch mcpValue {
        case .null: self = .null
        case .bool(let value): self = .bool(value)
        case .int(let value): self = .number(Double(value))
        case .double(let value): self = .number(value)
        case .string(let value): self = .string(value)
        case .array(let values): self = .array(values.map(ScriptValue.init(mcpValue:)))
        case .object(let fields): self = .object(fields.mapValues(ScriptValue.init(mcpValue:)))
        }
    }
}
