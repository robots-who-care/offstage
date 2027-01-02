import Foundation
import MCPTools
import OffstageEngine
import RelayWire
import Synchronization
import Testing
@testable import MCPHost

/// The idle clock (ofs-3jg.4) with a hand-moved clock and a hand-fired wake: no test waits for a tier in real time.

/// The wake a test fires by hand: it records the date the clock armed last.
private final class HandWake: IdleWakeScheduling {
    private let state = Mutex<(date: Date?, wake: (@Sendable () -> Void)?, arms: Int)>((nil, nil, 0))
    var armed: Date? { state.withLock { $0.date } }
    var arms: Int { state.withLock { $0.arms } }

    func arm(at date: Date?, _ wake: @escaping @Sendable () -> Void) {
        state.withLock { $0 = (date, date == nil ? nil : wake, $0.arms + 1) }
    }

    /// Fires the wake the clock armed, as the timer would at (or after) its date.
    func fire() {
        let wake = state.withLock { $0.wake }
        wake?()
    }
}

/// The tiers a clock reached, in order.
private final class Reached: Sendable {
    private let all = Mutex<[(session: String, tier: IdleTier, idleFor: Duration)]>([])
    var tiers: [IdleTier] { all.withLock { $0.map(\.tier) } }
    var entries: [(session: String, tier: IdleTier, idleFor: Duration)] { all.withLock { $0 } }
    func add(_ session: String, _ tier: IdleTier, _ idleFor: Duration) { all.withLock { $0.append((session, tier, idleFor)) } }
}

private final class LogLines: Sendable {
    private let lines = Mutex<[String]>([])
    var all: [String] { lines.withLock { $0 } }
    func add(_ line: String) { lines.withLock { $0.append(line) } }
}

private final class Flag: Sendable {
    private let value = Mutex(false)
    var isSet: Bool { value.withLock { $0 } }
    func set(_ new: Bool) { value.withLock { $0 = new } }
}

/// Holds each tier action at its start until the test opens it, and says which tiers got there.
private final class Gate: Sendable {
    private struct State {
        var entered: [IdleTier] = []
        var isOpen = false
        var waiting: [CheckedContinuation<Void, Never>] = []
    }

    private let state = Mutex(State())
    var entered: [IdleTier] { state.withLock { $0.entered } }

    func pass(_ tier: IdleTier) async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            let open = state.withLock { state in
                state.entered.append(tier)
                if !state.isOpen { state.waiting.append(continuation) }
                return state.isOpen
            }
            if open { continuation.resume() }
        }
    }

    func open() {
        let waiting = state.withLock { state in
            state.isOpen = true
            defer { state.waiting = [] }
            return state.waiting
        }
        for continuation in waiting { continuation.resume() }
    }

    /// Holds the tier actions that come from now on.
    func close() { state.withLock { $0.isOpen = false } }

    /// Waits (up to 5 s) until `count` tier actions have reached the gate.
    func waitUntilEntered(_ count: Int) async {
        let deadline = ContinuousClock.now + .seconds(5)
        while entered.count < count, ContinuousClock.now < deadline { try? await Task.sleep(for: .milliseconds(1)) }
    }
}

private struct ClockRig {
    let time = TestClock()
    let wake = HandWake()
    let reached = Reached()
    let handoff = Flag()
    let reveals = SessionReveals()
    let idle: SessionIdleClock

    init(timeouts: IdleTimeouts = .standard, started: Bool = true) {
        let time = time, handoff = handoff
        idle = SessionIdleClock(timeouts: timeouts, reveals: reveals, handoffOpen: { _ in handoff.isSet },
                                now: { time.now }, wake: wake)
        if started { start() }
    }

    func start(known: @escaping @Sendable (String) -> Bool = { _ in true }) {
        let reached = reached
        idle.start(isKnown: known) { session, tier, idleFor, _ in
            reached.add(session, tier, idleFor)
            return nil
        }
    }

    /// Starts the clock with a handler that waits at `gate` first (as the real one hops to the registry and the engine),
    /// then acts (records in `acted`) only if `stillIdle` still says so, as the real switch checks before it touches a page.
    func start(gate: Gate, acted: Reached) {
        idle.start(isKnown: { _ in true }) { session, tier, idleFor, stillIdle in
            await gate.pass(tier)
            if stillIdle() { acted.add(session, tier, idleFor) }
            return nil
        }
    }

    /// Moves the clock on and fires the wake, without waiting for the tier actions it started.
    func fire(after seconds: TimeInterval) {
        time.advance(by: seconds)
        wake.fire()
    }

    /// Moves the clock on and fires the wake, then waits for the tier actions it started.
    func advance(by seconds: TimeInterval) async {
        time.advance(by: seconds)
        wake.fire()
        await idle.tierActionsFinished()
    }

    /// One call of the session, begun and ended now.
    func call(_ session: String = "a") {
        idle.callBegan(session)
        idle.callEnded(session)
    }

    func status(_ session: String = "a") -> SessionIdleStatus { idle.status(of: session) }
}

@Suite("Idle clock: idle periods, pauses and tiers (ofs-3jg.4)")
struct SessionIdleClockTests {
    @Test("nothing runs before the session's first call ends, and the wake is not armed")
    func notStartedBeforeFirstCall() async {
        let rig = ClockRig()
        #expect(rig.status().state == .notStarted)
        rig.idle.callBegan("a")
        #expect(rig.status().state == .paused && rig.status().pausedBecause == [.call])
        #expect(rig.wake.armed == nil)
        await rig.advance(by: 3_600)
        #expect(rig.reached.tiers.isEmpty)
    }

    @Test("a call's end starts the idle period: tier 1 comes 60 s later, once, and the wake moves on to tier 2")
    func tierOneOnScheduleOnce() async {
        let rig = ClockRig()
        let start = rig.time.now
        rig.call()
        let status = rig.status()
        #expect(status.state == .running && status.idleSince == start && status.nextTier == 1)
        #expect(status.dueAt == start.addingTimeInterval(60) && rig.wake.armed == start.addingTimeInterval(60))
        #expect(status.timeouts.tier1Seconds == 60 && status.timeouts.tier2Seconds == 1_800 && status.timeouts.tier3Seconds == 28_800)
        #expect(status.timeouts.source == "standard")

        await rig.advance(by: 59)  // a wake that comes early reaches nothing
        #expect(rig.reached.tiers.isEmpty)
        await rig.advance(by: 1)
        #expect(rig.reached.tiers == [.one])
        #expect(rig.reached.entries.first?.idleFor == .seconds(60))
        #expect(rig.wake.armed == start.addingTimeInterval(1_800))
        rig.wake.fire()  // a second wake at the same time reaches nothing more
        await rig.idle.tierActionsFinished()
        #expect(rig.reached.tiers == [.one])
        let after = rig.status()
        #expect(after.nextTier == 2 && after.reached?.map(\.tier) == [1] && after.reached?.first?.at == start.addingTimeInterval(60))
    }

    @Test("each call's end starts the idle period again, and a tier reached is reached again after the next call")
    func resetOnCallEnd() async {
        let rig = ClockRig()
        let start = rig.time.now
        rig.call()
        await rig.advance(by: 30)
        rig.call()
        #expect(rig.status().idleSince == start.addingTimeInterval(30))
        #expect(rig.wake.armed == start.addingTimeInterval(90))
        await rig.advance(by: 45)  // 75 s after the first call, 45 s after the second
        #expect(rig.reached.tiers.isEmpty)
        await rig.advance(by: 15)
        #expect(rig.reached.tiers == [.one])
        rig.call()
        #expect(rig.status().reached == nil && rig.status().nextTier == 1)
        await rig.advance(by: 60)
        #expect(rig.reached.tiers == [.one, .one])
    }

    @Test("a call in flight holds the clock, however long it runs, until the last of overlapping calls ends")
    func pausedByCallInFlight() async {
        let rig = ClockRig()
        rig.call()
        rig.idle.callBegan("a")
        rig.idle.callBegan("a")
        #expect(rig.wake.armed == nil)
        await rig.advance(by: 600)
        #expect(rig.reached.tiers.isEmpty)
        let paused = rig.status()
        #expect(paused.state == .paused && paused.pausedBecause == [.call] && paused.idleSince == nil && paused.dueAt == nil)
        rig.idle.callEnded("a")
        #expect(rig.status().state == .paused)
        rig.idle.callEnded("a")
        let resumed = rig.status()
        #expect(resumed.state == .running && resumed.idleSince == rig.time.now)
        await rig.advance(by: 60)
        #expect(rig.reached.tiers == [.one])
    }

    @Test("a reveal holds the clock, and the person closing the window starts a new idle period")
    func pausedByReveal() async {
        let rig = ClockRig()
        rig.call()
        _ = rig.reveals.set(true, claudeSession: "a")
        #expect(rig.status().pausedBecause == [.revealed] && rig.wake.armed == nil)
        await rig.advance(by: 600)
        #expect(rig.reached.tiers.isEmpty)
        _ = rig.reveals.set(false, claudeSession: "a")
        #expect(rig.status().state == .running && rig.status().idleSince == rig.time.now)
        await rig.advance(by: 60)
        #expect(rig.reached.tiers == [.one])
    }

    @Test("a reveal that ends starts the idle period even before any call ended")
    func revealEndStartsClock() async {
        let rig = ClockRig()
        _ = rig.reveals.set(true, claudeSession: "a")
        _ = rig.reveals.set(false, claudeSession: "a")
        #expect(rig.status().state == .running)
    }

    @Test("an open handoff holds the clock: status says so, and a tier due while it is open starts the period again")
    func pausedByHandoff() async {
        let rig = ClockRig()
        let start = rig.time.now
        rig.call()
        rig.handoff.set(true)
        #expect(rig.status().state == .paused && rig.status().pausedBecause == [.handoff])
        await rig.advance(by: 60)
        #expect(rig.reached.tiers.isEmpty)
        #expect(rig.wake.armed == start.addingTimeInterval(120))
        rig.handoff.set(false)
        #expect(rig.status().idleSince == start.addingTimeInterval(60))
        await rig.advance(by: 60)
        #expect(rig.reached.tiers == [.one])
    }

    @Test("a question waiting for the person holds the clock, and the answer starts a new idle period")
    func pausedByQuestion() async {
        let rig = ClockRig()
        rig.call()
        rig.call("b")
        rig.idle.questionsChanged { ["a"] }
        #expect(rig.status().pausedBecause == [.question])
        #expect(rig.status("b").state == .running)
        await rig.advance(by: 60)
        #expect(rig.reached.entries.map(\.session) == ["b"])
        rig.idle.questionsChanged { [] }
        #expect(rig.status().state == .running && rig.status().idleSince == rig.time.now)
        await rig.advance(by: 60)
        #expect(rig.reached.entries.map(\.session) == ["b", "a"])
    }

    @Test("several holds at once are all listed, and the clock runs again only when the last one ends")
    func severalPauses() async {
        let rig = ClockRig()
        rig.call()
        rig.idle.callBegan("a")
        _ = rig.reveals.set(true, claudeSession: "a")
        rig.idle.questionsChanged { ["a"] }
        rig.handoff.set(true)
        #expect(rig.status().pausedBecause == [.call, .revealed, .handoff, .question])
        rig.handoff.set(false)
        rig.idle.callEnded("a")
        _ = rig.reveals.set(false, claudeSession: "a")
        #expect(rig.status().pausedBecause == [.question])
        rig.idle.questionsChanged { [] }
        #expect(rig.status().state == .running)
    }

    @Test("with shortened timeouts, tiers 2 and 3 reach their hooks on schedule, then the clock is done and disarmed")
    func laterTiersOnSchedule() async {
        let rig = ClockRig(timeouts: IdleTimeouts(tierOne: .seconds(1), tierTwo: .seconds(2), tierThree: .seconds(3)))
        rig.call()
        await rig.advance(by: 1)
        #expect(rig.reached.tiers == [.one])
        await rig.advance(by: 1)
        #expect(rig.reached.tiers == [.one, .two])
        await rig.advance(by: 1)
        #expect(rig.reached.tiers == [.one, .two, .three])
        #expect(rig.reached.entries.map(\.idleFor) == [.seconds(1), .seconds(2), .seconds(3)])
        #expect(rig.status().state == .done && rig.status().nextTier == nil && rig.wake.armed == nil)
    }

    @Test("a wake that comes late (the Mac slept) reaches every tier due, once each, in order")
    func lateWakeReachesAllInOrder() async {
        let rig = ClockRig(timeouts: IdleTimeouts(tierOne: .seconds(1), tierTwo: .seconds(2), tierThree: .seconds(3)))
        rig.call()
        await rig.advance(by: 10)
        #expect(rig.reached.tiers == [.one, .two, .three])
        await rig.advance(by: 10)
        #expect(rig.reached.tiers == [.one, .two, .three])
    }

    @Test("the dev setting gives one session its own timeouts and starts its idle period from now; default puts the product's back")
    func devTimeouts() async {
        let rig = ClockRig()
        rig.call()
        rig.call("b")
        await rig.advance(by: 20)
        rig.idle.setTimeouts(IdleTimeouts(tierOne: .seconds(3), tierTwo: .seconds(1_800), tierThree: .seconds(28_800)), for: "a")
        let set = rig.status()
        #expect(set.timeouts.source == "dev" && set.timeouts.tier1Seconds == 3 && set.idleSince == rig.time.now)
        #expect(rig.status("b").timeouts.source == "standard")
        await rig.advance(by: 3)
        #expect(rig.reached.entries.map(\.session) == ["a"])
        rig.idle.setTimeouts(nil, for: "a")
        #expect(rig.status().timeouts.source == "standard" && rig.status().nextTier == 1 && rig.status().reached == nil)
    }

    @Test("the dev setting while a call is in flight keeps the clock held")
    func devTimeoutsWhileHeld() {
        let rig = ClockRig()
        rig.idle.callBegan("a")
        rig.idle.setTimeouts(IdleTimeouts(tierOne: .seconds(3), tierTwo: .seconds(1_800), tierThree: .seconds(28_800)), for: "a")
        #expect(rig.status().state == .paused && rig.status().timeouts.source == "dev")
    }

    @Test("a session that ends is forgotten: its clock stops and the wake is disarmed")
    func forgetCancels() async {
        let rig = ClockRig()
        rig.call()
        #expect(rig.wake.armed != nil)
        rig.idle.forget("a")
        #expect(rig.wake.armed == nil && rig.status().state == .notStarted)
        await rig.advance(by: 120)
        #expect(rig.reached.tiers.isEmpty)
    }

    @Test("edges for a session the registry does not know are dropped, and one that went away is dropped at the wake")
    func unknownSessions() async {
        let known = Flag()
        known.set(true)
        let rig = ClockRig(started: false)
        rig.start(known: { $0 == "a" && known.isSet })
        rig.call("ghost")
        #expect(rig.status("ghost").state == .notStarted)
        rig.call()
        known.set(false)
        await rig.advance(by: 60)
        #expect(rig.reached.tiers.isEmpty && rig.wake.armed == nil)
    }

    @Test("before start the clock follows the sessions but arms nothing; start arms the earliest tier")
    func armsOnlyAfterStart() async {
        let rig = ClockRig(started: false)
        let start = rig.time.now
        rig.call()
        rig.call("b")
        #expect(rig.wake.arms == 0)
        rig.time.advance(by: 10)
        rig.call("b")
        rig.start()
        #expect(rig.wake.armed == start.addingTimeInterval(60))
        rig.idle.stop()
        #expect(rig.wake.armed == nil)
    }

    @Test("a call that begins after the wake, before the tier's action changes anything, skips it; the call's end starts a new period whose tier 1 acts")
    func callAfterWakeSkipsTier() async {
        let rig = ClockRig(started: false)
        let gate = Gate(), acted = Reached()
        rig.start(gate: gate, acted: acted)
        rig.call()
        rig.fire(after: 60)
        await gate.waitUntilEntered(1)
        #expect(gate.entered == [.one], "the wake started tier 1's action")
        rig.idle.callBegan("a")  // the agent's next call arrives while the action makes its way to the engine
        gate.open()
        await rig.idle.tierActionsFinished()
        #expect(acted.tiers.isEmpty, "tier 1 acted although a call had begun")
        #expect(rig.idle.status(of: "a").lastTier1 == nil)

        rig.idle.callEnded("a")
        #expect(rig.status().state == .running && rig.status().nextTier == 1 && rig.status().reached == nil)
        rig.fire(after: 60)
        await rig.idle.tierActionsFinished()
        #expect(gate.entered == [.one, .one] && acted.tiers == [.one], "the new period's tier 1 acts")
    }

    @Test("a tier queued behind a slow earlier tier runs only if its idle period still runs: calls in between skip it, and an open handoff does too")
    func queuedTierSkippedAfterNewPeriod() async {
        let rig = ClockRig(timeouts: IdleTimeouts(tierOne: .seconds(1), tierTwo: .seconds(2), tierThree: .seconds(3)), started: false)
        let gate = Gate(), acted = Reached()
        rig.start(gate: gate, acted: acted)
        rig.call()
        rig.fire(after: 1)
        await gate.waitUntilEntered(1)  // tier 1's action is slow (a restore can take many seconds)
        rig.fire(after: 1)  // tier 2 comes and waits for it
        rig.call()  // a call begins and ends: a new idle period
        gate.open()
        await rig.idle.tierActionsFinished()
        #expect(gate.entered == [.one], "tier 2 of the old period ran: \(gate.entered)")
        #expect(acted.tiers.isEmpty, "tier 1 of the old period acted: \(acted.tiers)")

        // The new period: tier 1 acts; tier 2 is reached with no handoff open, and one opens before its action changes
        // anything, so it does not act.
        rig.fire(after: 1)
        await rig.idle.tierActionsFinished()
        #expect(acted.tiers == [.one])
        gate.close()
        rig.fire(after: 1)
        await gate.waitUntilEntered(3)
        #expect(gate.entered == [.one, .one, .two])
        rig.handoff.set(true)
        gate.open()
        await rig.idle.tierActionsFinished()
        #expect(acted.tiers == [.one], "tier 2 acted with a handoff open: \(acted.tiers)")
    }

    @Test("a call of the session fires the host's call edges, begun then ended, and a call with no session fires none")
    func callEdgesFromActivity() async {
        let activity = ToolCallActivity(begin: { _ in NSObject() }, end: { _ in })
        let edges = Mutex<[String]>([])
        activity.sessionCalls.setObserver { session, began in edges.withLock { $0.append("\(began ? "began" : "ended"):\(session)") } }
        await activity.hold(for: "test", session: "a") { _ in
            #expect(edges.withLock { $0 } == ["began:a"])
        }
        await activity.hold(for: "test") {}
        #expect(edges.withLock { $0 } == ["began:a", "ended:a"])
    }
}

@Suite("Idle clock: the dev setting's values (ofs-3jg.4)")
struct IdleDevRequestTests {
    @Test("status, default and one to three tiers in seconds; missing tiers keep the product's value")
    func parses() {
        #expect(IdleDevRequest("status") == .status)
        #expect(IdleDevRequest("default") == .standard)
        #expect(IdleDevRequest("3") == .set(IdleTimeouts(tierOne: .seconds(3), tierTwo: .seconds(1_800), tierThree: .seconds(28_800))))
        #expect(IdleDevRequest("2,4") == .set(IdleTimeouts(tierOne: .seconds(2), tierTwo: .seconds(4), tierThree: .seconds(28_800))))
        #expect(IdleDevRequest("0.5,1,1.5") == .set(IdleTimeouts(tierOne: .milliseconds(500), tierTwo: .seconds(1), tierThree: .milliseconds(1_500))))
    }

    @Test("refuses zero, negative, non-numbers, more than a day, too many tiers and tiers out of order")
    func refuses() {
        for bad in ["", "0", "-1", "x", "1,,2", "86401", "1,2,3,4", "5,4", "1,2,1", "nan", "inf"] {
            #expect(IdleDevRequest(bad) == nil, "\(bad)")
        }
        // 3600 s for tier 1 is past tier 2's 1800 s, so the tiers would be out of order.
        #expect(IdleDevRequest("3600") == nil)
        #expect(IdleDevRequest("3600,7200") != nil)
    }
}

/// The registry over a `RecordingEngine` with an idle clock: tier 1 asks the engine's session-level switch to hidden.
private struct IdleRegistryRig {
    let engine = RecordingEngine()
    let time = TestClock()
    let wake = HandWake()
    let lines = LogLines()
    let idle: SessionIdleClock
    let registry: SessionRegistry

    init(timeouts: IdleTimeouts = .standard) {
        let time = time, lines = lines
        idle = SessionIdleClock(timeouts: timeouts, now: { time.now }, wake: wake, log: { lines.add($0) })
        registry = SessionRegistry(engine: engine, ledger: AttachmentLedger(now: { time.now }), idle: idle)
        registry.startIdleClock()
    }

    func attach(_ id: String) -> CallerIdentity {
        let attachment = registry.ledger.attach(.fake(session: id))
        return CallerIdentity(claudeSessionID: id, projectDirectory: "/work/project", connectionID: attachment.connectionID)
    }

    func advance(by seconds: TimeInterval) async {
        time.advance(by: seconds)
        wake.fire()
        await idle.tierActionsFinished()
    }
}

@Suite("Idle tiers in the registry (ofs-3jg.4, ofs-3jg.5)")
struct SessionRegistryIdleTests {
    @Test("tier 1 sends the session's pages back to hidden through the session-level switch, once, and status shows the pass")
    func tierOneSwitchesHidden() async throws {
        let rig = IdleRegistryRig()
        let caller = rig.attach("claude-a")
        let tab = try await rig.registry.openTab(for: caller)
        _ = try await rig.engine.switchHosting(.live, ofTab: tab)
        let start = rig.time.now
        rig.idle.callEnded("claude-a")
        await rig.advance(by: 60)
        #expect(await rig.engine.sessionSwitches == ["hidden:-"])
        #expect(try await rig.engine.hostingMode(ofTab: tab) == .hidden)
        let status = try #require(rig.registry.idleStatus(ofClaudeSession: "claude-a"))
        let last = try #require(status.lastTier1)
        #expect(last.at == start.addingTimeInterval(60) && last.idleSeconds == 60 && last.problem == nil)
        #expect(last.tabs.map(\.tab) == [tab.rawValue] && last.tabs.first?.to == "hidden" && last.tabs.first?.willSuspend == true)
        #expect(status.nextTier == 2)
        let line = try #require(rig.lines.all.first)
        #expect(line.contains("tier 1 after 60 s") && line.contains("1 page(s) back to hidden, 1 will suspend") && !line.contains("claude-a"))
        await rig.advance(by: 60)
        #expect(await rig.engine.sessionSwitches == ["hidden:-"])
    }

    @Test("a refused tier 1 (the session revealed, a live page's call running) is the pass's problem and a log line; the page stays live")
    func tierOneRefused() async throws {
        let rig = IdleRegistryRig()
        let caller = rig.attach("claude-a")
        let tab = try await rig.registry.openTab(for: caller)
        _ = try await rig.engine.switchHosting(.live, ofTab: tab)
        await rig.engine.refuseSessionSwitches(with: .invalidRequest("tab \(tab) has a call running"))
        rig.idle.callEnded("claude-a")
        await rig.advance(by: 60)
        #expect(await rig.engine.sessionSwitches == ["hidden:-"])
        #expect(try await rig.engine.hostingMode(ofTab: tab) == .live)
        let last = try #require(rig.registry.idleStatus(ofClaudeSession: "claude-a")?.lastTier1)
        #expect(last.tabs.isEmpty && last.problem == "invalid request: tab \(tab) has a call running", "\(last)")
        let line = try #require(rig.lines.all.first)
        #expect(line.hasPrefix("idle: tier 1 after 60 s left browser ") && line.hasSuffix("has a call running") && !line.contains("claude-a"),
                "\(line)")
    }

    @Test("tier 1 on a session with no browser or no tabs asks the engine nothing")
    func tierOneWithoutTabs() async throws {
        let rig = IdleRegistryRig()
        _ = rig.attach("claude-a")
        rig.idle.callEnded("claude-a")
        await rig.advance(by: 60)
        #expect(await rig.engine.sessionSwitches.isEmpty)
        let last = try #require(rig.registry.idleStatus(ofClaudeSession: "claude-a")?.lastTier1)
        #expect(last.tabs.isEmpty && last.problem == nil)
    }

    @Test("tier 2 releases the session's views (IdleTierTwoRegistryTests has the rest); tier 3 releases its store (IdleTierThreeRegistryTests)")
    func laterTiersLog() async throws {
        let rig = IdleRegistryRig(timeouts: IdleTimeouts(tierOne: .seconds(1), tierTwo: .seconds(2), tierThree: .seconds(3)))
        let caller = rig.attach("claude-a")
        _ = try await rig.registry.openTab(for: caller)
        rig.idle.callEnded("claude-a")
        await rig.advance(by: 3)
        let lines = rig.lines.all
        #expect(lines.contains { $0.hasPrefix("idle: tier 2 after 3 s") && $0.contains("1 tab(s) recorded and released") }, "\(lines)")
        #expect(lines.contains { $0.hasPrefix("idle: tier 3 after 3 s") && $0.contains("store released") }, "\(lines)")
        #expect(await rig.engine.releases.count == 1)
        #expect(await rig.engine.storeReleases.count == 1)
        #expect(await rig.engine.unloaded.isEmpty)
    }

    @Test("ending the session cancels its clock: no tier comes after the close")
    func endCancels() async throws {
        let rig = IdleRegistryRig()
        let caller = rig.attach("claude-a")
        let tab = try await rig.registry.openTab(for: caller)
        _ = try await rig.engine.switchHosting(.live, ofTab: tab)
        rig.idle.callBegan("claude-a")
        await rig.registry.end(claudeSessionID: "claude-a")
        rig.idle.callEnded("claude-a")  // the close call itself ends after the session is gone
        #expect(rig.wake.armed == nil)
        await rig.advance(by: 120)
        #expect(await rig.engine.sessionSwitches.isEmpty)
        #expect(rig.registry.idleStatus(ofClaudeSession: "claude-a")?.state == .notStarted)
    }

    @Test("the dev request sets, reads and clears a session's timeouts, and refuses a session the registry does not know")
    func devRequest() async throws {
        let rig = IdleRegistryRig()
        _ = rig.attach("claude-a")
        let set = try await rig.registry.applyIdleRequest(try #require(IdleDevRequest("2")), ofClaudeSession: "claude-a")
        #expect(set.timeouts.source == "dev" && set.timeouts.tier1Seconds == 2 && set.state == .running)
        #expect(set.dueAt == rig.time.now.addingTimeInterval(2))
        let read = try await rig.registry.applyIdleRequest(.status, ofClaudeSession: "claude-a")
        #expect(read == set)
        let cleared = try await rig.registry.applyIdleRequest(.standard, ofClaudeSession: "claude-a")
        #expect(cleared.timeouts.source == "standard")
        await #expect(throws: SessionRegistryError.self) {
            _ = try await rig.registry.applyIdleRequest(.status, ofClaudeSession: "claude-nobody")
        }
    }

    @Test("status --json carries each session's idle state")
    func statusCarriesIdle() async throws {
        let rig = IdleRegistryRig()
        _ = rig.attach("claude-a")
        rig.idle.callEnded("claude-a")
        let report = await StatusReporter(ledger: rig.registry.ledger, registry: rig.registry, commands: nil).report(includeWindows: false)
        let idle = try #require(report.sessions.first { $0.claudeSessionId == "claude-a" }?.idle)
        #expect(idle.state == .running && idle.nextTier == 1)
        let json = StatusJSON.string(from: report)
        #expect(json.contains("\"idle\"") && json.contains("\"next_tier\":1") && json.contains("\"tier1_s\":60"))
    }
}

@Suite("Idle clock: the app's wake (ofs-3jg.4)")
struct DispatchIdleWakeTests {
    @Test("one timer fires once at the date it was armed for, rearms for a new date, and a disarmed wake does not fire")
    func firesAndDisarms() async throws {
        let wake = DispatchIdleWake()
        let fired = Mutex<[String]>([])
        wake.arm(at: Date().addingTimeInterval(0.1)) { fired.withLock { $0.append("first") } }
        wake.arm(at: Date().addingTimeInterval(0.2)) { fired.withLock { $0.append("second") } }  // replaces the first
        let deadline = ContinuousClock.now + .seconds(5)
        while fired.withLock({ $0.isEmpty }), ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(20)) }
        #expect(fired.withLock { $0 } == ["second"])
        wake.arm(at: Date().addingTimeInterval(0.1)) { fired.withLock { $0.append("disarmed") } }
        wake.arm(at: nil) { fired.withLock { $0.append("never") } }
        try await Task.sleep(for: .milliseconds(900))
        #expect(fired.withLock { $0 } == ["second"])
    }
}
