import AppKit
@_spi(SilenceControl) import SPIGuard
import Testing

/// `AppKitPatches.withholdAlertBeepSuppression()` is the silence check's control (ofs-285.13): it must never take the
/// suppression away from a process that has it. Only the refusal is tested here; a granted withholding would leave this
/// test process without the suppression, and its beeps would reach the sound guard.
@MainActor
@Suite("Beep suppression control", .registryIsolated, .timeLimit(.hangBackstop))
struct BeepSuppressionControlTests {
    @Test("withholding is refused once the suppression is installed, and the suppression stays")
    func refusedOnceInstalled() {
        _ = NSApplication.shared
        let installed = AppKitPatches.suppressAlertBeeps()
        #expect(!installed.isEmpty && AppKitPatches.isSuppressingAlertBeeps, "\(installed)")
        #expect(!AppKitPatches.withholdAlertBeepSuppression())
        #expect(AppKitPatches.suppressAlertBeeps() == installed)
        #expect(AppKitPatches.isSuppressingAlertBeeps)
    }
}
