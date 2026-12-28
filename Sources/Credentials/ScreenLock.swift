import CoreGraphics

/// Tells whether the Mac's screen is locked, so a provider can fail at once instead of calling a password manager
/// that will not answer (spike 4: a read started 47 s after a screen lock never returned).
public protocol ScreenLockChecking: Sendable {
    func isScreenLocked() -> Bool
}

/// The login session's lock state, from `CGSessionCopyCurrentDictionary` (public CoreGraphics API, `CGSession.h`).
///
/// - Locked: the dictionary's `CGSSessionScreenIsLocked` is true (the key is present, and true, only while the screen
///   is locked), or the session is not on the console (`kCGSSessionOnConsoleKey` false: another user is switched in,
///   and this user's screen needs a password to come back).
/// - The lock key is not declared in a public header. It is a dictionary key, not a symbol, so there is nothing for
///   SPIGuard to look up (and nothing in OffstageSPI.h); `offstage-capture-check` reads the same key. If a macOS
///   release dropped or renamed it, this would read "unlocked", and the provider's per-call deadline still bounds
///   every call: the check is the fast path, the deadline the guarantee.
/// - No dictionary (no window-server session at all) reads as unlocked for the same reason.
public struct SessionScreenLock: ScreenLockChecking {
    /// The dictionary keys, as CoreGraphics spells them. `kCGSessionOnConsoleKey` is a C macro, so its string is
    /// written out here, as offstage-capture-check does.
    static let lockedKey = "CGSSessionScreenIsLocked"
    static let onConsoleKey = "kCGSSessionOnConsoleKey"

    public init() {}

    public func isScreenLocked() -> Bool {
        guard let session = CGSessionCopyCurrentDictionary() as? [String: Any] else { return false }
        return Self.isLocked(session: session)
    }

    /// The decision on a session dictionary (separate for tests).
    static func isLocked(session: [String: Any]) -> Bool {
        if (session[lockedKey] as? Bool) == true { return true }
        if (session[onConsoleKey] as? Bool) == false { return true }
        return false
    }
}
