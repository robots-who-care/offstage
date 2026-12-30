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

/// What a session does with its pages' clipboard writes (ofs-vhe.32, ofs-ml8.14; docs/architecture.md, "Clipboard").
public enum ClipboardPolicy: String, Sendable, Equatable, CaseIterable {
    /// Writes stay on Offstage's private pasteboard and go to the agent as page content (docs/decisions.md, the clipboard
    /// ruling). Every hidden session's policy, and every session's outside a reveal.
    case captureForAgent
    /// The session is shown to the person in a reveal window, so its writes are the person's, as in any browser: a write
    /// attributed to this session alone goes to the system clipboard (the person's copy or cut, a page's copy button
    /// they clicked), and no write it may have made is ever given to an agent. Only the engine's reveal sets it, and its
    /// end sets `captureForAgent` again; writes made shortly after (while a gesture the person gave could still run in
    /// page code) stay private, given to no one.
    case personClipboard
}

/// What a session's pages get when they ask to read the clipboard with `navigator.clipboard.read` or `readText` (ofs-vhe.34,
/// ofs-ml8.14; docs/architecture.md, "DOM paste"), beside `ClipboardPolicy`.
public enum ClipboardReadPolicy: String, Sendable, Equatable, CaseIterable {
    /// Every DOM paste request is refused before WebKit can build its native Paste menu, and the page's read rejects with
    /// `NotAllowedError`. Every hidden session's policy.
    case refuse
    /// The session is shown to the person in a reveal window: WebKit's Paste menu is shown to them at the pointer, and if
    /// they choose Paste the page reads their clipboard, lent for that read only. Only the engine's reveal sets it.
    ///
    /// The gate's backstop refuses every context menu that has no view, process-wide (`DOMPasteRefusal.refusesMenu`),
    /// because WebKit passes no view for a windowless web view. WebKit's Paste menu for a revealed page carries its window's
    /// content view, so it passes. Any other menu shown to a person must also be popped up against a view.
    case showToPerson
}

/// Per-session clipboard policy. Its own protocol, like `SessionAudioControl`, so engines without pages are unaffected.
/// The policies follow the person's reveal of a session (ofs-ml8.14), which only the engine's reveal starts and ends; an
/// engine refuses any other change.
public protocol SessionClipboardControl: BrowserEngine {
    func setClipboardPolicy(_ policy: ClipboardPolicy, for session: SessionID) async throws(EngineError)
    func clipboardPolicy(of session: SessionID) async throws(EngineError) -> ClipboardPolicy
    func clipboardReadPolicy(of session: SessionID) async throws(EngineError) -> ClipboardReadPolicy
}
