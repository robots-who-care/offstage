import Foundation
import OffstageEngine

/// The name an agent gives its browser session with `navigate`'s `session_name`, made safe for the
/// menubar row it becomes.
///
/// Sanitizing keeps only what a person sees, so a name cannot reorder or hide the text around it
/// in the menu, look blank, or look like another name. In order:
/// - every whitespace character, line breaks and tabs included, becomes a space, so the name is one line;
/// - control characters, format characters (the bidirectional embeddings, overrides, isolates and
///   marks, the soft hyphen, zero-width space, word joiner, byte-order mark, tag characters and the
///   rest of Unicode's Cf), every other default-ignorable character (Hangul fillers, variation
///   selectors) and the blank braille pattern and object replacement character are removed, with
///   three exceptions that a person does see the effect of:
///   - the zero-width joiner and non-joiner, kept only between two visible characters, because
///     emoji sequences and several scripts need them;
///   - the text and emoji presentation selectors (U+FE0E, U+FE0F), kept only straight after an emoji;
///   - the tag characters of the England, Scotland and Wales flags, kept only inside those flags;
/// - a combining mark with nothing before it to combine with is removed;
/// - runs of spaces collapse to one, and the ends are trimmed;
/// - the result is cut to `maximumLength` characters (grapheme clusters, so an emoji or an accented
///   letter is never split), and a space or joiner the cut left at the end is removed.
///
/// A name with no visible character left is no name (`init` returns nil). Two names are the same
/// name when their `comparisonKey`s match: the sanitized text without its joiners and presentation
/// selectors (which change how a name looks, not what it says), with case and character width
/// folded. Swift's string equality also treats canonically equivalent forms (a precomposed é and
/// e plus a combining accent) as equal. Accents are not folded: "año" and "ano" are different names.
public struct SessionName: Sendable, Equatable {
    /// The longest name the menu shows, in characters.
    public static let maximumLength = 40

    /// The sanitized name, as the menu shows it.
    public let text: String
    /// Whether sanitizing had to cut the name to `maximumLength`.
    public let wasShortened: Bool

    /// Sanitizes `raw`; nil when nothing visible is left.
    public init?(sanitizing raw: String) {
        guard let sanitized = Self.sanitized(raw, limit: Self.maximumLength) else { return nil }
        (text, wasShortened) = sanitized
    }

    /// Other one-line text an agent gives the person to read, made safe the same way, cut to `limit` characters instead of
    /// `maximumLength` (a `request_human` reason, ofs-ml8.6): the text and whether it was cut, or nil when nothing visible is
    /// left.
    public static func sanitized(_ raw: String, limit: Int) -> (text: String, wasShortened: Bool)? {
        let joined = String(String.UnicodeScalarView(spaced(kept(Array(raw.unicodeScalars)))))
        var cut = Array(joined.prefix(limit).unicodeScalars)
        while let last = cut.last, last == " " || joiners.contains(last) { cut.removeLast() }
        guard cut.contains(where: isVisible) else { return nil }
        return (String(String.UnicodeScalarView(cut)), joined.count > limit)
    }

    /// What uniqueness compares: the name without joiners and presentation selectors, case and
    /// width folded.
    public var comparisonKey: String { Self.comparisonKey(of: text) }

    /// The comparison key of an already sanitized name, such as one a session record holds.
    public static func comparisonKey(of text: String) -> String {
        String(String.UnicodeScalarView(text.unicodeScalars.filter { !joiners.contains($0) && !presentationSelectors.contains($0) }))
            .folding(options: [.caseInsensitive, .widthInsensitive], locale: nil)
    }

    // MARK: Sanitizing

    /// The zero-width non-joiner and joiner.
    private static let joiners: Set<Unicode.Scalar> = ["\u{200C}", "\u{200D}"]
    /// The text and emoji presentation selectors.
    private static let presentationSelectors: Set<Unicode.Scalar> = ["\u{FE0E}", "\u{FE0F}"]
    /// Characters of ordinary categories that draw nothing: the blank braille pattern, and the
    /// object replacement character, which AppKit text may draw as nothing.
    private static let blanks: Set<Unicode.Scalar> = ["\u{2800}", "\u{FFFC}"]
    /// The regions of the flags written with tag characters (England, Scotland, Wales).
    private static let tagFlagRegions: Set<String> = ["gbeng", "gbsct", "gbwls"]

    /// First pass: whitespace as spaces, removed characters dropped, joiners kept for `spaced`.
    private static func kept(_ input: [Unicode.Scalar]) -> [Unicode.Scalar] {
        var output: [Unicode.Scalar] = []
        var index = input.startIndex
        while index < input.endIndex {
            if let flagEnd = tagFlagEnd(in: input, at: index) {
                output += input[index..<flagEnd]
                index = flagEnd
                continue
            }
            let scalar = input[index]
            index += 1
            let previous = output.last
            if scalar.properties.isWhitespace {
                output.append(" ")
            } else if joiners.contains(scalar) {
                output.append(scalar)
            } else if presentationSelectors.contains(scalar) {
                if previous?.properties.isEmoji == true { output.append(scalar) }
            } else if isRemoved(scalar) {
                continue
            } else if isMark(scalar) {
                if let previous, previous != " ", !joiners.contains(previous) { output.append(scalar) }
            } else {
                output.append(scalar)
            }
        }
        return output
    }

    /// Second pass: joiners not between two visible characters dropped, runs of spaces collapsed,
    /// leading spaces trimmed.
    private static func spaced(_ input: [Unicode.Scalar]) -> [Unicode.Scalar] {
        var output: [Unicode.Scalar] = []
        for (offset, scalar) in input.enumerated() {
            if scalar == " " {
                if let last = output.last, last != " " { output.append(scalar) }
            } else if joiners.contains(scalar) {
                guard let last = output.last, last != " ", !joiners.contains(last),
                      offset + 1 < input.endIndex, isVisible(input[offset + 1]) else { continue }
                output.append(scalar)
            } else {
                output.append(scalar)
            }
        }
        return output
    }

    /// The end of an England, Scotland or Wales flag that starts at `index` (a black flag, the tag
    /// letters of its region, a cancel tag), nil when none starts there. Tag characters anywhere
    /// else are removed: they draw nothing and can carry hidden text.
    private static func tagFlagEnd(in scalars: [Unicode.Scalar], at index: Int) -> Int? {
        guard scalars[index] == "\u{1F3F4}" else { return nil }
        var region = String.UnicodeScalarView()
        var next = index + 1
        while next < scalars.endIndex, region.count < 7, (0xE0020...0xE007E).contains(scalars[next].value),
              let letter = Unicode.Scalar(scalars[next].value - 0xE0000) {
            region.append(letter)
            next += 1
        }
        guard next < scalars.endIndex, scalars[next] == "\u{E007F}", tagFlagRegions.contains(String(region)) else { return nil }
        return next + 1
    }

    /// Control, format and default-ignorable characters, and the blanks.
    private static func isRemoved(_ scalar: Unicode.Scalar) -> Bool {
        let properties = scalar.properties
        return properties.generalCategory == .control || properties.generalCategory == .format
            || properties.isDefaultIgnorableCodePoint || blanks.contains(scalar)
    }

    private static func isMark(_ scalar: Unicode.Scalar) -> Bool {
        switch scalar.properties.generalCategory {
        case .nonspacingMark, .spacingMark, .enclosingMark: true
        default: false
        }
    }

    /// A character that draws on its own: not a space, joiner, mark or removed character.
    private static func isVisible(_ scalar: Unicode.Scalar) -> Bool {
        scalar != " " && !joiners.contains(scalar) && !isMark(scalar) && !isRemoved(scalar)
    }
}

/// What happened to the name a call asked for.
public enum SessionNameChange: Sendable, Equatable {
    /// The session had no name and now has this one.
    case named(SessionName)
    /// The session had another name, and now has this one.
    case renamed(from: String, to: SessionName)
    /// The session already had exactly this name.
    case unchanged(SessionName)
    /// Another session the menu lists already uses this name, ignoring case, so it was not applied.
    /// `current` is the name the caller's session keeps, nil when it has none.
    case inUse(SessionName, current: String?)
}

/// Names the caller's browser session. The session registry is the real implementation; the
/// tools see only this.
public protocol SessionNaming: Sendable {
    /// Gives the caller's session `name`, unless another session, attached or detached, already
    /// uses it. The check and the assignment are one step, so two sessions cannot take one name.
    func nameSession(_ name: SessionName, for caller: CallerIdentity) async throws(EngineError) -> SessionNameChange

    /// The caller's session name, nil while it has none.
    func sessionName(for caller: CallerIdentity) async throws(EngineError) -> String?
}

extension SessionNameChange {
    /// One or two sentences for the end of the tool's outcome line, in Offstage's voice.
    var sentence: String {
        switch self {
        case .named(let name):
            "Named this browser session \(Self.quoted(name.text)) in the Offstage menu.\(Self.shortenedNote(name))"
        case .renamed(let old, let name):
            "Renamed this browser session from \(Self.quoted(old)) to \(Self.quoted(name.text)).\(Self.shortenedNote(name))"
        case .unchanged(let name):
            "This browser session is already named \(Self.quoted(name.text)); session_name is only needed again to rename it."
        case .inUse(let name, let current):
            "The session name \(Self.quoted(name.text)) is already used by another Offstage session, so it was not applied"
                + (current.map { " and this session keeps the name \(Self.quoted($0))" } ?? " and this session has no name")
                + ". Choose a different name and set session_name again."
        }
    }

    /// The sentence for a `session_name` that sanitizing left empty.
    static let ignoredSentence =
        "The session_name was ignored: nothing visible was left once line breaks, control and invisible characters and extra spaces were removed."

    /// The sentence for a `session_name` the registry could not apply.
    static func notAppliedSentence(for error: EngineError) -> String {
        "The session_name was not applied (\(error.description))."
    }

    private static func shortenedNote(_ name: SessionName) -> String {
        name.wasShortened ? " It was cut to \(SessionName.maximumLength) characters." : ""
    }

    private static func quoted(_ text: String) -> String { "\"\(text)\"" }
}
