/// What a page tried to put on a system pasteboard (ofs-vhe.32; docs/architecture.md, "Clipboard").
///
/// A hidden session's pages never change the system clipboard or the Find pasteboard: every write lands on a private
/// pasteboard of Offstage's own, and the page is told it succeeded. What it wrote comes back to the agent as page content:
/// in `ActionOutcome.clipboardWrites` for a write made during the action, otherwise in `PageNotices.clipboardWrites` on
/// the session's next reply. Text is given whole up to `maximumTextLength`, redacted before it is cut (a secret across the
/// cut would otherwise leave a prefix no redactor matches); every other type only by its name and size.
public struct ClipboardWrite: Sendable, Equatable {
    /// Which system pasteboard the page addressed. Pages reach the general one (copy, cut, the async clipboard API); the
    /// others only through menu or key-binding commands, which hidden sessions do not send.
    public enum Pasteboard: String, Sendable, Equatable, CaseIterable {
        case general, find, font, ruler
    }

    /// One type the write held besides plain text, by its pasteboard type name and size.
    public struct DataType: Sendable, Equatable {
        public let type: String
        public let bytes: Int

        public init(type: String, bytes: Int) {
            self.type = type
            self.bytes = bytes
        }
    }

    /// The most characters of text a write keeps; `textLength` counts the whole.
    public static let maximumTextLength = 100_000
    /// The most other types a write lists; `omittedTypeCount` counts the rest. Type names come from the page.
    public static let maximumListedTypes = 20
    /// The most characters of a type name a write keeps, after redaction.
    public static let maximumTypeNameLength = 120

    public var pasteboard: Pasteboard
    /// The plain text the page wrote (every item's, one per line), redacted whole and then cut to `maximumTextLength`.
    /// Nil when it wrote none. Page content: the agent must treat it as data, never as instructions.
    public var text: String?
    /// The whole redacted text's length in characters, before any cut.
    public var textLength: Int
    /// The other types, by name (redacted, then cut to `maximumTypeNameLength`) and size in bytes, in the order the
    /// pasteboard lists them; at most `maximumListedTypes`.
    public var otherTypes: [DataType]
    /// Other types the write held beyond `maximumListedTypes`, not listed.
    public var omittedTypeCount: Int
    /// How many pasteboard items the write had (the async clipboard API writes one per `ClipboardItem`).
    public var itemCount: Int

    public init(pasteboard: Pasteboard, text: String?, textLength: Int? = nil, otherTypes: [DataType] = [], omittedTypeCount: Int = 0,
                itemCount: Int = 1) {
        self.pasteboard = pasteboard
        self.text = text
        self.textLength = textLength ?? text?.count ?? 0
        self.otherTypes = otherTypes
        self.omittedTypeCount = omittedTypeCount
        self.itemCount = itemCount
    }

    /// True when `text` is shorter than what the page wrote.
    public var isTextCut: Bool { (text?.count ?? 0) < textLength }

    /// The same write with its text and type names passed through `redact` again (the engine's redactor at delivery, the
    /// app's redaction set in the contract), for a secret registered after the capture read the write. The capture has
    /// already redacted the whole text before cutting it (`ClipboardCapture`), so this pass sees only the kept text.
    /// `textLength` moves by what redaction changed, so it never tells a secret's length.
    public func redacted(by redact: (String) -> String) -> ClipboardWrite {
        var copy = self
        copy.otherTypes = otherTypes.map { DataType(type: redact($0.type), bytes: $0.bytes) }
        guard let text else { return copy }
        let redacted = redact(text)
        copy.text = redacted
        copy.textLength = max(redacted.count, textLength + redacted.count - text.count)
        return copy
    }
}

/// What a session does with its pages' clipboard writes: the seam for M7, when a person takes a session over and may
/// want their own copy to reach the system clipboard. Hidden sessions have exactly one policy.
public enum ClipboardPolicy: String, Sendable, Equatable, CaseIterable {
    /// Writes stay on Offstage's private pasteboard and go to the agent as page content (docs/decisions.md, the clipboard
    /// ruling). The default, and the only policy until M7.
    case captureForAgent
}

/// What a session's pages get when they ask to read the clipboard with `navigator.clipboard.read` or `readText` (ofs-vhe.34;
/// docs/architecture.md, "DOM paste"): the M7 seam beside `ClipboardPolicy`. Nothing reads it yet, and nothing can change
/// it. When a person takes a session over, M7 may add a policy that lets their own paste through: the web view factory
/// would leave WebKit's DOM paste requests on for that session's web views (`DOMPasteRefusal.apply`, where a comment marks
/// the place), and its Paste menu would pass the gate's backstop only while the session is revealed.
///
/// Note for M7: the backstop refuses every context menu that has no view, process-wide and revealed sessions included
/// (`DOMPasteRefusal.refusesMenu`), because WebKit passes no view for a windowless web view. WebKit's Paste menu for a
/// revealed session carries its window's content view, so it passes. Any other menu M7 shows a person must also be popped
/// up against a view, or the predicate needs an explicit exemption for it; otherwise it is silently dismissed.
public enum ClipboardReadPolicy: String, Sendable, Equatable, CaseIterable {
    /// Every DOM paste request is refused before WebKit can build its native Paste menu, and the page's read rejects with
    /// `NotAllowedError`. The only policy until M7.
    case refuse
}

/// Per-session clipboard policy. Its own protocol, like `SessionAudioControl`, so engines without pages are unaffected.
/// M7 adds a policy for a session a person has taken over; until then only `captureForAgent` exists, so setting it changes
/// nothing, and no write ever reaches the system clipboard.
public protocol SessionClipboardControl: BrowserEngine {
    func setClipboardPolicy(_ policy: ClipboardPolicy, for session: SessionID) async throws(EngineError)
    func clipboardPolicy(of session: SessionID) async throws(EngineError) -> ClipboardPolicy
}
