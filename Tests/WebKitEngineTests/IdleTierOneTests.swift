import AppKit
import Foundation
@testable import MCPHost
import OffstageEngine
import RelayWire
import MCPTools
import SPIGuard
import Synchronization
import Testing
import WebKit
@_spi(Check) @testable import WebKitEngine

/// Idle tier 1 (ofs-3jg.5) on the loopback fixture `hosting-switch.html`, through the whole path: the idle clock (ofs-3jg.4,
/// a hand-moved clock and a hand-fired wake, so no test waits 60 s), the registry's tier 1, and the WebKit session's
/// session-level switch to hidden. A live tab goes back to hidden in a new view whose process is suspended within 30 s, the
/// first reply after it says the page was loaded again, the next read and click wake it and succeed, and a tab already
/// hidden in a view that was never live is left alone; a tab whose view cannot be replaced safely goes hidden in place, with
/// the reason in status; a live tab's running call refuses tier 1; a call that begins while tier 1 waits for its turn skips it.
///
/// Safety as in `HostingSwitchTests`: live tabs sit in the parked host window (alpha 0, far off every display, never key,
/// never ordered front); a sentinel samples this process's on-screen windows every 10 ms for each whole test and exits the
/// process at the first sighting; no test clicks or keys into a picker, plays sound or touches the clipboard. Every test runs
/// alone (`.runsAlone`): a live host window is ordered in, which other suites' "no window visible" checks would see.
@MainActor
@Suite("Idle tier 1 on WebKit", .serialized, .registryIsolated, .timeLimit(.hangBackstop))
struct IdleTierOneTests {
    init() {
        _ = NSApplication.shared
        AppKitPatches.suppressAlertBeeps()
    }

    /// The wake a test fires by hand.
    final class HandWake: IdleWakeScheduling {
        private let wake = Mutex<(@Sendable () -> Void)?>(nil)

        func arm(at date: Date?, _ wake: @escaping @Sendable () -> Void) {
            self.wake.withLock { $0 = date == nil ? nil : wake }
        }

        func fire() {
            let wake = wake.withLock { $0 }
            wake?()
        }
    }

    /// The idle clock's time, moved by hand.
    final class Time: Sendable {
        private let moment = Mutex(Date(timeIntervalSince1970: 1_800_000_000))
        var now: Date { moment.withLock { $0 } }
        func advance(by seconds: TimeInterval) { moment.withLock { $0 = $0.addingTimeInterval(seconds) } }
    }

    final class Lines: Sendable {
        private let lines = Mutex<[String]>([])
        var all: [String] { lines.withLock { $0 } }
        func add(_ line: String) { lines.withLock { $0.append(line) } }
    }

    struct Rig {
        let page: HostingSwitchTests.Rig
        let registry: SessionRegistry
        let idle: SessionIdleClock
        let time: Time
        let wake: HandWake
        let lines: Lines
        let claudeSessionID: String

        /// A call of the session ends now, the clock moves on by `seconds` and the wake fires; returns once the tier actions
        /// it started have finished.
        func idleAfterCall(for seconds: TimeInterval) async {
            fireAfterCall(for: seconds)
            await idle.tierActionsFinished()
        }

        /// `idleAfterCall` without waiting for the tier actions.
        func fireAfterCall(for seconds: TimeInterval) {
            idle.callBegan(claudeSessionID)
            idle.callEnded(claudeSessionID)
            time.advance(by: seconds)
            wake.fire()
        }

        /// The page-reload notices the next reply on the session would carry (taking every notice).
        func reloadNotices() async throws -> [PageNotice] {
            try await page.engine.takePageNotices(in: page.session).events.filter {
                if case .pageReloaded = $0 { true } else { false }
            }
        }

        var status: SessionIdleStatus? { registry.idleStatus(ofClaudeSession: claudeSessionID) }

        func stop() async {
            await page.stop()
            await registry.end(claudeSessionID: claudeSessionID)
        }
    }

    /// Holds a hosting switch at its probe until the test opens it.
    @MainActor
    final class Hold {
        private var waiting: CheckedContinuation<Void, Never>?
        private var isOpen = false
        private(set) var entered = false

        func wait() async {
            entered = true
            guard !isOpen else { return }
            await withCheckedContinuation { waiting = $0 }
        }

        func open() {
            isOpen = true
            waiting?.resume()
            waiting = nil
        }
    }

    /// A registry with an idle clock over a WebKit engine, one ephemeral session and one hidden tab on
    /// `hosting-switch.html?step=1`. A test canceled before it starts makes nothing.
    private func rig(_ label: String) async throws -> Rig {
        try Task.checkCancellation()
        let sentinel = NativeSurfaceTests.ScreenSentinel(label: label)
        let guardian = HostingSwitchTests.Guardian()
        let server = try await FixtureServer.start()
        let engine = WebKitEngine()
        engine.actionabilityCap = .zero
        let time = Time(), wake = HandWake(), lines = Lines()
        let idle = SessionIdleClock(now: { time.now }, wake: wake, log: { lines.add($0) })
        let registry = SessionRegistry(engine: engine, idle: idle)
        registry.startIdleClock()
        let id = "idle-tier-one-tests-\(UUID().uuidString.prefix(8))"
        do {
            let attachment = registry.ledger.attach(HelperHello(
                claudeSessionID: id, claudeProjectDirectory: "/work/project", currentDirectory: "/work/project",
                parentProcessID: 4000, helperProcessID: 5000, isReconnect: false, profileFlag: nil, profileEnvironment: nil))
            let caller = CallerIdentity(claudeSessionID: id, projectDirectory: "/work/project", connectionID: attachment.connectionID)
            let session = try await registry.engineSession(for: caller)
            let tab = try await registry.openTab(for: caller)
            // The factory installs the gate with the first web view; nothing has loaded yet.
            try #require(NativePopupSuppression.menuRoute == .menuGate, "the menu gate must be in place before the page loads")
            _ = try await engine.navigate(tab, to: .url(server.url("hosting-switch.html?step=1")), timeout: .seconds(30))
            let page = HostingSwitchTests.Rig(engine: engine, session: session, tab: tab, server: server, sentinel: sentinel,
                                              guardian: guardian)
            try #require(page.view.window == nil, "a new tab is hidden")
            return Rig(page: page, registry: registry, idle: idle, time: time, wake: wake, lines: lines, claudeSessionID: id)
        } catch {
            await registry.end(claudeSessionID: id)
            server.stop()
            sentinel.stop()
            throw error
        }
    }

    @Test("a live tab at tier 1 goes back to hidden in a new view, its process is suspended within 30 s, the next read and click succeed; a hidden suspended tab is left alone",
          .runLimit(.minutes(2)), .runsAlone)
    func liveTabSuspendsAndWakes() async throws {
        let rig = try await rig("idle-tier-one")
        let engine = rig.page.engine, tab = rig.page.tab
        _ = try await engine.switchHosting(.live, ofTab: tab)
        try #require(rig.page.view.window != nil, "the tab is live")
        rig.page.checkUnseen("live")
        weak let liveView = rig.page.view

        // Tier 1 at 60 s: the clock, the registry and the session-level switch.
        await rig.idleAfterCall(for: 59)
        #expect(try await engine.hostingMode(ofTab: tab) == .live, "nothing before 60 s")
        rig.time.advance(by: 1)
        rig.wake.fire()
        await rig.idle.tierActionsFinished()
        let switchedAt = ContinuousClock.now
        let last = try #require(rig.status?.lastTier1, "status shows the tier 1 pass")
        let report = try #require(last.tabs.first, "\(last)")
        #expect(last.tabs.count == 1 && last.idleSeconds == 60 && last.problem == nil, "\(last)")
        #expect(report.tab == tab.rawValue && report.from == "live" && report.to == "hidden", "\(report)")
        #expect(report.method == "replaced" && report.willSuspend, "\(report)")
        #expect(report.reason?.hasPrefix("idle tier 1: the session had no call and nothing from the person for 60 s") == true, "\(report)")
        #expect(try await engine.hostingMode(ofTab: tab) == .hidden)
        #expect(try await engine.hostingMode(of: rig.page.session) == .hidden)
        #expect(rig.page.view !== liveView && rig.page.view.window == nil, "a new hidden view")
        let kept = try await engine.diagnostics(of: rig.page.session).automaticSwitches ?? []
        #expect(kept.contains { $0.tab == tab && $0.reason?.hasPrefix("idle tier 1") == true }, "kept as an automatic switch: \(kept)")
        #expect(rig.lines.all.contains { $0.contains("tier 1 after 60 s") && $0.contains("1 will suspend") && !$0.contains(rig.claudeSessionID) },
                "\(rig.lines.all)")
        rig.page.checkUnseen("tier 1")

        let (elapsed, process) = try await rig.page.waitForSuspension(limit: .seconds(30) - (ContinuousClock.now - switchedAt))
        #expect(elapsed != nil, "the page's process was not suspended within 30 s of tier 1: \(String(describing: process))")
        let released = ContinuousClock.now + .seconds(10)
        while liveView != nil, ContinuousClock.now < released { try await Task.sleep(for: .milliseconds(100)) }
        #expect(liveView == nil, "the live view was released")

        // The next action wakes the page and succeeds, and its reply says the page was loaded again.
        let content = try await engine.read(tab, as: .text, timeout: .seconds(20))
        #expect(content.body.contains("Press"), "\(content.body.prefix(200))")
        #expect(try await rig.reloadNotices() == [.pageReloaded(tab: tab, cause: .idleTierOne(idleSeconds: 60))],
                "the first reply after tier 1 does not say the page was loaded again")
        let clicked = try await engine.perform(.click(.role("button", name: "Press")), in: tab, timeout: .seconds(15))
        #expect(clicked.route == .spi, "a hidden tab is clicked through the SPI route: \(clicked)")
        let log = try await rig.page.script("return window.__hs.log") as? [[String: Any]] ?? []
        #expect(log.contains { $0["type"] as? String == "click" && $0["id"] as? String == "button" && $0["trusted"] as? Bool == true },
                "\(log)")

        // A second tier 1 leaves a tab hidden in a view that was never live alone: no report, the same view and process.
        let (suspendedAgain, _) = try await rig.page.waitForSuspension()
        #expect(suspendedAgain != nil, "the page suspended again after the click")
        let view = ObjectIdentifier(rig.page.view)
        let pid = try SPIWebView(rig.page.view).webContentProcessIdentifier()
        await rig.idleAfterCall(for: 60)
        let second = try #require(rig.status?.lastTier1)
        #expect(second.tabs.isEmpty && second.problem == nil, "\(second)")
        let pidAfter = try SPIWebView(rig.page.view).webContentProcessIdentifier()
        #expect(ObjectIdentifier(rig.page.view) == view && pidAfter == pid, "the same view and process")
        #expect(try await rig.page.process()?.state == .suspended, "the page was not woken")
        #expect(try await rig.reloadNotices().isEmpty, "nothing was loaded again")
        rig.page.checkUnseen("second tier 1")
        await rig.stop()
    }

    @Test("a live tab whose view cannot be replaced safely (typed input) goes hidden in place at tier 1, the reason in status; the next read succeeds",
          .runLimit(.minutes(1)), .runsAlone)
    func unsafeTabStaysAsSwitchDecides() async throws {
        let rig = try await rig("idle-tier-one-typed")
        let engine = rig.page.engine, tab = rig.page.tab
        _ = try await engine.switchHosting(.live, ofTab: tab)
        _ = try await rig.page.script("document.getElementById('text').value = 'typed'; return true")
        let view = ObjectIdentifier(rig.page.view)

        await rig.idleAfterCall(for: 60)
        let last = try #require(rig.status?.lastTier1)
        let report = try #require(last.tabs.first, "\(last)")
        #expect(report.method == "in-place" && !report.willSuspend, "\(report)")
        #expect(report.reason?.hasPrefix("idle tier 1: ") == true && report.reason?.contains("1 form field changed") == true, "\(report)")
        #expect(ObjectIdentifier(rig.page.view) == view && rig.page.view.window == nil, "the same view, now hidden")
        #expect(try await engine.hostingMode(ofTab: tab) == .hidden)
        #expect(rig.lines.all.contains { $0.contains("0 will suspend") && $0.contains("tab \(tab.rawValue) in-place, will not suspend") },
                "\(rig.lines.all)")
        #expect(try await rig.page.script("return document.getElementById('text').value") as? String == "typed", "the typed text stayed")
        #expect(try await rig.reloadNotices().isEmpty, "a page that went hidden in place was not loaded again")

        // The next idle period checks the page again and still cannot replace it: the pass shows it, but the unchanged report
        // is not kept again among the automatic switches, where it would push out the others.
        await rig.idleAfterCall(for: 60)
        let again = try #require(rig.status?.lastTier1?.tabs.first)
        #expect(again.method == "unchanged" && !again.willSuspend && again.reason?.contains("1 form field changed") == true, "\(again)")
        let kept = try await engine.diagnostics(of: rig.page.session).automaticSwitches ?? []
        #expect(kept.filter { $0.reason?.hasPrefix("idle tier 1") == true }.map(\.method) == [.inPlace], "\(kept)")
        let content = try await engine.read(tab, as: .text, timeout: .seconds(20))
        #expect(content.body.contains("Press"))
        rig.page.checkUnseen("tier 1 in place")
        await rig.stop()
    }

    @Test("a call running on a live tab refuses tier 1: the pass's problem says why, the tab stays live in the same view, and nothing is told",
          .runLimit(.minutes(1)), .runsAlone)
    func runningCallRefuses() async throws {
        let rig = try await rig("idle-tier-one-call")
        let engine = rig.page.engine, tab = rig.page.tab
        _ = try await engine.switchHosting(.live, ofTab: tab)
        let view = ObjectIdentifier(rig.page.view)
        // A script that awaits a promise keeps its call open in the page. The idle clock sees only calls at the host, so here
        // only the switch's own refusal guards the page.
        let held = Task { @MainActor in
            try await engine.evaluate("await new Promise(r => setTimeout(r, 4000)); return 1", arguments: [:], in: tab, timeout: .seconds(20))
        }
        let started = ContinuousClock.now + .seconds(10)
        while !rig.page.page.hasPageCallRunning, ContinuousClock.now < started { try await Task.sleep(for: .milliseconds(10)) }
        try #require(rig.page.page.hasPageCallRunning, "the script call did not start")

        await rig.idleAfterCall(for: 60)
        try #require(rig.page.page.hasPageCallRunning, "the script call ended before tier 1 ran, so the test shows nothing")
        let last = try #require(rig.status?.lastTier1)
        #expect(last.tabs.isEmpty && last.problem?.contains("tab \(tab.rawValue) has a call running") == true, "\(last)")
        #expect(try await engine.hostingMode(ofTab: tab) == .live, "the page left live hosting")
        #expect(ObjectIdentifier(rig.page.view) == view && rig.page.view.window != nil, "the same view, still in the session window")
        #expect(rig.lines.all.contains { $0.contains("left browser") && $0.contains("has a call running") && !$0.contains(rig.claudeSessionID) },
                "\(rig.lines.all)")
        #expect(try await held.value == .number(1))
        #expect(try await rig.reloadNotices().isEmpty)
        rig.page.checkUnseen("tier 1 refused")
        await rig.stop()
    }

    @Test("a call that begins while tier 1 waits behind a running switch skips it, with nothing moved; the next period's tier 1 replaces the page, and a click by a ref from before is refused with the reload notice",
          .runLimit(.minutes(1)), .runsAlone)
    func callBeforeSwitchTurnSkips() async throws {
        let rig = try await rig("idle-tier-one-skip")
        let engine = rig.page.engine, tab = rig.page.tab
        let switches = try engine.session(rig.page.session).hostingSwitches

        // A switch to live holds the session's switch queue until the test lets it go on.
        let hold = Hold()
        switches.enteringWindowProbe = { _ in await hold.wait() }
        let toLive = Task { @MainActor in try await engine.switchHosting(.live, ofTab: tab) }
        let entered = ContinuousClock.now + .seconds(10)
        while !hold.entered, ContinuousClock.now < entered { try await Task.sleep(for: .milliseconds(5)) }
        try #require(hold.entered, "the switch to live did not reach its probe")

        // Tier 1 passes the clock's and the registry's checks and waits for its turn; then the agent's next call begins.
        rig.fireAfterCall(for: 60)
        let queued = ContinuousClock.now + .seconds(10)
        while switches.waitingSwitches == 0, ContinuousClock.now < queued { try await Task.sleep(for: .milliseconds(5)) }
        try #require(switches.waitingSwitches == 1, "tier 1 did not reach the switch queue")
        rig.idle.callBegan(rig.claudeSessionID)
        hold.open()
        _ = try await toLive.value
        switches.enteringWindowProbe = nil
        await rig.idle.tierActionsFinished()

        #expect(rig.status?.lastTier1 == nil, "tier 1 kept a pass: \(String(describing: rig.status?.lastTier1))")
        #expect(try await engine.hostingMode(ofTab: tab) == .live, "tier 1 moved the page although a call had begun")
        #expect(rig.lines.all.contains { $0.contains("tier 1 after 60 s skipped for browser") && !$0.contains(rig.claudeSessionID) },
                "\(rig.lines.all)")
        let kept = try await engine.diagnostics(of: rig.page.session).automaticSwitches ?? []
        #expect(!kept.contains { $0.reason?.hasPrefix("idle tier 1") == true }, "\(kept)")
        #expect(try await rig.reloadNotices().isEmpty)
        rig.page.checkUnseen("skipped")

        // The call reads the page and ends; the new idle period's tier 1 replaces the live page.
        _ = try await engine.read(tab, as: .snapshot, timeout: .seconds(20))
        let ref = try #require(try engine.readerBridge(for: tab).held?.lines.first { $0.name == "Press" }?.ref)
        let liveView = ObjectIdentifier(rig.page.view)
        rig.idle.callEnded(rig.claudeSessionID)
        rig.time.advance(by: 60)
        rig.wake.fire()
        await rig.idle.tierActionsFinished()
        let report = try #require(rig.status?.lastTier1?.tabs.first)
        #expect(report.method == "replaced" && report.willSuspend, "\(report)")
        #expect(ObjectIdentifier(rig.page.view) != liveView && rig.page.view.window == nil, "a new hidden view")

        // A click by the ref from before tier 1 is refused as stale, and its reply says why: the page was loaded again.
        do {
            _ = try await engine.perform(.click(.ref(ref)), in: tab, timeout: .seconds(15))
            Issue.record("a ref from before tier 1 still resolved")
        } catch {
            guard case .staleRef = error else {
                Issue.record("not a stale ref: \(error)")
                return await rig.stop()
            }
        }
        let notices = try await rig.reloadNotices()
        #expect(notices == [.pageReloaded(tab: tab, cause: .idleTierOne(idleSeconds: 60))], "\(notices)")
        let line = PageNoticeText.notices(for: PageNotices(events: notices), actingOn: tab).first?.line ?? ""
        #expect(line.hasPrefix("The page on this tab was loaded again: the session had no call and nothing from the person for 60 s")
                && line.hasSuffix("refs from before are stale: read the page again."), "\(line)")
        rig.page.checkUnseen("tier 1 after the skip")
        await rig.stop()
    }
}
