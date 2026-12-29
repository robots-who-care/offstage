import AppKit
import Foundation
import Testing
import SPIGuard

@testable import HostShell

@MainActor
@Suite("Invisibility counters")
struct CounterTests {
    @Test("a fresh counter set is all zero and encodes the documented key names")
    func startsAtZero() throws {
        let snapshot = HostCounters().snapshot()
        #expect(snapshot.activations == 0 && snapshot.frontmostChanges == 0)
        #expect(snapshot.ownWindowsOnDisplay == 0 && snapshot.activeOutsideInjection == 0)
        let keys = try JSONSerialization.jsonObject(with: JSONEncoder().encode(CounterSnapshot())) as? [String: Int]
        #expect(Set(keys?.keys ?? [:].keys) == [
            "activations", "deactivations", "frontmost_changes", "own_windows_on_display", "active_outside_injection",
            "alert_beeps_suppressed", "attributed_activations", "attributed_deactivations", "attributed_frontmost_changes",
            "attributed_windows_on_display",
        ])
    }

    @Test("a snapshot saved before the attributed counters existed still reads, with them at 0 (ofs-ml8.18)")
    func readsOlderSnapshot() throws {
        let older = #"{"activations":1,"deactivations":0,"frontmost_changes":2,"own_windows_on_display":0,"active_outside_injection":0,"alert_beeps_suppressed":3}"#
        let snapshot = try JSONDecoder().decode(CounterSnapshot.self, from: Data(older.utf8))
        #expect(snapshot.activations == 1 && snapshot.frontmostChanges == 2 && snapshot.alertBeepsSuppressed == 3)
        #expect(snapshot.attributedActivations == 0 && snapshot.attributedWindowsOnDisplay == 0)
    }

    @Test("inside a person-initiated span, activations, resigns and own frontmost changes are attributed (ofs-ml8.18)")
    func personSpanAttributes() {
        let counters = HostCounters()
        let watcher = FocusWatcher(counters: counters)
        counters.enterPersonSpan()
        counters.countActivation()
        counters.countDeactivation()
        watcher.recordFrontmostChange(toProcess: ProcessInfo.processInfo.processIdentifier)
        counters.leavePersonSpan()
        let snapshot = counters.snapshot()
        #expect(snapshot.activations == 0 && snapshot.deactivations == 0 && snapshot.frontmostChanges == 0)
        #expect(snapshot.attributedActivations == 1 && snapshot.attributedDeactivations == 1)
        #expect(snapshot.attributedFrontmostChanges == 1)
        counters.countActivation()
        #expect(counters.snapshot().activations == 1, "after the span, an activation is a steal again")
    }

    @Test("a window the person asked for is counted apart; any other window is still a steal (ofs-ml8.18)")
    func windowTally() {
        var tally = WindowTally()
        tally.record(visible: [10, 11], personWindows: [11])
        #expect(tally.unattributed == [10] && tally.attributed == [11])
        // The person's window is gone as an NSWindow but still listed for a moment: still theirs.
        tally.record(visible: [11, 12], personWindows: [])
        #expect(tally.unattributed == [10, 12] && tally.attributed == [11])
        // A window counted as a steal before it was marked stays counted.
        tally.record(visible: [10], personWindows: [10])
        #expect(tally.unattributed == [10, 12] && tally.attributed == [10, 11])
    }

    @Test("a person's window is marked by identity and drops out when it is released (ofs-ml8.18)")
    func personWindowMarks() {
        let counters = HostCounters()
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 10, height: 10), styleMask: [.titled], backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        #expect(!counters.isPersonWindow(window))
        counters.attributePersonWindow(window)
        #expect(counters.isPersonWindow(window))
        #expect(counters.personWindowNumbers().isEmpty, "a window never ordered in has no number")
    }

    @Test("a swallowed alert beep is counted")
    func countsBeeps() {
        AppKitPatches.suppressAlertBeeps()
        let before = HostCounters().snapshot().alertBeepsSuppressed
        NSResponder().noResponder(for: Selector(("insertText:")))
        #expect(HostCounters().snapshot().alertBeepsSuppressed == before + 1)
    }

    @Test("attribution scopes nest and close")
    func scopesNest() {
        let scopes = AttributionScopes()
        #expect(!scopes.isOpen(.humanReveal))
        scopes.within(.humanReveal) {
            scopes.within(.humanReveal) { #expect(scopes.isOpen(.humanReveal)) }
            #expect(scopes.isOpen(.humanReveal))
            #expect(!scopes.isOpen(.injection))
        }
        #expect(!scopes.isOpen(.humanReveal))
    }

    @Test("becoming active is counted")
    func countsActivation() async throws {
        let counters = HostCounters()
        let watcher = FocusWatcher(counters: counters)
        watcher.start()
        defer { watcher.stop() }
        NotificationCenter.default.post(name: NSApplication.didBecomeActiveNotification, object: nil)
        try await Task.sleep(for: .milliseconds(50))
        #expect(counters.snapshot().activations == 1)
    }

    @Test("resigning active is counted (ofs-5uz.1)")
    func countsDeactivation() async throws {
        let counters = HostCounters()
        let watcher = FocusWatcher(counters: counters)
        watcher.start()
        defer { watcher.stop() }
        NotificationCenter.default.post(name: NSApplication.didResignActiveNotification, object: nil)
        try await Task.sleep(for: .milliseconds(50))
        // Only the resign: the activation test beside it posts its own notification, which this watcher may also hear.
        #expect(counters.snapshot().deactivations == 1)
    }

    @Test("an activation or own frontmost change while an agent acts is a steal, even inside a person's span (ofs-ml8.18)")
    func agentAtWorkIsNeverThePersons() {
        let counters = HostCounters()
        let watcher = FocusWatcher(counters: counters)
        counters.enterPersonSpan()
        for scope in [AttributionScope.agentAction, .injection] {
            counters.scopes.within(scope) {
                counters.countActivation()
                watcher.recordFrontmostChange(toProcess: ProcessInfo.processInfo.processIdentifier)
            }
        }
        counters.countActivation()
        counters.leavePersonSpan()
        let snapshot = counters.snapshot()
        #expect(snapshot.activations == 2 && snapshot.frontmostChanges == 2, "both agent spans' events are steals")
        #expect(snapshot.attributedActivations == 1, "the one with no agent at work is the person's")
    }

    @Test("a steal during an agent action is never re-filed by a person's span that opens just after (ofs-ml8.18)")
    func agentStealIsNotRefiled() {
        var clock = ContinuousClock.now
        let counters = HostCounters(now: { clock })
        counters.scopes.within(.agentAction) {
            counters.countActivation()
            counters.countFrontmostChange()
        }
        clock += .milliseconds(200)
        counters.enterPersonSpan()
        counters.leavePersonSpan()
        var snapshot = counters.snapshot()
        #expect(snapshot.activations == 1 && snapshot.frontmostChanges == 1)
        #expect(snapshot.attributedActivations == 0 && snapshot.attributedFrontmostChanges == 0)

        // Nor while an agent is still at work when the span opens.
        counters.countActivation()
        counters.scopes.enter(.agentAction)
        counters.enterPersonSpan()
        counters.leavePersonSpan()
        counters.scopes.leave(.agentAction)
        snapshot = counters.snapshot()
        #expect(snapshot.activations == 2 && snapshot.attributedActivations == 0)
    }

    @Test("Offstage becoming frontmost counts unless a human revealed it")
    func countsOwnFrontmostChange() {
        // Called directly: a test process has no NSRunningApplication for itself to post.
        let counters = HostCounters()
        let watcher = FocusWatcher(counters: counters)
        watcher.recordFrontmostChange(toProcess: ProcessInfo.processInfo.processIdentifier)
        #expect(counters.snapshot().frontmostChanges == 1)
        counters.scopes.within(.humanReveal) {
            watcher.recordFrontmostChange(toProcess: ProcessInfo.processInfo.processIdentifier)
        }
        #expect(counters.snapshot().frontmostChanges == 1)
    }

    @Test("another app becoming frontmost never counts, during an agent action too: it is the user switching apps (ofs-jx1)")
    func countsForeignFrontmostChange() async throws {
        let other = try #require(NSWorkspace.shared.runningApplications.first {
            $0.processIdentifier != ProcessInfo.processInfo.processIdentifier
        })
        let counters = HostCounters()
        let watcher = FocusWatcher(counters: counters)
        watcher.start()
        defer { watcher.stop() }
        try await postFrontmostChange(to: other)
        #expect(counters.snapshot().frontmostChanges == 0)
        counters.scopes.enter(.agentAction)
        try await postFrontmostChange(to: other)
        counters.scopes.leave(.agentAction)
        #expect(counters.snapshot().frontmostChanges == 0)
    }

    @Test("a process Offstage is responsible for becoming frontmost counts, unless a human revealed it (ofs-jx1)")
    func countsResponsibleFrontmostChange() {
        let own = ProcessInfo.processInfo.processIdentifier
        let counters = HostCounters()
        let watcher = FocusWatcher(counters: counters)
        watcher.responsibleProcess = { $0 == 7_001 ? own : $0 }
        watcher.recordFrontmostChange(toProcess: 7_002)
        watcher.recordFrontmostChange(toProcess: nil)
        #expect(counters.snapshot().frontmostChanges == 0, "another app, or no process, does not count")
        watcher.recordFrontmostChange(toProcess: 7_001)
        #expect(counters.snapshot().frontmostChanges == 1)
        counters.scopes.within(.humanReveal) { watcher.recordFrontmostChange(toProcess: 7_001) }
        #expect(counters.snapshot().frontmostChanges == 1)
    }

    @Test("an active sample counts only outside an injection window and outside a person-initiated span")
    func samplesOutsideInjection() {
        let counters = HostCounters()
        let sampler = ActiveSampler(counters: counters)
        sampler.record(isActive: false)
        counters.scopes.within(.injection) { sampler.record(isActive: true) }
        counters.scopes.within(.humanReveal) { sampler.record(isActive: true) }
        #expect(counters.snapshot().activeOutsideInjection == 0)
        sampler.record(isActive: true)
        #expect(counters.snapshot().activeOutsideInjection == 1)
    }

    @Test("the sampler's timer exists only while a scope is open, and counts then")
    func samplesOnlyWhileScopeOpen() async throws {
        let counters = HostCounters()
        let sampler = ActiveSampler(counters: counters)
        sampler.start()
        defer { sampler.stop() }
        #expect(!sampler.isSampling)
        for scope in [AttributionScope.agentAction, .injection] {
            counters.scopes.enter(scope)
            #expect(sampler.isSampling)
            counters.scopes.leave(scope)
            #expect(!sampler.isSampling)
        }
        // A person-initiated span alone does not sample: the person brought Offstage forward (ofs-ml8.18).
        counters.scopes.enter(.humanReveal)
        #expect(!sampler.isSampling)
        counters.scopes.leave(.humanReveal)
        counters.scopes.enter(.agentAction)
        counters.scopes.enter(.injection)
        counters.scopes.leave(.agentAction)
        #expect(sampler.isSampling)
        counters.scopes.leave(.injection)
        #expect(!sampler.isSampling)
    }

    @Test("a sampler started inside an open scope samples at once, and stop ends it")
    func startsInsideScope() {
        let counters = HostCounters()
        let sampler = ActiveSampler(counters: counters)
        counters.scopes.enter(.agentAction)
        sampler.start()
        #expect(sampler.isSampling)
        sampler.stop()
        #expect(!sampler.isSampling)
        counters.scopes.leave(.agentAction)
        #expect(!sampler.isSampling)
    }

    @Test("the timer records an active app during a scope and nothing outside one")
    func timerRecords() async throws {
        let counters = HostCounters()
        let sampler = ActiveSampler(counters: counters, isAppActive: { true })
        sampler.start()
        defer { sampler.stop() }
        try await Task.sleep(for: .milliseconds(100))
        #expect(counters.snapshot().activeOutsideInjection == 0)
        counters.scopes.enter(.agentAction)
        // The timer runs on the main queue every 10 ms, so 200 ms is about 20 samples; with other tests holding the main
        // queue in a full run it can be far fewer, so wait for 5 with a deadline instead of for a fixed time.
        let deadline = ContinuousClock.now + .seconds(5)
        try await Task.sleep(for: .milliseconds(200))
        while counters.snapshot().activeOutsideInjection < 5, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(20))
        }
        counters.scopes.leave(.agentAction)
        let recorded = counters.snapshot().activeOutsideInjection
        #expect(recorded >= 5)
        try await Task.sleep(for: .milliseconds(100))
        #expect(counters.snapshot().activeOutsideInjection == recorded)
    }

    @Test("the window poll slows to once a second at idle and speeds up while a scope is open")
    func windowPollFollowsScopes() {
        let counters = HostCounters()
        let watcher = WindowWatcher(counters: counters)
        #expect(watcher.currentInterval == nil)
        watcher.start()
        defer { watcher.stop() }
        #expect(watcher.currentInterval == WindowWatcher.idlePollInterval)
        counters.scopes.enter(.agentAction)
        #expect(watcher.currentInterval == WindowWatcher.activePollInterval)
        counters.scopes.leave(.agentAction)
        #expect(watcher.currentInterval == WindowWatcher.idlePollInterval)
        watcher.stop()
        #expect(watcher.currentInterval == nil)
    }

    @Test("the test process has no visible windows to count")
    func noWindowsInTests() {
        #expect(OnScreenWindows.ownVisibleWindowNumbers().isEmpty)
    }

    /// A window of this process as the window server lists it.
    private func listedWindow(number: Int, pid: Int32, frame: CGRect, layer: Int = 0, alpha: Double = 1) -> [String: Any] {
        [kCGWindowNumber as String: number, kCGWindowOwnerPID as String: pid, kCGWindowLayer as String: layer,
         kCGWindowAlpha as String: alpha, kCGWindowBounds as String: frame.dictionaryRepresentation]
    }

    @Test("a window on a display that is online but asleep is counted; one off every display, or another process's, is not (ofs-coo)")
    func countsWindowOnAsleepDisplay() {
        let awake = CGRect(x: 0, y: 0, width: 1920, height: 1080)
        let asleep = CGRect(x: 1920, y: 0, width: 1280, height: 800)
        // Display 2 is asleep: online, absent from the active list. The counter reads the online list.
        let provider = DisplayGeometry.Provider(onlineIDs: { [1, 2] }, activeIDs: { [1] }, frame: { $0 == 1 ? awake : asleep })
        let displays = DisplayGeometry.frames(provider)
        let own: Int32 = 4242
        let windows = [
            listedWindow(number: 1, pid: own, frame: CGRect(x: 2160, y: 584, width: 1000, height: 200)),
            listedWindow(number: 2, pid: own, frame: CGRect(x: -20000, y: -20000, width: 400, height: 300)),
            listedWindow(number: 3, pid: own &+ 1, frame: CGRect(x: 2160, y: 584, width: 1000, height: 200)),
            listedWindow(number: 4, pid: own, frame: CGRect(x: 2160, y: 584, width: 1000, height: 200), alpha: 0),
            listedWindow(number: 5, pid: own, frame: CGRect(x: 2160, y: 584, width: 1000, height: 200), layer: 25),
        ]
        #expect(OnScreenWindows.ownVisibleWindowNumbers(in: windows, ownProcessID: own, displays: displays) == [1])
        // The active-only list would have missed it.
        let activeOnly = provider.activeIDs().map(provider.frame)
        #expect(OnScreenWindows.ownVisibleWindowNumbers(in: windows, ownProcessID: own, displays: activeOnly).isEmpty)
    }

    /// Counts calls to a provider's two lists, so a test can tell which one the production path read.
    private final class ListReads: @unchecked Sendable {
        private let lock = NSLock()
        private var onlineCount = 0
        private var activeCount = 0
        func online() { lock.withLock { onlineCount += 1 } }
        func active() { lock.withLock { activeCount += 1 } }
        var counts: (online: Int, active: Int) { lock.withLock { (onlineCount, activeCount) } }
    }

    @Test("the counter's own read of the window server uses the online display list, never the active one (ofs-coo)")
    func productionPathReadsOnlineList() {
        let reads = ListReads()
        let provider = DisplayGeometry.Provider(
            onlineIDs: { reads.online(); return [1] }, activeIDs: { reads.active(); return [] },
            frame: { _ in CGRect(x: 0, y: 0, width: 100, height: 100) })
        _ = OnScreenWindows.ownVisibleWindowNumbers(provider: provider)
        #expect(reads.counts.online == 1)
        #expect(reads.counts.active == 0)
    }

    private func postFrontmostChange(to application: NSRunningApplication) async throws {
        NSWorkspace.shared.notificationCenter.post(
            name: NSWorkspace.didActivateApplicationNotification, object: NSWorkspace.shared,
            userInfo: [NSWorkspace.applicationUserInfoKey: application])
        try await Task.sleep(for: .milliseconds(50))
    }
}
