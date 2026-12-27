import Foundation

/// How much of the DOM's structure survives in WebKit's Markdown: the share of h1-h3 texts and
/// a[href] targets from the document that appear, and the size against the text modes.
enum MarkdownFidelity {
    struct Inputs {
        let headings: [[String: Any]]
        let links: [[String: Any]]
        let pageURL: URL?
        let markdown: String
        let plainText: String
        let innerText: String
    }

    static func measure(_ inputs: Inputs) -> [String: Any] {
        let markdownText = normalize(unescapeMarkdown(inputs.markdown))
        let plain = normalize(inputs.plainText)
        let inner = normalize(inputs.innerText)
        let targets = linkTargets(in: inputs.markdown, relativeTo: inputs.pageURL)
        return [
            "headings": [
                "all": headingCoverage(inputs.headings, markdown: markdownText, plain: plain, inner: inner),
                "rendered": headingCoverage(inputs.headings.filter { $0["rendered"] as? Bool ?? false },
                                            markdown: markdownText, plain: plain, inner: inner),
            ],
            "links": [
                "all": linkCoverage(inputs.links, targets: targets),
                "rendered": linkCoverage(inputs.links.filter { $0["rendered"] as? Bool ?? false }, targets: targets),
                // Rendered links to another page: leaves out same-page #fragment links, which the
                // Markdown drops (Wikipedia's citation back links).
                "renderedOffPage": linkCoverage(inputs.links.filter {
                    ($0["rendered"] as? Bool ?? false) && !isSamePage($0["href"] as? String, inputs.pageURL)
                }, targets: targets),
            ],
            "markdownHeadingLines": inputs.markdown.components(separatedBy: "\n").filter { $0.hasPrefix("#") }.count,
            "markdownLinkTargets": targets.exact.count,
            "elidedTargets": targets.elided.count,
            "sizeRatio": [
                "markdownOverPlainText": ratio(inputs.markdown, inputs.plainText),
                "markdownOverInnerText": ratio(inputs.markdown, inputs.innerText),
                "plainTextOverInnerText": ratio(inputs.plainText, inputs.innerText),
            ],
        ]
    }

    // MARK: Headings

    private static func headingCoverage(_ headings: [[String: Any]], markdown: String, plain: String, inner: String) -> [String: Any] {
        let texts = Set(headings.compactMap { $0["text"] as? String }.map(normalize).filter { !$0.isEmpty })
        let missing = texts.filter { !markdown.contains($0) }.sorted()
        return [
            "unique": texts.count,
            "inMarkdown": texts.count - missing.count,
            "inPlainText": texts.filter { plain.contains($0) }.count,
            "inInnerText": texts.filter { inner.contains($0) }.count,
            "missingExamples": Array(missing.prefix(5)).map { String($0.prefix(80)) },
        ]
    }

    // MARK: Links

    private struct Targets {
        var exact: Set<String> = []
        /// Targets WebKit shortened with an ellipsis: (prefix, suffix).
        var elided: [(String, String)] = []

        func contains(_ href: String) -> Bool {
            exact.contains(href) || elided.contains { href.hasPrefix($0.0) && href.hasSuffix($0.1) }
        }
    }

    private static func linkCoverage(_ links: [[String: Any]], targets: Targets) -> [String: Any] {
        let hrefs = Set(links.compactMap { $0["href"] as? String }.filter { !$0.isEmpty && !$0.lowercased().hasPrefix("javascript:") })
        let present = hrefs.filter(targets.contains)
        let missing = hrefs.subtracting(present).sorted()
        return [
            "unique": hrefs.count,
            "inMarkdown": present.count,
            "missingExamples": Array(missing.prefix(5)).map { String($0.prefix(120)) },
        ]
    }

    /// Every `](target)` in the Markdown, resolved to an absolute URL string. Parentheses inside
    /// a target are balanced or backslash-escaped, as Wikipedia's titles need.
    private static func linkTargets(in markdown: String, relativeTo base: URL?) -> Targets {
        var targets = Targets()
        let characters = Array(markdown)
        var index = 0
        while index + 1 < characters.count {
            guard characters[index] == "]", characters[index + 1] == "(" else { index += 1; continue }
            var cursor = index + 2
            var depth = 0
            var target = ""
            while cursor < characters.count {
                let character = characters[cursor]
                if character == "\\", cursor + 1 < characters.count {
                    target.append(characters[cursor + 1])
                    cursor += 2
                    continue
                }
                if character == "(" { depth += 1 }
                if character == ")" {
                    if depth == 0 { break }
                    depth -= 1
                }
                if character == "\n" { break }
                target.append(character)
                cursor += 1
            }
            record(target.components(separatedBy: " ").first ?? target, relativeTo: base, into: &targets)
            index = cursor
        }
        return targets
    }

    private static func record(_ target: String, relativeTo base: URL?, into targets: inout Targets) {
        guard !target.isEmpty else { return }
        if let ellipsis = target.range(of: "\u{2026}") {
            targets.elided.append((String(target[..<ellipsis.lowerBound]), String(target[ellipsis.upperBound...])))
            return
        }
        targets.exact.insert(URL(string: target, relativeTo: base)?.absoluteString ?? target)
    }

    /// True when `href` is the page itself plus at most a fragment.
    private static func isSamePage(_ href: String?, _ page: URL?) -> Bool {
        guard let href, let page, let url = URL(string: href) else { return false }
        func withoutFragment(_ url: URL) -> String { url.absoluteString.components(separatedBy: "#")[0] }
        return withoutFragment(url) == withoutFragment(page)
    }

    // MARK: Text

    static func normalize(_ text: String) -> String {
        text.lowercased().split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }

    /// Removes Markdown's backslash escapes (`\(`, `\[`, `\*`, ...).
    static func unescapeMarkdown(_ text: String) -> String {
        text.replacingOccurrences(of: #"\\([\\`*_{}\[\]()#+\-.!|>~<])"#, with: "$1", options: .regularExpression)
    }

    private static func ratio(_ numerator: String, _ denominator: String) -> Double? {
        let bottom = denominator.unicodeScalars.count
        return bottom == 0 ? nil : (Double(numerator.unicodeScalars.count) / Double(bottom)).rounded(toPlaces: 3)
    }
}
