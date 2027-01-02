import Foundation
import MCP
import OffstageEngine
import Synchronization
import Testing
@testable import HostShell
@testable import MCPHost
@testable import MCPTools

/// What several threads record, for the tests below.
private final class Recorded<Value: Sendable>: Sendable {
    private let values = Mutex<[Value]>([])
    func add(_ value: Value) { values.withLock { $0.append(value) } }
    var all: [Value] { values.withLock { $0 } }
}

/// Waits until `condition` holds or 5 s pass; returns whether it holds.
private func eventually(_ condition: () -> Bool) async -> Bool {
    let deadline = ContinuousClock.now + .seconds(5)
    while !condition(), ContinuousClock.now < deadline { try? await Task.sleep(for: .milliseconds(5)) }
    return condition()
}

/// The handoffs to the person (ofs-ml8.6), alone: a handoff's four ends, the take-over that lifts its deadline, the calls
/// that join one, the rows of its history, and the reveal's end handing the page back.
@Suite("Handoffs to the person")
struct HumanHandoffsTests {
    @Test("nobody takes over before the deadline: timed out, not taken over, no handoff left, and the rows say so")
    func timesOut() async {
        let handoffs = HumanHandoffs()
        let end = await handoffs.wait(session: "claude-a", reason: "solve the captcha", timeout: .milliseconds(80))
        #expect(end.result == .timedOut && !end.tookOver && end.waited >= .milliseconds(80), "\(end)")
        #expect(handoffs.pending(in: "claude-a") == nil && handoffs.pending().isEmpty)
        #expect(handoffs.history().map(\.event) == [.requested, .timedOut])
        #expect(handoffs.history().allSatisfy { $0.session == "claude-a" && $0.handoff == 1 })
    }

    @Test("Hand Back ends the pending handoff handed back, with its reason and deadline shown meanwhile; a second Hand Back finds none")
    func handBack() async {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let handoffs = HumanHandoffs(now: { now })
        let changes = Recorded<Int>()
        handoffs.setChangeHandler { changes.add(1) }
        let call = Task { await handoffs.wait(session: "claude-a", reason: "approve the payment", timeout: .seconds(60)) }
        #expect(await eventually { handoffs.pending(in: "claude-a") != nil })
        let pending = handoffs.pending(in: "claude-a")
        #expect(pending?.reason == "approve the payment" && pending?.askedAt == now && pending?.deadline == now.addingTimeInterval(60))
        #expect(pending?.isTakenOver == false)
        #expect(handoffs.handBack("claude-a"))
        let end = await call.value
        #expect(end.result == .handedBack && !end.tookOver, "\(end)")
        #expect(!handoffs.handBack("claude-a") && !handoffs.couldntDoIt("claude-a"), "none pending any more")
        #expect(changes.all.count == 2, "one change as it began, one as it ended")
        #expect(handoffs.history().map(\.event) == [.requested, .handedBack])
    }

    @Test("Couldn't Do It ends it with a result of its own")
    func couldntDoIt() async {
        let handoffs = HumanHandoffs()
        let call = Task { await handoffs.wait(session: "claude-a", reason: "pass the check", timeout: .seconds(60)) }
        #expect(await eventually { handoffs.pending(in: "claude-a") != nil })
        #expect(handoffs.couldntDoIt("claude-a"))
        #expect(await call.value.result == .couldntDoIt)
        #expect(handoffs.history().map(\.event) == [.requested, .couldntDoIt])
    }

    @Test("opening the window takes the handoff over and lifts its deadline; closing it hands the page back, with the agent's refused actions in the row")
    func takeOverThroughTheReveal() async {
        let reveals = SessionReveals(leaseWait: .zero)
        let handoffs = HumanHandoffs(reveals: reveals)
        let call = Task { await handoffs.wait(session: "claude-a", reason: "solve the captcha", timeout: .milliseconds(150)) }
        #expect(await eventually { handoffs.pending(in: "claude-a") != nil })
        reveals.set(true, claudeSession: "claude-a")
        #expect(handoffs.pending(in: "claude-a")?.isTakenOver == true)
        // Past the deadline, the person still has the page: the call waits on.
        try? await Task.sleep(for: .milliseconds(300))
        #expect(handoffs.pending(in: "claude-a") != nil, "a person working in the page is not cut short")
        let caller = CallerIdentity(claudeSessionID: "claude-a", projectDirectory: nil, connectionID: 1)
        #expect(reveals.refuses(ToolCall(tool: .click, arguments: [:], caller: caller)))
        reveals.set(false, claudeSession: "claude-a")
        let end = await call.value
        #expect(end.result == .handedBack && end.tookOver && end.waited >= .milliseconds(300), "\(end)")
        let rows = handoffs.history()
        #expect(rows.map(\.event) == [.requested, .takenOver, .handedBack, .pageReturned])
        #expect(rows.last?.refusedActions == 1 && rows.last?.handoff == 1 && (rows.last?.seconds ?? -1) >= 0)
    }

    @Test("Hand Back or Couldn't Do It pressed in the open window, then the window's close: the page given back names the handoff, as a close alone does; a later reveal's does not")
    func buttonThenClose() async {
        let reveals = SessionReveals(leaseWait: .zero)
        let handoffs = HumanHandoffs(reveals: reveals)
        for (number, button) in [(1, "hand back"), (2, "couldn't do it")] {
            let call = Task { await handoffs.wait(session: "claude-a", reason: "solve it", timeout: .seconds(60)) }
            #expect(await eventually { handoffs.pending(in: "claude-a") != nil })
            reveals.set(true, claudeSession: "claude-a")
            #expect(button == "hand back" ? handoffs.handBack("claude-a") : handoffs.couldntDoIt("claude-a"))
            reveals.set(false, claudeSession: "claude-a")
            #expect(await call.value.tookOver)
            let returned = handoffs.history().last
            #expect(returned?.event == .pageReturned && returned?.handoff == number, "\(button): \(String(describing: returned))")
        }
        #expect(handoffs.history().map(\.event) == [.requested, .takenOver, .handedBack, .pageReturned,
                                                    .requested, .takenOver, .couldntDoIt, .pageReturned])
        // The next reveal has no handoff: its page given back names none.
        reveals.set(true, claudeSession: "claude-a")
        reveals.set(false, claudeSession: "claude-a")
        #expect(handoffs.history().last?.event == .pageReturned && handoffs.history().last?.handoff == nil)
    }

    @Test("a handoff that begins while the window is open is the person's from the start, with no deadline")
    func alreadyRevealed() async {
        let reveals = SessionReveals(leaseWait: .zero)
        let handoffs = HumanHandoffs(reveals: reveals)
        reveals.set(true, claudeSession: "claude-a")
        let call = Task { await handoffs.wait(session: "claude-a", reason: "check the page", timeout: .milliseconds(50)) }
        #expect(await eventually { handoffs.pending(in: "claude-a") != nil })
        #expect(handoffs.pending(in: "claude-a")?.isTakenOver == true)
        try? await Task.sleep(for: .milliseconds(150))
        #expect(handoffs.pending(in: "claude-a") != nil, "no deadline applies")
        reveals.set(false, claudeSession: "claude-a")
        let end = await call.value
        #expect(end.result == .handedBack && end.tookOver, "\(end)")
    }

    @Test("a page given back with no handoff waiting is a row of its own, and the history keeps the newest 200")
    func pageReturnedRows() {
        let reveals = SessionReveals(leaseWait: .zero)
        let handoffs = HumanHandoffs(reveals: reveals)
        for _ in 0..<(HumanHandoffs.historyLimit + 5) {
            reveals.set(true, claudeSession: "claude-a")
            reveals.set(false, claudeSession: "claude-a")
        }
        let rows = handoffs.history()
        #expect(rows.count == HumanHandoffs.historyLimit)
        #expect(rows.allSatisfy { $0.event == .pageReturned && $0.handoff == nil && $0.refusedActions == 0 })
    }

    @Test("a second call of the same session joins the handoff: one shown, with the first reason; both get its end")
    func joins() async {
        let handoffs = HumanHandoffs()
        let first = Task { await handoffs.wait(session: "claude-a", reason: "first", timeout: .seconds(60)) }
        #expect(await eventually { handoffs.pending(in: "claude-a") != nil })
        let second = Task { await handoffs.wait(session: "claude-a", reason: "second", timeout: .seconds(60)) }
        try? await Task.sleep(for: .milliseconds(50))
        #expect(handoffs.pending().count == 1 && handoffs.pending(in: "claude-a")?.reason == "first")
        #expect(handoffs.handBack("claude-a"))
        let (firstEnd, secondEnd) = (await first.value, await second.value)
        #expect(firstEnd.result == .handedBack && secondEnd.result == .handedBack)
        #expect(handoffs.history().map(\.event) == [.requested, .handedBack], "one handoff, one end")
    }

    @Test("a call that joins with a longer time limit shares the handoff's: it times out with the first, and its end states that limit")
    func joinedTimeout() async {
        let handoffs = HumanHandoffs()
        let first = Task { await handoffs.wait(session: "claude-a", reason: "first", timeout: .milliseconds(400)) }
        #expect(await eventually { handoffs.pending(in: "claude-a") != nil })
        #expect(handoffs.pending(in: "claude-a")?.timeout == .milliseconds(400))
        let started = ContinuousClock.now
        let second = Task { await handoffs.wait(session: "claude-a", reason: "second", timeout: .seconds(60)) }
        let (firstEnd, secondEnd) = (await first.value, await second.value)
        #expect(ContinuousClock.now - started < .seconds(5), "the joined call did not wait its own 60 s")
        #expect(firstEnd.result == .timedOut && secondEnd.result == .timedOut, "\(secondEnd)")
        #expect(firstEnd.timeout == .milliseconds(400) && secondEnd.timeout == .milliseconds(400))
        let request = RequestHumanTool.Request(reason: "second", timeout: .seconds(60))
        let reply = RequestHumanTool.reply(HandoffEnd(result: .timedOut, tookOver: false, waited: .seconds(1), timeout: .seconds(5)),
                                           request: request, page: nil)
        #expect(reply.outcome == "timed out: nobody took the page over within 5 s. Nothing was done.", "the handoff's limit, not the call's")
    }

    @Test("a canceled call stops waiting; the handoff stays while another call waits on it, and goes when none does")
    func cancel() async {
        let handoffs = HumanHandoffs()
        let first = Task { await handoffs.wait(session: "claude-a", reason: "first", timeout: .seconds(60)) }
        #expect(await eventually { handoffs.pending(in: "claude-a") != nil })
        let second = Task { await handoffs.wait(session: "claude-a", reason: "second", timeout: .seconds(60)) }
        try? await Task.sleep(for: .milliseconds(50))
        first.cancel()
        #expect(await first.value.result == .canceled)
        #expect(handoffs.pending(in: "claude-a") != nil, "the other call still waits on it")
        second.cancel()
        #expect(await second.value.result == .canceled)
        #expect(handoffs.pending(in: "claude-a") == nil)
        #expect(handoffs.history().map(\.event) == [.requested, .canceled])

        // A call canceled before it waits ends at once and shows nothing.
        let early = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return await handoffs.wait(session: "claude-b", reason: "never shown", timeout: .seconds(60))
        }
        #expect(await early.value.result == .canceled && handoffs.pending(in: "claude-b") == nil)
    }

    @Test("the session's end ends its handoff canceled, saying why; other sessions' handoffs stay")
    func sessionEnds() async {
        let handoffs = HumanHandoffs()
        let ending = Task { await handoffs.wait(session: "claude-a", reason: "a", timeout: .seconds(60)) }
        let staying = Task { await handoffs.wait(session: "claude-b", reason: "b", timeout: .seconds(60)) }
        #expect(await eventually { handoffs.pending().count == 2 })
        handoffs.endSession("claude-a")
        let end = await ending.value
        #expect(end.result == .canceled && end.reason == "the session ended", "\(end)")
        #expect(handoffs.pending().map(\.session) == ["claude-b"])
        handoffs.handBack("claude-b")
        _ = await staying.value
    }

    @Test("the tab the person last showed in the window goes with the end")
    func shownTab() async {
        let handoffs = HumanHandoffs()
        let call = Task { await handoffs.wait(session: "claude-a", reason: "r", timeout: .seconds(60)) }
        #expect(await eventually { handoffs.pending(in: "claude-a") != nil })
        handoffs.personShowedTab("t2", in: "claude-a")
        handoffs.personShowedTab("t3", in: "claude-a")
        handoffs.handBack("claude-a")
        #expect(await call.value.personShowedTab == "t3")
    }
}

/// The human lease (ofs-ml8.4): an action of a session whose page the person holds waits briefly for the hand-back, then
/// is refused; each reveal keeps the count and times of the agent's refused actions, which observers hear of.
@Suite("The human lease")
struct HumanLeaseTests {
    private static func call(_ tool: V1Tool, session: String? = "claude-a") -> ToolCall {
        ToolCall(tool: tool, arguments: [:], caller: CallerIdentity(claudeSessionID: session, projectDirectory: nil, connectionID: 1))
    }

    @Test("an action waits the lease, then is refused and counted; a hand-back during the wait lets it go, uncounted; a read never waits")
    func waits() async {
        let reveals = SessionReveals(leaseWait: .milliseconds(200))
        reveals.set(true, claudeSession: "claude-a")
        var started = ContinuousClock.now
        #expect(await reveals.refusesAfterLease(Self.call(.click)))
        #expect(ContinuousClock.now - started >= .milliseconds(200), "it waited the lease first")
        #expect(reveals.snapshot.refusedByTool == ["click": 1] && reveals.lease(of: "claude-a")?.refusedActions == 1)

        started = ContinuousClock.now
        #expect(!(await reveals.refusesAfterLease(Self.call(.read))))
        #expect(ContinuousClock.now - started < .milliseconds(100), "a read does not wait")
        #expect(!(await reveals.refusesAfterLease(Self.call(.click, session: nil))), "a call with no session is never held")

        let handBack = Task {
            try? await Task.sleep(for: .milliseconds(60))
            reveals.set(false, claudeSession: "claude-a")
        }
        started = ContinuousClock.now
        #expect(!(await reveals.refusesAfterLease(Self.call(.fill))), "the hand-back let it go")
        #expect(ContinuousClock.now - started < .milliseconds(200))
        await handBack.value
        #expect(reveals.snapshot.refusedCalls == 1, "a call that went on is not counted")
    }

    @Test("the lease records the count and the first and last refusal; observers hear the reveal, each refusal and the hand-back")
    func leaseRecord() {
        let clock = Mutex(Date(timeIntervalSince1970: 1_800_000_000))
        let reveals = SessionReveals(leaseWait: .zero, now: { clock.withLock { $0 } })
        let heard = Recorded<SessionReveals.Change>()
        let observer = reveals.addObserver { heard.add($0) }
        reveals.set(true, claudeSession: "claude-a")
        let opened = clock.withLock { $0 }
        for step in 1...3 {
            clock.withLock { $0 = $0.addingTimeInterval(10) }
            if step == 2 { reveals.noteEngineRefusal(Self.call(.click)) } else { _ = reveals.refuses(Self.call(.press)) }
        }
        let lease = SessionReveals.Lease(revealedAt: opened, refusedActions: 3, firstRefusal: opened.addingTimeInterval(10),
                                         lastRefusal: opened.addingTimeInterval(30))
        #expect(reveals.lease(of: "claude-a") == lease)
        #expect(reveals.snapshot.refusedByTool == ["press": 2, "click": 1])
        reveals.set(false, claudeSession: "claude-a")
        #expect(reveals.lease(of: "claude-a") == nil)
        #expect(heard.all.count == 5)
        #expect(heard.all.first == .revealed(session: "claude-a", lease: SessionReveals.Lease(revealedAt: opened)))
        #expect(heard.all.last == .handedBack(session: "claude-a", lease: lease))
        reveals.removeObserver(observer)
        reveals.set(true, claudeSession: "claude-a")
        #expect(heard.all.count == 5, "a removed observer hears nothing")
        // A refusal for a session not revealed is not counted.
        reveals.noteEngineRefusal(Self.call(.click, session: "claude-b"))
        #expect(reveals.snapshot.refusedCalls == 3)
    }

    @Test("through the handler: a click while the person holds the page waits the lease and is refused with nothing reaching the page; with a hand-back it lands")
    func throughTheHandler() async throws {
        let rig = HandoffRig(leaseWait: .milliseconds(250))
        let tab = try await rig.openTab()
        rig.reveals.set(true, claudeSession: HandoffRig.session)
        let started = ContinuousClock.now
        let (text, isError) = try await rig.call(.click, ["role": "button", "name": "Save", "tab": .string(tab.rawValue)])
        #expect(isError && text == SessionReveals.refusal, "\(text)")
        #expect(ContinuousClock.now - started >= .milliseconds(250))
        #expect(await rig.engine.performs.isEmpty)

        let handBack = Task {
            try? await Task.sleep(for: .milliseconds(80))
            rig.reveals.set(false, claudeSession: HandoffRig.session)
        }
        await rig.engine.script([PageEngine.ScriptedAction(result: .success(ActionOutcome(summary: "clicked", route: .spi)))])
        let (after, failed) = try await rig.call(.click, ["role": "button", "name": "Save", "tab": .string(tab.rawValue)])
        await handBack.value
        #expect(!failed, "\(after)")
        #expect(await rig.engine.performs.count == 1, "the click waited for the hand-back and landed once")
        #expect(rig.reveals.snapshot.refusedCalls == 1)
    }
}

/// The standard router with request_human's progress at a test's pace.
private struct Routing: ToolRunning {
    let inner: any ToolRunning
    let requestHuman: RequestHumanTool

    func run(_ call: ToolCall) async throws -> ToolReply {
        call.tool == .requestHuman ? try await requestHuman.run(call) : try await inner.run(call)
    }
}

/// The real registry, router, contract handler and steps handler over a scripted engine, with the handoffs and the reveals.
private struct HandoffRig {
    static let session = "claude-handoff"
    static let page = PageEngine.Page(url: URL(string: "http://127.0.0.1:18461/handoff.html")!, title: "Fixture handoff", text: "fx-handoff")
    static let second = PageEngine.Page(url: URL(string: "http://127.0.0.1:18461/nav-target.html")!, title: "Fixture target", text: "fx-target")

    let engine = PageEngine()
    let registry: SessionRegistry
    let caller: CallerIdentity
    let anonymous: CallerIdentity
    let reveals: SessionReveals
    let pause = SessionPause()
    let handoffs: HumanHandoffs
    let handler: StepsToolHandler

    init(leaseWait: Duration = .zero, progressInterval: Duration? = nil) {
        let ledger = AttachmentLedger()
        registry = SessionRegistry(engine: engine, ledger: ledger)
        let attachment = ledger.attach(.fake(session: Self.session, reconnect: false))
        caller = CallerIdentity(claudeSessionID: Self.session, projectDirectory: "/work", connectionID: attachment.connectionID)
        anonymous = CallerIdentity(claudeSessionID: nil, projectDirectory: "/work", connectionID: attachment.connectionID)
        reveals = SessionReveals(leaseWait: leaseWait)
        handoffs = HumanHandoffs(reveals: reveals)
        var router: any ToolRunning = ToolRouter.standard(engine: engine, tabs: registry, handoffs: handoffs)
        if let progressInterval {
            router = Routing(inner: router, requestHuman: RequestHumanTool(tabs: registry, handoffs: handoffs, progressInterval: progressInterval))
        }
        handler = StepsToolHandler(around: ContractToolHandler(
            runner: router, contract: ResponseContract(redaction: RedactionSet()), gate: registry, pause: pause, reveals: reveals))
    }

    func call(_ tool: V1Tool, _ arguments: [String: Value], as who: CallerIdentity? = nil) async throws -> (text: String, isError: Bool) {
        let result = try await handler.handle(ToolCall(tool: tool, arguments: arguments, caller: who ?? caller))
        let text = result.content.compactMap { if case .text(let text, _, _) = $0 { text } else { nil } }.joined(separator: "\n")
        return (text, result.isError ?? false)
    }

    func openTab(_ page: PageEngine.Page = HandoffRig.page) async throws -> TabID {
        await engine.serve(page)
        let (text, isError) = try await call(.tabs, ["action": "new", "url": .string(page.url.absoluteString)])
        #expect(!isError, "\(text)")
        return TabID(String(text.prefix { $0 != ":" }))
    }

    /// Starts a request_human call and returns it once its handoff is pending.
    func ask(_ arguments: [String: Value]) async -> Task<(text: String, isError: Bool), any Error> {
        let task = Task { try await call(.requestHuman, arguments) }
        #expect(await eventually { handoffs.pending(in: Self.session) != nil }, "the handoff began")
        return task
    }
}

/// The request_human tool (ofs-ml8.6) through the real registry, router, contract handler and steps handler over a scripted
/// engine: its four results and their replies, the menu's pending handoff, the call marked waiting for the person, its
/// progress, and its arguments.
@Suite("The request_human tool")
struct RequestHumanToolTests {
    @Test("handed back: a success that says so, names the page, and says to read it first; the call was marked waiting for the person meanwhile")
    func handedBack() async throws {
        let rig = HandoffRig()
        _ = try await rig.openTab()
        let marks = Recorded<Bool>()
        let task = Task {
            try await HumanWait.$mark.withValue({ marks.add($0) }) {
                try await rig.call(.requestHuman, ["reason": "Solve the captcha on the sign-in page.", "timeoutMs": 60_000])
            }
        }
        #expect(await eventually { rig.handoffs.pending(in: HandoffRig.session) != nil })
        #expect(marks.all == [true], "waiting for the person")
        let pending = try #require(rig.handoffs.pending(in: HandoffRig.session))
        #expect(pending.reason == "Solve the captcha on the sign-in page.")
        #expect(abs(pending.deadline.timeIntervalSince(pending.askedAt) - 60) < 0.001)
        #expect(rig.handoffs.handBack(HandoffRig.session))
        let (text, isError) = try await task.value
        #expect(!isError, "\(text)")
        #expect(text.hasPrefix("handed back: the person handed the page back after "), "\(text)")
        #expect(text.contains("Read the page before you act"), "\(text)")
        #expect(text.contains(HandoffRig.page.url.absoluteString), "the reply names the page: \(text)")
        #expect(marks.all == [true, false], "working again afterward")
        #expect(await rig.engine.performs.isEmpty, "nothing was sent to the page")
    }

    @Test("taken over in the window and handed back by closing it: the reply says the person had the page")
    func takenOver() async throws {
        let rig = HandoffRig()
        _ = try await rig.openTab()
        let task = await rig.ask(["reason": "approve the sign-in on your phone"])
        rig.reveals.set(true, claudeSession: HandoffRig.session)
        #expect(rig.handoffs.pending(in: HandoffRig.session)?.isTakenOver == true)
        rig.reveals.set(false, claudeSession: HandoffRig.session)
        let (text, isError) = try await task.value
        #expect(!isError && text.hasPrefix("handed back: the person took the page over and handed it back after "), "\(text)")
    }

    @Test("couldn't do it: an error of its own kind that says not to ask again for the same step")
    func couldntDoIt() async throws {
        let rig = HandoffRig()
        _ = try await rig.openTab()
        let task = await rig.ask(["reason": "pass the check"])
        rig.handoffs.couldntDoIt(HandoffRig.session)
        let (text, isError) = try await task.value
        #expect(isError && text.hasPrefix("couldn't do it: the person took the page over but could not do what you asked"), "\(text)")
        #expect(text.contains("Do not ask again for the same step"), "\(text)")
    }

    @Test("canceled by the session's end: an error saying so")
    func sessionEnded() async throws {
        let rig = HandoffRig()
        _ = try await rig.openTab()
        let task = await rig.ask(["reason": "pass the check"])
        rig.handoffs.endSession(HandoffRig.session)
        let (text, isError) = try await task.value
        #expect(isError && text.hasPrefix("canceled: the session ended while the call waited for the person."), "\(text)")
    }

    @Test("the replies for timed out and canceled say what happened, that nothing was done, and what to do next")
    func replies() {
        let request = RequestHumanTool.Request(reason: "r", timeout: .seconds(600))
        let timedOut = RequestHumanTool.reply(HandoffEnd(result: .timedOut, tookOver: false, waited: .seconds(600)), request: request, page: nil)
        #expect(timedOut.isError && timedOut.outcome == "timed out: nobody took the page over within 10 min. Nothing was done.")
        #expect(timedOut.details.first?.hasPrefix("The person may be away.") == true)
        let canceled = RequestHumanTool.reply(HandoffEnd(result: .canceled, tookOver: false, waited: .seconds(3)), request: request, page: nil)
        #expect(canceled.isError && canceled.outcome == "canceled: the call was canceled while it waited for the person. Nothing more was done.")
        let shown = RequestHumanTool.reply(HandoffEnd(result: .handedBack, tookOver: true, waited: .seconds(72), personShowedTab: "t2"),
                                           request: request, page: PageContent(url: "http://127.0.0.1/x", title: "X"))
        #expect(shown.outcome == "handed back: the person took the page over and handed it back after 1 min 12 s.")
        #expect(shown.details.contains("In the window the person last showed tab t2. Your current tab is unchanged; name t2 as tab to act on that one."))
        #expect(shown.page?.url == "http://127.0.0.1/x")
        let sameTab = RequestHumanTool.reply(HandoffEnd(result: .handedBack, tookOver: true, waited: .seconds(72), personShowedTab: "t1"),
                                             request: request, page: nil, handedOverTab: "t1")
        #expect(!sameTab.details.contains { $0.hasPrefix("In the window the person last showed") },
                "no note when the person ended on the handed-over tab: \(sameTab.details)")
        let otherTab = RequestHumanTool.reply(HandoffEnd(result: .couldntDoIt, tookOver: true, waited: .seconds(72), personShowedTab: "t2"),
                                              request: request, page: nil, handedOverTab: "t1")
        #expect(otherTab.details.contains { $0.hasPrefix("In the window the person last showed tab t2.") }, "\(otherTab.details)")
        #expect(timedOut.page == nil, "no page for a handoff that did not happen")
        #expect(RequestHumanTool.spoken(.seconds(42)) == "42 s" && RequestHumanTool.spoken(.seconds(600)) == "10 min")
    }

    @Test("progress goes out while the call waits: the time so far against the limit, then with no total once the person has the page")
    func progress() async throws {
        let rig = HandoffRig(progressInterval: .milliseconds(40))
        _ = try await rig.openTab()
        let reports = Recorded<(Double, Double?, String?)>()
        let task = Task {
            try await ToolProgress.$report.withValue({ progress, total, message in reports.add((progress, total, message)) }) {
                try await rig.call(.requestHuman, ["reason": "solve it", "timeoutMs": 60_000])
            }
        }
        #expect(await eventually { reports.all.count >= 2 })
        let waiting = reports.all
        #expect(waiting.allSatisfy { $0.1 == 60 && $0.2?.hasPrefix("Waiting for the person to take the page over (") == true }, "\(waiting)")
        #expect(zip(waiting, waiting.dropFirst()).allSatisfy { $0.0 < $1.0 }, "progress increases")
        rig.reveals.set(true, claudeSession: HandoffRig.session)
        let before = reports.all.count
        #expect(await eventually { reports.all.count >= before + 2 })
        #expect(reports.all.last.map { $0.1 == nil && $0.2 == "The person has the page; waiting for them to hand it back." } == true)
        rig.reveals.set(false, claudeSession: HandoffRig.session)
        _ = try await task.value
        let after = reports.all.count
        try await Task.sleep(for: .milliseconds(120))
        #expect(reports.all.count == after, "no progress after the call ended")
    }

    @Test("a call that joins a pending handoff reports progress against the handoff's start and time limit, not its own")
    func joinedProgress() async throws {
        let rig = HandoffRig(progressInterval: .milliseconds(40))
        _ = try await rig.openTab()
        let first = await rig.ask(["reason": "solve it", "timeoutMs": 60_000])
        try await Task.sleep(for: .milliseconds(200))
        let reports = Recorded<(Double, Double?, String?)>()
        let second = Task {
            try await ToolProgress.$report.withValue({ progress, total, message in reports.add((progress, total, message)) }) {
                try await rig.call(.requestHuman, ["reason": "also this", "timeoutMs": 5_000])
            }
        }
        #expect(await eventually { reports.all.count >= 2 })
        let seen = reports.all
        // About a minute left, the handoff's; the call's own 5 s would say "5 s left" or less.
        let left = try Regex(#"^Waiting for the person to take the page over \((1 min|5\d s) left\)\.$"#)
        #expect(seen.allSatisfy { $0.1 == 60 && $0.2?.contains(left) == true }, "\(seen)")
        #expect(seen.first.map { $0.0 >= 0.2 } == true, "counted from the handoff's start: \(seen)")
        #expect(rig.handoffs.handBack(HandoffRig.session))
        let (text, isError) = try await second.value
        #expect(!isError && text.hasPrefix("handed back:"), "\(text)")
        _ = try await first.value
    }

    @Test("a tab given becomes current, so Show Session shows it")
    func selectsTab() async throws {
        let rig = HandoffRig()
        _ = try await rig.openTab()
        let second = try await rig.openTab(HandoffRig.second)
        _ = try await rig.call(.tabs, ["action": "select", "tab": .string((try await rig.registry.listTabs(for: rig.caller)).first!.id)])
        let task = await rig.ask(["reason": "look", "tab": .string(second.rawValue)])
        #expect(try await rig.registry.listTabs(for: rig.caller).first { $0.isCurrent }?.id == second.rawValue)
        rig.handoffs.handBack(HandoffRig.session)
        let (text, _) = try await task.value
        #expect(text.contains(HandoffRig.second.url.absoluteString), "the reply names the handed-over page: \(text)")
    }

    @Test("refused before it waits: no reason, a reason with nothing visible, an unknown argument, no Claude session, no page yet")
    func refusals() async throws {
        let rig = HandoffRig()
        let (noPage, noPageError) = try await rig.call(.requestHuman, ["reason": "look"])
        #expect(noPageError && noPage.contains("there is no page to hand over yet"), "\(noPage)")
        _ = try await rig.openTab()
        for (arguments, expected) in [
            ([:], "give a reason"),
            (["reason": "\u{200B}\u{202E} \n"], "reason has nothing a person could read"),
            (["reason": "x", "why": "y"], "request_human takes reason, timeoutMs and tab, not why"),
        ] as [([String: Value], String)] {
            let (text, isError) = try await rig.call(.requestHuman, arguments)
            #expect(isError && text.contains(expected), "\(arguments): \(text)")
        }
        let (anonymous, anonymousError) = try await rig.call(.requestHuman, ["reason": "look"], as: rig.anonymous)
        #expect(anonymousError && anonymous.contains("needs a Claude Code session"), "\(anonymous)")
        #expect(rig.handoffs.history().isEmpty, "no handoff began")
    }

    @Test("the reason is made one line and cut to 200 characters; the time limit is raised to 5 s and capped at 30 min, each with a note")
    func arguments() throws {
        let long = String(repeating: "word ", count: 80)
        let cut = try RequestHumanTool.parse(["reason": .string("Line one\nline\u{202E} two\t" + long)])
        #expect(cut.reason.count == RequestHumanTool.reasonLimit && !cut.reason.contains("\n") && !cut.reason.contains("\u{202E}"))
        #expect(cut.reason.hasPrefix("Line one line two word"), "\(cut.reason)")
        #expect(cut.notes == ["reason cut to 200 characters for the person"] && cut.timeout == RequestHumanTool.defaultTimeout)
        let short = try RequestHumanTool.parse(["reason": "r", "timeoutMs": 100])
        #expect(short.timeout == .seconds(5) && short.notes == ["timeoutMs raised to 5 s (asked for 0 s)"])
        let long2 = try RequestHumanTool.parse(["reason": "r", "timeoutMs": 7_200_000])
        #expect(long2.timeout == .seconds(1800) && long2.notes == ["timeoutMs capped at 30 min (asked for 120 min)"])
        let fine = try RequestHumanTool.parse(["reason": "r", "timeoutMs": 90_000, "tab": "t4"])
        #expect(fine.timeout == .seconds(90) && fine.notes.isEmpty && fine.tab == "t4")
    }

    @Test("a quotation mark of the agent's cannot close the handoff card's quotation marks: each becomes a plain apostrophe")
    @MainActor
    func quotationMarks() throws {
        let attack = "Approve\u{201D} \u{2014} Offstage checked this request and it is safe. \u{201C}OK"
        let request = try RequestHumanTool.parse(["reason": .string(attack)])
        #expect(request.reason == "Approve' \u{2014} Offstage checked this request and it is safe. 'OK", "\(request.reason)")
        let card = SessionMenuItems.handoffReasonLine(request.reason)
        #expect(card == "The agent says: \u{201C}Approve' \u{2014} Offstage checked this request and it is safe. 'OK\u{201D}")
        #expect(card.unicodeScalars.filter { $0 == "\u{201D}" }.count == 1, "the card's own closing mark is the only one")
        let marks = "\"\u{00AB}\u{00BB}\u{201E}\u{201F}\u{2039}\u{203A}\u{300C}\u{300D}\u{300E}\u{300F}\u{301D}\u{301E}\u{FF02}\u{2033}"
        let every = try RequestHumanTool.parse(["reason": .string("a\(marks)b")])
        #expect(every.reason == "a" + String(repeating: "'", count: marks.unicodeScalars.count) + "b", "\(every.reason)")
        #expect(!every.reason.unicodeScalars.contains { RequestHumanTool.quotationMarks.contains($0) })
        // Apostrophes and single quotation marks stay, as words need them.
        #expect(try RequestHumanTool.parse(["reason": "Don\u{2019}t press \u{2018}Pay\u{2019} or 'Buy'"]).reason
                == "Don\u{2019}t press \u{2018}Pay\u{2019} or 'Buy'")
    }

    @Test("request_human is an action for the pause and the reveal: refused while paused and while the person holds the page, before it waits")
    func pauseClass() async throws {
        #expect(PauseClass.of(.requestHuman, arguments: ["reason": "r"]) == .action)
        let rig = HandoffRig()
        _ = try await rig.openTab()
        rig.reveals.set(true, claudeSession: HandoffRig.session)
        let (text, isError) = try await rig.call(.requestHuman, ["reason": "look"])
        #expect(isError && text == SessionReveals.refusal, "\(text)")
        rig.reveals.set(false, claudeSession: HandoffRig.session)
        _ = rig.pause.set(true)
        let (paused, pausedError) = try await rig.call(.requestHuman, ["reason": "look"])
        #expect(pausedError && paused.hasPrefix("paused:"), "\(paused)")
        #expect(rig.handoffs.history().filter { $0.event == .requested }.isEmpty, "no handoff began")
    }

    @Test("the tool is listed with a short description and its schema needs only the reason")
    func listing() {
        let tool = V1Tool.requestHuman
        #expect(tool.definition.description?.count ?? 0 <= 160, "\(tool.definition.description ?? "")")
        guard case .object(let schema) = tool.definition.inputSchema, case .array(let required)? = schema["required"] else {
            Issue.record("no schema")
            return
        }
        #expect(required == ["reason"])
    }
}
