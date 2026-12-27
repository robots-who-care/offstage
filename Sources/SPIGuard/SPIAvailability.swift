import SPIHeaderScanner

/// The state of one header symbol in this process.
public struct SymbolStatus: Sendable, Equatable, Codable {
    public enum State: String, Sendable, Codable {
        /// Present and not disabled.
        case present
        /// Not unavailable, but WebKit gives no way to verify it from outside. Usable.
        case unverified
        /// Absent from this macOS.
        case missing
        /// Present, but stubbed out by `OFFSTAGE_SPI_DISABLE`.
        case disabled
    }

    public let declaration: SPIDeclaration
    public let state: State
    /// Why it is missing, disabled or unverified; empty when present.
    public let detail: String

    public var isUsable: Bool { state == .present || state == .unverified }
}

/// The state of one feature: its symbols, then its launch probe.
public struct FeatureStatus: Sendable, Equatable, Codable {
    public enum State: String, Sendable, Codable {
        /// Every symbol is usable and the probe, if the feature has one, passed.
        case available
        /// Every symbol is usable but the probe has not run. Callers may use the feature.
        case unprobed
        /// A symbol is missing or disabled, or the probe failed.
        case unavailable
    }

    public let feature: SPIFeature
    public let state: State
    /// Why the feature is unavailable or unprobed; empty when available.
    public let reasons: [String]
    /// The probe outcome, for features that have a probe step and once it has run.
    public let probe: LaunchProbeOutcome?

    public var isUsable: Bool { state != .unavailable }
}

/// A snapshot of every symbol's and feature's state. Built once at launch from runtime
/// lookups and the disable list; the probe outcomes are added when the probe finishes.
public struct SPIAvailability: Sendable {
    public let disableList: SPIDisableList
    public let symbols: [SymbolStatus]
    public private(set) var probeOutcomes: [LaunchProbeStep: LaunchProbeOutcome] = [:]
    private let symbolsByIdentifier: [String: SymbolStatus]

    /// Checks every header symbol against the runtime, honoring `disableList`.
    public static func evaluate(disableList: SPIDisableList) -> SPIAvailability {
        SPIAvailability(disableList: disableList, symbols: SPISymbolTable.all.map { status(of: $0, disableList: disableList) })
    }

    init(disableList: SPIDisableList, symbols: [SymbolStatus]) {
        self.disableList = disableList
        self.symbols = symbols
        self.symbolsByIdentifier = Dictionary(uniqueKeysWithValues: symbols.map { ($0.declaration.identifier, $0) })
    }

    /// Returns a copy with the probe outcomes recorded.
    public func recording(_ outcomes: [LaunchProbeOutcome]) -> SPIAvailability {
        var copy = self
        for outcome in outcomes { copy.probeOutcomes[outcome.step] = outcome }
        return copy
    }

    /// The status of the symbol with this identifier, or nil if the header has no such symbol.
    public func symbol(_ identifier: String) -> SymbolStatus? {
        symbolsByIdentifier[identifier]
    }

    /// The reasons any of the feature's symbols cannot be used; empty when all can.
    public func symbolProblems(for feature: SPIFeature) -> [String] {
        feature.requiredSymbols.compactMap { identifier in
            guard let status = symbolsByIdentifier[identifier] else { return "\(identifier): not declared in the header" }
            return status.isUsable ? nil : "\(identifier): \(status.state.rawValue) (\(status.detail))"
        }
    }

    /// Combines the symbol checks and the probe outcome into the feature's state.
    public func status(of feature: SPIFeature) -> FeatureStatus {
        let problems = symbolProblems(for: feature)
        guard problems.isEmpty else { return FeatureStatus(feature: feature, state: .unavailable, reasons: problems, probe: nil) }
        guard let step = feature.probeStep else { return FeatureStatus(feature: feature, state: .available, reasons: [], probe: nil) }
        guard let outcome = probeOutcomes[step] else {
            return FeatureStatus(feature: feature, state: .unprobed, reasons: ["launch probe step \(step.rawValue) has not run"], probe: nil)
        }
        switch outcome.result {
        case .passed: return FeatureStatus(feature: feature, state: .available, reasons: [], probe: outcome)
        case .failed, .skipped:
            return FeatureStatus(feature: feature, state: .unavailable,
                                 reasons: ["launch probe step \(step.rawValue) \(outcome.result.rawValue): \(outcome.detail)"], probe: outcome)
        }
    }

    private static func status(of declaration: SPIDeclaration, disableList: SPIDisableList) -> SymbolStatus {
        let presence = SPIRuntimeCheck.presence(of: declaration)
        if case .missing(let detail) = presence {
            return SymbolStatus(declaration: declaration, state: .missing, detail: detail)
        }
        if let entry = disableList.entry(disabling: declaration) {
            return SymbolStatus(declaration: declaration, state: .disabled, detail: "\(SPIDisableList.environmentVariable) entry \(entry)")
        }
        if case .unverifiable(let detail) = presence {
            return SymbolStatus(declaration: declaration, state: .unverified, detail: detail)
        }
        return SymbolStatus(declaration: declaration, state: .present, detail: "")
    }
}
