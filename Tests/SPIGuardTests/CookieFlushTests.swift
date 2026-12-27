import SPIGuard
import Testing
import WebKit

/// The guarded cookie flush (`persistence.cookie-flush`, bug ofs-1t4.22). Only a non-persistent
/// store is used, so nothing is written anywhere.
@MainActor
@Suite("Cookie flush", .serialized, .registryIsolated, .timeLimit(.hangBackstop))
struct CookieFlushTests {
    @Test("the cookie flush is available on this macOS and calls back for an ephemeral store")
    func flushCallsBack() async throws {
        #expect(SPIRegistry.isUsable(.cookieFlush))
        try await SPIConfiguration.flushCookiesToDisk(of: .nonPersistent(), timeout: .seconds(10))
    }

    @Test("a stubbed flush selector makes the wrapper throw instead of calling WebKit", .stubsRegistry)
    func stubbedFlushThrows() async {
        RegistrySwap.stub(disabling: .cookieFlush)
        defer { RegistrySwap.restore() }
        #expect(!SPIRegistry.isUsable(.cookieFlush))
        await #expect(throws: SPIError.self) {
            try await SPIConfiguration.flushCookiesToDisk(of: .nonPersistent())
        }
    }
}
