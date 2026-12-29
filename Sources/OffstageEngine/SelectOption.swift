/// How the text a select action gives matched the option it chose (ofs-vhe.19, ofs-pel; `PageAction.select`,
/// `ActionOutcome.optionMatch`). The engine matches in two tiers: the options whose value is the text exactly, and only when
/// none is, the options whose label, trimmed, is the text trimmed (`OptionMismatch.Tier`). The fill tool says in its reply
/// which it was.
public enum OptionMatch: String, Sendable, Equatable, CaseIterable {
    /// The option's label is the text (an option with no `value` attribute, whose value is its label, counts here too).
    case label
    /// The option's value is the text, and its label is something else.
    case value
    /// The option's value is the text, and another option's label is the text too: the value won, as values are matched first.
    case valueOverLabel = "value over label"
}

/// One option of a `<select>` (ofs-6kw): what a select action that chose nothing lists, and what a snapshot read shows under
/// a select's line. The label and value are page text: a tool shows them only inside the untrusted block, and the read tool
/// only quoted on the select's own line.
public struct SelectOption: Sendable, Equatable {
    /// The option's label as the page gives it (`HTMLOptionElement.label`: its `label` attribute, else its text).
    public var label: String
    public var value: String
    public var isSelected: Bool
    /// The option cannot be chosen: it is disabled, or in a disabled group. A snapshot read never knows this (WebKit's
    /// extraction does not say), so it is false there.
    public var isDisabled: Bool

    public init(label: String, value: String, isSelected: Bool = false, isDisabled: Bool = false) {
        self.label = label
        self.value = value
        self.isSelected = isSelected
        self.isDisabled = isDisabled
    }

    /// How many options a snapshot line shows, and how much of each label (ofs-6kw).
    public static let snapshotLimit = 10
    public static let snapshotLabelLength = 60

    /// The options as a snapshot line ends with them (ofs-6kw): `options: "Canada", "France" [selected], "Japan"`, at most
    /// `snapshotLimit`, each label cut at `snapshotLabelLength` characters, then `+N more (...)` for the rest, and
    /// `; selected: "..."` for a selected option past the ones listed, so the line always says what is chosen. `total` is the select's option
    /// count when `options` lists only some of them. `quote` quotes page text the way the line's format does. Empty for no options.
    public static func snapshotText(_ options: [SelectOption], total: Int? = nil, quote: (String) -> String) -> String {
        guard !options.isEmpty else { return "" }
        func label(_ option: SelectOption) -> String {
            quote(option.label.count > snapshotLabelLength ? String(option.label.prefix(snapshotLabelLength - 1)) + "…" : option.label)
        }
        let shown = options.prefix(snapshotLimit)
        var text = "options: " + shown.map { label($0) + ($0.isSelected ? " [selected]" : "") }.joined(separator: ", ")
        let all = max(total ?? 0, options.count)
        if all > shown.count {
            text += " +\(all - shown.count) more (a fill naming one that is not listed shows them)"
            let hidden = options.dropFirst(snapshotLimit).filter(\.isSelected).prefix(snapshotLimit)
            if !hidden.isEmpty { text += "; selected: " + hidden.map(label).joined(separator: ", ") }
        }
        return text
    }
}

/// A select action's text chose no option, so nothing was selected (ofs-6kw, ofs-pel; `EngineError.optionMismatch`): no
/// option matched, the one that matched cannot be chosen, or several matched with different values. It carries the agent's
/// text, the select's size and some of its options, which are page text: the error's description quotes only the agent's
/// text, and a tool lists the options only in the untrusted block.
public struct OptionMismatch: Sendable, Equatable {
    /// Which matching rule the text met: the options' values (exactly), or, when no value is the text, their trimmed labels.
    public enum Tier: String, Sendable, Equatable {
        case value
        case label
    }

    /// Why nothing was chosen.
    public enum Reason: Sendable, Equatable {
        /// No option's value is the text, and no option's trimmed label is the text trimmed.
        case noMatch
        /// Every option that matches in `tier` is disabled, or in a disabled group.
        case disabled(Tier)
        /// Several options match in `tier` and their values differ, so the text does not say which: `matches` options.
        case ambiguous(Tier, matches: Int)
    }

    /// What `listed` is drawn from, in page order.
    public enum Pool: Sendable, Equatable {
        /// The select's options.
        case all
        /// The options whose label or value contains the text, ignoring case, and how many there are: for a text that
        /// matches nothing in a select with more options than a reply lists, when some look like it.
        case containing(Int)
        /// The options that match (an ambiguous text).
        case matching
    }

    /// The most options a failure lists, and how much of each label and value.
    public static let listLimit = 30
    public static let listTextLength = 80

    /// The select action's text: the agent's own.
    public let wanted: String
    public let reason: Reason
    /// How many options the select has.
    public let optionCount: Int
    /// At most `listLimit` options from `pool`, in page order.
    public let listed: [SelectOption]
    public let pool: Pool

    public init(wanted: String, reason: Reason, optionCount: Int, listed: [SelectOption], pool: Pool) {
        self.wanted = wanted
        self.reason = reason
        self.optionCount = optionCount
        self.listed = listed
        self.pool = pool
    }

    /// How many options `pool` holds: `listed` is all of them, or the first.
    public var poolCount: Int {
        switch pool {
        case .all: optionCount
        case .containing(let count): count
        case .matching: if case .ambiguous(_, let matches) = reason { matches } else { listed.count }
        }
    }

    /// The description `EngineError.optionMismatch` gives: the agent's text quoted, never page text.
    public var description: String {
        let text = ElementLocator.quoted(wanted)
        switch reason {
        case .noMatch:
            return "the select has no option \(text), so nothing was chosen"
        case .disabled:
            return "the select's option \(text) is disabled, so nothing was chosen"
        case .ambiguous(let tier, let matches):
            return "\(matches) options of the select match \(text) by \(tier.rawValue) and their values differ, so nothing was chosen"
        }
    }

    /// The mismatch with every string passed through `redact` (the agent's text, and the options' labels and values).
    public func redacted(by redact: (String) -> String) -> OptionMismatch {
        OptionMismatch(wanted: redact(wanted), reason: reason, optionCount: optionCount,
                       listed: listed.map { SelectOption(label: redact($0.label), value: redact($0.value), isSelected: $0.isSelected,
                                                         isDisabled: $0.isDisabled) },
                       pool: pool)
    }
}

/// The select action's fixed refusals (ofs-vhe.19), engine-neutral so the fill tool can tell them apart from every other
/// failure: a fill at a `<select>` is answered with a select, and a select at an element that is not one with a fill.
public enum SelectRules {
    /// What a select at an element that is not a `<select>` fails with, before anything is sent.
    public static let notASelect = EngineError.invalidRequest("the element is not a <select>")

    /// What a fill at a `<select>` fails with, before anything is typed: its option is chosen, never typed.
    public static let notTyped = EngineError.invalidRequest("fill types no text into a <select>: choose one of its options instead")
}
