import AppKit
import Foundation
import OffstageEngine
import SPIGuard
import Testing
import WebKit
@_spi(Check) @testable import WebKitEngine

/// The three ways a page has been hosted on this Mac, for tests that compare them (ofs-od0, ofs-03s):
/// - `hidden`: the product's default, no window (`inactiveSchedulingPolicy = .suspend`, occlusion detection on);
/// - `parked`: the probe's config b, the same view in a borderless `HostWindow` parked at (-30000, -30000) at alpha 0 with
///   occlusion detection on, so the window is occluded and the page reports hidden (`offstage-probe`, `WindowParking`);
/// - `live`: the product's live hosting, the session window (alpha 0, off every display) with occlusion detection and
///   hidden-page timer throttling off, through the engine's hosting switch.
///
/// Every mode keeps every window off every display: the parked and live windows are ordered back at alpha 0, never key,
/// and a sentinel samples this process's on-screen windows every 10 ms for the whole rig and exits at the first sighting.
/// Tests that use `parked` or `live` order a window in, so they must carry `.runsAlone`.
@MainActor
struct HostingModeRig {
    enum Mode: String, CaseIterable, Sendable {
        case hidden, parked, live
    }

    let mode: Mode
    let engine: WebKitEngine
    let session: SessionID
    let tab: TabID
    let server: FixtureServer
    let sentinel: NativeSurfaceTests.ScreenSentinel
    /// The parked mode's window.
    private(set) var parking: NSWindow?

    /// The tab's web view now.
    var view: WKWebView { try! engine.webView(of: tab) }

    /// A rig whose tab is hosted in `mode` and shows `firstPage` (loaded before the switch, so a live switch has a page to
    /// probe). The page stays in the mode across later navigations.
    static func open(_ mode: Mode, label: String, firstPage: String, configure: (WebKitEngine) -> Void = { _ in }) async throws -> HostingModeRig {
        try Task.checkCancellation()
        let sentinel = NativeSurfaceTests.ScreenSentinel(label: label)
        let server = try await FixtureServer.start()
        let engine = WebKitEngine()
        engine.actionabilityCap = .zero
        configure(engine)
        do {
            let session = try await engine.createSession(SessionOptions(storage: .ephemeral))
            let tab = try await engine.openTab(in: session)
            try #require(NativePopupSuppression.menuRoute == .menuGate, "the menu gate must be in place before the page loads")
            var rig = HostingModeRig(mode: mode, engine: engine, session: session, tab: tab, server: server, sentinel: sentinel)
            _ = try await engine.navigate(tab, to: .url(server.url(firstPage)), timeout: .seconds(30))
            switch mode {
            case .hidden: break
            case .parked: rig.park()
            case .live: _ = try await engine.switchHosting(.live, ofTab: tab)
            }
            return rig
        } catch {
            server.stop()
            sentinel.stop()
            throw error
        }
    }

    /// As the probe parks a view (`WindowParking.park` with occlusion detection on): a new borderless host window at the
    /// parking origin, alpha 0, click-through, ordered back.
    private mutating func park() {
        let view = self.view
        let size = view.frame.size == .zero ? CGSize(width: 1280, height: 800) : view.frame.size
        let window = NativePopupSuppression.HostWindow(contentRect: CGRect(origin: SessionWindow.parkedOrigin, size: size),
                                                       styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        HostWindowPolicy.apply(to: window)
        window.contentView = view
        window.alphaValue = 0
        window.ignoresMouseEvents = true
        window.orderBack(nil)
        window.setFrameOrigin(SessionWindow.parkedOrigin)
        parking = window
    }

    func navigate(_ page: String) async throws {
        _ = try await engine.navigate(tab, to: .url(server.url(page)), timeout: .seconds(30))
    }

    /// A script in the page's own world, its value passed through JSON.
    func page(_ body: String, timeout: Duration = .seconds(10)) async throws -> Any? {
        try await Self.call(body, in: view, world: .page, timeout: timeout)
    }

    /// A script in Offstage's private world, its value passed through JSON.
    func agent(_ body: String, timeout: Duration = .seconds(10)) async throws -> Any? {
        try await Self.call(body, in: view, world: WebViewFactory.agentWorld, timeout: timeout)
    }

    private static func call(_ body: String, in view: WKWebView, world: WKContentWorld, timeout: Duration) async throws -> Any? {
        let wrapped = "return JSON.stringify(await (async () => { \(body) })())"
        let text: String? = try await awaitCallback("test script", timeout: timeout) { done in
            view.callAsyncJavaScript(wrapped, arguments: [:], in: nil, in: world) { result in
                MainActor.assumeIsolated {
                    switch result {
                    case .success(let value): done(value as? String)
                    case .failure(let error): done("{\"scriptError\": \(Self.quoted(error.localizedDescription))}")
                    }
                }
            }
        }
        guard let text else { return nil }
        return try JSONSerialization.jsonObject(with: Data(text.utf8), options: [.fragmentsAllowed])
    }

    private static func quoted(_ text: String) -> String {
        let data = (try? JSONSerialization.data(withJSONObject: [text])) ?? Data("[\"?\"]".utf8)
        return String(String(data: data, encoding: .utf8)!.dropFirst().dropLast())
    }

    /// The web content process behind the tab's view now, from the session diagnostics.
    func processState() async throws -> EngineProcess? {
        let pid = try SPIWebView(view).webContentProcessIdentifier()
        return try await engine.diagnostics(of: session).processes.first { $0.pid == Int(pid) }
    }

    /// Polls until the tab's process is `suspended`, up to `limit`; how long that took, nil when it never was.
    func waitForSuspension(limit: Duration) async throws -> Duration? {
        let started = ContinuousClock.now
        while ContinuousClock.now - started < limit {
            if try await processState()?.state == .suspended { return ContinuousClock.now - started }
            try await Task.sleep(for: .milliseconds(250))
        }
        return nil
    }

    /// Nothing reached the person: no window of this process on screen, none visible but a transparent host window, the
    /// process never active, no window key.
    func checkUnseen(_ step: String, sourceLocation: SourceLocation = #_sourceLocation) {
        #expect(NativeSurfaceTests.ScreenSentinel.ownWindowsOnScreen().isEmpty, "\(step): a window on screen", sourceLocation: sourceLocation)
        let visible = NSApp.windows.filter { $0.isVisible && !($0 is NativePopupSuppression.HostWindow && $0.alphaValue == 0) }
        #expect(visible.isEmpty, "\(step): visible \(visible)", sourceLocation: sourceLocation)
        #expect(!NSRunningApplication.current.isActive && !NSApp.isActive, "\(step): the test process became active",
                sourceLocation: sourceLocation)
        #expect(NSApp.windows.allSatisfy { !$0.isKeyWindow }, "\(step): a window became key", sourceLocation: sourceLocation)
    }

    func stop(sourceLocation: SourceLocation = #_sourceLocation) async {
        checkUnseen("end", sourceLocation: sourceLocation)
        if let parking {
            let view = self.view
            parking.contentView = nil
            view.removeFromSuperview()
            parking.orderOut(nil)
            parking.close()
        }
        for summary in (try? await engine.tabs(in: session)) ?? [] { try? await engine.closeTab(summary.tab) }
        server.stop()
        #expect(sentinel.samples > 0, "the sentinel never sampled", sourceLocation: sourceLocation)
        sentinel.stop()
        #expect(!NSApp.windows.contains { $0 is NativePopupSuppression.HostWindow && $0.isVisible }, "a host window is left",
                sourceLocation: sourceLocation)
    }
}
