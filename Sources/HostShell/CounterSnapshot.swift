/// The counters that say whether Offstage stayed out of the user's way. Every steal counter must
/// stay 0 in a normal run; the e2e and dogfood harnesses read them and fail on any other value.
///
/// The `attributed_*` counters are the same events inside a person-initiated span (`AttributionScope.humanReveal`):
/// the person opened Offstage from Finder or Spotlight, or a window they asked for came forward (ofs-ml8.18). They are
/// reported, never judged, and stay 0 in every agent-driven run, where nothing is shown.
public struct CounterSnapshot: Sendable, Equatable, Codable {
    /// Times this process became the active app (`didBecomeActive`) outside a person-initiated span.
    public var activations = 0
    /// Times this process stopped being the active app (`didResignActive`) outside a person-initiated span. Offstage
    /// never becomes active on its own, so this stays 0 too; a resign without an activation would mean the app had
    /// been active without AppKit announcing it, as an app-global active-app override would make it (ofs-5uz.1).
    public var deactivations = 0
    /// Frontmost-app changes to Offstage itself, or to a process it is responsible for, outside a
    /// person-initiated span.
    public var frontmostChanges = 0
    /// Distinct Offstage windows seen visible on a display (not counting the status item and its
    /// menu, nor a window the person asked for). Polled every 100 ms while a scope is open and every second otherwise,
    /// and on each AppKit window update (`WindowWatcher`), so a flash shorter than that is missed unless AppKit saw it.
    public var ownWindowsOnDisplay = 0
    /// 10 ms samples that found the app active outside an input-injection window and outside a person-initiated span.
    public var activeOutsideInjection = 0
    /// Alert beeps swallowed by `AppKitPatches.suppressAlertBeeps()`.
    public var alertBeepsSuppressed = 0
    /// Activations inside a person-initiated span (or just before one opened, `HostCounters.personActionGrace`).
    public var attributedActivations = 0
    /// Resigns inside a person-initiated span: the person moved on, or Offstage gave activation back.
    public var attributedDeactivations = 0
    /// Frontmost changes to Offstage inside a person-initiated span (or just before one opened).
    public var attributedFrontmostChanges = 0
    /// Distinct windows the person asked for (the reopen fallback window, the first run) seen visible on a display.
    public var attributedWindowsOnDisplay = 0

    public init() {}

    /// True when nothing was counted.
    public var isAllZero: Bool { self == CounterSnapshot() }

    private enum CodingKeys: String, CodingKey {
        case activations, deactivations
        case frontmostChanges = "frontmost_changes"
        case ownWindowsOnDisplay = "own_windows_on_display"
        case activeOutsideInjection = "active_outside_injection"
        case alertBeepsSuppressed = "alert_beeps_suppressed"
        case attributedActivations = "attributed_activations"
        case attributedDeactivations = "attributed_deactivations"
        case attributedFrontmostChanges = "attributed_frontmost_changes"
        case attributedWindowsOnDisplay = "attributed_windows_on_display"
    }

    /// Reads a snapshot written before a counter existed (a `last-run-counters.json` from an older build) with the
    /// missing counters at 0.
    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        func value(_ key: CodingKeys) throws -> Int { try container.decodeIfPresent(Int.self, forKey: key) ?? 0 }
        activations = try value(.activations)
        deactivations = try value(.deactivations)
        frontmostChanges = try value(.frontmostChanges)
        ownWindowsOnDisplay = try value(.ownWindowsOnDisplay)
        activeOutsideInjection = try value(.activeOutsideInjection)
        alertBeepsSuppressed = try value(.alertBeepsSuppressed)
        attributedActivations = try value(.attributedActivations)
        attributedDeactivations = try value(.attributedDeactivations)
        attributedFrontmostChanges = try value(.attributedFrontmostChanges)
        attributedWindowsOnDisplay = try value(.attributedWindowsOnDisplay)
    }
}
