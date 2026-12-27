/// The counters that say whether Offstage stayed out of the user's way. Every one must stay 0 in
/// a normal run; the e2e and dogfood harnesses read them and fail on any other value.
public struct CounterSnapshot: Sendable, Equatable, Codable {
    /// Times this process became the active app (`didBecomeActive`).
    public var activations = 0
    /// Times this process stopped being the active app (`didResignActive`). Offstage never becomes active, so this
    /// stays 0 too; a resign without an activation would mean the app had been active without AppKit announcing it, as
    /// an app-global active-app override would make it (ofs-5uz.1).
    public var deactivations = 0
    /// Frontmost-app changes while an agent action was running, or to Offstage itself, outside a
    /// human reveal. A 1Password or permission prompt shows up here.
    public var frontmostChanges = 0
    /// Distinct Offstage windows seen visible on a display (not counting the status item and its
    /// menu). Polled every 100 ms while a scope is open and every second otherwise, and on each
    /// AppKit window update (`WindowWatcher`), so a flash shorter than that is missed unless AppKit saw it.
    public var ownWindowsOnDisplay = 0
    /// 10 ms samples that found the app active outside an input-injection window.
    public var activeOutsideInjection = 0
    /// Alert beeps swallowed by `AppKitPatches.suppressAlertBeeps()`.
    public var alertBeepsSuppressed = 0

    public init() {}

    /// True when nothing was counted.
    public var isAllZero: Bool { self == CounterSnapshot() }

    private enum CodingKeys: String, CodingKey {
        case activations, deactivations
        case frontmostChanges = "frontmost_changes"
        case ownWindowsOnDisplay = "own_windows_on_display"
        case activeOutsideInjection = "active_outside_injection"
        case alertBeepsSuppressed = "alert_beeps_suppressed"
    }
}
