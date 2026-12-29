import AppKit
import Foundation
import OffstageEngine
import SPIGuard
import Testing
import WebKit
@_spi(Check) @testable import WebKitEngine

/// The polling memory (ofs-5uz.29) in real hidden tabs, on loopback fixture servers only: a page that polls every 200 ms
/// (`settle-polling.html`) reaches the cap on the full rule and is remembered as polling; the next wait in the tab settles on
/// the page's load and DOM quiet; a reload and a back navigation each end the memory with the document, and a navigation
/// during a set-aside wait gives that wait its request count back; another tab never shares it; and a page whose data request
/// is slow, alone or beside polls, stays on the full rule. The waits use a 3 s cap
/// to keep the suite short; `SettleAfterActionPageTests.pollingPage` runs the decided 10 s through the navigate tool, and
/// `SettlePollingTests` (EngineSeamTests) pins the decision's thresholds exactly.
///
/// Every test ends with the page-policy checks: no visible window, no panel or modal window, the app never active, no
/// beep, and no timer lease left on the tab.
@MainActor
@Suite("Settle polling memory in hidden tabs", .serialized, .registryIsolated, .timeLimit(.hangBackstop))
struct SettlePollingPageTests {
    init() {
        _ = NSApplication.shared
        AppKitPatches.suppressAlertBeeps()
    }

    /// Shorter than the decided 10 s, so each capped wait costs 3 s; the decision does not depend on the cap.
    private static let cap: Duration = .seconds(3)

    @MainActor
    private struct Rig {
        let engine: WebKitEngine
        let session: SessionID
        let tab: TabID
        let view: WKWebView
        let server: FixtureServer
        var signals: SettleSignals { try! engine.settleSignals(of: tab) }
    }

    private func rig() async throws -> Rig {
        let engine = WebKitEngine()
        let server = try await FixtureServer.start()
        let session = try await engine.createSession(SessionOptions(storage: .ephemeral))
        let tab = try await engine.openTab(in: session)
        return Rig(engine: engine, session: session, tab: tab, view: try engine.webView(of: tab), server: server)
    }

    private func finish(_ rig: Rig) async {
        try? await rig.engine.closeTab(rig.tab)
        rig.server.stop()
        #expect(NSApp.windows.allSatisfy { !$0.isVisible }, "a window of the test process was visible")
        #expect(!NSApp.windows.contains { $0 is NSPanel }, "a panel was created")
        #expect(NSApp.modalWindow == nil, "a modal window was running")
        #expect(!NSApp.isActive)
        #expect(BeepAttribution.suppressedBeepCount(for: rig.view) == 0, "the page beeped")
        #expect(TimerThrottlingLeases.activeCount(for: rig.view.configuration.preferences) == 0, "a timer-throttling lease outlived its wait")
    }

    private func load(_ target: NavigationTarget, in rig: Rig, tab: TabID? = nil) async throws {
        _ = try await rig.engine.navigate(tab ?? rig.tab, to: target, timeout: .seconds(15))
    }

    private func load(_ page: String, in rig: Rig, tab: TabID? = nil) async throws {
        try await load(.url(rig.server.url(page)), in: rig, tab: tab)
    }

    private func settle(_ rig: Rig, tab: TabID? = nil, cap: Duration = Self.cap, remembersPolling: Bool = true) async throws -> SettleOutcome {
        try await rig.engine.waitForSettle(in: tab ?? rig.tab, SettleRequest(cap: cap, remembersPolling: remembersPolling))
    }

    /// The polls the server answered so far.
    private func polls(_ rig: Rig) -> Int { rig.server.served.filter { $0.target.contains("tag=poll") }.count }

    @Test("a page polling every 200 ms: the first wait reaches the cap with only the network unmet and marks the document; the next settles on load and DOM quiet in under 1.5 s; another tab never shares the mark; a reload and a back navigation end it",
          .runLimit(.minutes(2)))
    func pollingPage() async throws {
        let rig = try await rig()
        try await load("nav-target.html", in: rig)
        try await load("settle-polling.html", in: rig)

        // A wait that leaves the memory alone: the rule matches, and nothing is remembered.
        let plain = try await settle(rig, remembersPolling: false)
        #expect(plain.reason == .cap && plain.unmet == [.network] && plain.polling == nil, "\(plain)")
        #expect(SettlePolling.pagePolls(plain), "the rule should match a page polling every 200 ms: \(String(describing: plain.requestChurn))")
        #expect(!rig.signals.documentPolls)

        let first = try await settle(rig)
        #expect(first.reason == .cap && first.unmet == [.network] && first.met == [.navigation, .dom] && first.polling == .found, "\(first)")
        let churn = try #require(first.requestChurn)
        #expect(churn.finished >= SettlePolling.minimumFinishedRequests && churn.longest < SettlePolling.longestPoll, "\(churn)")
        #expect(rig.signals.documentPolls)

        let pollsBefore = polls(rig)
        let next = try await settle(rig)
        #expect(next.isSettled && next.polling == .setAside && next.met == [.navigation, .dom] && next.unmet.isEmpty, "\(next)")
        #expect(next.inFlight == nil && next.requestChurn == nil, "the network signal was not observed: \(next)")
        #expect(next.elapsed < .milliseconds(1_500), "elapsed \(next.elapsed)")
        #expect(next.timersUnthrottled)
        print("SETTLE-POLLING pollingPage: first capped at \(first.elapsed) with \(churn.finished) requests finished (longest \(churn.longest)); next settled in \(next.elapsed), \(polls(rig) - pollsBefore) polls answered meanwhile")

        // Another tab in the same session never had the mark: its first wait is the full rule, and finds polling itself.
        let other = try await rig.engine.openTab(in: rig.session)
        try await load("settle-polling.html?tab=2", in: rig, tab: other)
        #expect(try rig.engine.settleSignals(of: other).documentPolls == false)
        let otherWait = try await settle(rig, tab: other)
        #expect(otherWait.reason == .cap && otherWait.unmet == [.network] && otherWait.polling == .found, "\(otherWait)")
        try await rig.engine.closeTab(other)
        #expect(rig.signals.documentPolls, "the first tab's mark held through the other tab's wait")

        // A reload is a new document: the mark ends, and the next wait is the full rule again.
        try await load(.reload, in: rig)
        #expect(!rig.signals.documentPolls, "the reload's commit ended the mark")
        let reloaded = try await settle(rig)
        #expect(reloaded.reason == .cap && reloaded.unmet == [.network] && reloaded.polling == .found, "\(reloaded)")
        #expect(rig.signals.documentPolls)

        // Back to the page before: the mark ends with this document too, and the quiet page settles on all three signals.
        try await load(.back, in: rig)
        #expect(!rig.signals.documentPolls, "the back navigation's commit ended the mark")
        let back = try await settle(rig)
        #expect(back.isSettled && back.polling == nil && back.met == [.navigation, .network, .dom] && back.inFlight == 0, "\(back)")
        await finish(rig)
    }

    /// The set-aside wait cannot settle on the polling page, whose DOM a script now changes every 100 ms, so it can only
    /// settle on the new document. Without the take-back it would settle on the new page's load and DOM quiet, about 500 ms
    /// after its load and before its 700 ms fetch is answered.
    @Test("a navigation during a wait that set the request count aside: the new document gets the full rule from its commit, so the wait waits for the new page's data request",
          .runLimit(.minutes(1)))
    func navigationDuringSetAside() async throws {
        let rig = try await rig()
        try await load("settle-polling.html", in: rig)
        let first = try await settle(rig)
        try #require(first.polling == .found && rig.signals.documentPolls, "\(first)")
        _ = try await rig.engine.evaluate("setInterval(() => { document.getElementById('status').textContent = String(Date.now()); }, 100); return true",
                                          arguments: [:], in: rig.tab, timeout: .seconds(5))

        let waiting = Task { @MainActor in try await rig.engine.waitForSettle(in: rig.tab, SettleRequest(cap: .seconds(8))) }
        try await Task.sleep(for: .milliseconds(300))
        try await load("settle-late-data.html?ms=700", in: rig)
        let crossed = try await waiting.value
        let returned = ContinuousClock.now
        #expect(crossed.isSettled && crossed.polling == nil && crossed.met == [.navigation, .network, .dom] && crossed.inFlight == 0, "\(crossed)")
        let fetch = rig.server.served.last { $0.target.contains("tag=late-data") }
        let answered = try #require(fetch?.answered, "the new page's fetch was never answered")
        #expect(answered < returned, "the wait settled before the new page's data arrived")
        #expect(!rig.signals.documentPolls)
        await finish(rig)
    }

    @Test("a page whose one data request is slow (the server holds it) reaches the cap on the full rule and is not marked, wait after wait; polls beside a slow request are not marked either",
          .runLimit(.minutes(1)))
    func slowRequest() async throws {
        let rig = try await rig()
        FixtureServer.inlinePages.withLock {
            $0["settle-slow-data.html"] = """
                <!doctype html><title>slow data</title><body><p>fx-slow-data</p><script>
                addEventListener('load', () => fetch('/hold', { cache: 'no-store' }).catch(() => {}));
                </script></body>
                """
        }
        try await load("settle-slow-data.html", in: rig)
        let slow = try await settle(rig)
        #expect(slow.reason == .cap && slow.unmet == [.network] && slow.polling == nil && slow.inFlight == 1, "\(slow)")
        #expect(slow.requestChurn?.finished == 0 && (slow.requestChurn?.longest ?? .zero) >= SettlePolling.longestPoll,
                "\(String(describing: slow.requestChurn))")
        #expect(!rig.signals.documentPolls)
        let again = try await settle(rig, cap: .seconds(1))
        #expect(again.reason == .cap && again.unmet == [.network] && again.polling == nil, "still the full rule: \(again)")

        try await load("settle-polling.html?hold=1&holdPath=/hold", in: rig)
        let beside = try await settle(rig)
        #expect(beside.reason == .cap && beside.unmet == [.network] && beside.polling == nil, "\(beside)")
        let churn = try #require(beside.requestChurn)
        #expect(churn.finished >= SettlePolling.minimumFinishedRequests && churn.longest >= SettlePolling.longestPoll,
                "the page polled beside the held request: \(churn)")
        #expect(!rig.signals.documentPolls)
        await finish(rig)
    }
}
