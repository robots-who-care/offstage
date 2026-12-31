import Foundation

/// How a fill enters its text (ofs-vhe.11; docs/architecture.md, "Text entry").
///
/// - `pasteStyle`: one insertion of the whole text. On the SPI route WebKit's text input (a click, then trusted `beforeinput`
///   and `input` of type `insertFromPaste`); on the script route WebKit's editing command `insertText`, run from Offstage's
///   private world (trusted `beforeinput` and `input` of type `insertText`, its own route label, `ActionRoute.scriptEditing`).
///   No key events, no `paste` event, no pasteboard.
/// - `perKey`: one key event sequence per character through the SPI key-press interaction (trusted `keydown`, `keypress`,
///   `beforeinput`, `input`, `keyup`), into the field the action targets. Only the 95 printable ASCII characters
///   (U+0020 to U+007E) can be typed so (measured: WebKit refuses every other character, Latin-1 letters included), so a
///   per-key fill of any other text is refused before anything is typed. The script route cannot type per key (synthetic key
///   events type nothing), so a per-key fill without the key-press interaction has no input route; nor has one into a field
///   inside a frame (WebKit's key press goes to the main frame's document, measured).
/// - `automatic` (the default): paste-style, except for a one-time-code target (`TextEntryReport.Target`), which is typed
///   per key; a paste-style entry whose value does not match is cleared and typed again per key once, when the text and the
///   route allow it.
public enum TextEntryMode: String, Sendable, Equatable, CaseIterable {
    case automatic
    case pasteStyle = "paste-style"
    case perKey = "per-key"
}

/// What a fill did to its field (ofs-vhe.11): how it entered the text, what it judged the target to be, and whether the field's
/// value, read back in Offstage's private world afterward, is what the fill should have produced. `ActionOutcome.textEntry`
/// carries it for a fill at a ref; a fill at a WebKit node id (dev tools and tests) has none.
public struct TextEntryReport: Sendable, Equatable {
    /// The entry the fill used.
    public enum Entry: String, Sendable, Equatable, CaseIterable {
        case pasteStyle = "paste-style"
        case perKey = "per-key"
        /// Paste-style first; its value did not match, so the field was cleared and the text typed per key.
        case pasteStyleThenPerKey = "paste-style then per-key"
    }

    /// What the fill judged its target to be, in Offstage's private world.
    public enum Target: Sendable, Equatable {
        /// An ordinary field: an input, a text area or editable content.
        case field
        /// One field with `autocomplete="one-time-code"` and a short text (at most `TextEntryRules.oneTimeCodeFieldLimit`
        /// characters): typed per key in automatic mode.
        case oneTimeCodeField
        /// One of at least 4 adjacent single-character inputs (`boxes` of them): typed per key from the first box, the page
        /// moving the focus from box to box as it does for a person.
        case oneTimeCodeGroup(boxes: Int)
    }

    /// Why a paste-style entry whose value did not match was not typed again per key (automatic mode).
    public enum NoRetry: String, Sendable, Equatable, CaseIterable {
        /// The text has a character the key press cannot type (outside printable ASCII), or a control character.
        case textNotTypeable = "the text has a character the key press cannot type"
        /// The key-press interaction is unavailable on this Mac.
        case keyPressUnavailable = "the key-press interaction is unavailable"
        /// The field is inside a frame: WebKit's key press goes to the main frame's document, so it cannot type there.
        case inFrame = "the field is inside a frame, where the key press does not reach"
        /// The fill ran on the script route, which has no key press: the input stays on one route.
        case notOnRoute = "the script route has no key press"
        /// The field's maxlength is shorter than the text: typing per key cannot do better than the paste did.
        case maxLength = "the field's maxlength is shorter than the text"
        /// A date, time, color or range field takes its value whole, never as keys.
        case fixedForm = "the field takes a value in a fixed form, not keys"
        /// The fill appends: emptying the field to type again would remove the value it already had.
        case appending = "the fill appends, and emptying the field would remove its old value"
        /// The fill asked for paste-style entry, which never retries per key.
        case pasteStyleAsked = "the fill asked for paste-style entry"
        /// The field could not be read back (the page replaced it, or left the document), so there was nothing to compare.
        case unreadable = "the field could not be read back"
    }

    /// The kind of field that took the text, as the private world judged it (ofs-vhe.19): the fill tool presses Enter to submit
    /// only in an `input`, where Enter submits the form; in a text area or editable content it would add a line break.
    public enum FieldKind: String, Sendable, Equatable, CaseIterable {
        /// An `<input>`: a text field, or one box of a one-time-code group.
        case input
        case textArea = "text area"
        /// Editable content: an editing host, or an element inside one.
        case editable = "editable content"
    }

    /// Why the field's value could not be read back after the input, so nothing was verified.
    public enum Unreadable: String, Sendable, Equatable, CaseIterable {
        /// A uid line the read's join did not reach: Offstage's private world cannot find the element, so it was filled by its
        /// WebKit node id alone.
        case unreachable = "the reader cannot reach the field"
        /// The element was gone by the read-back: the page replaced or removed it after the input (a framework re-rendering it).
        case replaced = "the page replaced or removed the field after the input"
        /// The frame's document had changed by the read-back: the page left it after the input (it navigated, perhaps
        /// submitting the form, as one-time-code widgets do after the last digit).
        case pageLeft = "the page left the document after the input (it navigated, perhaps submitting the form)"
    }

    /// Per-key typing that ended before the whole text went in, when the field could not be read back afterward (ofs-03s):
    /// the page moved the focus away and replaced the field, so neither the shown value nor a mismatch can say what it holds.
    public struct Stopped: Sendable, Equatable {
        /// The keys that went into the field (keys the key guard canceled left out).
        public let typed: Int
        /// The characters of the text.
        public let characters: Int

        public init(typed: Int, characters: Int) {
            self.typed = typed
            self.characters = characters
        }
    }

    public let entry: Entry
    public let target: Target
    /// How many entries the fill made: 2 when it cleared the field and typed again (`pasteStyleThenPerKey`, or a per-key fill
    /// typed a second time after a mismatch).
    public let attempts: Int
    /// The field's value matched what the fill should have produced: the text when replacing, the old value followed by the
    /// text when appending.
    public let verified: Bool
    /// For an ordinary fill whose final value differs: what the field shows. Always nil for a secret-carrying fill, which fails
    /// instead (`SecretActionFailure.notAccepted`), and when the value could not be read back (`unreadable`).
    public let mismatch: TextEntryMismatch?
    /// Why the fill did not type again per key after a paste-style mismatch; nil when it did, or did not need to.
    public let noRetry: NoRetry?
    /// Why the element's value could not be read back, when it could not, so nothing was verified (`verified` false, `mismatch`
    /// nil). Not an error: the text went in and nothing contradicts it, and a page that replaces the field or navigates right
    /// after the input has often accepted it (a one-time-code widget that submits itself). A secret-carrying fill says so in
    /// its fixed summary too (`ActionOutcome.unverifiedFillSummary`), so an agent never takes it for a verified fill.
    public let unreadable: Unreadable?
    /// The kind of field that took the text; for a uid line the read's join did not reach (`unreadable == .unreachable`), the
    /// kind the read itself gives (ofs-ci7). Nil for a field of no text kind (a date or color input), and when neither the
    /// private world nor the read could tell.
    public let fieldKind: FieldKind?
    /// With `unreadable`: the per-key typing had already stopped short of the text, so the field holds at most `typed` of its
    /// characters. Nil when every key went in, and whenever the value was read back (a short value read back is a mismatch).
    public let stopped: Stopped?

    public init(entry: Entry, target: Target = .field, attempts: Int = 1, verified: Bool, mismatch: TextEntryMismatch? = nil,
                noRetry: NoRetry? = nil, unreadable: Unreadable? = nil, fieldKind: FieldKind? = nil, stopped: Stopped? = nil) {
        self.entry = entry
        self.target = target
        self.attempts = attempts
        self.verified = verified
        self.mismatch = mismatch
        self.noRetry = noRetry
        self.unreadable = unreadable
        self.fieldKind = fieldKind
        self.stopped = stopped
    }

    /// Whether the field is known to hold less than the fill should have produced (ofs-03s): the typing stopped before the
    /// whole text went in (the focus left, the field could not be emptied, or `stopped`), or the value read back has fewer
    /// characters than it should (a maxlength, a page that dropped or stripped some). The fill tool does not submit after
    /// such a field: a form sent with a short value (a password missing a character, a cut address) is worse than one the
    /// agent submits knowingly. A field whose maxlength is shorter than the text counts too, deliberate or not: Offstage
    /// cannot tell a page that truncates by design from one that cuts a password, and the agent can press Enter itself. A longer or reformatted value (a mask's punctuation) is not short.
    public var isShort: Bool {
        if stopped != nil { return true }
        guard let mismatch else { return false }
        switch mismatch.cause {
        case .focusLeft, .notCleared: return true
        case .pageChanged, .maxLength: return mismatch.shownLength < mismatch.expectedLength
        }
    }
}

/// An ordinary fill's field ended with a different value from the one the fill should have produced (ofs-vhe.11). Not an
/// error: masks and formatters reformat values, and the agent decides. `shownValue` is page text: a tool shows it only inside
/// the reply's untrusted page block, never in Offstage's own lines.
public struct TextEntryMismatch: Sendable, Equatable {
    /// Why the value differs, as far as Offstage can tell.
    public enum Cause: Sendable, Equatable {
        /// The page reformatted, rejected or ignored some of the input (a mask, a formatter, a field that checks keys or
        /// refuses pastes).
        case pageChanged
        /// The field's maxlength kept the first `kept` characters.
        case maxLength(kept: Int)
        /// The page moved the focus out of the field (or its one-time-code group) after Offstage had sent it `afterKeys` keys,
        /// so the rest were not typed. Offstage checks the focus before each key, and while it types, its private world cancels
        /// any of its keys that reaches another element (the page moved the focus between the check and the key, or in its own
        /// keydown handler); `afterKeys` leaves those out.
        case focusLeft(afterKeys: Int)
        /// The field could not be emptied before typing per key (tried twice), so nothing was typed per key. For a group, the
        /// boxes emptied before the one that failed stay empty.
        case notCleared
    }

    /// What the field shows now: an input's or text area's value, editable content's text, or a group's boxes joined; cut to
    /// `shownLimit` characters. Page text.
    public let shownValue: String
    /// The characters in the whole shown value.
    public let shownLength: Int
    /// The characters in the value the fill should have produced.
    public let expectedLength: Int
    public let cause: Cause

    /// The most characters of the shown value an outcome carries.
    public static let shownLimit = 1_000

    public init(shownValue: String, shownLength: Int? = nil, expectedLength: Int, cause: Cause = .pageChanged) {
        self.shownLength = shownLength ?? shownValue.count
        self.shownValue = shownValue.count > Self.shownLimit ? String(shownValue.prefix(Self.shownLimit)) : shownValue
        self.expectedLength = expectedLength
        self.cause = cause
    }

    /// The same mismatch with its shown value passed through `redact`.
    public func redacted(by redact: (String) -> String) -> TextEntryMismatch {
        TextEntryMismatch(shownValue: redact(shownValue), shownLength: shownLength, expectedLength: expectedLength, cause: cause)
    }

    /// Why, in Offstage's words only (never the value).
    public var causeText: String {
        switch cause {
        case .pageChanged: "the page reformatted, rejected or ignored some of the input (a mask, a formatter, or a field that checks keys or refuses pastes)"
        case .maxLength(let kept): "the field's maxlength kept the first \(kept) character\(kept == 1 ? "" : "s")"
        case .focusLeft(let keys):
            "the page moved the focus out of the field after Offstage had sent it \(keys) key\(keys == 1 ? "" : "s"), so it typed no more "
                + "(it checks the focus before each key, and cancels a key of its own that reaches another element)"
        case .notCleared:
            "the field could not be emptied before typing per key, so nothing was typed per key (for a one-time-code group, "
                + "some boxes may already have been emptied)"
        }
    }
}

/// The rules text entry judges a text by (ofs-vhe.11), engine-neutral so tools and tests share them.
public enum TextEntryRules {
    /// The longest text an `autocomplete="one-time-code"` field is typed per key for in automatic mode.
    public static let oneTimeCodeFieldLimit = 12
    /// The fewest adjacent single-character inputs that make a one-time-code group.
    public static let groupMinimum = 4

    /// What a per-key request with text the key press cannot type fails with (`invalidRequest`), before anything is typed.
    public static let perKeyUnsupported = "per-key entry unsupported for this text"

    /// Whether the key press can type every character of `text`, one interaction each: only the printable ASCII characters
    /// U+0020 to U+007E (measured on macOS 27.3: WebKit's key press typed all 95 of them with US keyboard keys and codes, and
    /// refused all 96 Latin-1 characters from U+00A0 to U+00FF with nothing typed; a tab is refused and a line break presses
    /// Enter, which can submit a form, so control characters are left out too).
    public static func isTypeablePerKey(_ text: String) -> Bool {
        text.unicodeScalars.allSatisfy { $0.value >= 0x20 && $0.value <= 0x7E }
    }

    /// The `invalidRequest` for a per-key entry of `text` the key press cannot type: Offstage's words only, never the text.
    public static var perKeyRefusal: EngineError {
        .invalidRequest(perKeyUnsupported + ": the key press types only the printable ASCII characters (U+0020 to U+007E), and this text "
            + "has another character (an accented letter, a symbol, a line break or a tab), so nothing was typed; fill it paste-style instead")
    }
}
