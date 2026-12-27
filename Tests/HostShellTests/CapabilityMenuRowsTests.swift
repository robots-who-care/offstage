import Testing

@testable import HostShell
@testable import SPIGuard

@Suite("Capability menu rows")
struct CapabilityMenuRowsTests {
    private func feature(_ identifier: String, _ state: FeatureStatus.State, reasons: [String] = []) -> CapabilityReport.Feature {
        CapabilityReport.Feature(identifier: identifier, summary: "summary of \(identifier)", state: state, reasons: reasons, probe: nil)
    }

    @Test("rows lead with the usable count, and every feature gets one row")
    func headingAndRows() {
        let rows = CapabilityMenuRow.rows(for: [
            feature("a", .available), feature("b", .unprobed), feature("c", .unavailable, reasons: ["missing"]),
        ])
        #expect(rows.map(\.title) == ["2 of 3 features usable", "a", "b", "c (unavailable)"])
        #expect(rows.map(\.mark) == [.unavailable, .available, .unprobed, .unavailable])
    }

    @Test("an unavailable feature carries its reasons in the tooltip")
    func reasonsInDetail() {
        let rows = CapabilityMenuRow.rows(for: [feature("c", .unavailable, reasons: ["missing", "disabled"])])
        #expect(rows[1].detail == "summary of c\nmissing\ndisabled")
    }

    @Test("everything usable marks the heading available")
    func allUsable() {
        #expect(CapabilityMenuRow.rows(for: [feature("a", .available)])[0].mark == .available)
    }
}
