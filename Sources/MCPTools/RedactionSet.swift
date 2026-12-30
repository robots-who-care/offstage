import Foundation

/// The secrets that must never leave the app in a response: resolved credentials, one-time codes
/// and tokens. One set serves the whole process, and `ResponseContract` passes every outgoing
/// frame through it, whichever tool produced the frame and whichever session asked.
///
/// The app's credential provider registers every value it resolves here before handing it to the caller (ofs-57v.6,
/// `Credentials.RegisteringCredentialProvider`, wired in the app's `AppCredentials`), with every spelling a page or an
/// address may give it (`registerResolved`). How long a value stays:
///
/// - **A password: for the life of the process.** Nothing takes it out. Once filled, it may sit in a page's
///   memory, a form the browser restores from its back-forward cache, a page that echoes it later, or a session that has
///   not read it yet; none of that ends at a known time, and the value stays valid. The set lives in memory only, so it
///   ends with the process.
/// - **A username: not registered.** The agent sees it in a candidate list anyway, and a short or common one would turn
///   unrelated text into the placeholder; the call that fills it hides it in its own reply (`RegisteringCredentialProvider`).
/// - **A one-time code: for its retention** (`RegisteringCredentialProvider.oneTimeCodeRetention`, two periods plus 30 s),
///   then it leaves the set. A code no server takes any more is no secret, and six digits kept forever would turn
///   unrelated numbers in later replies into the placeholder.
///
/// The registered strings are ordinary Swift strings, which cannot be zeroed: redaction needs the value itself, so a
/// resolved value's `SecretValue` buffer is zeroed when its last copy goes, but this copy lives as long as the entry.
public final class RedactionSet: @unchecked Sendable {
    /// What replaces a secret in a response.
    public static let replacement = "[redacted]"

    /// The set the app uses.
    public static let shared = RedactionSet()

    /// One registered value, and when it leaves the set (nil: never).
    private struct Entry {
        var text: String
        var expires: ContinuousClock.Instant?
    }

    private let lock = NSLock()
    private var entries: [Entry] = []
    /// The set this one extends: everything it holds, now and later, is redacted too (`init(adding:to:)`).
    private let base: RedactionSet?
    /// The time, for entries that leave the set (tests drive it).
    private let now: @Sendable () -> ContinuousClock.Instant

    public init(now: @escaping @Sendable () -> ContinuousClock.Instant = { ContinuousClock.now }) {
        base = nil
        self.now = now
    }

    /// A set that redacts `secrets` as well as every value `base` holds, now and later. A call's own secrets (a fill's, a
    /// steps call's) do not use one: they go through `CallSecretRedaction`, which leaves Offstage's structural text alone.
    public init(adding secrets: [String], to base: RedactionSet) {
        self.base = base
        now = base.now
        for secret in secrets { register(secret) }
    }

    /// Adds a value to redact for the life of this set. Empty values are ignored: replacing "" would corrupt every string.
    public func register(_ secret: String) {
        register(secret, keptFor: nil)
    }

    /// Adds a value that leaves the set `duration` from now, or never when `duration` is nil. A value registered again keeps
    /// the later of its two ends (never wins). Empty values are ignored.
    public func register(_ secret: String, keptFor duration: Duration?) {
        guard !secret.isEmpty else { return }
        let expires = duration.map { now() + $0 }
        lock.withLock {
            if let index = entries.firstIndex(where: { $0.text == secret }) {
                guard let current = entries[index].expires else { return }
                entries[index].expires = expires.map { max($0, current) }
                return
            }
            entries.append(Entry(text: secret, expires: expires))
        }
    }

    /// Registers a value a credential provider resolved (ofs-57v.6), and every spelling a page, an address or a quoted
    /// span may give it (`ToolReply.spellings(of:)`: percent-encoded, form-encoded, HTML-escaped, JSON-escaped), each kept
    /// for `duration` (nil: for the life of the set).
    public func registerResolved(_ value: String, keptFor duration: Duration?) {
        for spelling in ToolReply.spellings(of: value) { register(spelling, keptFor: duration) }
    }

    /// Forgets every value registered here; a set this one extends keeps its own. For tests.
    public func removeAll() {
        lock.withLock { entries.removeAll() }
    }

    /// True when nothing is registered, here or in the set this one extends (values whose time has passed count as gone).
    public var isEmpty: Bool { current.isEmpty && base?.isEmpty != false }

    /// How many values (spellings counted apart) this set holds now, not counting the set it extends.
    public var count: Int { current.count }

    /// `text` with every registered value replaced, the extended set's included. Every occurrence of every value is found
    /// in the original text first, overlapping occurrences are merged into one span, and each span is replaced once, so
    /// a value that overlaps another leaves no part of either behind, and a value that happens to occur in the
    /// placeholder never rewrites it. Matching is Foundation's default comparison, as
    /// `replacingOccurrences(of:with:)` uses, so canonically equivalent spellings match too.
    public func redact(_ text: String) -> String {
        let values = self.values
        guard !values.isEmpty, !text.isEmpty else { return text }
        var spans: [Range<String.Index>] = []
        for value in values {
            var start = text.startIndex
            while start < text.endIndex, let found = text.range(of: value, range: start..<text.endIndex) {
                spans.append(found)
                start = found.upperBound > found.lowerBound ? found.upperBound : text.index(after: found.lowerBound)
            }
        }
        guard !spans.isEmpty else { return text }
        spans.sort { $0.lowerBound < $1.lowerBound }
        var merged: [Range<String.Index>] = []
        for span in spans {
            if let last = merged.last, span.lowerBound < last.upperBound {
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

    /// The values this set holds now, expired entries dropped as they are found.
    private var current: [String] {
        let moment = now()
        return lock.withLock {
            entries.removeAll { $0.expires.map { $0 <= moment } ?? false }
            return entries.map(\.text)
        }
    }

    /// Every value this set and the sets it extends hold now.
    private var values: [String] {
        current + (base?.values ?? [])
    }
}
