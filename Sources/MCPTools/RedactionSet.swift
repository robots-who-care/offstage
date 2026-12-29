import Foundation

/// The secrets that must never leave the app in a response: resolved credentials, one-time codes
/// and tokens. One set serves the whole process, and `ResponseContract` passes every outgoing
/// frame through it, whichever tool produced the frame.
///
/// It is empty until M4 starts registering credential values (ofs-57v.6), but the wiring is
/// already in place so no tool can bypass it later.
public final class RedactionSet: @unchecked Sendable {
    /// What replaces a secret in a response.
    public static let replacement = "[redacted]"

    /// The set the app uses.
    public static let shared = RedactionSet()

    private let lock = NSLock()
    private var secrets: [String] = []
    /// The set this one extends: everything it holds, now and later, is redacted too (`init(adding:to:)`).
    private let base: RedactionSet?

    public init() {
        base = nil
    }

    /// A set that redacts `secrets` as well as every value `base` holds, now and later. A call's own secrets (a fill's, a
    /// steps call's) do not use one: they go through `CallSecretRedaction`, which leaves Offstage's structural text alone.
    public init(adding secrets: [String], to base: RedactionSet) {
        self.base = base
        for secret in secrets { register(secret) }
    }

    /// Adds a value to redact. Empty values are ignored: replacing "" would corrupt every string.
    public func register(_ secret: String) {
        guard !secret.isEmpty else { return }
        lock.withLock {
            guard !secrets.contains(secret) else { return }
            secrets.append(secret)
            // Longest first, so a secret that contains another is replaced whole.
            secrets.sort { $0.count > $1.count }
        }
    }

    /// Forgets every value registered here; a set this one extends keeps its own. For tests and for ending a credential's
    /// lifetime.
    public func removeAll() {
        lock.withLock { secrets.removeAll() }
    }

    /// True when nothing is registered, here or in the set this one extends.
    public var isEmpty: Bool { lock.withLock { secrets.isEmpty } && base?.isEmpty != false }

    /// `text` with every registered value replaced, the extended set's included, longest first across both.
    public func redact(_ text: String) -> String {
        var current = lock.withLock { secrets }
        if let base { current = (current + base.values).sorted { $0.count > $1.count } }
        return current.reduce(text) { $0.replacingOccurrences(of: $1, with: Self.replacement) }
    }

    /// Every value this set and the sets it extends hold.
    private var values: [String] {
        lock.withLock { secrets } + (base?.values ?? [])
    }
}
