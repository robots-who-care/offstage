import AppKit
import ObjectiveC
import Synchronization

/// The AppKit side of Offstage's method replacements: the beep suppression. It changes AppKit methods, so it lives
/// here, behind one guard. (The scoped `_isActiveApp` override that ofs-5uz.1 installed here was inert and is gone,
/// ofs-5uz.27; see `InjectionScope`.)
@MainActor
public enum AppKitPatches {
    /// Silences the system alert beep for the whole process. Hidden sessions must never make a
    /// sound (docs/decisions.md, "Background sessions make no sound"). `NSBeep` is a C function
    /// that cannot be replaced, so each AppKit path that calls it is replaced instead:
    ///
    /// - `-[NSResponder noResponderFor:]`, where a key event that nothing handles ends;
    /// - `-[NSResponder doCommandBySelector:]`, which beeps when no responder performs the command;
    /// - `-[NSResponder interpretKeyEvents:]` on a receiver that is not a text input client;
    /// - `-[NSApplication sendEvent:]` for a key event with no window, or for a parked host window
    ///   that is not key (`SilentKeyWindow`), which WebKit re-sends when a page leaves a key
    ///   unhandled and which can only beep.
    ///
    /// All four are public API; only the replacements are unusual. Each swallowed beep is counted
    /// in `suppressedBeepCount`, and per web view in `BeepAttribution` where the receiver is a
    /// view. Idempotent. Installs nothing after `withholdAlertBeepSuppression()` (the silence check's control).
    ///
    /// - Returns: the replaced methods, as "Class.selector".
    @discardableResult
    public static func suppressAlertBeeps() -> [String] {
        if let installed = beepSuppressedMethods { return installed }
        if isSuppressionWithheld { return [] }
        let replaced = replaceNoResponderFor() + replaceDoCommand() + replaceInterpretKeyEvents() + replaceWindowlessKeySend()
        beepSuppressedMethods = replaced
        return replaced
    }

    /// True once `suppressAlertBeeps()` has replaced at least one method in this process.
    public static var isSuppressingAlertBeeps: Bool {
        beepSuppressedMethods?.isEmpty == false
    }

    /// For the control run of the silence check only (`offstage-silence-check --no-suppression`, scripts/test-silence.zsh):
    /// every later `suppressAlertBeeps()` in this process installs nothing. `WebViewFactory` installs the suppression with
    /// the first web view it makes, so without this the control was suppressed from its first tab and counted no alert
    /// (ofs-285.13). Refused (false) once the suppression is installed: a process that has it keeps it. The product never
    /// calls this. The checker calls it only after proving that the sound interposer is loaded in its own process, so the
    /// alerts the control asks for are counted there and never played.
    @_spi(SilenceControl)
    public static func withholdAlertBeepSuppression() -> Bool {
        guard beepSuppressedMethods == nil else { return false }
        isSuppressionWithheld = true
        return true
    }

    /// How many alert beeps the replacements have swallowed since launch. Readable from any thread,
    /// because the responder chain may run off the end on a thread that is not the main one.
    public nonisolated static var suppressedBeepCount: Int {
        suppressedBeepTally.withLock { $0 }
    }

    nonisolated static let suppressedBeepTally = Mutex(0)
    private static var beepSuppressedMethods: [String]?
    private static var isSuppressionWithheld = false

    static func definesOwnMethod(_ cls: AnyClass, _ selector: Selector) -> Bool {
        var count: UInt32 = 0
        guard let methods = class_copyMethodList(cls, &count) else { return false }
        defer { free(methods) }
        return (0..<Int(count)).contains { method_getName(methods[$0]) == selector }
    }
}

/// Presence-only private API: symbols Offstage checks for but never calls.
@MainActor
public enum SPIPresenceChecks {
    /// True when WebKit still exposes `_activePopupButtonCell`, its handle on an open `<select>`
    /// popup. It returns a C++ object, so it is never called; its absence means WebKit changed
    /// how it tracks native popups, which the select-safety code must re-check.
    public static var hasPopupTrackingHook: Bool {
        SPIRegistry.isUsable(.popupTracking)
    }
}
