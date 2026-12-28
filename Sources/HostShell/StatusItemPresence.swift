import Foundation

/// Whether the menubar icon is in the menu bar, as far as the app can tell without capturing the screen (ofs-ml8.18).
///
/// The HIG says not to count on the icon being there: a person can turn it off in System Settings (Menu Bar, "Allow in
/// the Menu Bar" on macOS 26 and later), and macOS hides icons when the bar is crowded. On macOS 27 the menu bar is drawn
/// by another process (MenuBarAgent), which lists one window per menu bar and none per item, so the window server cannot
/// say whether one item is drawn, and no public API reports the system's choice. What the app can read:
///
/// - `isVisible`: `NSStatusItem.isVisible`, which AppKit sets to false when the item is removed through its own
///   behaviours (and persists as `NSStatusItem Visible <autosave name>`). Documented; Offstage does not allow removal,
///   so it is expected to stay true.
/// - `isInMenubar`: the item's in-process window is visible, on a screen and at the status bar level (the facts the
///   shell report already gives). Expected false if AppKit takes the item's window down.
/// - `systemVisibility`: the Boolean AppKit stores in the app's own defaults under `NSStatusItem VisibleCC <autosave
///   name>` when the menu bar host tells the app to show or hide the item. An undocumented key, read only from the app's
///   own domain (no permission, no other app's data). Seen on macOS 27.3 (2026-12-28): the Input menu, turned off, had
///   it false in its own domain, and apps turned off with the per-app "Allow in the Menu Bar" switch had no such key,
///   so it is a hint for one way of hiding, not a complete answer.
///
/// Any of the three saying "hidden" makes the item hidden. "Shown" is therefore only "nothing says it is hidden": the
/// reopen path backs it with a second check, that the menu really begins tracking (`PersonWindowCoordinator`), and shows
/// the fallback window when it does not.
public struct StatusItemPresence: Sendable, Equatable, Codable {
    public let isVisible: Bool
    public let isInMenubar: Bool
    /// `NSStatusItem VisibleCC <autosave name>` in the app's defaults; nil when AppKit has not written it.
    public let systemVisibility: Bool?

    public init(isVisible: Bool, isInMenubar: Bool, systemVisibility: Bool?) {
        self.isVisible = isVisible
        self.isInMenubar = isInMenubar
        self.systemVisibility = systemVisibility
    }

    /// True when nothing the app can read says the icon is hidden.
    public var isShown: Bool { reasons.isEmpty }

    /// Why the icon counts as hidden; empty when it counts as shown.
    public var reasons: [String] {
        var reasons: [String] = []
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
        case isVisible, isInMenubar, systemVisibility, isShown, reasons
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        isVisible = try container.decode(Bool.self, forKey: .isVisible)
        isInMenubar = try container.decode(Bool.self, forKey: .isInMenubar)
        systemVisibility = try container.decodeIfPresent(Bool.self, forKey: .systemVisibility)
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(isVisible, forKey: .isVisible)
        try container.encode(isInMenubar, forKey: .isInMenubar)
        try container.encode(systemVisibility, forKey: .systemVisibility)
        try container.encode(isShown, forKey: .isShown)
        try container.encode(reasons, forKey: .reasons)
    }
}
