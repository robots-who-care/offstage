import Foundation

/// Whether the menubar icon is in the menu bar, as far as the app can tell without capturing the screen (ofs-ml8.18).
///
/// The HIG says not to count on the icon being there. A person can turn an app's item off in System Settings: on macOS
/// 27.3 the Menu Bar pane's Menu Bar Controls… button opens a sheet of apps with switches, described with the same
/// string System Settings keeps for the "Allow in the Menu Bar" section of macOS 26 ("Turning off a menu bar item will
/// prevent it from ever appearing in the menu bar"). An app is listed there only once the menu bar host tracks it, and a
/// dev-signed build was not listed at the sitting of 2026-12-29 (ofs-wfs). macOS also hides items when the bar is
/// crowded, behind an arrow that shows them again. On macOS 27 the menu bar is drawn by another process (MenuBarAgent),
/// which lists one window per menu bar and none per item, so the window server cannot say whether one item is drawn, and
/// no public API reports the system's choice. What the app can read:
///
/// - `isVisible`: `NSStatusItem.isVisible`, which AppKit sets to false when the item is removed through its own
///   behaviours (and persists as `NSStatusItem Visible <autosave name>`). Documented; Offstage does not allow removal,
///   so it is expected to stay true.
/// - `isInMenubar`: the item's in-process window is visible, on a screen and at the status bar level (the facts the
///   shell report already gives). Expected false if AppKit takes the item's window down.
/// - `systemVisibility`: the Boolean AppKit stores in the app's own defaults under `NSStatusItem VisibleCC <autosave
///   name>` when the menu bar host tells the app to show or hide the item. An undocumented key, read only from the app's
///   own domain (no permission, no other app's data). Seen on macOS 27.3 (2026-12-28): the Input menu, turned off, had
///   it false in its own domain, and apps turned off with their per-app switch had no such key, so it is a hint for one
///   way of hiding, not a complete answer.
///
/// Any of the three saying "hidden" makes the item hidden. "Shown" is therefore only "nothing says it is hidden": the
/// reopen path backs it with a second check, that the menu really begins tracking (`PersonWindowCoordinator`), and shows
/// the fallback window when it does not.
///
/// `forcedHidden` is the dev switch's mark (`StatusItemDevSwitch`, ofs-wfs): a presence the switch counts as hidden
/// whatever the three say. The app's own readings never set it.
public struct StatusItemPresence: Sendable, Equatable, Codable {
    public let isVisible: Bool
    public let isInMenubar: Bool
    /// `NSStatusItem VisibleCC <autosave name>` in the app's defaults; nil when AppKit has not written it.
    public let systemVisibility: Bool?
    /// True when the dev switch counts the item as hidden (`StatusItemDevSwitch`); false in every reading of the app's own.
    public let forcedHidden: Bool

    public init(isVisible: Bool, isInMenubar: Bool, systemVisibility: Bool?, forcedHidden: Bool = false) {
        self.isVisible = isVisible
        self.isInMenubar = isInMenubar
        self.systemVisibility = systemVisibility
        self.forcedHidden = forcedHidden
    }

    /// The same readings, counted as hidden by the dev switch.
    public func forcedToHidden() -> StatusItemPresence {
        StatusItemPresence(isVisible: isVisible, isInMenubar: isInMenubar, systemVisibility: systemVisibility, forcedHidden: true)
    }

    /// True when nothing the app can read says the icon is hidden.
    public var isShown: Bool { reasons.isEmpty }

    /// Why the icon counts as hidden; empty when it counts as shown.
    public var reasons: [String] {
        var reasons: [String] = []
        if forcedHidden { reasons.append(StatusItemDevSwitch.forcedReason) }
        if !isVisible { reasons.append("the status item is not visible") }
        if !isInMenubar { reasons.append("the status item's window is not on a screen at the status bar level") }
        if systemVisibility == false { reasons.append("the menu bar hid the item (NSStatusItem VisibleCC is false)") }
        return reasons
    }

    /// The defaults key AppKit keeps the menu bar host's choice under, for an item with `autosaveName`.
    public static func systemVisibilityKey(autosaveName: String) -> String {
        "NSStatusItem VisibleCC \(autosaveName)"
    }

    /// Reads the menu bar host's choice through `lookup` (the app passes `UserDefaults.standard.object(forKey:)`;
    /// tests pass a dictionary). Nil when the key is missing or not a Boolean.
    public static func systemVisibility(autosaveName: String, lookup: (String) -> Any?) -> Bool? {
        switch lookup(systemVisibilityKey(autosaveName: autosaveName)) {
        case let value as Bool: value
        case let value as NSNumber: value.boolValue
        default: nil
        }
    }

    private enum CodingKeys: String, CodingKey {
        case isVisible, isInMenubar, systemVisibility, forcedHidden, isShown, reasons
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        isVisible = try container.decode(Bool.self, forKey: .isVisible)
        isInMenubar = try container.decode(Bool.self, forKey: .isInMenubar)
        systemVisibility = try container.decodeIfPresent(Bool.self, forKey: .systemVisibility)
        forcedHidden = try container.decodeIfPresent(Bool.self, forKey: .forcedHidden) ?? false
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(isVisible, forKey: .isVisible)
        try container.encode(isInMenubar, forKey: .isInMenubar)
        try container.encode(systemVisibility, forKey: .systemVisibility)
        // Only a forced presence carries the mark, so the shell report's reading keeps its keys.
        if forcedHidden { try container.encode(forcedHidden, forKey: .forcedHidden) }
        try container.encode(isShown, forKey: .isShown)
        try container.encode(reasons, forKey: .reasons)
    }
}

/// The dev switch behind `offstage-mcp --dev-status-item hidden|auto|status` (ofs-wfs): it makes the reopen count the
/// menubar icon as hidden, so a sitting or a test can see the fallback window without hiding the icon. macOS 27 gives
/// no way to hide it for a check: a dev-signed build is not listed under Menu Bar Controls…, and Offstage does not allow
/// ⌘-dragging its item off the bar.
///
/// In memory only: a relaunch is back to `auto`, and it changes no system setting, no defaults key and nothing of the
/// person's. Only the dev hook sets it (`HostShell.setStatusItemDevSwitch`, called from `AppHostCommands` in Apple
/// Development builds only). The real icon is untouched: it stays in the menu bar, and a click on it opens the menu as
/// always.
@MainActor
public final class StatusItemDevSwitch {
    /// What the switch does to the reopen's reading.
    public enum Mode: String, Sendable, CaseIterable {
        /// The app's own reading, unchanged.
        case auto
        /// Counted as hidden, whatever the app reads.
        case hidden
    }

    /// The first reason a forced presence gives, for the log and `status`.
    public nonisolated static let forcedReason = "counted as hidden by the dev switch (offstage-mcp --dev-status-item hidden)"

    public private(set) var mode = Mode.auto
    private let log: @MainActor (String) -> Void

    /// `log` hears one line per change.
    public init(log: @escaping @MainActor (String) -> Void = { _ in }) {
        self.log = log
    }

    /// Sets the mode and returns whether it changed. `real` is the app's own reading now, for the log line.
    @discardableResult
    func set(_ newMode: Mode, real: StatusItemPresence?) -> Bool {
        guard newMode != mode else { return false }
        mode = newMode
        switch newMode {
        case .hidden:
            log("status item: counted as hidden by the dev switch from now on; a reopen shows the fallback window "
                + "(the app's own reading: \(Self.describe(real)))")
        case .auto:
            log("status item: the dev switch is off; a reopen follows the app's own reading again (\(Self.describe(real)))")
        }
        return true
    }

    /// What a reopen goes by: `real` itself in `auto`; in `hidden`, `real` marked as forced hidden. No status item (nil)
    /// stays nil, which a reopen already answers with the fallback window.
    public func applied(to real: StatusItemPresence?) -> StatusItemPresence? {
        switch mode {
        case .auto: real
        case .hidden: real?.forcedToHidden()
        }
    }

    /// "shown", or "hidden: <reasons>", for log lines.
    static func describe(_ presence: StatusItemPresence?) -> String {
        guard let presence else { return "hidden: there is no status item" }
        return presence.isShown ? "shown" : "hidden: " + presence.reasons.joined(separator: "; ")
    }
}
