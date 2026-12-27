import SPIGuard
import SPIHeaderScanner
import Testing

@Suite("SPI symbol table and features", .registryIsolated, .timeLimit(.hangBackstop))
struct SymbolTableTests {
    @Test("the compiled table is the header as it is now")
    func tableMatchesHeader() throws {
        #expect(SPISymbolTable.all == (try HeaderFiles.scannedDeclarations()))
    }

    @Test("every header symbol belongs to a feature, so stubbing it marks something unavailable")
    func everySymbolHasAFeature() {
        let required = Set(SPIFeature.allCases.flatMap(\.requiredSymbols))
        let orphans = SPISymbolTable.all.map(\.identifier).filter { !required.contains($0) }
        #expect(orphans.isEmpty)
    }

    @Test("every symbol a feature names is declared in the header")
    func everyFeatureSymbolIsDeclared() {
        let missing = SPIFeature.allCases.flatMap(\.requiredSymbols).filter { SPISymbolTable.declaration($0) == nil }
        #expect(missing.isEmpty)
    }

    @Test("unmatchedEntries names the entries that disable nothing, and adding keeps the earlier entries first")
    func unmatchedEntries() {
        let method = SPIDeclaration(kind: .instanceMethod, owner: "WKWebView", name: "_a:completionHandler:", headerLine: 1)
        let list = SPIDisableList(entries: ["_a:", "_typo:", "-[WKWebView _a:completionHandler:]"])
        #expect(list.unmatchedEntries(in: [method]) == ["_typo:"])
        #expect(SPIDisableList(entries: ["x"]).adding(["y", "z"]).entries == ["x", "y", "z"])
        // The one entry the harness's cookie-quit stub uses must name the flush in the real header.
        let flush = SPIFeature.cookieFlush.requiredSymbols
        #expect(SPIDisableList(entries: flush).unmatchedEntries().isEmpty)
    }

    @Test("disable entries match exactly, by identifier, or by selector prefix up to a colon")
    func disableMatching() {
        let method = SPIDeclaration(kind: .instanceMethod, owner: "WKWebView", name: "_a:completionHandler:", headerLine: 1)
        let property = SPIDeclaration(kind: .property, owner: "WKPreferences", name: "_flag", setter: "_setFlag:", headerLine: 2)
        let function = SPIDeclaration(kind: .function, owner: "", name: "private_call", headerLine: 3)
        let constant = SPIDeclaration(kind: .constant, owner: "", name: "_PrivateKey", headerLine: 4)
        #expect(SPIDisableList(entries: ["_a:"]).entry(disabling: method) == "_a:")
        #expect(SPIDisableList(entries: ["_a"]).entry(disabling: method) == "_a")
        #expect(SPIDisableList(entries: ["-[WKWebView _a:completionHandler:]"]).entry(disabling: method) != nil)
        #expect(SPIDisableList(entries: ["_setFlag:"]).entry(disabling: property) != nil)
        #expect(SPIDisableList(entries: ["private_call"]).entry(disabling: function) != nil)
        #expect(SPIDisableList(entries: ["_PrivateKey"]).entry(disabling: constant) != nil)
        #expect(SPIDisableList(entries: ["extern _PrivateKey"]).entry(disabling: constant) != nil)
        #expect(SPIDisableList(entries: ["_Private"]).entry(disabling: constant) == nil)
        #expect(SPIDisableList(entries: ["_ab", "_fla", "private"]).entry(disabling: method) == nil)
        #expect(SPIDisableList(entries: ["_fla"]).entry(disabling: property) == nil)
        #expect(SPIDisableList.fromEnvironment(["OFFSTAGE_SPI_DISABLE": " _x , ,_y:"]).entries == ["_x", "_y:"])
    }
}
