import Foundation
import ObjectiveC

/// The single choke point for private API. Every SPI call in the gate asks
/// here first, so `OFFSTAGE_SPI_DISABLE=<selector>[,<selector>...]` can make a
/// selector (or a class name) behave as if the OS no longer had it. A disabled
/// selector is never worked around inside a cell: the cell fails.
///
/// An entry matches a selector exactly, or as a prefix up to the next colon:
/// `_performInteraction:` matches `_performInteraction:completionHandler:`.
enum SPIGate {
    /// `OFFSTAGE_SPI_DISABLE`, plus the current run's `--spi-disable` (the in-app run: the app, started by launchd, does
    /// not have the variable, so `gate.zsh --target app` passes it as a flag).
    static var disabledEntries: [String] { environmentEntries + runEntries.filter { !environmentEntries.contains($0) } }

    private static let environmentEntries: [String] = {
        let raw = ProcessInfo.processInfo.environment["OFFSTAGE_SPI_DISABLE"] ?? ""
        return raw.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
    }()

    /// The current run's `--spi-disable`. Set at the start of every run, since the dylib stays loaded in the app between
    /// runs and a red proof's list must not outlive it.
    nonisolated(unsafe) private static var runEntries: [String] = []

    /// Names that were asked about while disabled, for the results file.
    nonisolated(unsafe) private(set) static var blockedNames: Set<String> = []

    /// Every name the gate asked about, disabled or not: a product cell records the ones asked during it, which shows
    /// that the cell used none of the gate's own private calls (ofs-vhe.21).
    nonisolated(unsafe) private(set) static var queriedNames: Set<String> = []

    /// Sets the run's own disabled list (`--spi-disable`), replacing the last run's.
    static func setRunDisabled(_ entries: [String]) {
        runEntries = entries.filter { !$0.isEmpty }
    }

    static func isDisabled(_ name: String) -> Bool {
        queriedNames.insert(name)
        let blocked = disabledEntries.contains { entry in
            name == entry || name.hasPrefix(entry.hasSuffix(":") ? entry : entry + ":")
        }
        if blocked { blockedNames.insert(name) }
        return blocked
    }

    /// True when `receiver` implements `selector` and it is not disabled.
    static func responds(_ receiver: AnyObject, _ selector: String) -> Bool {
        !isDisabled(selector) && receiver.responds(to: NSSelectorFromString(selector))
    }

    /// True when instances of `type` implement `selector` and it is not disabled.
    static func instancesRespond(_ type: AnyClass, _ selector: String) -> Bool {
        !isDisabled(selector) && type.instancesRespond(to: NSSelectorFromString(selector))
    }

    /// True when the class exists and is not disabled.
    static func hasClass(_ name: String) -> Bool {
        !isDisabled(name) && NSClassFromString(name) != nil
    }
}
