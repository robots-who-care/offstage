import Foundation
import WebKit

/// Playwright's side, as the confirming bake-off ran it (spikes/06-reader/native/confirm/Playwright.swift): the vendored
/// bundle (harness/vendor/playwright/injectedScript.js, Playwright 1.66.0, unmodified) installed once per document in a
/// private content world of the tab's view, `ariaSnapshot(body, {mode: 'ai'})` of the main frame, and aria-ref
/// resolution. The world is this tool's own: page script cannot see it, and Offstage's world never sees the bundle.
@MainActor
struct PlaywrightSide {
    static let world = WKContentWorld.world(name: "offstage-reader-bar-playwright")
    let webView: WKWebView
    let source: String

    /// Runs a function body in the main frame of the Playwright world. Scripts return JSON text; nil on any failure.
    func json(_ body: String, _ arguments: [String: Any] = [:]) async -> Any? {
        guard let value = try? await webView.callAsyncJavaScript(body, arguments: arguments, in: nil, contentWorld: Self.world),
              let text = value as? String else { return nil }
        return try? JSONSerialization.jsonObject(with: Data(text.utf8), options: [.fragmentsAllowed])
    }

    func install() async -> [String: Any] {
        let body = """
            if (globalThis.__ofsReader) return JSON.stringify({ installed: false, present: true });
            const ofsStarted = performance.now();
            const module = {};
            \(source)
            globalThis.__ofsReader = new (module.exports.InjectedScript())(globalThis, {
              isUnderTest: false, sdkLanguage: 'javascript', frameSeq: 0, testIdAttributeName: 'data-testid',
              stableRafCount: 1, browserName: 'webkit', shouldPrependErrorPrefix: false, isUtilityWorld: true,
              customEngines: [],
            });
            return JSON.stringify({ installed: true, ms: performance.now() - ofsStarted });
            """
        return await json(body) as? [String: Any] ?? ["error": "no reply"]
    }

    func snapshot() async -> String? {
        let body = """
            const reader = globalThis.__ofsReader;
            if (!reader) return JSON.stringify({ error: 'not-installed' });
            return JSON.stringify({ text: reader.ariaSnapshot(document.body || document.documentElement, { mode: 'ai' }) });
            """
        return (await json(body) as? [String: Any])?["text"] as? String
    }
}

/// One Playwright line with what the bake-off's matching rule needs (confirm/Playwright.swift, `PWLine`).
struct PlaywrightLine {
    let ref: String
    let role: String
    /// The quoted name, else the inline text.
    let name: String
    let quoted: String
    /// Inline text of descendant lines (AI mode moves link text there).
    let child: String
    let url: String?
    let index: Int
    var pwName: String { name.isEmpty ? child : name }
    var isInteractive: Bool { Bar.interactiveRoles.contains(role) }
}

/// Playwright AI-snapshot parse, ported line for line from confirm/Playwright.swift (`PWParse`), itself
/// native/synthesis/compare_pw_json.py's parse_playwright.
enum PlaywrightParse {
    static func lines(_ text: String) -> [PlaywrightLine] {
        let all = text.components(separatedBy: "\n")
        var out: [PlaywrightLine] = []
        for (i, line) in all.enumerated() {
            guard let ref = firstMatch(#"\[ref=([^\]]+)\]"#, in: line) else { continue }
            let indent = line.prefix { $0 == " " }.count
            var body = line.trimmingCharacters(in: .whitespaces)
            if body.hasPrefix("- ") { body.removeFirst(2) }
            var inline = ""
            if body.hasPrefix("'") {
                var key = ""
                var j = body.index(after: body.startIndex)
                var rest = ""
                while j < body.endIndex {
                    let c = body[j]
                    let n = body.index(after: j)
                    if c == "'" {
                        if n < body.endIndex, body[n] == "'" { key.append("'"); j = body.index(after: n); continue }
                        rest = String(body[n...]); break
                    }
                    key.append(c); j = n
                }
                body = key
                if rest.hasPrefix(": ") { inline = String(rest.dropFirst(2)) }
            } else if let r = body.range(of: "]: ") {
                inline = String(body[r.upperBound...])
            }
            let role = String(body.prefix { $0 != " " && $0 != ":" })
            let after = body.dropFirst(role.count).drop { $0 == " " }
            var quoted = ""
            if after.hasPrefix("\"") { quoted = jsonLiteral(String(after)) ?? "" }
            let name = quoted.isEmpty ? unquote(inline) : quoted
            var url: String?
            if i + 1 < all.count {
                let next = all[i + 1].trimmingCharacters(in: .whitespaces)
                if next.hasPrefix("- /url: ") { url = unquote(String(next.dropFirst("- /url: ".count))) }
            }
            var child: [String] = []
            var k = i + 1
            while k < all.count {
                let l2 = all[k]
                let ind2 = l2.prefix { $0 == " " }.count
                let b2 = l2.trimmingCharacters(in: .whitespaces)
                if b2.isEmpty || ind2 <= indent { break }
                if b2.hasPrefix("- /url:") { k += 1; continue }
                if b2.hasPrefix("- text: ") { child.append(unquote(String(b2.dropFirst("- text: ".count)))) }
                else if let r = b2.range(of: "]: ") { child.append(unquote(String(b2[r.upperBound...]))) }
                else if let m = firstMatch(#"^- [a-z]+ "((?:[^"\\]|\\.)*)""#, in: b2) { child.append(m) }
                k += 1
            }
            out.append(PlaywrightLine(ref: ref, role: role, name: name, quoted: quoted, child: child.joined(separator: " "), url: url,
                                      index: out.count))
        }
        return out
    }

    static func firstMatch(_ pattern: String, in text: String) -> String? {
        guard let regex = try? NSRegularExpression(pattern: pattern),
              let match = regex.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)), match.numberOfRanges > 1,
              let range = Range(match.range(at: 1), in: text) else { return nil }
        return String(text[range])
    }

    static func jsonLiteral(_ text: String) -> String? {
        var escaped = false
        for (offset, c) in text.enumerated().dropFirst() {
            if escaped { escaped = false; continue }
            if c == "\\" { escaped = true; continue }
            if c == "\"" {
                let literal = String(text.prefix(offset + 1))
                return try? JSONDecoder().decode(String.self, from: Data(literal.utf8))
            }
        }
        return nil
    }

    static func unquote(_ raw: String) -> String {
        let s = raw.trimmingCharacters(in: .whitespaces)
        if s.count >= 2, s.hasPrefix("\""), s.hasSuffix("\"") { return jsonLiteral(s) ?? String(s.dropFirst().dropLast()) }
        if s.count >= 2, s.hasPrefix("'"), s.hasSuffix("'") { return String(s.dropFirst().dropLast()).replacingOccurrences(of: "''", with: "'") }
        return s
    }
}
