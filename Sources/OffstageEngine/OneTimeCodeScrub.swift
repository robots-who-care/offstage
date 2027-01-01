import Foundation

/// Takes a one-time code's characters out of what a read returns (ofs-fwl).
///
/// While reads go through a fill lock after a code that did not take (`FillLock.Reason.rejectedCode`), a field still holds
/// part of the code, and the page may show that part elsewhere too, as an echo next to its error. A read never prints a
/// field's value; this covers the page's own copies. Every run of at least `minimumRun` consecutive characters of a code
/// (the whole code when it is shorter) is replaced with `replacement`, and runs that overlap or touch become one span. Spans
/// are found in the original text first and each is replaced once, so the placeholder is never matched again.
///
/// A page that shows the code in another form (spread out, encoded) is not caught. That is why the lock lets only reads
/// through, and only for a one-time code: it is short-lived, it was already typed into its own site's page, and the page did
/// not take it. The process-wide redaction set still replaces the whole code in every reply.
public struct OneTimeCodeScrub: Sendable, Equatable {
    /// The shortest run of a code's characters that is scrubbed. Shorter runs are left: most page text holds one or two
    /// digits, and two of six digits say little about a code.
    public static let minimumRun = 3
    /// What replaces a run, the placeholder the redaction set uses.
    public static let replacement = "[redacted]"

    /// What is looked for: every `minimumRun`-character window of each code, or a whole code that is no longer. Every run
    /// of at least `minimumRun` characters is covered by the windows inside it.
    let windows: [String]

    /// Nil when no code is left once empty ones are dropped.
    public init?(codes: [String]) {
        var windows: Set<String> = []
        for code in codes where !code.isEmpty {
            let characters = Array(code)
            guard characters.count > Self.minimumRun else {
                windows.insert(code)
                continue
            }
            for start in 0...(characters.count - Self.minimumRun) {
                windows.insert(String(characters[start..<(start + Self.minimumRun)]))
            }
        }
        guard !windows.isEmpty else { return nil }
        self.windows = windows.sorted()
    }

    /// `text` with every run of a code's characters replaced (see the type's notes).
    public func scrub(_ text: String) -> String {
        guard !text.isEmpty else { return text }
        var spans: [Range<String.Index>] = []
        for window in windows {
            var start = text.startIndex
            while start < text.endIndex, let found = text.range(of: window, range: start..<text.endIndex) {
                spans.append(found)
                start = text.index(after: found.lowerBound)
            }
        }
        guard !spans.isEmpty else { return text }
        spans.sort { $0.lowerBound < $1.lowerBound }
        var merged: [Range<String.Index>] = []
        for span in spans {
            if let last = merged.last, span.lowerBound <= last.upperBound {
                merged[merged.count - 1] = last.lowerBound..<max(last.upperBound, span.upperBound)
            } else {
                merged.append(span)
            }
        }
        var out = ""
        var cursor = text.startIndex
        for span in merged {
            out += text[cursor..<span.lowerBound]
            out += Self.replacement
            cursor = span.upperBound
        }
        out += text[cursor...]
        return out
    }

    /// A snapshot's rendered text with every run scrubbed outside its `[ref=...]` tags, which are Offstage's own and hold
    /// node ids (digits that may match a run).
    public func scrubKeepingRefs(_ text: String) -> String {
        var out = ""
        var cursor = text.startIndex
        for tag in text.ranges(of: #/\[ref=[^\]\n]*\]/#) {
            out += scrub(String(text[cursor..<tag.lowerBound]))
            out += text[tag]
            cursor = tag.upperBound
        }
        out += scrub(String(text[cursor...]))
        return out
    }

    /// The read with every run scrubbed from its title, its text and, for a snapshot, each line's name, text, link target
    /// and options. The page's address is left as it is (the redaction set replaces a whole code there), and so is every
    /// ref.
    public func scrub(_ content: PageContent) -> PageContent {
        var snapshot = content.snapshot
        snapshot?.lines = content.snapshot?.lines.map(scrub(line:)) ?? []
        return PageContent(url: content.url, title: content.title.map(scrub),
                           body: content.snapshot == nil ? scrub(content.body) : scrubKeepingRefs(content.body),
                           snapshot: snapshot, readAgainAfterNavigation: content.readAgainAfterNavigation,
                           renderingWait: content.renderingWait)
    }

    private func scrub(line: PageSnapshot.Line) -> PageSnapshot.Line {
        var line = line
        line.name = scrub(line.name)
        line.inline = scrub(line.inline)
        line.url = line.url.map(scrub)
        line.scriptName = line.scriptName.map(scrub)
        line.options = line.options.map { option in
            var option = option
            option.label = scrub(option.label)
            option.value = scrub(option.value)
            return option
        }
        return line
    }
}
