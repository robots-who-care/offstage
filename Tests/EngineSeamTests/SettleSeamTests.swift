import Foundation
import OffstageEngine
import Testing

/// The settle wait's protocol default (ofs-vhe.14): an engine that cannot observe its pages says so instead of
/// pretending the page settled.
@Suite("Settle seam")
struct SettleSeamTests {
    @Test("the default wait returns at once with no signals, every one skipped with a reason")
    func defaultWait() async throws {
        let engine = StubEngine()
        let session = try await engine.createSession(SessionOptions(storage: .ephemeral))
        let tab = try await engine.openTab(in: session)
        let outcome = try await engine.waitForSettle(in: tab, .provisional)
        #expect(outcome.reason == .noSignals && !outcome.isSettled)
        #expect(Set(outcome.skipped.keys) == Set(SettleSignal.allCases) && outcome.met.isEmpty)
        #expect(outcome.request == .provisional && outcome.inFlight == nil)
    }
}
