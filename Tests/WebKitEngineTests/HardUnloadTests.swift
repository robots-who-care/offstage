import AppKit
import Darwin
import Foundation
import OffstageEngine
import SPIGuard
import Testing
import WebKit
@_spi(Check) @testable import WebKitEngine

/// The rule that decides which closed pages' processes a hard unload ends, without WebKit.
@Suite("Hard unload: which processes end", .registryIsolated, .timeLimit(.hangBackstop))
struct WebContentEndingTests {
    private final class Token {}
    private let views = (0..<4).map { _ in Token() }
    private func id(_ index: Int) -> ObjectIdentifier { ObjectIdentifier(views[index]) }
    private func page(_ index: Int, pid: pid_t, provisional: pid_t = 0) -> WebContentEnding.Page {
        WebContentEnding.Page(view: id(index), pid: pid, provisionalPID: provisional)
    }

    @Test("a process only closing pages use is ended once, through the first of them")
    func endsOnce() {
        let decisions = WebContentEnding.decide([page(0, pid: 10), page(1, pid: 10), page(2, pid: 11)],
                                                served: [10: [id(0), id(1)], 11: [id(2)]])
        #expect(decisions == [.terminate(pids: [10]), .nothingToEnd, .terminate(pids: [11])])
    }

    @Test("a process a page outside the closing ones uses is kept, for every closing page in it")
    func keepsShared() {
        let decisions = WebContentEnding.decide([page(0, pid: 10), page(1, pid: 10)], served: [10: [id(0), id(3), id(1)]])
        #expect(decisions == [.keep(sharedPID: 10), .keep(sharedPID: 10)])
    }

    @Test("a provisional process counts too: shared, the page's own process is kept as well; unshared, both end")
    func provisional() {
        #expect(WebContentEnding.decide([page(0, pid: 10, provisional: 12)], served: [10: [id(0)], 12: [id(3)]])
            == [.keep(sharedPID: 12)])
        #expect(WebContentEnding.decide([page(0, pid: 10, provisional: 12)], served: [10: [id(0)]])
            == [.terminate(pids: [10, 12])])
        #expect(WebContentEnding.decide([page(0, pid: 10, provisional: 10)], served: [10: [id(0)]]) == [.terminate(pids: [10])])
    }

    @Test("a page with no process yet has nothing to end")
    func noProcess() {
        #expect(WebContentEnding.decide([page(0, pid: 0)], served: [:]) == [.nothingToEnd])
        #expect(WebContentEnding.decide([], served: [10: [id(3)]]).isEmpty)
    }
}

/// `unload(.terminateProcesses)` in real, hidden tabs on the loopback fixture pages (ofs-vhe.28): the session's
/// WebContent processes end within 5 s, a held dialog is dismissed as an unload, and a process a page outside
/// the session uses is left running.
///
/// Every test keeps a page loaded in a second session of the same engine through the unload (one keeps it in a
/// second engine instead). The engine then keeps the network process, which every engine in this test process shares
/// (the ref oracle's hard unload once ended it and failed other suites' loads), and the keeper's own process and page
/// must come through untouched.
@MainActor
@Suite("Hard unload in hidden tabs", .serialized, .registryIsolated, .timeLimit(.hangBackstop))
struct HardUnloadTests {
    init() {
        _ = NSApplication.shared
        AppKitPatches.suppressAlertBeeps()
    }

    private struct Rig {
        let engine: WebKitEngine
        let server: FixtureServer
        let keeperSession: SessionID
        let keeper: TabID
        let keeperPID: pid_t
        let session: SessionID
        let tab: TabID
    }

    /// An engine with a keeper session holding `nav-target.html`, and the session under test with one tab, on
    /// `page` when given. Holds no web view, so nothing here keeps a closed page alive.
    private func rig(page: String?, features: SPIFeatures = .processWide) async throws -> Rig {
        let engine = WebKitEngine(spiFeatures: features)
        let server = try await FixtureServer.start()
        let keeperSession = try await engine.createSession(SessionOptions(storage: .ephemeral))
        let keeper = try await engine.openTab(in: keeperSession)
        _ = try await engine.navigate(keeper, to: .url(server.url("nav-target.html")), timeout: .seconds(15))
        let session = try await engine.createSession(SessionOptions(storage: .ephemeral))
        let tab = try await engine.openTab(in: session)
        if let page { _ = try await engine.navigate(tab, to: .url(server.url(page)), timeout: .seconds(15)) }
        return Rig(engine: engine, server: server, keeperSession: keeperSession, keeper: keeper, keeperPID: try pid(of: keeper, in: engine),
                   session: session, tab: tab)
    }

    private func pid(of tab: TabID, in engine: WebKitEngine) throws -> pid_t {
        let pid = try SPIWebView(try engine.webView(of: tab)).webContentProcessIdentifier()
        try #require(pid > 0 && pid != getpid(), "no WebContent process for the tab")
        return pid
    }

    private static func isRunning(_ pid: pid_t) -> Bool { kill(pid, 0) == 0 || errno == EPERM }

    /// Expects `pid` to exit within 5 s, polled every 10 ms, and prints how long it took (`HARD-UNLOAD <case>`).
    private static func expectGone(_ pid: pid_t, _ label: String, _ failure: String) async {
        let start = ContinuousClock.now
        while isRunning(pid), ContinuousClock.now - start <= .seconds(5) { try? await Task.sleep(for: .milliseconds(10)) }
        let (seconds, attoseconds) = (ContinuousClock.now - start).components
        let elapsed = Double(seconds) + Double(attoseconds) / 1e18
        print("HARD-UNLOAD \(label): pid \(pid) \(isRunning(pid) ? "still running" : "gone") after \(String(format: "%.3f", elapsed)) s")
        #expect(!isRunning(pid), "\(failure)")
    }

    /// The keeper still has its process and its page answers; then it is released (never hard-unloaded, so
    /// the shared network process stays), and the server stops. Nothing reached AppKit.
    private func finish(_ rig: Rig) async throws {
        #expect(Self.isRunning(rig.keeperPID), "the keeper session's process ended")
        let title = try await rig.engine.evaluate("return document.title", arguments: [:], in: rig.keeper, timeout: .seconds(5))
        #expect(title == .string("Fixture nav target"))
        try await rig.engine.unload(rig.keeperSession, depth: .releasePages)
        rig.server.stop()
        #expect(NSApp.windows.allSatisfy { !$0.isVisible }, "a window of the test process was visible")
        #expect(!NSApp.windows.contains { $0 is NSPanel }, "a panel was created")
        #expect(!NSApp.isActive)
    }

    @Test("ends the session's WebContent process within 5 s; the keeper session's process and page stay", .runLimit(.minutes(1)))
    func endsProcess() async throws {
        let rig = try await rig(page: "nav-target.html")
        let pid = try pid(of: rig.tab, in: rig.engine)
        #expect(pid != rig.keeperPID)

        try await rig.engine.unload(rig.session, depth: .terminateProcesses)
        await Self.expectGone(pid, "alone", "the WebContent process \(pid) still ran 5 s after the hard unload")
        #expect(rig.engine.lastWebContentEnding == WebContentEndingReport(terminated: [pid]))
        #expect(try await rig.engine.diagnostics(of: rig.session).processes.isEmpty)
        try await finish(rig)
    }

    @Test("with a held confirm: dismissed as an unload, the process ends and the interrupted navigate lets the view go",
          .runLimit(.minutes(1)))
    func heldDialog() async throws {
        let rig = try await rig(page: nil)
        weak var view = try rig.engine.webView(of: rig.tab)
        do {
            _ = try await rig.engine.navigate(rig.tab, to: .url(rig.server.url("dialog-tool.html?ask=confirm")), timeout: .seconds(40))
            Issue.record("the navigation finished while the page held a confirm")
        } catch {
            guard case .blockedByDialog(let dialog) = error else { throw error }
            #expect(dialog.kind == .confirm)
        }
        let pid = try pid(of: rig.tab, in: rig.engine)

        try await rig.engine.unload(rig.session, depth: .terminateProcesses)
        let notices = try await rig.engine.takePageNotices(in: rig.session)
        let dismissed = notices.events.compactMap { notice -> DialogDismissal? in
            guard case .dialogClosed(_, .dismissed(let reason)) = notice else { return nil }
            return reason
        }
        #expect(dismissed == [.sessionUnloaded])
        await Self.expectGone(pid, "held confirm", "the WebContent process \(pid) still ran 5 s after the hard unload")
        #expect(rig.engine.lastWebContentEnding?.terminated == [pid])
        // The navigate the dialog interrupted waited on WebKit, holding the tab, until its 40 s timeout; closing the
        // tab now ends that wait, so the web view goes at once.
        let deadline = ContinuousClock.now + .seconds(3)
        while view != nil, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(20)) }
        #expect(view == nil, "the closed tab's web view was still held 3 s after the unload")
        try await finish(rig)
    }

    @Test("a popup tab shares its opener's process: both close and the process is ended once", .runLimit(.minutes(1)))
    func popupAndOpener() async throws {
        let rig = try await rig(page: nil)
        let loopback = try await LoopbackServer.start()
        defer { loopback.stop() }
        let events = try await rig.engine.events(for: rig.session)
        _ = try await rig.engine.navigate(rig.tab, to: .url(loopback.url("/opener")), timeout: .seconds(15))
        _ = try await rig.engine.evaluate("window.open(address); return null",
                                          arguments: ["address": .string(loopback.url("/popup-stay").absoluteString)],
                                          in: rig.tab, timeout: .seconds(10))
        var popup: TabID?
        for await event in events {
            if case .tabOpened(let opened, _) = event { popup = opened; break }
        }
        let popupTab = try #require(popup)
        let pid = try pid(of: rig.tab, in: rig.engine)
        let deadline = ContinuousClock.now + .seconds(5)
        while (try? SPIWebView(try rig.engine.webView(of: popupTab)).webContentProcessIdentifier()) != pid, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(20))
        }
        #expect(try self.pid(of: popupTab, in: rig.engine) == pid, "the popup is not in its opener's process")

        try await rig.engine.unload(rig.session, depth: .terminateProcesses)
        #expect(rig.engine.lastWebContentEnding == WebContentEndingReport(terminated: [pid]))
        await Self.expectGone(pid, "popup and opener", "the shared process \(pid) still ran 5 s after the hard unload")
        try await finish(rig)
    }

    @Test("never ends a process a page outside the session uses; WebKit ends it once that page is gone", .runLimit(.minutes(1)))
    func sharedWithOutsidePage() async throws {
        let rig = try await rig(page: nil)
        let loopback = try await LoopbackServer.start()
        defer { loopback.stop() }
        _ = try await rig.engine.navigate(rig.tab, to: .url(loopback.url("/opener")), timeout: .seconds(15))
        // The page's window.open is answered here, not by the session: the popup is a web view outside every session
        // that shares the tab's process, as a page of another session would if WebKit ever put one there.
        let outside = OutsidePopups()
        try rig.engine.webView(of: rig.tab).uiDelegate = outside
        _ = try await rig.engine.evaluate("window.open(address); return null",
                                          arguments: ["address": .string(loopback.url("/popup-stay").absoluteString)],
                                          in: rig.tab, timeout: .seconds(10))
        let pid = try pid(of: rig.tab, in: rig.engine)
        let deadline = ContinuousClock.now + .seconds(5)
        while outside.view.map({ $0.isLoading || $0.title != "Popup stays" }) ?? true, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(20))
        }
        let popupPID = try SPIWebView(try #require(outside.view, "the page opened no popup")).webContentProcessIdentifier()
        try #require(popupPID == pid, "the outside popup is not in the tab's process")

        try await rig.engine.unload(rig.session, depth: .terminateProcesses)
        #expect(rig.engine.lastWebContentEnding == WebContentEndingReport(keptShared: [pid]))
        try await Task.sleep(for: .seconds(1))
        #expect(Self.isRunning(pid), "the hard unload ended a process a page outside the session used")
        let title = try await awaitCallback("outside page", timeout: .seconds(5)) { (done: @escaping @Sendable (String?) -> Void) in
            outside.view?.evaluateJavaScript("document.title") { value, _ in done(value as? String) }
        }
        #expect(title == "Popup stays", "the outside page stopped answering")

        outside.view = nil
        await Self.expectGone(pid, "outside page released", "WebKit kept the process 5 s after its last page went")
        try await finish(rig)
    }

    @Test("a page loaded in another engine keeps the network process every engine shares; that page still loads",
          .runLimit(.minutes(1)))
    func otherEngineKeepsNetworkProcess() async throws {
        // The keeper is in a second engine (the app has one during a dev gate run, ofs-vhe.21): before the check
        // covered every engine, this engine, with nothing left loaded, ended the network process under the other.
        let server = try await FixtureServer.start()
        let other = WebKitEngine()
        let otherSession = try await other.createSession(SessionOptions(storage: .ephemeral))
        let otherTab = try await other.openTab(in: otherSession)
        _ = try await other.navigate(otherTab, to: .url(server.url("nav-target.html")), timeout: .seconds(15))
        let otherPID = try pid(of: otherTab, in: other)
        let engine = WebKitEngine()
        let session = try await engine.createSession(SessionOptions(storage: .ephemeral))
        let tab = try await engine.openTab(in: session)
        _ = try await engine.navigate(tab, to: .url(server.url("nav-target.html")), timeout: .seconds(15))
        let pid = try pid(of: tab, in: engine)
        #expect(pid != otherPID)

        try await engine.unload(session, depth: .terminateProcesses)
        #expect(engine.lastHardUnloadKeptNetworkProcess == true, "the hard unload ended the network process another engine uses")
        await Self.expectGone(pid, "other engine keeps network", "the WebContent process \(pid) still ran 5 s after the hard unload")
        #expect(Self.isRunning(otherPID), "the other engine's page process ended")
        let title = try await other.evaluate("return document.title", arguments: [:], in: otherTab, timeout: .seconds(5))
        #expect(title == .string("Fixture nav target"))
        _ = try await other.navigate(otherTab, to: .url(server.url("nav-target.html?again")), timeout: .seconds(15))

        try await other.unload(otherSession, depth: .releasePages)
        server.stop()
        #expect(NSApp.windows.allSatisfy { !$0.isVisible }, "a window of the test process was visible")
        #expect(!NSApp.windows.contains { $0 is NSPanel }, "a panel was created")
        #expect(!NSApp.isActive)
    }

    @Test("without the SPI the closed pages are released and WebKit still ends the process within 5 s", .runLimit(.minutes(1)))
    func publicFallback() async throws {
        // Stubbed in this test's own engine alone, before its sessions exist, as a launch without the SPI would be.
        let features = RegistrySwap.ownFeatures()
        RegistrySwap.stub(disabling: .hardUnload, in: features)
        #expect(!features.isUsable(.hardUnload))
        let rig = try await rig(page: "nav-target.html", features: features)
        let pid = try pid(of: rig.tab, in: rig.engine)

        try await rig.engine.unload(rig.session, depth: .terminateProcesses)
        #expect(rig.engine.lastWebContentEnding?.fallback == "process termination unavailable")
        await Self.expectGone(pid, "public fallback", "the WebContent process \(pid) still ran 5 s after the pages were released")
        try await finish(rig)
    }
}

/// Answers a page's window.open with a web view of its own, outside every session. It is never put in a window.
@MainActor
private final class OutsidePopups: NSObject, WKUIDelegate {
    var view: WKWebView?

    func webView(_ webView: WKWebView, createWebViewWith configuration: WKWebViewConfiguration,
                 for navigationAction: WKNavigationAction, windowFeatures: WKWindowFeatures) -> WKWebView? {
        let created = WKWebView(frame: CGRect(x: 0, y: 0, width: 800, height: 600), configuration: configuration)
        view = created
        return created
    }
}
