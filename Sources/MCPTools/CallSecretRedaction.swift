import Foundation

/// How the secrets one call carries are kept out of its reply (ofs-vhe.19, ofs-if3): a fill's `secret` fields in the fill's
/// own reply (`ToolReply.redacting`), and a steps call's fill secrets in every step's reply (`ResponseContract.redactingAlso`).
///
/// A secret can reach a reply only through what came from the page or the agent: the page echoing it, an address it was
/// sent in, a page message an engine error quotes. Offstage's own structural text (refs, field numbers, counts, timings,
/// the settle line, tool words) never holds it, so a short secret (a 2-digit PIN) must not rewrite it. So every spelling of
/// each secret (`ToolReply.spellings(of:)`) is redacted:
///
/// - everywhere in what came from the page: the URL, the title and the page block's body, each notice's page text, the
///   clipboard writes and the attachment;
/// - in Offstage's lines (the outcome, the details and the notices' lines), only in the spans that quote page or agent text.
///   Two forms carry such text there: a double-quoted span (`ElementLocator.quoted`, `SnapshotReply.quote`, JSON strings,
///   each escaping a quote inside with a backslash), redacted inside; and an engine error's free text (an `actionFailed`
///   message that quotes a page's validation message, a `navigationFailed` address), which starts at one of
///   `freeTextMarkers` and runs to the end of the line, so the line is redacted whole from the marker on. What a line holds
///   before its first marker, outside quotes, is Offstage's own words and numbers, and is left alone.
///
/// The process-wide `RedactionSet` (credentials registered by 1Password fills) still applies everywhere, whole lines
/// included, in the response contract: those values are long, so it garbles nothing.
struct CallSecretRedaction: Sendable {
    /// The secrets as the call gave them.
    let secrets: [String]
    private let set: RedactionSet
    /// Whether Offstage's lines are redacted inside their quoted spans (false: only from a free-text marker on).
    private let quotedSpans: Bool

    /// Nil when no secret is left once empty values are dropped.
    init?(secrets: [String], quotedSpans: Bool = true) {
        self.quotedSpans = quotedSpans
        let kept = secrets.filter { !$0.isEmpty }
        guard !kept.isEmpty else { return nil }
        self.secrets = kept
        set = RedactionSet()
        for secret in kept { for spelling in ToolReply.spellings(of: secret) { set.register(spelling) } }
    }

    /// Where an engine error's free text starts in one of Offstage's lines, matched ignoring case (`EngineError.description`
    /// for the cases whose payload is text from WebKit or the page, and the wait tool's read failure). A test keeps the list
    /// in step with the descriptions.
    static let freeTextMarkers = [
        "action failed: ", "script failed: ", "invalid request: ", "navigation failed: ", "navigation refused: ",
        "capability unavailable: ", "the script threw ", "the script did not run: ", "the page's text could not be read (",
    ]

    /// The reply with the secrets redacted as the type's notes say.
    func reply(_ reply: ToolReply) -> ToolReply {
        var reply = reply
        reply.outcome = line(reply.outcome)
        reply.details = reply.details.map(line)
        if let page = reply.page {
            reply.page = PageContent(url: page.url.map(set.redact), title: page.title.map(set.redact), body: page.body.map(set.redact))
        }
        reply.notices = reply.notices.map { ReplyNotice(line: line($0.line), pageText: $0.pageText.map(set.redact)) }
        reply.clipboard.writes = reply.clipboard.writes.map { $0.redacted(by: set.redact) }
        if let text = reply.attachment?.text { reply.attachment?.text = set.redact(text) }
        return reply
    }

    /// One of Offstage's lines with the secrets redacted in its quoted spans and from its first free-text marker on. It walks
    /// the line's Unicode scalars, so a combining mark after a quote cannot hide the quote.
    func line(_ text: String) -> String {
        guard set.redact(text) != text else { return text }
        let scalars = text.unicodeScalars
        func part(_ range: Range<String.Index>) -> String { String(scalars[range]) }
        var out = ""
        var index = scalars.startIndex
        var plainStart = index
        while index < scalars.endIndex {
            if quotedSpans, scalars[index] == "\"" {
                out += part(plainStart..<index)
                let close = Self.end(ofQuoteAt: index, in: scalars)
                out += set.redact(part(index..<close))
                index = close
                plainStart = index
                continue
            }
            if Self.marker(at: index, in: scalars) {
                return out + part(plainStart..<index) + set.redact(part(index..<scalars.endIndex))
            }
            index = scalars.index(after: index)
        }
        return out + part(plainStart..<index)
    }

    /// Whether one of `freeTextMarkers` starts at `index`, ignoring case (the markers are lowercase ASCII).
    private static func marker(at index: String.Index, in scalars: String.UnicodeScalarView) -> Bool {
        freeTextMarkers.contains { marker in
            var position = index
            for expected in marker.unicodeScalars {
                guard position < scalars.endIndex, scalars[position].properties.lowercaseMapping.unicodeScalars.elementsEqual([expected]) else {
                    return false
                }
                position = scalars.index(after: position)
            }
            return true
        }
    }

    /// The index after the quote that closes the span opened at `open`: a quote not escaped by a backslash; the line's end
    /// when none closes it, so an unclosed span counts as quoted to the end.
    private static func end(ofQuoteAt open: String.Index, in scalars: String.UnicodeScalarView) -> String.Index {
        var index = scalars.index(after: open)
        var escaped = false
        while index < scalars.endIndex {
            let scalar = scalars[index]
            if escaped {
                escaped = false
            } else if scalar == "\\" {
                escaped = true
            } else if scalar == "\"" {
                return scalars.index(after: index)
            }
            index = scalars.index(after: index)
        }
        return scalars.endIndex
    }
}
