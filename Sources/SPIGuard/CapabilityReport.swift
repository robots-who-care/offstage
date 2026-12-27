import Foundation
import SPIHeaderScanner
import WebKit

/// What `Offstage --capabilities` prints: every header symbol with its state, then every
/// feature with its state and probe outcome.
public struct CapabilityReport: Sendable, Codable {
    public struct Environment: Sendable, Codable {
        /// The WebKit tag the header was copied from.
        public let headerWebKitTag: String
        /// The installed WebKit framework's bundle version.
        public let installedWebKitVersion: String
        public let macOSVersion: String
        /// `OFFSTAGE_SPI_DISABLE` entries in effect.
        public let disabledEntries: [String]
        /// `OFFSTAGE_SPI_PROBE_FAIL` steps in effect.
        public let forcedProbeFailures: [String]
        /// False when the report was made with `--no-probe`.
        public let didRunProbe: Bool
    }

    public struct Symbol: Sendable, Codable {
        public let identifier: String
        public let kind: SPIDeclaration.Kind
        public let state: SymbolStatus.State
        public let detail: String
        public let headerLine: Int
        /// The features that need this symbol.
        public let features: [String]
    }

    public struct Feature: Sendable, Codable {
        public let identifier: String
        public let summary: String
        public let state: FeatureStatus.State
        public let reasons: [String]
        public let probe: LaunchProbeOutcome?
    }

    public let environment: Environment
    public let symbols: [Symbol]
    public let features: [Feature]
    /// Whether `PasteboardGate` keeps pages off the system clipboard (ofs-vhe.32). Public API, so not a feature; when it
    /// failed the engine opens no pages.
    public let clipboardGate: PasteboardGate.Status
    /// Which layers of `DOMPasteGate` keep WebKit's native Paste menu off the screen (ofs-vhe.34): the request switch (the
    /// feature `permissions.dom-paste-requests-off`) and the public context-menu backstop. With neither, the engine opens no
    /// pages.
    public let domPasteGate: DOMPasteGate.Status

    /// Builds the report from the registry's current snapshot.
    @MainActor
    public static func current(forcedProbeFailures: Set<LaunchProbeStep>, didRunProbe: Bool) -> CapabilityReport {
        let availability = SPIRegistry.availability
        let environment = Environment(
            headerWebKitTag: SPISymbolTable.webKitTag,
            installedWebKitVersion: Bundle(for: WKWebView.self).object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "unknown",
            macOSVersion: ProcessInfo.processInfo.operatingSystemVersionString,
            disabledEntries: availability.disableList.entries,
            forcedProbeFailures: forcedProbeFailures.map(\.rawValue).sorted(),
            didRunProbe: didRunProbe
        )
        let symbols = availability.symbols.map { status in
            Symbol(identifier: status.declaration.identifier, kind: status.declaration.kind, state: status.state,
                   detail: status.detail, headerLine: status.declaration.headerLine,
                   features: SPIFeature.allCases.filter { $0.requiredSymbols.contains(status.declaration.identifier) }.map(\.rawValue))
        }
        let features = SPIFeature.allCases.map { feature in
            let status = availability.status(of: feature)
            return Feature(identifier: feature.rawValue, summary: feature.summary, state: status.state,
                           reasons: status.reasons, probe: status.probe)
        }
        return CapabilityReport(environment: environment, symbols: symbols, features: features, clipboardGate: PasteboardGate.status,
                                domPasteGate: DOMPasteGate.status)
    }

    /// Pretty-printed JSON with sorted keys.
    public func jsonData() throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        return try encoder.encode(self)
    }
}
