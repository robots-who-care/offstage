import Foundation

/// The key grammar the press tool and the engine's key routes share (ofs-vhe.20; docs/architecture.md, "The press tool").
///
/// One press is one key or one chord:
/// - a named key (`namedKeys`), in any case (`enter` is Enter);
/// - one printable ASCII character (U+0020 to U+007E), a space included;
/// - a chord (`KeyChord`): one or more modifiers joined to one named key or printable character by `+` (`Meta+A`,
///   `Shift+Tab`, `Control+Shift+Z`, `Meta++` for the plus key).
///
/// Anything else is text, which the press tool refuses and the fill tool types. The engine's `PageAction.press` still
/// takes text for its own callers (a fill's per-key entry types through it), but the tool sends one key or chord only.
public enum KeyPress: Sendable, Equatable {
    /// A named key, as `namedKeys` spells it.
    case named(String)
    /// One printable ASCII character.
    case character(Character)
    case chord(KeyChord)

    /// The key names a press takes, in any case. A string that spells one of them is a single key press, never text
    /// (`PageAction.press`); anything else is typed character by character. Not every route sends every one:
    /// `keyPressSpellings` has the keys a hidden tab's route, WebKit's key press, can send, and the NSEvent route of a tab
    /// hosted live sends them all (`liveOnlyKeys` are the rest).
    public static let namedKeys: [String] = [
        "Enter", "Return", "Tab", "Escape", "Backspace", "Delete", "Space",
        "ArrowUp", "ArrowDown", "ArrowLeft", "ArrowRight", "Home", "End", "PageUp", "PageDown",
    ]

    /// `namedKeys` as a set, for lookups that match the spelling exactly.
    public static let namedKeySet: Set<String> = Set(namedKeys)

    /// The named key `name` spells in any case, as `namedKeys` spells it; nil when it names none.
    public static func namedKey(_ name: String) -> String? {
        namedKeys.first { $0.caseInsensitiveCompare(name) == .orderedSame }
    }

    /// What WebKit's key press (`_performInteraction` keyPress, the SPI route, the only key route of a tab hosted hidden)
    /// takes for each named key it can send, measured on macOS 27.3 (ofs-pn5; the opt-in `PressNamedKeyMeasureTests` tries
    /// every spelling, `PressNamedKeyPageTests` checks the table): each key sent raw into a focused text field holding
    /// `fx-abcdef` with the caret after its third character, on a page scrolled to 1200 (`press-named-keys.html`).
    ///
    /// | Key | Sent as | The page saw (keydown key/code, all trusted) | Then |
    /// |---|---|---|---|
    /// | Enter | `Enter` | Enter/Enter | (the page handles it) |
    /// | Return | `Enter` | Enter/Enter | as Enter; `Return` itself also gives Enter, by a fallback WebKit reports as text |
    /// | Tab | `Tab` | Tab/Tab | (the page handles it) |
    /// | Escape | `Escape` | Escape/Escape | (the page handles it) |
    /// | Backspace | `Backspace` | Backspace/Backspace | deleteContentBackward: `fxabcdef`, caret 2 |
    /// | Delete | `Delete` | Delete/Delete | deleteContentForward: `fx-bcdef`, caret 3 |
    /// | Space | a space (U+0020) | key " ", code Space, keypress | insertText: `fx- abcdef`, caret 4; `Space` itself types S, p, a, c, e |
    /// | ArrowUp | `ArrowUp` | ArrowUp/ArrowUp | caret 0 (a one-line field's start) |
    /// | ArrowDown | `ArrowDown` | ArrowDown/ArrowDown | caret 9 (its end) |
    /// | ArrowLeft | `ArrowLeft` | ArrowLeft/ArrowLeft | caret 2 |
    /// | ArrowRight | `ArrowRight` | ArrowRight/ArrowRight | caret 4 |
    /// | Home, End, PageUp, PageDown | none | each name typed letter by letter (H, o, m, e), WebKit saying it is not a valid key | no spelling works |
    ///
    /// Spellings tried for the last four, none taken as the key: the name in other cases (`home`, `HOME`), `Page Up`,
    /// `Prior`, `Next` (each typed as letters); the AppKit function-key characters (U+F729, U+F72B, U+F72C, U+F72D) and
    /// control characters (U+0001, U+0004, U+000B, U+000C), each refused by WebKit with nothing typed. WebKit's key names
    /// are case-sensitive (`enter` types five letters), and it refuses `\r`, `\t`, U+001B, U+0008 and U+007F as keys.
    ///
    /// The NSEvent route on a tab hosted live sends all fifteen as themselves (measured on the same page): Home, End, PageUp
    /// and PageDown each one trusted keydown with their own key and code that scrolls the page (scrollY 1200 to the top, to
    /// the end, up and down a page), the caret left where it is, as the Mac's key bindings do; on a page that cannot scroll
    /// and does not handle them, Home and End are left unhandled and AppKit's beep for them is swallowed and counted.
    public static let keyPressSpellings: [String: String] = [
        "Enter": "Enter", "Return": "Enter", "Tab": "Tab", "Escape": "Escape", "Backspace": "Backspace", "Delete": "Delete",
        "Space": " ", "ArrowUp": "ArrowUp", "ArrowDown": "ArrowDown", "ArrowLeft": "ArrowLeft", "ArrowRight": "ArrowRight",
    ]

    /// The named keys WebKit's key press cannot send (`keyPressSpellings` has none for them): only the NSEvent route of a tab
    /// hosted live presses them. In `namedKeys` order: Home, End, PageUp, PageDown.
    public static let liveOnlyKeys: [String] = namedKeys.filter { keyPressSpellings[$0] == nil }

    /// What WebKit's key press takes for the named key `name` (as `namedKeys` spells it), or nil when it cannot send it.
    public static func keyPressSpelling(for name: String) -> String? {
        keyPressSpellings[name]
    }

    /// Shortcuts Offstage never presses with Meta (Command): the clipboard's (`c`, `x`, `v`: the page could reach the system
    /// pasteboard) and the app's and window's (`q`, `w`, `h`, `m`, `` ` ``, `,`, Tab, Space: a main menu or AppKit could act
    /// on Offstage itself). Letters in lower case. The app has no main menu today; one added later needs its key
    /// equivalents here, since WebKit hands an unhandled key back to `NSApp.sendEvent`.
    public static let refusedMetaKeys: Set<String> = ["c", "x", "v", "q", "w", "h", "m", "`", ",", "Tab", "Space"]

    /// Why Offstage never presses `chord`, or nil when it may: a Meta chord on one of `refusedMetaKeys`.
    public static func refusal(for chord: KeyChord) -> String? {
        guard chord.modifiers.contains(.meta) else { return nil }
        let key = chord.key.count == 1 ? chord.key.lowercased() : chord.key
        guard refusedMetaKeys.contains(key) else { return nil }
        return "Offstage never presses Meta+\(chord.key): it is a clipboard, app or window shortcut"
    }

    /// The one key or chord `text` spells, or nil when it is neither (text, an unknown name, an empty string).
    public static func parse(_ text: String) -> KeyPress? {
        if let chord = KeyChord.parse(text) { return .chord(chord) }
        if text == " " { return .named("Space") }
        if let named = namedKey(text) { return .named(named) }
        if text.count == 1, let character = text.first, TextEntryRules.isTypeablePerKey(text) { return .character(character) }
        return nil
    }

    /// What the engine's `PageAction.press` takes for this key: the named key as `namedKeys` spells it, the character, or
    /// the chord as `Modifier+...+key`.
    public var keys: String {
        switch self {
        case .named(let name): name
        case .character(let character): String(character)
        case .chord(let chord): chord.description
        }
    }

    public var isChord: Bool {
        if case .chord = self { return true }
        return false
    }

    /// True when only the NSEvent route, on a tab hosted live, can press this: a chord (WebKit's key press takes no
    /// modifier keys) or one of `liveOnlyKeys`.
    public var needsLiveTab: Bool {
        switch self {
        case .chord: true
        case .named(let name): Self.keyPressSpelling(for: name) == nil
        case .character: false
        }
    }
}

/// A key with modifiers, as the press tool takes it (`Meta+A`, `Shift+ArrowLeft`, `Control+Shift+Z`): one or more
/// modifiers, each followed by `+`, then one key, a named key (`KeyPress.namedKeys`) or one printable ASCII character other
/// than a space (Space is the named key). Modifier names: Meta, Command, Cmd; Control, Ctrl; Alt, Option; Shift, in any case.
/// Only the NSEvent route presses a chord (ofs-5uz.3): WebKit's key press takes no modifier keys, so the SPI route rules a
/// chord out before anything is sent, and a hidden tab, which has no window for NSEvents, cannot take one.
public struct KeyChord: Sendable, Hashable, CustomStringConvertible {
    public enum Modifier: String, Sendable, Hashable, CaseIterable {
        case meta = "Meta", control = "Control", alt = "Alt", shift = "Shift"
    }

    public let modifiers: Set<Modifier>
    /// A named key as `KeyPress.namedKeys` spells it, or one printable ASCII character as given.
    public let key: String

    public init(modifiers: Set<Modifier>, key: String) {
        self.modifiers = modifiers
        self.key = key
    }

    /// The chord `keys` spells, or nil when it is no chord (plain text or a lone named key).
    public static func parse(_ keys: String) -> KeyChord? {
        var parts = keys.split(separator: "+", omittingEmptySubsequences: false).map(String.init)
        // A trailing "++" is the plus key itself.
        if keys.hasSuffix("++") {
            parts.removeLast(2)
            parts.append("+")
        }
        guard parts.count >= 2, let key = parts.last else { return nil }
        var modifiers: Set<Modifier> = []
        for name in parts.dropLast() {
            guard let modifier = modifier(named: name) else { return nil }
            modifiers.insert(modifier)
        }
        if let named = KeyPress.namedKey(key) {
            return KeyChord(modifiers: modifiers, key: named)
        }
        guard key.count == 1, TextEntryRules.isTypeablePerKey(key), key != " " else { return nil }
        return KeyChord(modifiers: modifiers, key: key)
    }

    /// `Meta+Shift+ArrowLeft`: the modifiers in a fixed order (Meta, Control, Alt, Shift), then the key. `parse` reads it back.
    public var description: String {
        (Modifier.allCases.filter(modifiers.contains).map(\.rawValue) + [key]).joined(separator: "+")
    }

    private static func modifier(named name: String) -> Modifier? {
        switch name.lowercased() {
        case "meta", "command", "cmd": .meta
        case "control", "ctrl": .control
        case "alt", "option": .alt
        case "shift": .shift
        default: nil
        }
    }
}
