import SPIGuard

/// One line of Settings' Advanced pane (ofs-ml8.19; until then the status menu's Capabilities submenu).
public struct CapabilityMenuRow: Equatable, Sendable {
    public enum Mark: Equatable, Sendable {
        /// The feature is usable and, where it has one, its probe passed.
        case available
        /// The symbols are present but the launch probe has not run.
        case unprobed
        /// The feature cannot be used; `detail` says why.
        case unavailable
    }

    public let title: String
    public let mark: Mark
    /// The summary, then the reasons when the feature is unavailable.
    public let detail: String

    /// The rows for a capability report: a heading with the usable count, then one per feature.
    public static func rows(for features: [CapabilityReport.Feature]) -> [CapabilityMenuRow] {
        let usable = features.filter { $0.state != .unavailable }.count
        let heading = CapabilityMenuRow(
            title: "\(usable) of \(features.count) features usable", mark: usable == features.count ? .available : .unavailable,
            detail: "Features built on private WebKit interfaces, checked at launch")
        return [heading] + features.map(row(for:))
    }

    private static func row(for feature: CapabilityReport.Feature) -> CapabilityMenuRow {
        switch feature.state {
        case .available:
            CapabilityMenuRow(title: feature.identifier, mark: .available, detail: feature.summary)
        case .unprobed:
            CapabilityMenuRow(title: feature.identifier, mark: .unprobed, detail: feature.summary)
        case .unavailable:
            CapabilityMenuRow(
                title: feature.identifier + " (unavailable)", mark: .unavailable,
                detail: ([feature.summary] + feature.reasons).joined(separator: "\n"))
        }
    }
}
