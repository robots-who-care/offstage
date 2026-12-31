import Foundation
import os

/// The log line of each dev input fault that fired (ofs-57v.10, `InputFault`), so an end-to-end case can tell that the
/// fault it asked for really happened. A line names the fault and a count, never the text.
enum InputFaultLog {
    static let logger = Logger(subsystem: Bundle.main.bundleIdentifier ?? "WebKitEngine", category: "input-fault")

    /// The fixed start of the line `wholeTextKeyPress(characters:)` logs.
    static let wholeTextKeyPressLine = "dev fault whole-text-key-press: sent a per-key entry as one key press"

    /// How many times the whole-text key press fault fired in this process, for tests.
    @MainActor static private(set) var wholeTextKeyPresses = 0

    @MainActor
    static func wholeTextKeyPress(characters: Int) {
        wholeTextKeyPresses += 1
        logger.notice("\(wholeTextKeyPressLine, privacy: .public) (\(characters, privacy: .public) characters)")
    }
}
