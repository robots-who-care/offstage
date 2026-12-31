import AppKit
import HostShell
import LaunchAgent
import OffstageIdentity
import RelayWire
import Synchronization
@preconcurrency import XPC

// One Offstage at a time (ofs-y16; docs/architecture.md, "One copy (ofs-y16)"). The process that stays is the one launchd starts
// for the launch agent: only it may listen on the Mach service, so only it is reachable by helpers. A copy a person
// starts (Finder, Spotlight, `open`, an `offstage://` link) hands what it was launched for to launchd's copy and exits
// before it shows anything, unless launchd cannot start its copy yet (the first run, or the login item turned off).

/// Whether launchd can start its copy of the app now: the launch agent is registered and enabled.
enum AgentReadiness: Equatable, Sendable {
    case enabled
    /// Why it cannot, for the log: the agent's status, or no app bundle to register from.
    case notReady(String)

    /// Reads the launch agent's status through `SMAppService` (a few milliseconds).
    static func current() -> AgentReadiness {
        do {
            let status = try AgentRegistrar.forRunningApp().status
            return status == .enabled ? .enabled : .notReady("the launch agent is \(status.rawValue)")
        } catch {
            return .notReady("this copy is not running from an app bundle")
        }
    }
}

/// What a launch does about the one-copy rule.
enum LaunchPlan: Equatable, Sendable {
    /// launchd started this copy for its agent: it listens on the Mach service, takes hand-overs, and stays.
    case serve
    /// A copy a person started while launchd can start its own: hand this over to launchd's copy and exit before the
    /// shell starts.
    case handOver(HandOverRequest.Action)
    /// Run here as the app always has: a command-line mode, or a person's launch while launchd cannot start its copy.
    /// A person's copy then steps aside once the agent can run and the person is done with it (`PersonCopyHandOver`).
    case runHere(String)

    /// - A launchd launch serves. A command-line mode runs here.
    /// - A person's launch hands over when the agent is enabled: a launch for links hands the links over, any other the
    ///   reopen it would have answered, and a launch that asked to stay unseen (`OFFSTAGE_SKIP_FIRST_RUN`) hands over
    ///   nothing to do.
    /// - With the agent not enabled (the first run, before the app registers it; or the person turned the login item
    ///   off), a person's launch runs here: the first run, the registration and the reopen as before.
    static func decide(origin: LaunchOrigin, agent: AgentReadiness, openedByLink: Bool) -> LaunchPlan {
        switch origin {
        case .agent:
            return .serve
        case .commandLine:
            return .runHere("a command-line mode")
        case .person, .suppressed:
            guard agent == .enabled else {
                let reason = if case .notReady(let why) = agent { why } else { "unknown" }
                return .runHere("\(reason), so launchd cannot start its copy")
            }
            if origin == .suppressed { return .handOver(.none) }
            return .handOver(openedByLink ? .links : .reopen)
        }
    }
}

/// Why a hand-over did not go through.
struct HandOverFailure: Error, Equatable, Sendable {
    var reason: String
}

/// Sends one hand-over to launchd's copy and answers on the main actor. `XPCHandOverChannel` is the real one; tests use a
/// stand-in, so no test reaches the real Mach service.
@MainActor
protocol HandOverChannel: AnyObject {
    func send(_ request: HandOverRequest, timeout: Duration,
              completion: @escaping @MainActor (Result<HandOverAcknowledgment, HandOverFailure>) -> Void)
}

/// Connects to the app's Mach service, as a helper does, so launchd starts its copy when it is not running, and checks
/// that the answer comes from the app's own signed identity (`AppPeerRequirements.ownApp`): the same build of
/// Offstage. launchd's copy admits this process by the same identity and takes only `ping` and the hand-over from it.
@MainActor
final class XPCHandOverChannel: HandOverChannel {
    private let serviceName: String
    private let requirement: PeerRequirement

    init(serviceName: String = OffstageIdentity.machServiceName, requirement: PeerRequirement) {
        self.serviceName = serviceName
        self.requirement = requirement
    }

    func send(_ request: HandOverRequest, timeout: Duration,
              completion: @escaping @MainActor (Result<HandOverAcknowledgment, HandOverFailure>) -> Void) {
        let queue = DispatchQueue(label: "offstage.hand-over")
        nonisolated(unsafe) let connection = xpc_connection_create_mach_service(serviceName, queue, 0)
        let finish = AnswerOnce { result in
            xpc_connection_set_event_handler(connection) { _ in }
            xpc_connection_cancel(connection)
            DispatchQueue.main.async { MainActor.assumeIsolated { completion(result) } }
        }
        let pinsCodeHash = requirement.text.contains("cdhash")
        let status = xpc_connection_set_peer_code_signing_requirement(connection, requirement.text)
        guard status == 0 else {
            // Fail closed: an answer that cannot be checked is not trusted with the person's launch.
            finish.answer(.failure(HandOverFailure(reason: "cannot set the peer requirement (status \(status))")))
            return
        }
        xpc_connection_set_event_handler(connection) { event in
            guard xpc_get_type(event) == XPC_TYPE_ERROR else { return }
            finish.answer(.failure(HandOverFailure(reason: Self.explained(WireMessage.errorDescription(of: event), pins: pinsCodeHash))))
        }
        xpc_connection_activate(connection)
        xpc_connection_send_message_with_reply(connection, WireMessage.handOver(request).xpcMessage(), queue) { reply in
            finish.answer(Self.acknowledgment(in: reply, pins: pinsCodeHash))
        }
        queue.asyncAfter(deadline: .now() + timeout.asSeconds) {
            finish.answer(.failure(HandOverFailure(reason: "no answer within \(timeout.asSeconds.formatted()) s")))
        }
    }

    /// An ad hoc build pins launchd's copy to this build's code hash, so a connection that fails the check, or breaks, is
    /// most likely another build of the app (an upgrade, or a development build next to the installed one). The limit is
    /// accepted: the hand-over fails closed and this copy goes on, and the log says which kind of failure it was.
    nonisolated static func explained(_ description: String, pins: Bool) -> String {
        pins ? "\(description); this copy pins launchd's copy to its own code hash, so a different build of the app (cdhash mismatch) fails here" : description
    }

    private nonisolated static func acknowledgment(in reply: xpc_object_t, pins: Bool) -> Result<HandOverAcknowledgment, HandOverFailure> {
        guard xpc_get_type(reply) == XPC_TYPE_DICTIONARY else {
            return .failure(HandOverFailure(reason: explained(WireMessage.errorDescription(of: reply), pins: pins)))
        }
        guard let json = WireMessage.json(inReply: reply) else { return .failure(HandOverFailure(reason: "the answer has no JSON")) }
        if let acknowledgment = try? JSONDecoder().decode(HandOverAcknowledgment.self, from: Data(json.utf8)) {
            return .success(acknowledgment)
        }
        // A refusal by the peer check's access rules comes back as {"error": ...}.
        if let refusal = try? JSONDecoder().decode([String: String].self, from: Data(json.utf8)), let error = refusal["error"] {
            return .failure(HandOverFailure(reason: error))
        }
        return .failure(HandOverFailure(reason: "an unreadable answer"))
    }
}

/// Runs a completion the first time it is answered and never again, from any queue.
private final class AnswerOnce: Sendable {
    private let pending: Mutex<(@Sendable (Result<HandOverAcknowledgment, HandOverFailure>) -> Void)?>

    init(_ completion: @escaping @Sendable (Result<HandOverAcknowledgment, HandOverFailure>) -> Void) {
        pending = Mutex(completion)
    }

    func answer(_ result: Result<HandOverAcknowledgment, HandOverFailure>) {
        let completion = pending.withLock { value in
            defer { value = nil }
            return value
        }
        completion?(result)
    }
}

/// The hand-over a copy a person started makes to launchd's copy.
///
/// - **At launch** (`handOverAtLaunch`), before the shell starts, so no icon and no window ever shows: it sends what the
///   launch was for and waits for launchd's copy to take it (`launchTimeout`; connecting starts launchd's copy on demand,
///   as a helper's connection does). Taken, it gives launchd's copy the activation macOS gave this launch, so that copy's
///   menu or window comes forward as it would for a reopen or a link from Launch Services, forwards any link or reopen
///   that reached this copy meanwhile, and exits. Not taken (launchd refused or was slow to start the app, or the answer
///   came from another build), this copy goes on as the app always has: the caller's `otherwise`.
/// - **Later** (`considerSteppingAside`), in a copy that runs (its hand-over failed, or launchd could not start its
///   copy at launch), whenever the person may be done with it, the agent became registered, or another copy started: if
///   the person has nothing of Offstage's open and the agent is enabled, it hands over nothing to do, and once launchd's
///   copy has answered, quits the usual way. A window the person is using (the first run, Settings) never vanishes:
///   nothing happens until it is closed.
@MainActor
final class PersonCopyHandOver {
    struct Seams {
        var channel: any HandOverChannel
        /// Whether launchd can start its copy now.
        var agentReadiness: @MainActor () -> AgentReadiness
        /// Waits until this process is the active app, at most the given time, and says whether it is.
        var waitUntilActive: @MainActor (Duration, @escaping @MainActor (Bool) -> Void) -> Void
        /// Gives activation to that process from this one (cooperative activation); false when it is refused.
        var activate: @MainActor (Int) -> Bool
        /// Ends the process at launch: its shell never started, so nothing was shown or written.
        var exitNow: @MainActor () -> Void
        /// Quits the process the usual way once its shell ran (`NSApp.terminate`).
        var quit: @MainActor () -> Void
        /// Whether the person has nothing of Offstage's open (`HostShell.isPersonIdle`).
        var isPersonIdle: @MainActor () -> Bool
        /// The clock `HandOverRequest.sentAt` uses: `ProcessInfo.systemUptime`.
        var uptime: @MainActor () -> Double
    }

    enum Phase: Equatable {
        /// Handing over at launch; the shell has not started.
        case handingOver
        /// This copy runs, and steps aside when it can.
        case running
        /// A step-aside hand-over is waiting for its answer.
        case steppingAside
        /// Exiting or quitting.
        case done
    }

    /// How long a launch waits for launchd's copy to take the hand-over: a cold launch to listening takes well under a
    /// second; past this the person would be looking at nothing, so this copy runs instead.
    static let launchTimeout: Duration = .seconds(5)
    /// How long a link or reopen that came during the hand-over waits for its own answer.
    static let followUpTimeout: Duration = .seconds(2)
    /// How long a step-aside waits for launchd's copy.
    static let stepAsideTimeout: Duration = .seconds(5)
    /// How long this copy waits for the activation macOS gives its launch before it hands activation on.
    static let activationWait: Duration = .milliseconds(500)

    private let seams: Seams
    private let processID: Int
    private let log: @MainActor (String) -> Void
    private(set) var phase = Phase.running
    private var followUps: [HandOverRequest] = []
    private var otherwise: (@MainActor (String) -> Void)?

    init(seams: Seams, processID: Int = Int(ProcessInfo.processInfo.processIdentifier),
         log: @escaping @MainActor (String) -> Void = { HostLog.host.notice("\($0, privacy: .public)") }) {
        self.seams = seams
        self.processID = processID
        self.log = log
    }

    /// The requests a launch hands over: the reopen, nothing, or the launch's links grouped by sender, at most
    /// `HandOverRequest.maximumLinks` to a request.
    nonisolated static func requests(for action: HandOverRequest.Action, links: [(url: URL, sender: String?)], processID: Int) -> [HandOverRequest] {
        guard action == .links else { return [HandOverRequest(action: action, processID: processID)] }
        var requests: [HandOverRequest] = []
        for link in links {
            if var last = requests.last, last.linkSender == link.sender, last.links.count < HandOverRequest.maximumLinks {
                last.links.append(link.url.absoluteString)
                requests[requests.count - 1] = last
            } else {
                requests.append(HandOverRequest(action: .links, links: [link.url.absoluteString], linkSender: link.sender, processID: processID))
            }
        }
        return requests.isEmpty ? [HandOverRequest(action: .reopen, processID: processID)] : requests
    }

    // MARK: At launch

    /// Hands `requests` over (the first decides whether the hand-over went through) and exits, or calls `otherwise` with
    /// the reason when it did not.
    func handOverAtLaunch(_ requests: [HandOverRequest], otherwise: @escaping @MainActor (String) -> Void) {
        guard phase == .running, let first = requests.first else { return }
        phase = .handingOver
        self.otherwise = otherwise
        followUps = Array(requests.dropFirst())
        log("launch: launchd can start its copy of Offstage, so this copy, which a person started, hands \(Self.describe(first)) to it and exits")
        send(first, timeout: Self.launchTimeout) { [weak self] result in self?.firstAnswered(first, result) }
    }

    /// A link or a reopen that reached this copy while it hands over; true when it will go to launchd's copy too. The
    /// caller keeps it as well (links wait in `AppLinks`), so it runs here if the hand-over does not go through.
    @discardableResult
    func addDuringHandOver(_ request: HandOverRequest) -> Bool {
        guard phase == .handingOver else { return false }
        followUps.append(request)
        return true
    }

    private func firstAnswered(_ request: HandOverRequest, _ result: Result<HandOverAcknowledgment, HandOverFailure>) {
        guard phase == .handingOver else { return }
        switch result {
        case .failure(let failure):
            fallBack(failure.reason)
        case .success(let answer) where !answer.accepted:
            fallBack("launchd's copy refused it: \(answer.reason ?? "no reason given")")
        case .success(let answer):
            log("launch: launchd's copy (pid \(answer.appProcessID)) took \(Self.describe(request))")
            guard request.action != .none else { return forwardFollowUps() }
            seams.waitUntilActive(Self.activationWait) { [weak self] isActive in
                guard let self else { return }
                if !isActive {
                    self.log("launch: this copy is not the active app, so it has no activation to hand on")
                } else if self.seams.activate(answer.appProcessID) {
                    self.log("launch: activation handed to launchd's copy")
                } else {
                    self.log("launch: launchd's copy did not take activation")
                }
                self.forwardFollowUps()
            }
        }
    }

    private func fallBack(_ reason: String) {
        phase = .running
        followUps = []
        log("launch: the hand-over did not go through (\(reason)); this copy runs instead")
        let otherwise = self.otherwise
        self.otherwise = nil
        otherwise?(reason)
    }

    private func forwardFollowUps() {
        guard !followUps.isEmpty else {
            phase = .done
            otherwise = nil
            log("launch: exiting; launchd's copy answers from now on")
            seams.exitNow()
            return
        }
        let next = followUps.removeFirst()
        send(next, timeout: Self.followUpTimeout) { [weak self] result in
            guard let self else { return }
            switch result {
            case .success(let answer) where answer.accepted: self.log("launch: handed over \(Self.describe(next)) as well")
            case .success(let answer): self.log("launch: \(Self.describe(next)) that came meanwhile was refused: \(answer.reason ?? "no reason given")")
            case .failure(let failure): self.log("launch: \(Self.describe(next)) that came meanwhile was not handed over: \(failure.reason)")
            }
            self.forwardFollowUps()
        }
    }

    // MARK: Stepping aside

    /// Steps aside for launchd's copy when the person has nothing of Offstage's open and the agent is enabled; otherwise
    /// does nothing until the next call. `trigger` says why it is asked, for the log.
    func considerSteppingAside(_ trigger: String) {
        guard phase == .running, seams.isPersonIdle(), seams.agentReadiness() == .enabled else { return }
        phase = .steppingAside
        log("step aside (\(trigger)): the person has nothing of Offstage's open and launchd can start its copy; handing over")
        send(HandOverRequest(action: .none, processID: processID), timeout: Self.stepAsideTimeout) { [weak self] result in
            guard let self, self.phase == .steppingAside else { return }
            switch result {
            case .failure(let failure):
                self.phase = .running
                self.log("step aside: launchd's copy did not answer (\(failure.reason)); this copy keeps running")
            case .success(let answer) where !answer.accepted:
                self.phase = .running
                self.log("step aside: launchd's copy refused (\(answer.reason ?? "no reason given")); this copy keeps running")
            case .success(let answer):
                guard self.seams.isPersonIdle() else {
                    self.phase = .running
                    self.log("step aside: the person opened something meanwhile; this copy steps aside once they are done")
                    return
                }
                self.phase = .done
                self.log("step aside: launchd's copy (pid \(answer.appProcessID)) runs; quitting this copy")
                self.seams.quit()
            }
        }
    }

    // MARK: Sending

    private func send(_ request: HandOverRequest, timeout: Duration,
                      completion: @escaping @MainActor (Result<HandOverAcknowledgment, HandOverFailure>) -> Void) {
        var stamped = request
        stamped.sentAt = seams.uptime()
        stamped.answerWithin = timeout.asSeconds
        seams.channel.send(stamped, timeout: timeout, completion: completion)
    }

    nonisolated static func describe(_ request: HandOverRequest) -> String {
        switch request.action {
        case .reopen: "a reopen"
        case .links: request.links.count == 1 ? "a link" : "\(request.links.count) links"
        case .none: "nothing to do"
        }
    }
}

/// Waits for the app to become active, for the hand-over's activation (`PersonCopyHandOver`, `HandOverReceiver`).
enum ActivationWait {
    /// Answers at once when the app is active; otherwise on its next activation, or with false after `limit`.
    @MainActor
    static func appKit(_ limit: Duration, _ then: @escaping @MainActor (Bool) -> Void) {
        if NSApp.isActive { return then(true) }
        let wait = PendingActivation(then)
        wait.observer = NotificationCenter.default.addObserver(
            forName: NSApplication.didBecomeActiveNotification, object: nil, queue: .main
        ) { _ in
            MainActor.assumeIsolated { wait.finish(true) }
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + limit.asSeconds) {
            MainActor.assumeIsolated { wait.finish(NSApp.isActive) }
        }
    }
}

@MainActor
private final class PendingActivation {
    var observer: NSObjectProtocol?
    private var then: (@MainActor (Bool) -> Void)?

    init(_ then: @escaping @MainActor (Bool) -> Void) { self.then = then }

    func finish(_ isActive: Bool) {
        guard let then else { return }
        self.then = nil
        if let observer { NotificationCenter.default.removeObserver(observer) }
        observer = nil
        then(isActive)
    }
}

extension Duration {
    /// The duration in seconds, as a Double.
    var asSeconds: Double {
        let parts = components
        return Double(parts.seconds) + Double(parts.attoseconds) / 1e18
    }
}
