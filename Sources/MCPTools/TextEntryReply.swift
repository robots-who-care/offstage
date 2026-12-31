import OffstageEngine

/// How a reply reports a fill's text entry (ofs-vhe.11; docs/architecture.md, "Text entry"), for the fill tool (ofs-vhe.19)
/// and fill_totp (ofs-57v.9). Offstage's own words go in the trusted lines: the entry used, whether the value was verified,
/// why it was not typed again, and the lengths. What the field shows after an ordinary fill whose value differs is page
/// text (a mask's formatting, a framework's rewrite), so it goes only in the untrusted page block. A secret-carrying fill
/// never has a shown value: it is verified, unverified because the field could not be read back (its summary then says so
/// too, `ActionOutcome.unverifiedFillSummary`), or it failed with `SecretActionFailure.notAccepted`.
public enum TextEntryReply {
    /// Offstage's lines for `report`, for the reply's details.
    public static func details(_ report: TextEntryReport) -> [String] {
        var entry = "entry: \(report.entry.rawValue)"
        switch report.target {
        case .field: break
        case .oneTimeCodeField: entry += " (a one-time-code field, typed per key)"
        case .oneTimeCodeGroup(let boxes): entry += " (a one-time-code group of \(boxes) boxes, typed per key from the first box)"
        }
        var lines = [entry]
        if report.verified {
            lines.append("verified: yes, the field's value read back is what the fill should have produced")
        } else if let unreadable = report.unreadable, let stopped = report.stopped {
            let holds = switch stopped.typed {
            case 0: "the field holds none of the text"
            case 1: "the field holds at most that one"
            default: "the field holds at most those \(stopped.typed)"
            }
            lines.append("verified: no, Offstage stopped typing after \(stopped.typed) of the text's \(stopped.characters) character"
                + "\(stopped.characters == 1 ? "" : "s"), and could not read the field's value back afterward (\(unreadable.rawValue)); "
                + holds + ", so read the page and fill it again")
        } else if let unreadable = report.unreadable {
            lines.append("verified: no, Offstage could not read the field's value back (\(unreadable.rawValue)); read the page to check it")
        } else if let mismatch = report.mismatch {
            lines.append("verified: no, the field shows \(mismatch.shownLength) character\(mismatch.shownLength == 1 ? "" : "s") "
                + "where the fill should have produced \(mismatch.expectedLength): \(mismatch.causeText)")
            lines.append("shown value: in the page block, as the field shows it"
                + (mismatch.shownLength > mismatch.shownValue.count ? " (its first \(mismatch.shownValue.count) characters)" : ""))
        }
        if let reason = report.noRetry, !report.verified { lines.append("not typed again per key: \(reason.rawValue)") }
        return lines
    }

    /// The page block for `report`: the field's shown value when an ordinary fill's value differs, else nil.
    public static func pageBlock(_ report: TextEntryReport) -> String? {
        guard let mismatch = report.mismatch else { return nil }
        return "field value: \(mismatch.shownValue)"
    }
}

extension ToolReply {
    /// The reply with the outcome's text entry report (`ActionOutcome.textEntry`), when it has one: Offstage's lines in the
    /// details, the field's shown value (page text) in the page block after anything already there. For a reply about one
    /// field, after `withInput(from:)`; the fill tool builds its per-field lines from `details` and `pageBlock` directly, so
    /// it can label each with its field.
    public func withTextEntry(from outcome: ActionOutcome) -> ToolReply {
        guard let report = outcome.textEntry else { return self }
        var reply = self
        reply.details += TextEntryReply.details(report)
        if let block = TextEntryReply.pageBlock(report) {
            var page = reply.page ?? PageContent()
            page.body = [page.body, block].compactMap { $0 }.joined(separator: "\n")
            reply.page = page
        }
        return reply
    }
}
