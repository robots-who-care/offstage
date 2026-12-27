/// The process-wide availability snapshot every wrapper consults before a private call.
///
/// It is evaluated on first use from the runtime and `OFFSTAGE_SPI_DISABLE`, and updated once
/// when the launch probe finishes. Main-actor isolated, like WebKit itself.
@MainActor
public enum SPIRegistry {
    /// The current snapshot.
    public private(set) static var availability = SPIAvailability.evaluate(disableList: .fromEnvironment())

    /// Records the launch probe's outcomes, which can turn a probed route unavailable.
    public static func record(_ outcomes: [LaunchProbeOutcome]) {
        availability = availability.recording(outcomes)
    }

    /// Replaces the snapshot with one computed from `disableList`, as a launch with
    /// `OFFSTAGE_SPI_DISABLE` would. For tests that exercise a degraded Mac in-process; a launch
    /// never calls it.
    public static func reevaluate(disableList: SPIDisableList) {
        availability = SPIAvailability.evaluate(disableList: disableList)
    }

    /// As `reevaluate(disableList:)`, stubbing the symbols `feature` needs the way a disable list
    /// naming them would, so tests never spell a private selector.
    public static func reevaluate(disabling feature: SPIFeature) {
        let names = feature.requiredSymbols.compactMap(SPISymbolTable.declaration).map(\.identifier)
        reevaluate(disableList: SPIDisableList(entries: names))
    }

    /// What `disable(adding:)` did.
    public struct DisableOutcome: Sendable, Equatable {
        /// The entries in effect afterwards, the environment's first.
        public let entries: [String]
        /// The entries given that name no header symbol; when there are any, nothing was changed.
        public let unmatched: [String]
        /// The raw values of every feature that is not usable afterwards (`SPIFeature.rawValue`), sorted.
        public let unusable: [String]

        public init(entries: [String], unmatched: [String], unusable: [String]) {
            self.entries = entries
            self.unmatched = unmatched
            self.unusable = unusable
        }
    }

    /// Adds `entries` to the disable list for the rest of this process, as a launch with them in
    /// `OFFSTAGE_SPI_DISABLE` would have, keeping the launch probe's outcomes (`reevaluate(disableList:)` drops them,
    /// which would turn every probed route unavailable). Changes nothing when an entry names no header symbol. For the
    /// dev hook `dev-spi-disable`, which lets the e2e harness show a case fail with a feature stubbed out; a launch
    /// never calls it.
    public static func disable(adding entries: [String]) -> DisableOutcome {
        let list = availability.disableList.adding(entries)
        let unmatched = SPIDisableList(entries: entries).unmatchedEntries()
        if unmatched.isEmpty {
            let probes = Array(availability.probeOutcomes.values)
            availability = SPIAvailability.evaluate(disableList: list).recording(probes)
        }
        let unusable = SPIFeature.allCases.filter { !availability.status(of: $0).isUsable }.map(\.rawValue).sorted()
        return DisableOutcome(entries: availability.disableList.entries, unmatched: unmatched, unusable: unusable)
    }

    /// Throws unless every symbol the feature needs is usable and its probe has not failed.
    public static func require(_ feature: SPIFeature) throws(SPIError) {
        let status = availability.status(of: feature)
        guard status.isUsable else { throw .unavailable(feature, reasons: status.reasons) }
    }

    /// True when `require(feature)` would not throw.
    public static func isUsable(_ feature: SPIFeature) -> Bool {
        availability.status(of: feature).isUsable
    }
}
