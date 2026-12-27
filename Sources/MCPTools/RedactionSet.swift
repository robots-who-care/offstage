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

    public init() {}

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

    /// Forgets every value. For tests and for ending a credential's lifetime.
    public func removeAll() {
        lock.withLock { secrets.removeAll() }
    }

    /// True when nothing is registered.
    public var isEmpty: Bool { lock.withLock { secrets.isEmpty } }

    /// `text` with every registered value replaced.
    public func redact(_ text: String) -> String {
        let current = lock.withLock { secrets }
        return current.reduce(text) { $0.replacingOccurrences(of: $1, with: Self.replacement) }
    }
}
