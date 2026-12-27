import Foundation

/// One addressable line of a reader's output: the ref or uid an agent would act on, and what the
/// line claims about the node (role, name, link target).
struct SnapshotLine: Equatable {
    let id: String
    let role: String
    let name: String
    let url: String?
    let raw: String

    var json: [String: Any] {
        ["id": id, "role": role, "name": String(name.prefix(80)), "url": url as Any, "raw": String(raw.prefix(200))]
    }
}

/// Parsers for the two outputs. Both formats were read from this machine's output
/// (`offstage-reader-spike explore`), not from documentation.
enum SnapshotLines {
    /// Roles an agent clicks or types into, per reader vocabulary.
    static let interactiveRoles: Set<String> = [
        "link", "button", "textbox", "searchbox", "combobox", "checkbox", "radio", "switch", "tab",
        "menuitem", "menuitemcheckbox", "menuitemradio", "option", "slider", "spinbutton", "listbox",
        "input", "select", "textarea",
    ]

    // MARK: Playwright (aria snapshot, ai mode)

    /// Lines like `- link "Sign in" [ref=e52] [cursor=pointer]:` with a `- /url: ...` child, or
    /// `- generic [ref=e48]: Search`. A key YAML had to quote arrives as `- 'link "a: b" [ref=e5]':`.
    static func playwright(_ text: String) -> [SnapshotLine] {
        let lines = text.components(separatedBy: "\n")
        var result: [SnapshotLine] = []
        for (index, line) in lines.enumerated() {
            guard let ref = firstMatch(#"\[ref=([^\]]+)\]"#, in: line) else { continue }
            var body = line.trimmingCharacters(in: .whitespaces)
            if body.hasPrefix("- ") { body.removeFirst(2) }
            var inlineText = ""
            if body.hasPrefix("'") {
                let (key, rest) = yamlSingleQuoted(body)
                body = key
                if rest.hasPrefix(": ") { inlineText = String(rest.dropFirst(2)) }
            } else if let range = body.range(of: "]: ") {
                inlineText = String(body[range.upperBound...])
            }
            let role = String(body.prefix { $0 != " " && $0 != ":" })
            var name = ""
            let afterRole = body.dropFirst(role.count).drop { $0 == " " }
            if afterRole.hasPrefix("\"") { name = jsonString(atStartOf: String(afterRole)) ?? "" }
            if name.isEmpty { name = unquoteYAMLScalar(inlineText) }
            let url = childURL(after: index, in: lines)
            result.append(SnapshotLine(id: ref, role: role, name: name, url: url, raw: line))
        }
        return result
    }

    /// The `- /url: ...` child of the line at `index`, if it is the next line.
    private static func childURL(after index: Int, in lines: [String]) -> String? {
        guard index + 1 < lines.count else { return nil }
        let next = lines[index + 1].trimmingCharacters(in: .whitespaces)
        guard next.hasPrefix("- /url: ") else { return nil }
        return unquoteYAMLScalar(String(next.dropFirst("- /url: ".count)))
    }

    // MARK: Text extraction (text tree with node ids)

    /// Lines like `\tlink uid=550 url=http://... 'Sign in'`, `\tbutton uid=549 label='Search ...'`
    /// or `\tuid=561` (no role), with text children as deeper `'...'` lines.
    static func extraction(_ text: String) -> [SnapshotLine] {
        let lines = text.components(separatedBy: "\n")
        var result: [SnapshotLine] = []
        for (index, line) in lines.enumerated() {
            guard let uid = firstMatch(#"(?:^|\s)uid=(\S+)"#, in: line) else { continue }
            let depth = line.prefix { $0 == "\t" }.count
            let body = line.trimmingCharacters(in: .whitespaces)
            let firstToken = String(body.prefix { $0 != " " })
            let role = firstToken.hasPrefix("uid=") ? (firstMatch(#"\brole=(\S+)"#, in: body) ?? "") : firstToken
            let ownText = firstMatch(#" '(.*)'(?: \[[-\d.,;×]+\])?$"#, in: body)
            let label = firstMatch(#"\blabel=(?:'([^']*)'|(\S+))"#, in: body)
            let found = ownText ?? label ?? childText(after: index, depth: depth, in: lines)
                ?? firstMatch(#"\balt=(?:'([^']*)'|(\S+))"#, in: body)
                ?? firstMatch(#"\bplaceholder=(?:'([^']*)'|(\S+))"#, in: body) ?? ""
            let name = unescapeExtraction(found)
            let url = firstMatch(#"\burl=(\S+)"#, in: body)
            result.append(SnapshotLine(id: uid, role: role, name: name, url: url, raw: line))
        }
        return result
    }

    /// Text extraction escapes quotes and backslashes inside its quoted text (`'\"Ars\"'` in the
    /// raw output reads `"Ars"`).
    private static func unescapeExtraction(_ text: String) -> String {
        text.replacingOccurrences(of: #"\\(["'\\])"#, with: "$1", options: .regularExpression)
    }

    /// The quoted text lines directly under the line at `index`, joined, if any.
    private static func childText(after index: Int, depth: Int, in lines: [String]) -> String? {
        var parts: [String] = []
        var cursor = index + 1
        while cursor < lines.count, parts.count < 4 {
            let line = lines[cursor]
            let lineDepth = line.prefix { $0 == "\t" }.count
            guard lineDepth > depth else { break }
            let body = line.trimmingCharacters(in: .whitespaces)
            if lineDepth == depth + 1, body.hasPrefix("'"), body.hasSuffix("'"), body.count >= 2 {
                parts.append(String(body.dropFirst().dropLast()))
            } else if body.contains("uid=") {
                break
            }
            cursor += 1
        }
        return parts.isEmpty ? nil : parts.joined(separator: " ")
    }

    // MARK: Sampling

    /// `count` lines spread evenly over `lines`, in order.
    static func evenSample(_ lines: [SnapshotLine], count: Int) -> [SnapshotLine] {
        guard lines.count > count else { return lines }
        return (0..<count).map { lines[Int((Double($0) + 0.5) * Double(lines.count) / Double(count))] }
    }

    // MARK: Small parsers

    /// The first capture group of `pattern` that matched, else the whole match.
    static func firstMatch(_ pattern: String, in text: String) -> String? {
        guard let expression = try? NSRegularExpression(pattern: pattern),
              let match = expression.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)) else {
            return nil
        }
        for group in 1..<max(match.numberOfRanges, 1) {
            if let range = Range(match.range(at: group), in: text) { return String(text[range]) }
        }
        return Range(match.range, in: text).map { String(text[$0]) }
    }

    /// A JSON string literal at the start of `text` (`"..."` with escapes), decoded.
    private static func jsonString(atStartOf text: String) -> String? {
        var escaped = false
        for (offset, character) in text.enumerated().dropFirst() {
            if escaped { escaped = false; continue }
            if character == "\\" { escaped = true; continue }
            if character == "\"" {
                let literal = String(text.prefix(offset + 1))
                return try? JSONDecoder().decode(String.self, from: Data(literal.utf8))
            }
        }
        return nil
    }

    /// Splits `'key'rest` (YAML single quotes, `''` for a quote) into the key and what follows.
    private static func yamlSingleQuoted(_ text: String) -> (String, String) {
        var key = ""
        var index = text.index(after: text.startIndex)
        while index < text.endIndex {
            let character = text[index]
            let next = text.index(after: index)
            if character == "'" {
                if next < text.endIndex, text[next] == "'" {
                    key.append("'")
                    index = text.index(after: next)
                    continue
                }
                return (key, String(text[next...]))
            }
            key.append(character)
            index = next
        }
        return (key, "")
    }

    /// A YAML scalar as Playwright writes it: plain, "double-quoted" (JSON escapes) or 'single'.
    private static func unquoteYAMLScalar(_ text: String) -> String {
        if text.hasPrefix("\"") { return jsonString(atStartOf: text) ?? text }
        if text.hasPrefix("'") { return yamlSingleQuoted(text).0 }
        return text
    }
}
