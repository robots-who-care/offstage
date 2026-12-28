import Foundation
import RelayWire

/// How long the relay waits at each step. Tests shorten them.
struct RelayTiming: Sendable {
    /// How long one attempt waits for the app's acknowledgement. Longer than launchd's 10 s relaunch
    /// throttle plus a slow launch, because a message to a throttled service simply waits for it.
    var connectTimeout: Duration = .seconds(30)
    /// Pauses between failed attempts: each failure takes the next, the last repeats.
    var retryDelays: [Duration] = [.seconds(1), .seconds(2), .seconds(5), .seconds(10)]
    /// The longest the relay waits for pending frames to leave before exiting at end of input.
    var flushTimeout: Duration = .milliseconds(50)
    /// The longest the relay waits for the new app to answer the replayed `initialize`.
    var replayTimeout: Duration = .seconds(5)
    /// What the retryable error tells the agent to wait.
    var retryAfterSeconds = 10
    /// Frames held, and bytes, while the app starts for the first time.
    var heldFrameLimit = 256
    var heldByteLimit = 8 * 1024 * 1024
    /// Attempts in a row the app closes without answering before the helper says the two are probably from
    /// different builds (`AppRefusal.droppedWithoutAnswer`). One could be an app that stopped mid-hello.
    var droppedAttemptsBeforeRefusal = 3
}

/// The helper's brain: relays frames between Claude Code and the app, and keeps Claude's pipe
/// open while the app is away.
///
/// While connected it forwards every frame as it came, byte for byte. When the connection is
/// lost (an app crash, a restart) it does what an interactive Claude Code will not do for it,
/// which is to carry on: it fails the requests that were waiting, answers new ones with a
/// retryable error, reconnects as soon as launchd starts the app again, sends the hello once
/// more, and replays the client's handshake if there was one.
///
/// Everything runs on one serial queue, which is also the queue the links call back on, so no
/// state needs a lock. Entry points are the `receive...` and `start` methods, safe from any thread.
final class RelayCore: @unchecked Sendable {
    private enum State {
        /// Opening a link and waiting for the hello acknowledgement.
        case connecting
        /// Acknowledged by a restarted app; waiting for it to answer the replayed `initialize`.
        case replaying(RequestID)
        case connected
        /// An attempt failed; the next one is scheduled.
        case waitingToRetry
        /// The app said the user quit it. No link and no attempts until the next tool call.
        case standingDown
    }

    private let queue: DispatchQueue
    private let links: any AppLinkFactory
    private let output: any FrameSink
    private let log: any RelayLog
    private let timing: RelayTiming
    private let makeHello: @Sendable (_ isReconnect: Bool) -> HelperHello
    private let terminate: @Sendable (Int32, String) -> Void
    private let warn: @Sendable (String) -> Void

    private var state: State = .connecting
    private var link: (any AppLink)?
    /// Numbers the link attempts, so callbacks from an abandoned link are ignored.
    private var generation = 0
    private var failedAttempts = 0
    private var hasConnected = false
    private var heldFrames: [Data] = []
    private var heldBytes = 0
    private var inFlight = InFlightRequests()
    private var handshake = HandshakeMemory()
    private var pendingTimer: DispatchWorkItem?
    /// True from the tool call that starts the app after a quit until the app answers; frames wait
    /// meanwhile, as they do before the first connection.
    private var isRestartingAfterQuit = false
    /// Attempts in a row that the app closed before acknowledging, without an answer.
    private var droppedAttempts = 0
    /// Set while the app and this helper refuse each other's signature (different builds), with the message
    /// that says so: requests are answered with it instead of waiting or being told to retry. Attempts go on
    /// meanwhile, so quitting the app is enough to recover; an acknowledged attempt clears it, and so does an
    /// attempt that ends some other way (the app gone, a timeout), which is newer evidence.
    private var refusal: (kind: AppRefusal, message: String)?

    init(
        queue: DispatchQueue,
        links: any AppLinkFactory,
        output: any FrameSink,
        log: any RelayLog,
        timing: RelayTiming = RelayTiming(),
        makeHello: @escaping @Sendable (_ isReconnect: Bool) -> HelperHello,
        terminate: @escaping @Sendable (Int32, String) -> Void,
        warn: @escaping @Sendable (String) -> Void = { _ in }
    ) {
        self.queue = queue
        self.links = links
        self.output = output
        self.log = log
        self.timing = timing
        self.makeHello = makeHello
        self.terminate = terminate
        self.warn = warn
    }

    // MARK: Entry points

    /// Starts the first connection attempt.
    func start() {
        queue.async { self.beginAttempt() }
    }

    /// One frame arrived from Claude Code.
    func receiveFromClaude(_ frame: Data) {
        queue.async { self.handleClaudeFrame(frame) }
    }

    /// Claude Code closed the helper's stdin: send what is pending, then exit.
    func claudeInputEnded() {
        queue.async { self.finishAfterFlush() }
    }

    // MARK: Connecting

    private func beginAttempt() {
        generation += 1
        let attempt = generation
        state = .connecting
        let link = links.makeLink(queue: queue)
        self.link = link
        log.event("connecting", ["attempt": String(attempt), "reconnect": String(hasConnected)])
        link.open(
            hello: makeHello(hasConnected),
            onFrame: { [self] frame in handleAppFrame(frame, attempt: attempt) },
            onLost: { [self] reason in handleLinkEnded(reason, attempt: attempt) },
            onGoodbye: { [self] in handleGoodbye(attempt: attempt) },
            completion: { [self] result in handleHelloResult(result, attempt: attempt) }
        )
        scheduleTimer(after: timing.connectTimeout) { [self] in
            guard attempt == generation, case .connecting = state else { return }
            handleLinkEnded("no acknowledgement within the connect timeout", attempt: attempt)
        }
    }

    private func handleHelloResult(_ result: Result<HelloAcknowledgement, LinkFailure>, attempt: Int) {
        guard attempt == generation, case .connecting = state else { return }
        cancelTimer()
        switch result {
        case .failure(let failure):
            handleLinkEnded(failure.reason, attempt: attempt)
        case .success(let acknowledgement):
            failedAttempts = 0
            droppedAttempts = 0
            endRefusal(because: "acknowledged")
            log.event("hello-acknowledged", [
                "app_pid": String(acknowledgement.appProcessID), "attach": acknowledgement.attach.rawValue,
            ])
            if hasConnected, handshake.canReplay { beginReplay() } else { becomeConnected() }
        }
    }

    private func handleLinkEnded(_ reason: String, attempt: Int) {
        guard attempt == generation else { return }
        let wasConnected: Bool
        switch state {
        case .connected, .replaying: wasConnected = true
        case .connecting: wasConnected = false
        case .waitingToRetry, .standingDown: return
        }
        cancelTimer()
        link?.close()
        link = nil
        log.event("link-lost", ["reason": reason, "was_connected": String(wasConnected)])
        if wasConnected { failInFlightRequests() } else { noteUnacknowledgedEnd(reason) }
        if wasConnected { beginAttempt() } else { scheduleRetry() }
    }

    /// An attempt ended before the app acknowledged it. A peer-check refusal there means the app and this
    /// helper are from different builds: definitely when this helper refused the app, probably when the app
    /// closed the connection unanswered several times in a row.
    private func noteUnacknowledgedEnd(_ reason: String) {
        switch AppRefusal(errorDescription: reason) {
        case .appFailedHelperCheck?:
            droppedAttempts = 0
            establishRefusal(.appFailedHelperCheck)
        case .droppedWithoutAnswer?:
            droppedAttempts += 1
            if droppedAttempts >= timing.droppedAttemptsBeforeRefusal { establishRefusal(.droppedWithoutAnswer) }
        case nil:
            droppedAttempts = 0
            endRefusal(because: reason)
        }
    }

    /// Says what to do once, on stderr (Claude Code's MCP log) and in the event log, and answers the requests
    /// held for the first connection with it: they would otherwise wait for a user action.
    private func establishRefusal(_ kind: AppRefusal) {
        if refusal?.kind != kind {
            let message = kind.message(attempts: max(droppedAttempts, 1))
            log.event("app-refused", ["refusal": kind.name])
            warn(message)
            refusal = (kind, message)
        }
        let held = heldFrames
        heldFrames = []
        heldBytes = 0
        for frame in held { answerRefused(FrameInspector.inspect(frame)) }
    }

    private func endRefusal(because reason: String) {
        guard let refusal else { return }
        log.event("app-refusal-ended", ["refusal": refusal.kind.name, "reason": reason])
        self.refusal = nil
    }

    /// The user quit the app from its menubar. Stop talking to it, fail what was waiting on it, and
    /// do not reconnect: connecting would make launchd start the app the user just quit.
    private func handleGoodbye(attempt: Int) {
        guard attempt == generation else { return }
        switch state {
        case .connected, .replaying: break
        case .connecting, .waitingToRetry, .standingDown: return
        }
        cancelTimer()
        link?.close()
        link = nil
        generation += 1
        state = .standingDown
        log.event("app-quit-by-user")
        for request in inFlight.drain() {
            replyToClaude(RelayError.quitByUser(for: request.id, retryAfterSeconds: timing.retryAfterSeconds, wasRunning: request.isToolCall))
        }
    }

    private func scheduleRetry() {
        state = .waitingToRetry
        let delay = timing.retryDelays.isEmpty ? .seconds(1) : timing.retryDelays[min(failedAttempts, timing.retryDelays.count - 1)]
        failedAttempts += 1
        scheduleTimer(after: delay) { [self] in beginAttempt() }
    }

    private func becomeConnected() {
        cancelTimer()
        state = .connected
        hasConnected = true
        isRestartingAfterQuit = false
        log.event("connected")
        let frames = heldFrames
        heldFrames = []
        heldBytes = 0
        for frame in frames { forwardToApp(frame, FrameInspector.inspect(frame)) }
    }

    // MARK: Handshake replay

    private func beginReplay() {
        guard let frame = handshake.initializeFrame, let id = handshake.initializeID else { return becomeConnected() }
        let attempt = generation
        state = .replaying(id)
        log.event("replaying-initialize")
        link?.send(frame)
        scheduleTimer(after: timing.replayTimeout) { [self] in
            guard attempt == generation, case .replaying = state else { return }
            log.event("replay-timed-out")
            finishReplay()
        }
    }

    private func finishReplay() {
        if let initialized = handshake.initializedFrame { link?.send(initialized) }
        becomeConnected()
    }

    // MARK: Frames from Claude Code

    private func handleClaudeFrame(_ frame: Data) {
        log.trace("c2a", frame)
        let infos = FrameInspector.inspect(frame)
        for info in infos { handshake.observe(frame, info) }
        switch state {
        case .connected:
            forwardToApp(frame, infos)
        case .connecting, .waitingToRetry:
            if refusal != nil {
                answerRefused(infos)
            } else if hasConnected && !isRestartingAfterQuit {
                answerWhileAway(infos)
            } else {
                holdUntilFirstConnection(frame, infos)
            }
        case .standingDown:
            answerWhileQuit(frame, infos)
        case .replaying:
            answerWhileAway(infos)
        }
    }

    private func forwardToApp(_ frame: Data, _ infos: [FrameInfo]) {
        // Tracked before the send: a link that is already dead but not yet reported lost still gets the call reported as
        // possibly run (ofs-faf.29), which errs on the safe side.
        for info in infos { inFlight.track(info) }
        link?.send(frame)
    }

    /// Before the first connection the app may still be launching. Claude Code's own startup
    /// timeout is far longer than that, so its first requests wait instead of failing.
    private func holdUntilFirstConnection(_ frame: Data, _ infos: [FrameInfo]) {
        guard heldFrames.count < timing.heldFrameLimit, heldBytes + frame.count <= timing.heldByteLimit else {
            return answerWhileAway(infos)
        }
        heldFrames.append(frame)
        heldBytes += frame.count
    }

    /// The app is away: tell the agent to retry. Notifications and responses are dropped, because
    /// nothing is waiting on them.
    private func answerWhileAway(_ infos: [FrameInfo]) {
        for info in infos {
            guard case .request = info.kind, let id = info.id else { continue }
            replyToClaude(retryableError(for: id))
        }
    }

    /// The app and this helper refuse each other: tell the agent what the user has to do. Notifications and
    /// responses are dropped, because nothing is waiting on them.
    private func answerRefused(_ infos: [FrameInfo]) {
        guard let refusal else { return }
        for info in infos {
            guard case .request = info.kind, let id = info.id else { continue }
            replyToClaude(RelayError.appRefused(for: id, message: refusal.message, refusal: refusal.kind))
        }
    }

    /// After a quit, a tool call is what starts the app again: the call waits for it and then
    /// runs. Every other request is answered with the retryable quit error, and notifications are
    /// dropped, so a listing or a ping never brings back an app the user quit.
    private func answerWhileQuit(_ frame: Data, _ infos: [FrameInfo]) {
        let startsApp = infos.contains { $0.kind == .request(method: Self.toolCallMethod) }
        guard startsApp else {
            for info in infos {
                guard case .request = info.kind, let id = info.id else { continue }
                replyToClaude(RelayError.quitByUser(for: id, retryAfterSeconds: timing.retryAfterSeconds, wasRunning: false))
            }
            return
        }
        log.event("restarting-after-quit")
        isRestartingAfterQuit = true
        holdUntilFirstConnection(frame, infos)
        beginAttempt()
    }

    private static let toolCallMethod = "tools/call"

    /// A tool call the app had may have acted before the link went (ofs-faf.29), so it is told to check the page before
    /// repeating anything; other requests (a listing, a ping) ran nothing that changes a page.
    private func failInFlightRequests() {
        for request in inFlight.drain() {
            replyToClaude(request.isToolCall
                ? RelayError.inFlightLost(for: request.id, retryAfterSeconds: timing.retryAfterSeconds)
                : retryableError(for: request.id))
        }
    }

    private func retryableError(for id: RequestID) -> Data {
        RelayError.appUnavailable(for: id, retryAfterSeconds: timing.retryAfterSeconds, isStarting: !hasConnected)
    }

    // MARK: Frames from the app

    private func handleAppFrame(_ frame: Data, attempt: Int) {
        guard attempt == generation else { return }
        log.trace("a2c", frame)
        let infos = FrameInspector.inspect(frame)
        if case .replaying(let replayedID) = state,
           infos.contains(where: { $0.kind == .response && $0.id == replayedID }) {
            // The new app's answer to the replayed initialize; Claude never asked for it.
            cancelTimer()
            return finishReplay()
        }
        for info in infos { inFlight.complete(info) }
        writeToClaude(frame)
    }

    /// A reply the helper makes itself (`appUnavailable`, `quitByUser`, `inFlightLost`), traced as `h2c` (helper to Claude),
    /// apart from the app's frames (`a2c`), so `OFFSTAGE_MCP_TRACE` holds every frame Claude got (ofs-faf.31).
    private func replyToClaude(_ frame: Data) {
        log.trace("h2c", frame)
        writeToClaude(frame)
    }

    private func writeToClaude(_ frame: Data) {
        do {
            try output.write(frame)
        } catch {
            terminate(1, "stdout write failed: \(error)")
        }
    }

    // MARK: Ending

    private func finishAfterFlush() {
        log.event("stdin-eof")
        guard case .connected = state, let link else { return terminate(0, "stdin EOF") }
        // The cap covers an app that is not draining; the exit must not wait on it.
        let capture = terminate
        link.flush { capture(0, "stdin EOF") }
        scheduleTimer(after: timing.flushTimeout) { capture(0, "stdin EOF, flush timed out") }
    }

    private func scheduleTimer(after delay: Duration, _ action: @escaping @Sendable () -> Void) {
        cancelTimer()
        let item = DispatchWorkItem(block: action)
        pendingTimer = item
        queue.asyncAfter(deadline: .now() + delay.dispatchInterval, execute: item)
    }

    private func cancelTimer() {
        pendingTimer?.cancel()
        pendingTimer = nil
    }
}

private extension Duration {
    var dispatchInterval: DispatchTimeInterval {
        let parts = components
        return .nanoseconds(Int(parts.seconds) * 1_000_000_000 + Int(parts.attoseconds / 1_000_000_000))
    }
}
