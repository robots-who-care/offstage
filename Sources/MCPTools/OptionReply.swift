import OffstageEngine

/// How the fill tool reports a select whose option text chose nothing (ofs-6kw, ofs-pel; `EngineError.optionMismatch`): the
/// outcome names the option the agent asked for (its own text, quoted), never the target, which was right; the details say
/// what the page block lists and how options match; the page block lists the options, label and value, since they are page
/// text. A text that matches no option, or only a disabled one, lists the select's options (at most
/// `OptionMismatch.listLimit`; for a longer select, those whose label or value contains the text, when some do); an
/// ambiguous text lists the options it matches.
///
///     The select has no option "Atlantis", so nothing was chosen.
///     options: the select's 4 options, in the page block in page order as label and value; [selected] marks the selected one, [disabled] one that cannot be chosen
///     An option matches when its value is the text exactly or, if no option's value is, when its label is, once surrounding spaces are trimmed: give one of the options by its value or its label.
///     <untrusted-page-content>
///     - option "Choose a country" value "" [selected]
///     - option "Canada" value "ca"
///     ...
enum OptionReply {
    /// The reply for an option mismatch; nil for any other error.
    static func failureReply(for error: EngineError) -> ToolReply? {
        guard case .optionMismatch(let miss) = error else { return nil }
        var details: [String] = []
        switch miss.reason {
        case .noMatch, .disabled:
            details.append("options: \(listedText(miss)), in the page block in page order as label and value; "
                + "[selected] marks the selected one, [disabled] one that cannot be chosen")
        case .ambiguous:
            details.append("matches: \(listedText(miss)), in the page block in page order as label and value; "
                + "[selected] marks the selected one, [disabled] one that cannot be chosen")
        }
        details.append(hint(for: miss.reason))
        var body = miss.listed.map(optionLine)
        let more = miss.poolCount - miss.listed.count
        if more > 0 { body.append("+\(more) more") }
        return ToolReply(outcome: sentence(miss.description), isError: true, page: PageContent(body: body.joined(separator: "\n")),
                         details: details)
    }

    /// What to do about a text that chose no option, by why.
    static func hint(for reason: OptionMismatch.Reason) -> String {
        switch reason {
        case .noMatch:
            "An option matches when its value is the text exactly or, if no option's value is, when its label is, once surrounding "
                + "spaces are trimmed: give one of the options by its value or its label."
        case .disabled:
            "A disabled option cannot be chosen: choose another option, or read the page to see what enables this one."
        case .ambiguous:
            "Give the value of the option you mean: values are matched before labels, so a value names one option."
        }
    }

    /// One option as the untrusted block lists it: `- option "Canada" value "ca" [selected]`, the label and value cut at
    /// `OptionMismatch.listTextLength` characters.
    static func optionLine(_ option: SelectOption) -> String {
        var line = "- option " + SnapshotReply.quote(cut(option.label)) + " value " + SnapshotReply.quote(cut(option.value))
        if option.isSelected { line += " [selected]" }
        if option.isDisabled { line += " [disabled]" }
        return line
    }

    /// Which options the block lists, in Offstage's words: "the select's 4 options", "the first 30 of the select's 250
    /// options", "the 3 of the select's 250 options whose label or value contains the text", "the 2 options that match".
    static func listedText(_ miss: OptionMismatch) -> String {
        let shown = miss.listed.count
        let first = shown < miss.poolCount ? "the first \(shown) of " : ""
        switch miss.pool {
        case .all:
            return first.isEmpty ? "the select's \(counted(miss.optionCount, "option"))" : "\(first)the select's \(miss.optionCount) options"
        case .containing(let count):
            return "\(first)the \(count) of the select's \(miss.optionCount) options whose label or value contains the text"
        case .matching:
            return "\(first)the \(counted(miss.poolCount, "option")) that match"
        }
    }

    private static func cut(_ text: String) -> String {
        text.count > OptionMismatch.listTextLength ? String(text.prefix(OptionMismatch.listTextLength - 1)) + "…" : text
    }

    private static func counted(_ count: Int, _ noun: String) -> String {
        count == 1 ? "1 \(noun)" : "\(count) \(noun)s"
    }

    /// The description as an outcome: its first letter capitalized, a full stop after.
    private static func sentence(_ text: String) -> String {
        guard let first = text.first else { return text }
        return first.uppercased() + text.dropFirst() + "."
    }
}
