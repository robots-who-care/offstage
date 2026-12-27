import AppKit
import Foundation

/// WebKit's automatic text substitutions, off for every web view of this process (ofs-vhe.11).
///
/// WebKit applies the Mac's "smart quotes and dashes", text replacement and spelling correction settings to typed text in
/// web views (its text checker reads them from the app's defaults, falling back to the system's `NSSpellChecker`
/// settings). Text typed per key through the interaction SPI is typed text, so on a Mac with smart quotes on, `"` arrived
/// as `”` and `'` as `’` (measured on macOS 27.3: a per-key fill of the printable ASCII characters read back with both
/// changed), `--` can become a dash, and the user's own text replacements could expand inside what the agent types. Paste-
/// style entry is not substituted. So Offstage switches all four off for its own process, without touching the user's
/// settings: it registers `false` for WebKit's defaults keys in this process's registration domain (nothing is written to
/// any defaults file), before the first web view, and posts AppKit's public change notifications for each setting in this
/// process, which make a text checker that has already started read them again.
///
/// The keys are WebKit's undocumented defaults names, kept here with the other private details; the public fallback is
/// that nothing changes (the Mac's own settings apply), which `isDisabled` reports.
@MainActor
public enum TextSubstitution {
    /// WebKit's defaults keys for the substitutions that change typed text.
    static let keys = [
        "WebAutomaticQuoteSubstitutionEnabled",
        "WebAutomaticDashSubstitutionEnabled",
        "WebAutomaticTextReplacementEnabled",
        "WebAutomaticSpellingCorrectionEnabled",
    ]

    private static var done = false

    /// Switches the substitutions off for this process; idempotent. Call before the first web view.
    public static func disableForProcess() {
        guard !done else { return }
        done = true
        UserDefaults.standard.register(defaults: Dictionary(uniqueKeysWithValues: keys.map { ($0, false) }))
        for name in [NSSpellChecker.didChangeAutomaticQuoteSubstitutionNotification, NSSpellChecker.didChangeAutomaticDashSubstitutionNotification,
                     NSSpellChecker.didChangeAutomaticTextReplacementNotification, NSSpellChecker.didChangeAutomaticSpellingCorrectionNotification] {
            NotificationCenter.default.post(name: name, object: nil)
        }
    }

    /// Whether this process's defaults have every substitution off (none of them set on in the app's own domain).
    public static var isDisabled: Bool {
        keys.allSatisfy { UserDefaults.standard.object(forKey: $0) as? Bool == false }
    }
}
