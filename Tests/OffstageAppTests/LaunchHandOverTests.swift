import Foundation
import HostShell
import RelayWire
import Testing

@testable import Offstage

/// ofs-y16: one Offstage at a time, launchd's copy. Every process, connection and activation here is a stand-in: no
/// test launches a process, looks up the real Mach service or activates anything.

/// A hand-over channel that records each request and answers only when the test says so.
@MainActor
final class StandInHandOverChannel: HandOverChannel {
    private(set) var sent: [HandOverRequest] = []
    private(set) var timeouts: [Duration] = []
    private var waiting: [@MainActor (Result<HandOverAcknowledgment, HandOverFailure>) -> Void] = []

    var unanswered: Int { waiting.count }

    func send(_ request: HandOverRequest, timeout: Duration,
              completion: @escaping @MainActor (Result<HandOverAcknowledgment, HandOverFailure>) -> Void) {
        sent.append(request)
        timeouts.append(timeout)
        waiting.append(completion)
    }

    /// Answers the oldest request still waiting.
    func answer(_ result: Result<HandOverAcknowledgment, HandOverFailure>) {
        guard !waiting.isEmpty else {
            Issue.record("no request is waiting for an answer")
            return
        }
        waiting.removeFirst()(result)
    }

    func accept(pid: Int = 4242) { answer(.success(HandOverAcknowledgment(accepted: true, appProcessID: pid))) }
}

/// What the person copy's seams were asked to do, in order, and what they answer.
@MainActor
private final class PersonCopyState {
    var events: [String] = []
    var lines: [String] = []
    var agent = AgentReadiness.enabled
    var isIdle = true
    /// Whether this copy is (or becomes, within the wait) the active app.
    var becomesActive = true
    var activationTaken = true
    var stayReasons: [String] = []
}

@MainActor
private final class PersonCopyRig {
    let channel = StandInHandOverChannel()
    let state = PersonCopyState()
    let handOver: PersonCopyHandOver

    var events: [String] { state.events }
    var lines: [String] { state.lines }
    var stayReasons: [String] { state.stayReasons }

    init() {
        let state = state
        handOver = PersonCopyHandOver(seams: PersonCopyHandOver.Seams(
            channel: channel,
            agentReadiness: { state.agent },
            waitUntilActive: { limit, then in
                state.events.append("wait for activation \(limit)")
                then(state.becomesActive)
            },
            activate: { pid in
                state.events.append("activate \(pid)")
                return state.activationTaken
            },
            exitNow: { state.events.append("exit") },
            quit: { state.events.append("quit") },
            isPersonIdle: { state.isIdle },
            uptime: { 1000 }),
            processID: 77, log: { state.lines.append($0) })
    }

    func handOverAtLaunch(_ action: HandOverRequest.Action, links: [(url: URL, sender: String?)] = []) {
        let state = state
        handOver.handOverAtLaunch(PersonCopyHandOver.requests(for: action, links: links, processID: 77)) { reason in
            state.stayReasons.append(reason)
            state.events.append("run here")
        }
    }
}

@Suite("One copy: the launch plan (ofs-y16)")
struct LaunchPlanTests {
    @Test("launchd's copy serves; a command-line mode runs here, whatever the agent says")
    func serveAndCommandLine() {
        for agent in [AgentReadiness.enabled, .notReady("the launch agent is notRegistered")] {
            for link in [false, true] {
                #expect(LaunchPlan.decide(origin: .agent, agent: agent, openedByLink: link) == .serve)
                guard case .runHere = LaunchPlan.decide(origin: .commandLine, agent: agent, openedByLink: link) else {
                    Issue.record("a command-line mode with \(agent) would hand over")
                    continue
                }
            }
        }
    }

    @Test("a person's launch hands over while the agent is enabled: the reopen, the links, or nothing for an unseen launch")
    func handOver() {
        #expect(LaunchPlan.decide(origin: .person, agent: .enabled, openedByLink: false) == .handOver(.reopen))
        #expect(LaunchPlan.decide(origin: .person, agent: .enabled, openedByLink: true) == .handOver(.links))
        #expect(LaunchPlan.decide(origin: .suppressed, agent: .enabled, openedByLink: false) == .handOver(.none))
        #expect(LaunchPlan.decide(origin: .suppressed, agent: .enabled, openedByLink: true) == .handOver(.none))
    }

    @Test("with the agent not enabled (the first run, the login item off, no bundle) a person's launch runs here and says why")
    func runHere() {
        for status in ["notRegistered", "requiresApproval", "notFound"] {
            for origin in [LaunchOrigin.person, .suppressed] {
                let plan = LaunchPlan.decide(origin: origin, agent: .notReady("the launch agent is \(status)"), openedByLink: false)
                #expect(plan == .runHere("the launch agent is \(status), so launchd cannot start its copy"))
            }
        }
        #expect(LaunchPlan.decide(origin: .person, agent: .notReady("this copy is not running from an app bundle"), openedByLink: true)
            == .runHere("this copy is not running from an app bundle, so launchd cannot start its copy"))
    }

    @Test("the first run is unaffected: a person's first launch on a fresh state folder runs here and shows it")
    func firstRunOnFreshState() throws {
        let base = FileManager.default.temporaryDirectory.appending(path: "offstage-hand-over-test-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: base) }
        let state = StateDirectory(root: base.appending(path: "Offstage", directoryHint: .isDirectory))
        try state.prepare()
        // Before the first run registers it, the agent is not registered: this copy runs, and shows the first run.
        guard case .runHere = LaunchPlan.decide(origin: .person, agent: .notReady("the launch agent is notRegistered"), openedByLink: false) else {
            Issue.record("the first launch would hand over before the agent exists")
            return
        }
        #expect(FirstRun.decide(origin: .person, stored: FirstRunStore(stateDirectory: state).read()) == .show)
    }

    @Test("the requests a launch hands over: the reopen, nothing, or the links grouped by sender, 16 to a request")
    func requests() throws {
        #expect(PersonCopyHandOver.requests(for: .reopen, links: [], processID: 5) == [HandOverRequest(action: .reopen, processID: 5)])
        #expect(PersonCopyHandOver.requests(for: .none, links: [], processID: 5) == [HandOverRequest(action: .none, processID: 5)])
        let pause = try #require(URL(string: "offstage://pause"))
        let settings = try #require(URL(string: "offstage://settings?pane=about"))
        let grouped = PersonCopyHandOver.requests(
            for: .links, links: [(pause, "Shortcuts (pid 1)"), (settings, "Shortcuts (pid 1)"), (pause, nil)], processID: 5)
        #expect(grouped == [
            HandOverRequest(action: .links, links: ["offstage://pause", "offstage://settings?pane=about"], linkSender: "Shortcuts (pid 1)", processID: 5),
            HandOverRequest(action: .links, links: ["offstage://pause"], linkSender: nil, processID: 5),
        ])
        let many = PersonCopyHandOver.requests(for: .links, links: Array(repeating: (pause, nil), count: 20), processID: 5)
        #expect(many.map(\.links.count) == [16, 4])
        #expect(many.allSatisfy { $0.problem == nil })
    }
}

@MainActor
@Suite("One copy: a person's copy hands its launch over (ofs-y16)", .serialized)
struct PersonCopyHandOverTests {
    @Test("taken: the reopen goes over, activation is handed to launchd's copy, and this copy exits without its shell")
    func reopenTaken() {
        let rig = PersonCopyRig()
        rig.handOverAtLaunch(.reopen)
        #expect(rig.handOver.phase == .handingOver)
        #expect(rig.channel.sent.map(\.action) == [.reopen])
        #expect(rig.channel.timeouts == [PersonCopyHandOver.launchTimeout])
        #expect(rig.channel.sent[0].sentAt == 1000, "stamped on the shared clock")
        #expect(rig.channel.sent[0].answerWithin == 5, "with how long this copy waits")
        #expect(rig.events.isEmpty, "nothing happens before launchd's copy answers")
        rig.channel.accept(pid: 4242)
        #expect(rig.events == ["wait for activation \(PersonCopyHandOver.activationWait)", "activate 4242", "exit"])
        #expect(rig.stayReasons.isEmpty)
        #expect(rig.handOver.phase == .done)
    }

    @Test("not the active app: nothing to hand on, and it still exits")
    func notActive() {
        let rig = PersonCopyRig()
        rig.state.becomesActive = false
        rig.handOverAtLaunch(.reopen)
        rig.channel.accept()
        #expect(rig.events == ["wait for activation \(PersonCopyHandOver.activationWait)", "exit"])
        #expect(rig.lines.contains("launch: this copy is not the active app, so it has no activation to hand on"))
    }

    @Test("an unseen launch hands over nothing to do and exits without touching activation")
    func unseen() {
        let rig = PersonCopyRig()
        rig.handOverAtLaunch(.none)
        rig.channel.accept()
        #expect(rig.events == ["exit"])
    }

    @Test("no answer, an error or a refusal: this copy runs as the app always has, and nothing exits")
    func fallBack() {
        for result in [Result<HandOverAcknowledgment, HandOverFailure>.failure(HandOverFailure(reason: "no answer within 5 s")),
                       .failure(HandOverFailure(reason: "Peer Forbidden")),
                       .success(HandOverAcknowledgment(accepted: false, appProcessID: 9, reason: "Offstage is still starting"))] {
            let rig = PersonCopyRig()
            rig.handOverAtLaunch(.reopen)
            rig.channel.answer(result)
            #expect(rig.events == ["run here"], "\(result)")
            #expect(rig.stayReasons.count == 1)
            #expect(rig.handOver.phase == .running)
            #expect(!rig.handOver.addDuringHandOver(HandOverRequest(action: .reopen, processID: 77)),
                    "after the fallback, a reopen is this copy's own again")
        }
    }

    @Test("links and a reopen that come during the hand-over follow it to launchd's copy before this copy exits")
    func followUps() throws {
        let rig = PersonCopyRig()
        let pause = try #require(URL(string: "offstage://pause"))
        rig.handOverAtLaunch(.links, links: [(pause, "Shortcuts (pid 3)")])
        #expect(rig.handOver.addDuringHandOver(HandOverRequest(action: .links, links: ["offstage://settings"], processID: 77)))
        #expect(rig.handOver.addDuringHandOver(HandOverRequest(action: .reopen, processID: 77)))
        rig.channel.accept()
        #expect(rig.events == ["wait for activation \(PersonCopyHandOver.activationWait)", "activate 4242"], "no exit while follow-ups wait")
        #expect(rig.channel.sent.map(\.action) == [.links, .links])
        rig.channel.accept()
        #expect(rig.channel.sent.map(\.action) == [.links, .links, .reopen])
        #expect(rig.channel.timeouts.suffix(2) == [PersonCopyHandOver.followUpTimeout, PersonCopyHandOver.followUpTimeout])
        // A follow-up that is lost is logged, and the copy still exits: launchd's copy already took the launch.
        rig.channel.answer(.failure(HandOverFailure(reason: "Connection interrupted")))
        #expect(rig.events.last == "exit")
        #expect(rig.lines.contains("launch: a reopen that came meanwhile was not handed over: Connection interrupted"))
    }

    @Test("stepping aside waits until the person has nothing of Offstage's open and the agent is enabled")
    func stepAsideWaits() {
        let rig = PersonCopyRig()
        rig.state.isIdle = false
        rig.handOver.considerSteppingAside("the launch agent is registered")
        rig.state.isIdle = true
        rig.state.agent = .notReady("the launch agent is requiresApproval")
        rig.handOver.considerSteppingAside("the person is done with Offstage's windows and menu")
        #expect(rig.channel.sent.isEmpty, "the first run or Settings never vanishes, and a turned-off login item keeps this copy")
        rig.state.agent = .enabled
        rig.handOver.considerSteppingAside("the person is done with Offstage's windows and menu")
        #expect(rig.channel.sent.map(\.action) == [.none])
        #expect(rig.channel.timeouts == [PersonCopyHandOver.stepAsideTimeout])
        rig.handOver.considerSteppingAside("another copy of Offstage started")
        #expect(rig.channel.sent.count == 1, "one step-aside at a time")
        rig.channel.accept(pid: 99)
        #expect(rig.events == ["quit"], "quits the usual way: its shell ran")
        #expect(rig.handOver.phase == .done)
    }

    @Test("a step-aside answered after the person opened something waits for the next time they are done")
    func stepAsideInterrupted() {
        let rig = PersonCopyRig()
        rig.handOver.considerSteppingAside("the launch agent is registered")
        rig.state.isIdle = false
        rig.channel.accept()
        #expect(rig.events.isEmpty)
        #expect(rig.handOver.phase == .running)
        rig.state.isIdle = true
        rig.handOver.considerSteppingAside("the person is done with Offstage's windows and menu")
        rig.channel.accept()
        #expect(rig.events == ["quit"])
    }

    @Test("a step-aside launchd does not answer leaves this copy running, and the next trigger tries again")
    func stepAsideFails() {
        let rig = PersonCopyRig()
        rig.handOver.considerSteppingAside("the launch agent is registered")
        rig.channel.answer(.failure(HandOverFailure(reason: "no answer within 5 s")))
        #expect(rig.handOver.phase == .running)
        #expect(rig.events.isEmpty)
        rig.handOver.considerSteppingAside("another copy of Offstage started")
        #expect(rig.channel.sent.count == 2)
    }
}

/// What launchd's copy's seams were asked to do, in order, and what they answer.
@MainActor
private final class ReceiverState {
    var events: [String] = []
    var lines: [String] = []
    var now = 1000.0
    var becomesActive = true
    var firstRunNeverShown = false
    var linkSink: (@MainActor ([URL], String?) -> Void)?
    var scheduled: [(delay: Duration, body: @MainActor () -> Void)] = []
}

@MainActor
private final class ReceiverRig {
    let state = ReceiverState()
    let receiver: HandOverReceiver

    var events: [String] { state.events }
    var lines: [String] { state.lines }

    init() {
        let state = state
        receiver = HandOverReceiver(seams: HandOverReceiver.Seams(
            reopen: { state.events.append("reopen") },
            presentFirstRunIfNeverShown: {
                let shows = state.firstRunNeverShown
                state.firstRunNeverShown = false
                if shows { state.events.append("first run") }
                return shows
            },
            openLinks: { urls, sender in
                state.events.append("links \(urls.map(\.absoluteString).joined(separator: " ")) from \(sender ?? "nobody")")
                state.linkSink?(urls, sender)
            },
            beginPersonAction: { state.events.append("begin") },
            endPersonAction: { state.events.append("end") },
            waitUntilActive: { limit, then in
                state.events.append("wait for activation \(limit)")
                then(state.becomesActive)
            },
            uptime: { state.now },
            after: { delay, body in state.scheduled.append((delay, body)) }),
            processID: 4242, log: { state.lines.append($0) })
    }

    func request(_ action: HandOverRequest.Action, links: [String] = [], sender: String? = nil, sentAt: Double = 999.5) -> HandOverRequest {
        HandOverRequest(action: action, links: links, linkSender: sender, processID: 77, sentAt: sentAt, answerWithin: 5)
    }
}

/// What the real `AppLinks` did with the links a hand-over gave it.
@MainActor
private final class LinkOutcome {
    var actions: [String] = []
    var lines: [String] = []
}

@MainActor
@Suite("One copy: launchd's copy takes a hand-over (ofs-y16)", .serialized)
struct HandOverReceiverTests {
    @Test("while launchd's copy launches, a hand-over is taken at once and runs once it is ready, inside the person's span")
    func waitsUntilReady() {
        let rig = ReceiverRig()
        let answer = rig.receiver.take(rig.request(.reopen), from: 77)
        #expect(answer == HandOverAcknowledgment(accepted: true, appProcessID: 4242))
        #expect(rig.events == ["begin"], "the span holds from the answer, so the activation handed over is the person's; nothing runs yet")
        rig.receiver.becameReady()
        #expect(rig.events == ["begin", "wait for activation \(HandOverReceiver.activationWait)", "reopen", "end"])
        rig.receiver.becameReady()
        #expect(rig.events.count == 4, "ready once")
        rig.state.scheduled.forEach { $0.body() }
        #expect(rig.events.count == 4, "a request that ran is not dropped later")
    }

    @Test("a failed connection that pinned a code hash names a cdhash mismatch; one that did not stays plain")
    func explainsPinnedFailure() {
        #expect(XPCHandOverChannel.explained("Connection invalid", pins: false) == "Connection invalid")
        #expect(XPCHandOverChannel.explained("Connection invalid", pins: true).contains("cdhash mismatch"))
    }

    @Test("links that wait too long for the launch are dropped for good, and the span is let go")
    func dropped() {
        let rig = ReceiverRig()
        _ = rig.receiver.take(rig.request(.links, links: ["offstage://x"]), from: 77)
        #expect(rig.state.scheduled.map(\.delay) == [HandOverReceiver.readyLimit])
        rig.state.scheduled.forEach { $0.body() }
        #expect(rig.events == ["begin", "end"])
        #expect(rig.lines.last == "hand-over from pid 77 dropped: this copy did not finish launching within \(HandOverReceiver.readyLimit)")
        rig.receiver.becameReady()
        #expect(rig.events == ["begin", "end"], "nothing runs after the drop")
    }

    @Test("a reopen dropped for waiting too long runs once, when the copy becomes ready")
    func droppedReopenRunsLate() {
        let rig = ReceiverRig()
        _ = rig.receiver.take(rig.request(.reopen), from: 77)
        rig.state.scheduled.forEach { $0.body() }
        #expect(rig.events == ["begin", "end"])
        rig.receiver.becameReady()
        #expect(rig.events == ["begin", "end", "reopen"])
        #expect(rig.lines.contains { $0.hasSuffix("; the reopen runs once it has") })
    }

    @Test("once ready, a hand-over runs at once; the span opens before the answer goes back, so the activation is the person's")
    func runsAtOnce() {
        let rig = ReceiverRig()
        rig.receiver.becameReady()
        _ = rig.receiver.take(rig.request(.reopen), from: 77)
        #expect(rig.events == ["begin", "wait for activation \(HandOverReceiver.activationWait)", "reopen", "end"])
    }

    @Test("with no activation coming, the action still runs after the wait, and the log says so")
    func noActivation() {
        let rig = ReceiverRig()
        rig.state.becomesActive = false
        rig.receiver.becameReady()
        _ = rig.receiver.take(rig.request(.reopen), from: 77)
        #expect(rig.events.last == "end")
        #expect(rig.events.contains("reopen"))
        #expect(rig.lines.contains("hand-over: Offstage is not the active app; going on without activation"))
    }

    @Test("links run as links from Launch Services, naming who sent them and the copy that handed them over")
    func links() {
        let rig = ReceiverRig()
        rig.receiver.becameReady()
        _ = rig.receiver.take(rig.request(.links, links: ["offstage://pause", "offstage://settings"], sender: "Shortcuts (pid 3)"), from: 77)
        #expect(rig.events == ["begin", "wait for activation \(HandOverReceiver.activationWait)",
                               "links offstage://pause offstage://settings from Shortcuts (pid 3), handed over by pid 77", "end"])
    }

    @Test("a person's first link shows the first run first, as a cold launch by a link does")
    func firstLink() {
        let rig = ReceiverRig()
        rig.state.firstRunNeverShown = true
        rig.receiver.becameReady()
        _ = rig.receiver.take(rig.request(.links, links: ["offstage://pause"]), from: 77)
        #expect(rig.events.dropFirst(2).prefix(2) == ["first run", "links offstage://pause from an unnamed process, handed over by pid 77"])
    }

    @Test("a forwarded resume link is still refused: the links go through the same strict reading and no link resumes")
    func resumeRefused() {
        let rig = ReceiverRig()
        let outcome = LinkOutcome()
        let links = AppLinks(seams: AppLinks.Seams(
            sessions: { [] }, reveal: { _ in outcome.actions.append("reveal") }, showSettings: { _ in outcome.actions.append("settings") },
            pauseAll: { outcome.actions.append("pause") }, beginPersonAction: {}, endPersonAction: {}),
            log: { outcome.lines.append($0) })
        links.launchFinished()
        rig.state.linkSink = { urls, sender in links.receive(urls, sender: sender) }
        rig.receiver.becameReady()
        _ = rig.receiver.take(rig.request(.links, links: ["offstage://resume", "offstage:RESUME", "offstage://pause"], sender: "zsh (pid 8)"), from: 77)
        #expect(outcome.actions == ["pause"], "nothing resumes; the pause is the menu's")
        #expect(outcome.lines == [
            "link ignored (sent by zsh (pid 8), handed over by pid 77): \(OffstageLink.noResume)",
            "link ignored (sent by zsh (pid 8), handed over by pid 77): \(OffstageLink.noResume)",
            "link: pause every session (sent by zsh (pid 8), handed over by pid 77)",
        ])
    }

    @Test("nothing to do is taken and does nothing: no span, no action")
    func nothingToDo() {
        let rig = ReceiverRig()
        rig.receiver.becameReady()
        #expect(rig.receiver.take(rig.request(.none), from: 77).accepted)
        #expect(rig.events.isEmpty)
    }

    @Test("a request out of bounds, or one its sender stopped waiting for, is refused and does nothing")
    func refused() {
        let rig = ReceiverRig()
        rig.receiver.becameReady()
        let tooMany = rig.request(.links, links: Array(repeating: "offstage://pause", count: HandOverRequest.maximumLinks + 1))
        let reopenWithLinks = rig.request(.reopen, links: ["offstage://pause"])
        let late = rig.request(.reopen, sentAt: 1000 - 5)
        let fromTheFuture = rig.request(.reopen, sentAt: 1001)
        for request in [tooMany, reopenWithLinks, late, fromTheFuture] {
            let answer = rig.receiver.take(request, from: 77)
            #expect(!answer.accepted, "\(request)")
            #expect(answer.reason != nil)
        }
        #expect(rig.events.isEmpty)
        #expect(rig.lines.allSatisfy { !$0.contains("offstage://") }, "the log repeats no link")
    }
}

/// How many times the gate started the shell, and what it logged.
@MainActor
private final class StartCount {
    var count = 0
    var lines: [String] = []
}

/// Stand-in for the running copies of Offstage.
@MainActor
private final class StandInCopies: OtherCopiesWatching {
    var running: [Int] = []
    private var handlers: [@MainActor () -> Void] = []

    func others() -> [Int] { running }
    func onChange(_ handler: @escaping @MainActor () -> Void) { handlers.append(handler) }

    func change(to running: [Int]) {
        self.running = running
        for handler in handlers { handler() }
    }
}

@MainActor
@Suite("One copy: launchd's copy never shows a second icon (ofs-y16)", .serialized)
struct IconGateTests {
    @Test("alone, launchd's copy starts its shell at once")
    func alone() {
        let copies = StandInCopies()
        let gate = IconGate(copies: copies, recheckInterval: nil, log: { _ in })
        let starts = StartCount()
        gate.whenAlone { starts.count += 1 }
        #expect(starts.count == 1)
        #expect(!gate.isWaiting)
    }

    @Test("beside another copy it waits, says why, and starts its shell once, when the last other copy has quit")
    func waitsForOthers() {
        let copies = StandInCopies()
        copies.running = [501, 502]
        let starts = StartCount()
        let gate = IconGate(copies: copies, recheckInterval: nil, log: { starts.lines.append($0) })
        gate.whenAlone { starts.count += 1 }
        #expect(starts.count == 0)
        #expect(gate.isWaiting)
        #expect(starts.lines == ["launch: another copy of Offstage holds the menu bar (pid 501, 502); this copy, launchd's, answers helpers now and shows its icon once that copy has quit"])
        copies.change(to: [502])
        #expect(starts.count == 0)
        copies.change(to: [])
        #expect(starts.count == 1)
        #expect(!gate.isWaiting)
        copies.change(to: [])
        copies.change(to: [777])
        #expect(starts.count == 1, "the shell starts once, and a copy that starts later does not take the icon away")
    }

    @Test("a quit that was never announced is still seen: the gate looks again while it waits")
    func recheck() async throws {
        let copies = StandInCopies()
        copies.running = [501]
        let starts = StartCount()
        let gate = IconGate(copies: copies, recheckInterval: .milliseconds(20), log: { starts.lines.append($0) })
        gate.whenAlone { starts.count += 1 }
        copies.running = []
        for _ in 0..<100 where starts.count == 0 { try await Task.sleep(for: .milliseconds(10)) }
        #expect(starts.count == 1)
        #expect(!gate.isWaiting)
    }
}
