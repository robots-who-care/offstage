/// How the text a select action gives matched the option it chose (ofs-vhe.19; `PageAction.select`,
/// `ActionOutcome.optionMatch`). The engine looks for an option whose value is the text first, then for one whose label is
/// (trimmed), and chooses the first it finds; the fill tool says in its reply which it was.
public enum OptionMatch: String, Sendable, Equatable, CaseIterable {
    /// The option's label is the text (an option with no `value` attribute, whose value is its label, counts here too).
    case label
    /// The option's value is the text, and its label is something else.
    case value
    /// The option's value is the text, and another option's label is the text too: the value won, as values are matched first.
    case valueOverLabel = "value over label"
}

/// The select action's fixed refusals (ofs-vhe.19), engine-neutral so the fill tool can tell them apart from every other
/// failure: a fill at a `<select>` is answered with a select, and a select at an element that is not one with a fill.
public enum SelectRules {
    /// What a select at an element that is not a `<select>` fails with, before anything is sent.
    public static let notASelect = EngineError.invalidRequest("the element is not a <select>")

    /// What a fill at a `<select>` fails with, before anything is typed: its option is chosen, never typed.
    public static let notTyped = EngineError.invalidRequest("fill types no text into a <select>: choose one of its options instead")
}
