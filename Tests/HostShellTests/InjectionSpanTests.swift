import AppKit
import Foundation
import Testing

@testable import HostShell
@testable import SPIGuard

private struct Thrown: Error {}

/// The counters' side of the injection scope (ofs-5uz.1): every injection span is the `.injection` attribution scope
/// for exactly its length, so the 10 ms active sampler excuses an active app then and counts it at every other moment.
/// No active-app override is involved (ofs-5uz.27).
@MainActor
@Suite("Injection spans in the counters", .serialized)
struct InjectionSpanTests {
    /// Runs `body` with `counters` as the span observer, and puts the previous observer back.
    private func observing(_ counters: HostCounters, _ body: () throws -> Void) rethrows {
        let previous = InjectionScope.spanObserver
        InjectionScope.spanObserver = counters
        defer { InjectionScope.spanObserver = previous }
        try body()
    }

    @Test("an injection span opens the .injection scope for exactly its length, nested spans once, and a throw closes it")
    func spanIsTheInjectionScope() throws {
        let counters = HostCounters()
        try observing(counters) {
            #expect(!counters.scopes.isOpen(.injection))
            try InjectionScope.injecting {
                #expect(counters.scopes.isOpen(.injection))
                try InjectionScope.injecting { #expect(counters.scopes.isOpen(.injection)) }
                #expect(counters.scopes.isOpen(.injection))
            }
            #expect(!counters.scopes.isOpen(.injection))
            #expect(throws: Thrown.self) { try InjectionScope.injecting { throw Thrown() } }
            #expect(!counters.scopes.isAnyOpen)
        }
    }

    @Test("the sampler excuses an active app inside a span and counts it outside one")
    func samplerFollowsSpans() throws {
        let counters = HostCounters()
        let sampler = ActiveSampler(counters: counters)
        try observing(counters) {
            try InjectionScope.injecting { sampler.record(isActive: true) }
            #expect(counters.snapshot().activeOutsideInjection == 0)
            sampler.record(isActive: true)
            #expect(counters.snapshot().activeOutsideInjection == 1)
        }
    }

    @Test("start makes the counters the span observer and stop lets go")
    func startAndStopWireTheObserver() {
        let previous = InjectionScope.spanObserver
        defer { InjectionScope.spanObserver = previous }
        let counters = HostCounters()
        counters.start()
        #expect(InjectionScope.spanObserver === counters)
        counters.stop()
        #expect(InjectionScope.spanObserver == nil)
    }
}
