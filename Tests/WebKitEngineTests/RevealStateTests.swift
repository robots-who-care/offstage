import AppKit
import OffstageEngine
import SPIGuard
import Testing
import WebKit
@_spi(Check) @testable import WebKitEngine

/// The reveal state the NSEvent route obeys (ofs-5uz.1): `NativePopupSuppression.setRevealed` is the one place a
/// session is marked revealed to the person, and the injection scope (`InjectionScope.injecting`) refuses while any
/// session is. Nothing is revealed here: the web view stays windowless and no input is sent; only the state is flipped.
@MainActor
@Suite("Reveal state for the injection scope", .registryIsolated, .timeLimit(.hangBackstop))
struct RevealStateTests {
    init() { _ = NSApplication.shared }

    @Test("marking a session revealed counts it for the injection scope, and hiding it again lets go", .runLimit(.minutes(1)))
    func setRevealedReachesTheScope() async throws {
        let engine = WebKitEngine()
        let session = try await engine.createSession(SessionOptions(storage: .ephemeral))
        let tab = try await engine.openTab(in: session)
        let webView = try engine.webView(of: tab)
        #expect(webView.window == nil)
        let before = InjectionScope.revealedCount
        NativePopupSuppression.setRevealed(true, for: webView)
        #expect(InjectionScope.revealedCount == before + 1)
        #expect(!NativePopupSuppression.isHiddenSessionView(webView))
        NativePopupSuppression.setRevealed(false, for: webView)
        #expect(InjectionScope.revealedCount == before)
        #expect(NativePopupSuppression.isHiddenSessionView(webView))
        try await engine.unload(session, depth: .releasePages)
    }
}
