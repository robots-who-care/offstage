import Foundation
import SPIGuard
import SPIHeaderScanner
import Testing

/// Runs the real executable, so these cover the whole chain: header, generated table, runtime
/// checks, disable list, launch probe and the printed report.
@Suite("Offstage --capabilities", .serialized, .registryIsolated, .timeLimit(.hangBackstop))
struct CapabilitiesTests {
    @Test("lists exactly the symbols the header declares")
    func reportMatchesHeader() throws {
        let run = try OffstageProcess.capabilities(probe: false)
        #expect(run.status == 0)
        let reported = Set(run.symbols.compactMap { $0["identifier"] as? String })
        let declared = Set(try HeaderFiles.scannedDeclarations().map(\.identifier))
        #expect(reported.subtracting(declared).isEmpty, "reported but not in the header")
        #expect(declared.subtracting(reported).isEmpty, "in the header but not reported")
        #expect(run.symbols.count == (try HeaderFiles.countByPattern()))
    }

    @Test("a stubbed selector is reported disabled and its features unavailable, and launch still completes")
    func stubbedSelector() throws {
        let declaration = try #require(SPIFeature.interactionClick.requiredSymbols
            .compactMap(SPISymbolTable.declaration).first { $0.kind == .instanceMethod })
        let run = try OffstageProcess.capabilities(probe: true, environment: ["OFFSTAGE_SPI_DISABLE": declaration.name])
        #expect(run.status == 0)
        #expect(run.symbol(declaration.identifier)?["state"] as? String == "disabled")
        for feature in SPIFeature.allCases where feature.requiredSymbols.contains(declaration.identifier) {
            #expect(run.feature(feature.rawValue)?["state"] as? String == "unavailable", "\(feature.rawValue)")
        }
    }

    @Test("a stubbed menu gate selector shows popups.menu-gate unavailable and launch still completes")
    func stubbedMenuGate() throws {
        let declaration = try #require(SPIFeature.popupMenuGate.requiredSymbols
            .compactMap(SPISymbolTable.declaration).first { $0.kind == .instanceMethod && $0.name.contains("popUpMenu") })
        let run = try OffstageProcess.capabilities(probe: true, environment: ["OFFSTAGE_SPI_DISABLE": declaration.name])
        #expect(run.status == 0)
        #expect(run.feature(SPIFeature.popupMenuGate.rawValue)?["state"] as? String == "unavailable")
        #expect(run.feature(SPIFeature.interactionClick.rawValue)?["state"] as? String == "available")
    }

    @Test("the DOM paste gate is reported with both layers, and a stubbed request switch leaves the context-menu backstop alone (ofs-vhe.34)")
    func domPasteGate() throws {
        let run = try OffstageProcess.capabilities(probe: false)
        #expect(run.status == 0)
        let gate = try #require(run.report["domPasteGate"] as? [String: Any])
        #expect(gate["state"] as? String == "protecting")
        #expect(gate["layers"] as? [String] == ["requests-off", "menu-backstop"])
        #expect(run.feature(SPIFeature.domPasteRequestsOff.rawValue)?["state"] as? String == "available")

        let declaration = try #require(SPIFeature.domPasteRequestsOff.requiredSymbols
            .compactMap(SPISymbolTable.declaration).first { $0.kind == .instanceMethod })
        let stubbed = try OffstageProcess.capabilities(probe: false, environment: ["OFFSTAGE_SPI_DISABLE": declaration.name])
        #expect(stubbed.status == 0)
        let degraded = try #require(stubbed.report["domPasteGate"] as? [String: Any])
        #expect(degraded["state"] as? String == "protecting")
        #expect(degraded["layers"] as? [String] == ["menu-backstop"])
        #expect(stubbed.feature(SPIFeature.domPasteRequestsOff.rawValue)?["state"] as? String == "unavailable")
    }

    @Test("a forced probe failure marks only that route unavailable")
    func forcedProbeFailure() throws {
        let run = try OffstageProcess.capabilities(probe: true, environment: ["OFFSTAGE_SPI_PROBE_FAIL": "click"])
        #expect(run.status == 0)
        let click = try #require(run.feature(SPIFeature.interactionClick.rawValue))
        #expect(click["state"] as? String == "unavailable")
        #expect((click["probe"] as? [String: Any])?["result"] as? String == "failed")
        #expect(run.feature(SPIFeature.interactionKeyPress.rawValue)?["state"] as? String == "available")
    }
}
