import Foundation
import SPIHeaderScanner

/// The private symbols a run treats as missing, from `OFFSTAGE_SPI_DISABLE`.
///
/// `OFFSTAGE_SPI_DISABLE=<name>[,<name>...]` makes each named selector, class or function behave
/// as if this macOS no longer had it, so the fallback paths can be exercised on a Mac that has
/// them all. An entry matches a symbol's runtime name exactly, its full identifier
/// (`-[WKWebView _killWebContentProcessAndResetState]`), or a selector prefix up to the next colon:
/// `_performInteraction:` matches `_performInteraction:completionHandler:`.
public struct SPIDisableList: Sendable, Equatable {
    /// The environment variable read by `fromEnvironment`.
    public static let environmentVariable = "OFFSTAGE_SPI_DISABLE"

    public let entries: [String]

    public init(entries: [String]) {
        self.entries = entries
    }

    /// Reads `OFFSTAGE_SPI_DISABLE` from the process environment.
    public static func fromEnvironment(_ environment: [String: String] = ProcessInfo.processInfo.environment) -> SPIDisableList {
        let raw = environment[environmentVariable] ?? ""
        let entries = raw.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        return SPIDisableList(entries: entries)
    }

    /// The first entry that disables `declaration`, or nil when none does.
    public func entry(disabling declaration: SPIDeclaration) -> String? {
        entries.first { entry in
            entry == declaration.identifier || declaration.runtimeNames.contains { Self.name($0, matches: entry) }
        }
    }

    /// This list with `more` entries after its own.
    public func adding(_ more: [String]) -> SPIDisableList {
        SPIDisableList(entries: entries + more)
    }

    /// The entries that disable no declaration in `declarations`: a misspelled name, which would otherwise stub nothing
    /// and leave a run that meant to degrade a feature running at full strength.
    public func unmatchedEntries(in declarations: [SPIDeclaration] = SPISymbolTable.all) -> [String] {
        entries.filter { entry in
            let single = SPIDisableList(entries: [entry])
            return !declarations.contains { single.entry(disabling: $0) != nil }
        }
    }

    private static func name(_ name: String, matches entry: String) -> Bool {
        if name == entry { return true }
        guard entry.contains(":") || name.contains(":") else { return false }
        return name.hasPrefix(entry.hasSuffix(":") ? entry : entry + ":")
    }
}
