import AppKit
import OSLog
import Synchronization

/// One log line per swallowed alert beep (ofs-sv7), so a run that counts suppressed beeps can say which input path made
/// them: where the beep came from, the view and window it reached, the window's first responder, the agent's input
/// action running at the time, and the key event the beep follows. Never a typed character or a field value: a key is
/// named by its key code only when it is not a printable one (Return, Tab, Escape, arrows, Delete), and a printable key
/// is logged only as "a printable key", with its modifiers.
public enum BeepLog {
    /// Which replacement swallowed the beep.
    enum Source: String, Sendable {
        case noResponder = "noResponderFor"
        case doCommand = "doCommandBySelector"
        case interpretKeys = "interpretKeyEvents"
        case windowlessKey = "key event with no window"
        case silentWindowKey = "key event for a parked window"
    }

    /// The key event a beep follows, reduced to what may be logged.
    struct KeyFacts: Equatable, Sendable {
        var phase: String
        var isPrintable: Bool
        var keyCode: UInt16
        var modifiers: [String]

        /// "keyDown Return (key code 36) modifiers none", or "keyDown a printable key modifiers shift".
        var text: String {
            let key = isPrintable ? "a printable key" : "key code \(keyCode)"
            return "\(phase), \(key), modifiers \(modifiers.isEmpty ? "none" : modifiers.joined(separator: "+"))"
        }

        init(phase: String, isPrintable: Bool, keyCode: UInt16, modifiers: [String]) {
            self.phase = phase
            self.isPrintable = isPrintable
            self.keyCode = keyCode
            self.modifiers = modifiers
        }

        init?(_ event: NSEvent?) {
            guard let event, event.type == .keyDown || event.type == .keyUp else { return nil }
            phase = event.type == .keyDown ? "keyDown" : "keyUp"
            let characters = event.charactersIgnoringModifiers ?? ""
            isPrintable = Self.isPrintable(characters)
            keyCode = event.keyCode
            modifiers = Self.names(event.modifierFlags)
        }

        /// A character a person would read as typed text: not a control character, DEL or a function-key code.
        static func isPrintable(_ characters: String) -> Bool {
            guard let scalar = characters.unicodeScalars.first else { return false }
            return scalar.value >= 0x20 && scalar.value != 0x7F && !(0xF700 ... 0xF8FF).contains(scalar.value)
        }

        static func names(_ flags: NSEvent.ModifierFlags) -> [String] {
            var names: [String] = []
            if flags.contains(.shift) { names.append("shift") }
            if flags.contains(.control) { names.append("control") }
            if flags.contains(.option) { names.append("option") }
            if flags.contains(.command) { names.append("command") }
            return names
        }
    }

    /// What the process knows about the running agent action when a beep lands: set by the engine, which owns the actions.
    /// Main actor; nil when nothing runs.
    @MainActor public static var activity: (@MainActor () -> String?)?

    /// The lines logged, newest last, 50 at most, for tests and the silence check.
    @_spi(Check) public static let recentLines = Mutex<[String]>([])

    private static let log = Logger(subsystem: Bundle.main.bundleIdentifier ?? "SPIGuard", category: "input")

    /// The line for a beep: source, receiver, window, first responder, action, key.
    @MainActor
    static func line(source: Source, receiver: AnyObject?, event: NSEvent?) -> String {
        var parts = ["suppressed alert beep from \(source.rawValue)"]
        if let receiver { parts.append("receiver \(type(of: receiver))") }
        let window = (receiver as? NSWindow) ?? (receiver as? NSView)?.window ?? NSApp?.keyWindow
        if let window {
            parts.append("window \(type(of: window)) (\(window.isKeyWindow ? "key" : "not key"))")
            parts.append("first responder \(window.firstResponder.map { "\(type(of: $0))" } ?? "none")")
        } else {
            parts.append("no window")
        }
        parts.append("action \(activity?() ?? "none running")")
        parts.append("event \(KeyFacts(event)?.text ?? "not a key event")")
        return parts.joined(separator: "; ")
    }

    /// Logs one swallowed beep. Off the main thread there is no view to read, so the line says only the source.
    static func record(source: Source, receiver: AnyObject?) {
        nonisolated(unsafe) let receiver = receiver
        let text: String
        if Thread.isMainThread {
            text = MainActor.assumeIsolated { line(source: source, receiver: receiver, event: NSApp?.currentEvent) }
        } else {
            text = "suppressed alert beep from \(source.rawValue); off the main thread"
        }
        recentLines.withLock { lines in
            lines.append(text)
            if lines.count > 50 { lines.removeFirst(lines.count - 50) }
        }
        log.notice("\(text, privacy: .public)")
    }
}
