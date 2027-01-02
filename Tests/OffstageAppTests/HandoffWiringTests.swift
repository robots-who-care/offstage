import AppKit
import Foundation
import HostShell
import MCPHost
import MCPTools
import OffstageEngine
import Testing
import WebKitEngine

@testable import Offstage

/// Waits on the main actor, letting the main queue run, until `condition` holds or 5 s pass.
@MainActor
private func eventually(_ condition: () -> Bool) async -> Bool {
    let deadline = ContinuousClock.now + .seconds(5)
    while !condition(), ContinuousClock.now < deadline { try? await Task.sleep(for: .milliseconds(5)) }
    return condition()
}

/// The held-page reminder (ofs-ml8.4) on a stepping clock, with its timer run by the test: nothing is posted, scheduled
/// or slept for real.
@MainActor
@Suite("Held-page reminder")
struct HeldPageReminderTests {
    @MainActor
    final class Rig {
        let start = ContinuousClock.now
        var now: ContinuousClock.Instant
        var timers: [(delay: Duration, body: @MainActor () -> Void, canceled: Bool)] = []
        var mayPost = true
        var posted: [PersonNotification] = []
        var withdrawn: [String] = []
        var reminder: HeldPageReminder!

        init() {
            now = start
            reminder = HeldPageReminder(seams: HeldPageReminder.Seams(
                now: { [unowned self] in now },
                schedule: { [unowned self] delay, body in
                    timers.append((delay, body, false))
                    let index = timers.count - 1
                    return { [unowned self] in timers[index].canceled = true }
                },
                mayPost: { [unowned self] in mayPost },
                post: { [unowned self] in posted.append($0) },
                withdraw: { [unowned self] in withdrawn.append($0) },
                title: { "Name of \($0)" }), log: { _ in })
        }

        func advance(_ duration: Duration) { now += duration }

        /// Runs the live timers whose time has come on the stepping clock.
        func runDue() {
            for index in timers.indices where !timers[index].canceled {
                timers[index].canceled = true
                timers[index].body()
            }
        }

        var liveTimers: Int { timers.filter { !$0.canceled }.count }
    }

    @Test("due 5 minutes after the later of the window losing focus and the agent beginning to wait; posted once, withdrawn when the reveal ends")
    func postsOnce() {
        let rig = Rig()
        rig.reminder.revealBegan("claude-a")
        rig.reminder.windowFocusChanged("claude-a", isFocused: false)
        #expect(rig.liveTimers == 0, "the agent is not waiting yet")
        rig.advance(.seconds(60))
        rig.reminder.agentWaiting("claude-a")
        #expect(rig.reminder.dueAt("claude-a") == rig.start + .seconds(60) + HeldPageReminder.unfocusedDelay)
        #expect(rig.timers.last?.delay == .seconds(300))
        rig.advance(.seconds(300))
        rig.runDue()
        #expect(rig.posted == [PersonNotification(id: "offstage.held-page.claude-a", title: "Name of claude-a",
                                                  body: "The agent is waiting for its page.", claudeSessionID: "claude-a",
                                                  categoryIdentifier: HeldPageReminder.categoryIdentifier)])
        #expect(rig.reminder.outcome(of: "claude-a") == .posted)

        // Once per reveal: focus and unfocus again, the agent refused again, nothing more.
        rig.reminder.windowFocusChanged("claude-a", isFocused: true)
        rig.reminder.windowFocusChanged("claude-a", isFocused: false)
        rig.reminder.agentWaiting("claude-a")
        rig.advance(.seconds(600))
        rig.runDue()
        #expect(rig.posted.count == 1 && rig.liveTimers == 0)
        rig.reminder.revealEnded("claude-a")
        #expect(rig.withdrawn == ["offstage.held-page.claude-a"] && rig.reminder.outcome(of: "claude-a") == nil)

        // The next reveal may remind again.
        rig.reminder.revealBegan("claude-a")
        rig.reminder.agentWaiting("claude-a")
        rig.reminder.windowFocusChanged("claude-a", isFocused: false)
        rig.advance(.seconds(300))
        rig.runDue()
        #expect(rig.posted.count == 2)
    }

    @Test("the window coming back into focus cancels it; losing focus again starts the count again")
    func focusResets() {
        let rig = Rig()
        rig.reminder.revealBegan("claude-a")
        rig.reminder.agentWaiting("claude-a")
        rig.reminder.windowFocusChanged("claude-a", isFocused: false)
        rig.advance(.seconds(240))
        rig.reminder.windowFocusChanged("claude-a", isFocused: true)
        #expect(rig.liveTimers == 0 && rig.reminder.dueAt("claude-a") == nil)
        rig.advance(.seconds(30))
        rig.reminder.windowFocusChanged("claude-a", isFocused: false)
        #expect(rig.reminder.dueAt("claude-a") == rig.start + .seconds(270) + .seconds(300), "counted from the new loss of focus")
        // A second unfocused report keeps the first time.
        rig.advance(.seconds(10))
        rig.reminder.windowFocusChanged("claude-a", isFocused: false)
        #expect(rig.reminder.dueAt("claude-a") == rig.start + .seconds(570))
        rig.advance(.seconds(290))
        rig.runDue()
        #expect(rig.posted.count == 1)
    }

    @Test("a timer that wakes before the due time waits again instead of posting")
    func earlyWake() {
        let rig = Rig()
        rig.reminder.revealBegan("claude-a")
        rig.reminder.agentWaiting("claude-a")
        rig.reminder.windowFocusChanged("claude-a", isFocused: false)
        rig.advance(.seconds(100))
        rig.runDue()
        #expect(rig.posted.isEmpty && rig.liveTimers == 1 && rig.timers.last?.delay == .seconds(200))
        rig.advance(.seconds(200))
        rig.runDue()
        #expect(rig.posted.count == 1)
    }

    @Test("with notifications off for a test run, or not allowed, nothing is posted, it is not tried again, and nothing is withdrawn")
    func withheld() {
        let rig = Rig()
        rig.mayPost = false
        rig.reminder.revealBegan("claude-a")
        rig.reminder.agentWaiting("claude-a")
        rig.reminder.windowFocusChanged("claude-a", isFocused: false)
        rig.advance(.seconds(300))
        rig.runDue()
        #expect(rig.posted.isEmpty && rig.reminder.outcome(of: "claude-a") == .withheld)
        rig.mayPost = true
        rig.reminder.windowFocusChanged("claude-a", isFocused: true)
        rig.reminder.windowFocusChanged("claude-a", isFocused: false)
        #expect(rig.liveTimers == 0 && rig.reminder.dueAt("claude-a") == nil)
        rig.reminder.revealEnded("claude-a")
        #expect(rig.withdrawn.isEmpty)
    }

    @Test("a session not revealed has no reminder; a reveal's end cancels its timer")
    func notRevealed() {
        let rig = Rig()
        rig.reminder.agentWaiting("claude-b")
        rig.reminder.windowFocusChanged("claude-b", isFocused: false)
        #expect(rig.timers.isEmpty && rig.reminder.outcome(of: "claude-b") == nil)
        rig.reminder.revealBegan("claude-b")
        rig.reminder.agentWaiting("claude-b")
        rig.reminder.windowFocusChanged("claude-b", isFocused: false)
        #expect(rig.liveTimers == 1)
        rig.reminder.revealEnded("claude-b")
        #expect(rig.liveTimers == 0 && rig.posted.isEmpty)
    }
}

/// The app's handoff controller (ofs-ml8.6, ofs-ml8.4) with stand-ins for the reveal and the engine: the window's Hand
/// Back and Couldn't Do It, the tab the person shows, the menu's handoff card, the lease, and the reveals driving the reminder.
@MainActor
@Suite("Handoff wiring")
struct HandoffWiringTests {
    @MainActor
    final class Seen {
        var steps: [String] = []
        var shown: Set<String> = ["claude-a"]
        var tabs: [TabID: String] = [TabID("t1"): "claude-a", TabID("t2"): "claude-a", TabID("t9"): "claude-other"]
        var showFailure: EngineError?
    }

    private func controller(_ seen: Seen, handoffs: HumanHandoffs, reveals: SessionReveals,
                            onHide: @escaping @MainActor (String) -> Void = { _ in }) -> AppHandoff {
        let seams = AppHandoff.Seams(
            hide: { id in
                seen.steps.append("hide \(id)")
                guard seen.shown.remove(id) != nil else { return false }
                onHide(id)
                return true
            },
            isShown: { seen.shown.contains($0) },
            showTab: { tab throws(EngineError) in
                if let failure = seen.showFailure { throw failure }
                seen.steps.append("show \(tab.rawValue)")
            },
            claudeSession: { seen.tabs[$0] },
            tabs: { id in seen.tabs.filter { $0.value == id }.keys.sorted { $0.rawValue < $1.rawValue }.map {
                RevealedTab(tab: $0, title: nil, url: nil, isLive: true, isShown: $0.rawValue == "t1")
            } },
            refresh: { seen.steps.append("refresh") })
        let reminder = HeldPageReminder(seams: HeldPageReminder.Seams(
            schedule: { _, _ in {} }, mayPost: { false }, post: { _ in }, withdraw: { _ in }, title: { $0 }), log: { _ in })
        return AppHandoff(handoffs: handoffs, reveals: reveals, seams: seams, reminder: reminder, log: { _, _ in })
    }

    @Test("Hand Back ends the handoff handed back, then takes the window down and refreshes; with none waiting the window still goes")
    func handBack() async {
        let seen = Seen()
        let handoffs = HumanHandoffs()
        let handoff = controller(seen, handoffs: handoffs, reveals: SessionReveals(leaseWait: .zero))
        let call = Task { await handoffs.wait(session: "claude-a", reason: "r", timeout: .seconds(60)) }
        #expect(await eventually { handoffs.pending(in: "claude-a") != nil })
        #expect(handoff.offersHandoffButtons("claude-a") && !handoff.offersHandoffButtons("claude-b"))
        #expect(handoff.handBack("claude-a"))
        #expect(await call.value.result == .handedBack)
        #expect(seen.steps == ["hide claude-a", "refresh"])
        seen.shown.insert("claude-a")
        #expect(!handoff.handBack("claude-a"), "none waiting")
        #expect(seen.steps.suffix(2) == ["hide claude-a", "refresh"], "the window goes either way")
    }

    @Test("Hand Back in an open window writes the same history as closing it: the page given back names the handoff")
    func handBackHistory() async {
        let seen = Seen()
        let reveals = SessionReveals(leaseWait: .zero)
        let handoffs = HumanHandoffs(reveals: reveals)
        let handoff = controller(seen, handoffs: handoffs, reveals: reveals, onHide: { reveals.set(false, claudeSession: $0) })
        for close in [false, true] {
            seen.shown.insert("claude-a")
            let call = Task { await handoffs.wait(session: "claude-a", reason: "r", timeout: .seconds(60)) }
            #expect(await eventually { handoffs.pending(in: "claude-a") != nil })
            reveals.set(true, claudeSession: "claude-a")
            if close {
                reveals.set(false, claudeSession: "claude-a")
            } else {
                #expect(handoff.handBack("claude-a"))
            }
            #expect(await call.value.result == .handedBack)
        }
        let rows = handoffs.history()
        #expect(rows.map(\.event) == [.requested, .takenOver, .handedBack, .pageReturned, .requested, .takenOver, .handedBack, .pageReturned])
        #expect(rows.filter { $0.event == .pageReturned }.map(\.handoff) == [1, 2], "\(rows)")
    }

    @Test("Couldn't Do It ends the handoff with its own result and takes the window down; with none waiting nothing happens")
    func couldntDoIt() async {
        let seen = Seen()
        let handoffs = HumanHandoffs()
        let handoff = controller(seen, handoffs: handoffs, reveals: SessionReveals(leaseWait: .zero))
        #expect(!handoff.couldntDoIt("claude-a") && seen.steps.isEmpty)
        let call = Task { await handoffs.wait(session: "claude-a", reason: "r", timeout: .seconds(60)) }
        #expect(await eventually { handoffs.pending(in: "claude-a") != nil })
        #expect(handoff.couldntDoIt("claude-a"))
        #expect(await call.value.result == .couldntDoIt)
        #expect(seen.steps == ["hide claude-a", "refresh"])
    }

    @Test("showing another tab goes to the engine only for a tab of the shown session, and the handoff's end names it")
    func showTab() async throws {
        let seen = Seen()
        let handoffs = HumanHandoffs()
        let handoff = controller(seen, handoffs: handoffs, reveals: SessionReveals(leaseWait: .zero))
        let call = Task { await handoffs.wait(session: "claude-a", reason: "r", timeout: .seconds(60)) }
        #expect(await eventually { handoffs.pending(in: "claude-a") != nil })
        #expect(handoff.tabs("claude-a").map(\.tab) == [TabID("t1"), TabID("t2")] && handoff.tabs("claude-other").isEmpty,
                "the tab list of a shown session only")
        try await handoff.showTab(TabID("t2"), in: "claude-a")
        #expect(seen.steps == ["show t2", "refresh"])
        await #expect(throws: EngineError.self) { try await handoff.showTab(TabID("t9"), in: "claude-a") }
        await #expect(throws: EngineError.self) { try await handoff.showTab(TabID("t1"), in: "claude-b") }
        seen.showFailure = .invalidRequest("the page could not be brought live")
        await #expect(throws: EngineError.self) { try await handoff.showTab(TabID("t1"), in: "claude-a") }
        #expect(seen.steps == ["show t2", "refresh"], "nothing else reached the engine")
        handoffs.handBack("claude-a")
        #expect(await call.value.personShowedTab == "t2")
    }

    @Test("the menu's handoff card carries the reason and the deadline until the person takes over; the lease reads the refused actions")
    func rowAndLease() async {
        let seen = Seen()
        let clock = Date(timeIntervalSince1970: 1_800_000_000)
        let reveals = SessionReveals(leaseWait: .zero, now: { clock })
        let handoffs = HumanHandoffs(reveals: reveals, now: { clock })
        let handoff = controller(seen, handoffs: handoffs, reveals: reveals)
        #expect(handoff.handoffRow("claude-a") == nil && handoff.heldPage("claude-a") == nil)
        let call = Task { await handoffs.wait(session: "claude-a", reason: "Solve the captcha", timeout: .seconds(600)) }
        #expect(await eventually { handoffs.pending(in: "claude-a") != nil })
        #expect(handoff.handoffRow("claude-a") == SessionHandoffRow(reason: "Solve the captcha", deadline: clock.addingTimeInterval(600)))
        reveals.set(true, claudeSession: "claude-a")
        #expect(handoff.handoffRow("claude-a") == SessionHandoffRow(reason: "Solve the captcha", deadline: nil))
        _ = reveals.refuses(ToolCall(tool: .click, arguments: [:],
                                     caller: CallerIdentity(claudeSessionID: "claude-a", projectDirectory: nil, connectionID: 1)))
        let held = handoff.heldPage("claude-a")
        #expect(held?.agentTries == 1 && held?.since == clock && held?.firstTry == clock && held?.lastTry == clock)
        reveals.set(false, claudeSession: "claude-a")
        #expect(await call.value.result == .handedBack && handoff.handoffRow("claude-a") == nil)
    }

    @Test("the reveals drive the reminder: a reveal opens its record, a refusal or a handoff taken over starts the wait, the hand-back ends it")
    func revealsDriveTheReminder() async {
        let seen = Seen()
        let reveals = SessionReveals(leaseWait: .zero)
        let handoffs = HumanHandoffs(reveals: reveals)
        let handoff = controller(seen, handoffs: handoffs, reveals: reveals)
        reveals.set(true, claudeSession: "claude-a")
        #expect(await eventually { handoff.reminder.outcome(of: "claude-a") == .pending })
        handoff.windowFocusChanged("claude-a", isFocused: false)
        #expect(handoff.reminder.dueAt("claude-a") == nil, "the agent is not waiting yet")
        _ = reveals.refuses(ToolCall(tool: .click, arguments: [:],
                                     caller: CallerIdentity(claudeSessionID: "claude-a", projectDirectory: nil, connectionID: 1)))
        #expect(await eventually { handoff.reminder.dueAt("claude-a") != nil })
        reveals.set(false, claudeSession: "claude-a")
        #expect(await eventually { handoff.reminder.outcome(of: "claude-a") == nil })

        // A handoff waiting as the window opens starts the wait at once.
        let call = Task { await handoffs.wait(session: "claude-b", reason: "r", timeout: .seconds(60)) }
        #expect(await eventually { handoffs.pending(in: "claude-b") != nil })
        reveals.set(true, claudeSession: "claude-b")
        handoff.windowFocusChanged("claude-b", isFocused: false)
        #expect(await eventually { handoff.reminder.dueAt("claude-b") != nil })
        reveals.set(false, claudeSession: "claude-b")
        _ = await call.value
    }
}

/// The session window's seams joined to the handoff (ofs-0rs with ofs-ml8.6 and ofs-ml8.4): the app's reveal and handoff
/// controllers together, with the real reveals and handoffs and stand-ins for the engine and the shell. The test plays the
/// window: it runs the request's `onClose`, then `handedBack` or `couldNotDoIt`, as the coordinator does.
@MainActor
@Suite("Session window handoff wiring", .serialized)
struct SessionWindowHandoffWiringTests {
    @MainActor
    final class Rig {
        let clock = Date(timeIntervalSince1970: 1_800_000_000)
        let reveals: SessionReveals
        let handoffs: HumanHandoffs
        var reveal: AppReveal!
        var handoff: AppHandoff!
        var steps: [String] = []
        var requests: [RevealRequest] = []
        var logs: [String] = []
        /// The tab in front of the window, as the engine lists the shown session's tabs.
        var front: String? = "t1"
        var showFailure: EngineError?
        let tabOwners: [TabID: String] = [TabID("t1"): "claude-a", TabID("t2"): "claude-a", TabID("t9"): "claude-other"]

        init() {
            let clock = clock
            reveals = SessionReveals(leaseWait: .zero, now: { clock })
            handoffs = HumanHandoffs(reveals: reveals, now: { clock })
            var seams = AppReveal.Seams(
                target: { _ in RevealTarget(engineSession: SessionID("engine-1"), tab: TabID("t1")) },
                reveal: { tab, _, _ throws(EngineError) in
                    AppReveal.RevealedPages(session: SessionID("engine-1"), tab: tab, content: NSView(),
                                           contentSize: CGSize(width: 800, height: 600), address: { nil })
                },
                conceal: { [unowned self] in steps.append("conceal \($0.rawValue)") },
                title: { $0 },
                present: { [unowned self] in requests.append($0) },
                bringForward: { _ in false },
                close: { [unowned self] in steps.append("close \($0)") },
                refresh: {})
            seams.connect(to: { [weak self] in self?.handoff })
            reveal = AppReveal(reveals: reveals, seams: seams, log: { [unowned self] message, _ in logs.append(message) })
            let reminder = HeldPageReminder(seams: HeldPageReminder.Seams(
                schedule: { _, _ in {} }, mayPost: { false }, post: { _ in }, withdraw: { _ in }, title: { $0 }), log: { _ in })
            handoff = AppHandoff(handoffs: handoffs, reveals: reveals, seams: AppHandoff.Seams(
                hide: { [unowned self] in
                    steps.append("hide \($0)")
                    return reveal.hide($0)
                },
                isShown: { [unowned self] in reveal.isShown($0) },
                showTab: { [unowned self] tab throws(EngineError) in
                    if let showFailure { throw showFailure }
                    steps.append("show \(tab.rawValue)")
                },
                claudeSession: { [unowned self] in tabOwners[$0] },
                tabs: { [unowned self] _ in
                    ["t1", "t2"].map { RevealedTab(tab: TabID($0), title: nil, url: nil, isLive: true, isShown: $0 == front) }
                },
                refresh: {}), reminder: reminder, log: { [unowned self] message, _ in logs.append(message) })
        }

        /// Starts a `request_human` call of claude-a and waits until its handoff is pending.
        func ask(_ reason: String = "Solve the captcha") async -> Task<HandoffEnd, Never> {
            let handoffs = handoffs
            let call = Task { await handoffs.wait(session: "claude-a", reason: reason, timeout: .seconds(600)) }
            _ = await eventually { handoffs.pending(in: "claude-a") != nil }
            return call
        }

        /// Opens claude-a's window (the menu's row) and returns what the window was given.
        func open() async throws -> RevealRequest {
            await reveal.show("claude-a")
            return try #require(requests.last)
        }

        /// The history of claude-a as events with the handoff each names.
        var history: [String] {
            handoffs.history(of: "claude-a").map { "\($0.event.rawValue)\($0.handoff.map { " \($0)" } ?? "")" }
        }
    }

    @Test("a handoff waiting as the window opens shows its card with the reason and no deadline (the window took it over); none shows none")
    func handoffCard() async throws {
        let rig = Rig()
        let plain = try await rig.open()
        #expect(plain.handoff == nil, "a reveal the person started with no handoff has no card")
        plain.onClose()
        plain.handedBack?()
        let call = await rig.ask()
        let request = try await rig.open()
        #expect(request.handoff == RevealHandoff(reason: "Solve the captcha", deadline: nil))
        #expect(request.couldNotDoIt != nil && request.showTab != nil, "Couldn't Do It offered, the other tabs can be shown")
        request.onClose()
        request.handedBack?()
        #expect(await call.value.result == .handedBack)
    }

    @Test("the window's Hand Back, close button and ⌘W end the handoff handed back once, then give the page back naming it; the window is not taken down twice")
    func windowHandsBack() async throws {
        let rig = Rig()
        let call = await rig.ask()
        let request = try await rig.open()
        request.onClose()
        #expect(rig.reveals.isRevealed("claude-a") && rig.handoffs.pending(in: "claude-a") != nil,
                "the close alone ends nothing until the window says how")
        request.handedBack?()
        #expect(await call.value.result == .handedBack)
        #expect(rig.history == ["requested 1", "taken_over 1", "handed_back 1", "page_returned 1"])
        #expect(rig.steps == ["conceal engine-1", "hide claude-a"], "the pages went back once and no window was closed from code")
        #expect(!rig.reveals.isRevealed("claude-a") && !rig.reveal.isShown("claude-a"))
    }

    @Test("the window's Couldn't Do It ends the handoff with its own result, not the hand-back the reveal's end makes")
    func windowCouldNotDoIt() async throws {
        let rig = Rig()
        let call = await rig.ask()
        let request = try await rig.open()
        request.onClose()
        let couldNotDoIt = try #require(request.couldNotDoIt)
        couldNotDoIt()
        #expect(await call.value.result == .couldntDoIt)
        #expect(rig.history == ["requested 1", "taken_over 1", "couldnt_do_it 1", "page_returned 1"])
        #expect(rig.steps == ["conceal engine-1", "hide claude-a"] && !rig.reveals.isRevealed("claude-a"))
    }

    @Test("Hand Back through the window and through the handoff controller with the window open write the same history")
    func sameHistoryBothOrders() async throws {
        let rig = Rig()
        let first = await rig.ask()
        let window = try await rig.open()
        window.onClose()
        window.handedBack?()
        _ = await first.value
        let second = await rig.ask()
        _ = try await rig.open()
        #expect(rig.handoff.handBack("claude-a"))
        _ = await second.value
        #expect(rig.history == ["requested 1", "taken_over 1", "handed_back 1", "page_returned 1",
                                "requested 2", "taken_over 2", "handed_back 2", "page_returned 2"])
        #expect(rig.steps.suffix(3) == ["hide claude-a", "conceal engine-1", "close claude-a"],
                "the controller's own Hand Back takes the open window down")
    }

    @Test("with no handoff waiting, Hand Back and Couldn't Do It are a plain close: one page given back, naming none")
    func plainClose() async throws {
        let rig = Rig()
        for couldNot in [false, true] {
            let request = try await rig.open()
            request.onClose()
            if couldNot { request.couldNotDoIt?() } else { request.handedBack?() }
            #expect(!rig.reveals.isRevealed("claude-a"))
        }
        #expect(rig.history == ["page_returned", "page_returned"])
        #expect(!rig.steps.contains { $0.hasPrefix("close") })
    }

    @Test("a handoff that ended while the window was open is the one the page given back names; the close ends nothing more")
    func endedWhileOpen() async throws {
        let rig = Rig()
        let call = await rig.ask()
        let request = try await rig.open()
        #expect(rig.handoffs.handBack("claude-a", from: "the dev hook"))
        #expect(await call.value.result == .handedBack)
        request.onClose()
        request.couldNotDoIt?()
        #expect(rig.history == ["requested 1", "taken_over 1", "handed_back 1", "page_returned 1"])
    }

    @Test("a close the window never says more about, with a handoff pending, ends on the next main-actor turn: handed back once, one page_returned naming it")
    func closeWithoutResultEndsHandoff() async throws {
        let rig = Rig()
        let call = await rig.ask()
        let request = try await rig.open()
        request.onClose()
        #expect(rig.reveals.isRevealed("claude-a"), "still marked right after the close")
        #expect(rig.history == ["requested 1", "taken_over 1"])
        await Task.yield()
        #expect(!rig.reveals.isRevealed("claude-a"))
        #expect(await call.value.result == .handedBack)
        #expect(rig.history == ["requested 1", "taken_over 1", "handed_back 1", "page_returned 1"])
    }

    @Test("End Session while the person holds the window ends the handoff as the session ending, not as a hand-back; the page given back names it")
    func endSessionDuringHandoff() async throws {
        let rig = Rig()
        let call = await rig.ask()
        _ = try await rig.open()
        rig.handoff.endSessionByPerson("claude-a")
        let end = await call.value
        #expect(end.result == .canceled && end.reason == "the session ended", "\(end)")
        #expect(!rig.reveals.isRevealed("claude-a"))
        #expect(rig.history == ["requested 1", "taken_over 1", "canceled 1", "page_returned 1"], "\(rig.history)")
    }

    @Test("a call canceled while the person holds the window: the page given back names the canceled handoff")
    func canceledInWindow() async throws {
        let rig = Rig()
        let call = await rig.ask()
        let request = try await rig.open()
        call.cancel()
        #expect(await call.value.result == .canceled)
        request.onClose()
        request.handedBack?()
        #expect(rig.history == ["requested 1", "taken_over 1", "canceled 1", "page_returned 1"], "\(rig.history)")
    }

    @Test("a tab outside the window goes to the engine through the handoff controller; another session's tab is refused before the engine is asked")
    func showTab() async throws {
        let rig = Rig()
        let call = await rig.ask()
        let request = try await rig.open()
        let show = try #require(request.showTab)
        show("t2")
        #expect(await eventually { rig.steps.contains("show t2") })
        #expect(await eventually { rig.logs.contains { $0.contains("showed another") } }, "\(rig.logs)")
        show("t9")
        #expect(await eventually { rig.logs.filter { $0.contains("could not be shown") }.count == 1 }, "\(rig.logs)")
        #expect(rig.steps == ["show t2"], "the engine was never asked for another session's tab")
        // Nothing was recorded for the refused tab: the handoff ends naming the one that was shown.
        #expect(rig.handoffs.handBack("claude-a", from: "the test"))
        #expect(await call.value.personShowedTab == "t2")
        request.onClose()
        request.handedBack?()
    }

    @Test("an engine failure on the session's own tab is logged, nothing is recorded as shown, and nothing else happens")
    func showTabFailure() async throws {
        let rig = Rig()
        let call = await rig.ask()
        let request = try await rig.open()
        let show = try #require(request.showTab)
        rig.showFailure = .invalidRequest("the page could not be brought live")
        show("t2")
        #expect(await eventually { rig.logs.filter { $0.contains("could not be shown") }.count == 1 }, "\(rig.logs)")
        #expect(rig.steps.isEmpty, "the failed show left no step")
        #expect(!rig.logs.contains { $0.contains("showed another") })
        // Before the window's close notes the tab in front, nothing is recorded as shown.
        #expect(rig.handoffs.handBack("claude-a", from: "the test"))
        #expect(await call.value.personShowedTab == nil)
        request.onClose()
        request.handedBack?()
    }

    @Test("only the window shows another tab: one caller of the engine's showRevealedTab, the handoff controller's seam, and one of the controller's showTab, the reveal's seam")
    func onlyTheWindowShowsTabs() throws {
        let sources = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appending(path: "Sources")
        var engineCallers: [String] = [], controllerCallers: [String] = []
        do {
            let enumerator = FileManager.default.enumerator(at: sources, includingPropertiesForKeys: nil)
            for file in (enumerator?.allObjects as? [URL] ?? []) where file.pathExtension == "swift" {
                let text = try String(contentsOf: file, encoding: .utf8)
                for line in text.split(separator: "\n") {
                    let entry = "\(file.lastPathComponent): \(line.trimmingCharacters(in: .whitespaces))"
                    let isDefinition = line.contains("func showRevealedTab(") || line.contains("func showRevealed(")
                    if !isDefinition, line.contains("showRevealedTab(") || line.contains("showRevealed(") { engineCallers.append(entry) }
                    if line.contains("handoff.showTab(") || line.contains("handoff?.showTab(") { controllerCallers.append(entry) }
                }
            }
        }
        // The app's one caller, and the engine's own hop from `showRevealedTab` to the session's `showRevealed`.
        #expect(engineCallers.count == 2 && engineCallers.filter { $0.hasPrefix("HandoffWiring.swift:") }.count == 1
                    && engineCallers.filter { $0.hasPrefix("SessionReveal.swift:") }.count == 1, "\(engineCallers)")
        #expect(controllerCallers.count == 1 && controllerCallers.first?.hasPrefix("HandoffWiring.swift:") == true, "\(controllerCallers)")
        let hostCommands = try String(contentsOf: sources.appending(path: "Offstage/AppHostCommands.swift"), encoding: .utf8)
        #expect(!hostCommands.contains("showTab") && !hostCommands.contains("showRevealedTab"), "no host command shows a tab")
    }

    @Test("the handoff's reply names the tab in front at the close, a page the window brought forward itself included; the handed-over tab in front names it too, which the reply leaves out")
    func frontTabAtClose() async throws {
        let rig = Rig()
        rig.front = "t2"
        let first = await rig.ask()
        var request = try await rig.open()
        request.onClose()
        request.handedBack?()
        #expect(await first.value.personShowedTab == "t2")
        rig.front = "t1"
        let second = await rig.ask()
        request = try await rig.open()
        request.onClose()
        request.handedBack?()
        #expect(await second.value.personShowedTab == "t1")
    }

    @Test("the held note reads the reveal's lease as it changes: since the window opened, the agent's tries and the last")
    func heldNote() async throws {
        let rig = Rig()
        let request = try await rig.open()
        let held = try #require(request.heldFacts)
        #expect(held() == RevealHeldFacts(since: rig.clock, attempts: 0, lastAttempt: nil))
        let caller = CallerIdentity(claudeSessionID: "claude-a", projectDirectory: nil, connectionID: 1)
        #expect(rig.reveals.refuses(ToolCall(tool: .click, arguments: [:], caller: caller)))
        #expect(rig.reveals.refuses(ToolCall(tool: .navigate, arguments: [:], caller: caller)))
        #expect(held() == RevealHeldFacts(since: rig.clock, attempts: 2, lastAttempt: rig.clock))
        request.onClose()
        request.handedBack?()
        #expect(held() == nil, "no lease once the page is back")
    }

    @Test("the window's focus reaches the held-page reminder: unfocused while the agent waits for a handoff it took over, the reminder is due")
    func focus() async throws {
        let rig = Rig()
        let call = await rig.ask()
        let request = try await rig.open()
        let focus = try #require(request.focusChanged)
        #expect(rig.handoff.reminder.dueAt("claude-a") == nil, "the window opens focused")
        focus(false)
        #expect(rig.handoff.reminder.dueAt("claude-a") != nil)
        focus(true)
        #expect(rig.handoff.reminder.dueAt("claude-a") == nil)
        request.onClose()
        request.handedBack?()
        let ended = await call.value
        #expect(rig.handoff.reminder.outcome(of: "claude-a") == nil && ended.result == .handedBack)
    }
}

/// `offstage-mcp --dev-handback`'s half in the app (ofs-ml8.6).
@MainActor
@Suite("Dev hand-back command")
struct DevHandBackCommandTests {
    private final class Ended: @unchecked Sendable {
        private let lock = NSLock()
        private var sessions: [String] = []
        func add(_ session: String) { lock.withLock { sessions.append(session) } }
        var all: [String] { lock.withLock { sessions } }
    }

    private static func commands(hooksAreEnabled: Bool, handoffs: HumanHandoffs?, ended: Ended = Ended()) -> AppHostCommands {
        AppHostCommands(
            shell: HostShell(stateDirectory: StateDirectory(root: URL(fileURLWithPath: "/nonexistent-offstage-test")), version: "test"),
            version: "test", hooksAreEnabled: { hooksAreEnabled },
            handBack: handoffs.map { DevHandBackHook(handoffs: $0, afterEnd: { ended.add($0) }) })
    }

    private static func decoded(_ json: String?) throws -> DevHandBackAnswer {
        try JSONDecoder().decode(DevHandBackAnswer.self, from: Data(try #require(json).utf8))
    }

    @Test("status reads the pending handoff and its rows; handed-back and couldnt end it as the window's buttons do, once")
    func endsHandoffs() async throws {
        let handoffs = HumanHandoffs()
        let ended = Ended()
        let commands = Self.commands(hooksAreEnabled: true, handoffs: handoffs, ended: ended)
        let call = Task { await handoffs.wait(session: "claude-a", reason: "solve it", timeout: .seconds(60)) }
        let deadline = ContinuousClock.now + .seconds(5)
        while handoffs.pending(in: "claude-a") == nil, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(5)) }

        let status = try Self.decoded(commands.answer(command: "dev-handback=status:claude-a"))
        #expect(status.ended == nil && status.result == nil)
        #expect(status.pending?.reason == "solve it" && status.pending?.takenOver == false && (status.pending?.secondsLeft ?? 0) > 50)
        #expect(status.history.map(\.event) == ["requested"])

        let back = try Self.decoded(commands.answer(command: "dev-handback=handed-back:claude-a"))
        #expect(back.ended == true && back.result == "handed_back" && back.pending == nil)
        #expect(back.history.map(\.event) == ["requested", "handed_back"])
        #expect(await call.value.result == .handedBack && ended.all == ["claude-a"])

        let again = try Self.decoded(commands.answer(command: "dev-handback=couldnt:claude-a"))
        #expect(again.ended == false && again.result == nil && ended.all == ["claude-a"], "none pending: nothing ended")

        let second = Task { await handoffs.wait(session: "claude-a", reason: "again", timeout: .seconds(60)) }
        while handoffs.pending(in: "claude-a") == nil, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(5)) }
        let couldnt = try Self.decoded(commands.answer(command: "dev-handback=couldnt:claude-a"))
        #expect(couldnt.ended == true && couldnt.result == "couldnt_do_it")
        #expect(await second.value.result == .couldntDoIt)
        // The answer's keys are snake_case.
        let raw = try #require(commands.answer(command: "dev-handback=status:claude-a"))
        #expect(!raw.contains("takenOver") && !raw.contains("refusedActions"))
    }

    @Test("refused in a release build, in an app without handoffs, and for a malformed argument")
    func refusals() {
        let handoffs = HumanHandoffs()
        #expect(Self.commands(hooksAreEnabled: false, handoffs: handoffs).answer(command: "dev-handback=status:claude-a")?
            .contains("dev hooks are disabled") == true)
        #expect(Self.commands(hooksAreEnabled: true, handoffs: nil).answer(command: "dev-handback=status:claude-a")?
            .contains("this app has no handoffs") == true)
        let commands = Self.commands(hooksAreEnabled: true, handoffs: handoffs)
        for argument in ["status", "status:", "done:claude-a", "handed_back:claude-a", ""] {
            #expect(commands.answer(command: "dev-handback=\(argument)")?.contains("dev-handback needs") == true, "\(argument)")
        }
    }
}
