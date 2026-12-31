import Foundation
import MCP
import MCPTools
import OffstageIdentity
import RelayWire
import os
@preconcurrency import XPC

/// What every helper connection shares.
struct HostContext: Sendable {
    var ledger: AttachmentLedger
    var servers: ConnectionServerFactory
    var logger: Logger
    /// Answers commands beyond `ping` and `status`; nil in tests that need none.
    var commands: (any HostCommandAnswering)?
    /// Builds `status-report` answers; nil in tests that need none.
    var statusReporter: StatusReporter?
    /// How long a helper with a session id may run before a missing `SessionStart` hook is warned about.
    var hookGrace: Duration = .seconds(10)
    /// Closes the browsers of sessions that attached again with another profile (ofs-5mq.1); the
    /// service passes the registry's `retireBrowser`. Must only schedule work.
    var closeBrowsers: @Sendable ([AttachmentLedger.ProfileSwitch]) -> Void = { _ in }
    /// Called with a connection's number after its helper went away and the ledger recorded the detach; the service
    /// passes the registry's `connectionEnded`, which deletes that connection's own spill folder. Must only schedule work.
    var connectionEnded: @Sendable (Int) -> Void = { _ in }
    /// Takes the hand-over of a person's launch from another copy of the app (ofs-y16), with that copy's process; nil
    /// when this host takes none, and then every hand-over is refused.
    var handOver: HandOverHandler?
}

/// Takes a hand-over and answers it. Called off the listener's queue.
public typealias HandOverHandler = @Sendable (_ request: HandOverRequest, _ peerProcessID: Int) async -> HandOverAcknowledgment

/// Sends frames to a helper over its XPC connection.
struct XPCPeerChannel: PeerChannel, @unchecked Sendable {
    let connection: xpc_connection_t

    func send(_ frame: Data) {
        xpc_connection_send_message(connection, WireMessage.data(frame).xpcMessage())
    }
}

/// One helper's connection to the app: its hello, its server and its end.
///
/// Created when a peer passes the code-signing check. Everything here runs on the listener's
/// serial queue, in the order XPC delivers events, so a helper's frames keep their order.
final class HelperConnection: @unchecked Sendable {
    private let peer: xpc_connection_t
    private let peerPID: Int
    private let access: PeerAccess
    private let context: HostContext
    private let onEnded: @Sendable () -> Void

    private var attachment: AttachmentLedger.Attachment?
    private var transport: XPCTransport?
    private var serverTask: Task<Void, Never>?

    init(peer: xpc_connection_t, access: PeerAccess = .full, context: HostContext,
         onEnded: @escaping @Sendable () -> Void) {
        self.peer = peer
        self.access = access
        self.peerPID = Int(xpc_connection_get_pid(peer))
        self.context = context
        self.onEnded = onEnded
    }

    /// Handles one event from the helper: a message, or the end of the connection.
    func handle(_ event: xpc_object_t) {
        switch xpc_get_type(event) {
        case XPC_TYPE_ERROR:
            end(description: WireMessage.errorDescription(of: event))
        case XPC_TYPE_DICTIONARY:
            do {
                try handle(WireMessage(xpc: event), replyingTo: event)
            } catch {
                context.logger.error("unreadable message from pid \(self.peerPID, privacy: .public): \(String(describing: error), privacy: .public)")
            }
        default:
            break
        }
    }

    private func handle(_ message: WireMessage, replyingTo event: xpc_object_t) {
        if let refusal = Self.refusal(of: message, access: access) {
            refuse(refusal, replyingTo: event)
            return
        }
        switch message {
        case .hello(let hello): receive(hello, replyingTo: event)
        case .data(let frame): transport?.deliver(frame)
        case .command(let name): answer(command: name, replyingTo: event)
        case .sessionEvent(let sessionEvent): receive(sessionEvent, replyingTo: event)
        case .goodbye: context.logger.error("goodbye from helper pid \(self.peerPID, privacy: .public) ignored: only the app sends it")
        case .handOver(let request): receive(request, replyingTo: event)
        }
    }

    /// Why a peer with `access` may not send `message`, or nil when it may. The helper gets everything but the hand-over;
    /// the app's own identity gets `ping` and the hand-over; a ping-only peer gets `ping`.
    static func refusal(of message: WireMessage, access: PeerAccess) -> String? {
        switch access {
        case .full:
            return message.isHandOver ? "only Offstage itself hands over a launch" : nil
        case .ownApp:
            return message.isPing || message.isHandOver ? nil : "this peer may only ping or hand over a launch"
        case .pingOnly:
            return message.isPing ? nil : "this peer may only ping"
        }
    }

    /// The peer asked for something its access does not cover.
    private func refuse(_ refusal: String, replyingTo event: xpc_object_t) {
        context.logger.error("refused a request from pid \(self.peerPID, privacy: .public): \(refusal, privacy: .public)")
        if let reply = WireMessage.jsonReply(to: event, json: WireMessage.encode(["error": refusal])) {
            xpc_connection_send_message(peer, reply)
        }
    }

    // MARK: Hand-over (ofs-y16)

    /// Another copy of the app, one a person started, hands over what it was launched for. The app's handler decides;
    /// without one the request is refused, so the other copy keeps running rather than exiting with its launch lost.
    private func receive(_ request: HandOverRequest, replyingTo event: xpc_object_t) {
        let peerPID = peerPID
        guard let handOver = context.handOver else {
            context.logger.error("hand-over from pid \(peerPID, privacy: .public) refused: this host takes none")
            let refused = HandOverAcknowledgment(accepted: false, appProcessID: Int(getpid()), reason: "this host takes no hand-over")
            if let reply = WireMessage.jsonReply(to: event, json: WireMessage.encode(refused)) {
                xpc_connection_send_message(peer, reply)
            }
            return
        }
        nonisolated(unsafe) let event = event
        let peer = peer
        Task {
            let acknowledgment = await handOver(request, peerPID)
            if let reply = WireMessage.jsonReply(to: event, json: WireMessage.encode(acknowledgment)) {
                xpc_connection_send_message(peer, reply)
            }
        }
    }

    // MARK: Hello

    private func receive(_ received: HelperHello, replyingTo event: xpc_object_t) {
        guard attachment == nil else {
            context.logger.error("second hello on connection \(self.attachment?.connectionID ?? 0, privacy: .public) ignored")
            return
        }
        // A session id of an unexpected shape (ofs-2yx) is dropped, not logged or stored: the helper attaches anonymously.
        let (hello, refusedID) = received.checkingSessionID()
        if let refusedID {
            context.logger.error("hello from pid \(self.peerPID, privacy: .public): session id refused (\(refusedID, privacy: .public)); attached without one")
        }
        let attachment = context.ledger.attach(hello)
        self.attachment = attachment
        let transport = XPCTransport(peer: XPCPeerChannel(connection: peer))
        self.transport = transport
        context.logger.info("""
        hello: connection \(attachment.connectionID, privacy: .public) attach \(attachment.kind.rawValue, privacy: .public) \
        session \(hello.claudeSessionID ?? "none", privacy: .public) project \(hello.claudeProjectDirectory ?? "none", privacy: .public) \
        cwd \(hello.currentDirectory, privacy: .public) helper \(hello.helperProcessID, privacy: .public) \
        parent \(hello.parentProcessID, privacy: .public) reconnect \(hello.isReconnect, privacy: .public) \
        \(Self.profileLogText(attachment.profile.resolution), privacy: .public)
        """)
        if let closed = attachment.profileSwitch { closeBrowsers([closed]) }
        let acknowledgment = HelloAcknowledgment(appProcessID: Int(getpid()), attach: attachment.kind)
        if let reply = WireMessage.jsonReply(to: event, json: WireMessage.encode(acknowledgment)) {
            xpc_connection_send_message(peer, reply)
        }
        warnLaterIfNoHook(connectionID: attachment.connectionID, sessionID: hello.claudeSessionID, parent: hello.parentProcessID)
        startServer(on: transport, for: CallerIdentity(
            claudeSessionID: hello.claudeSessionID, projectDirectory: hello.claudeProjectDirectory,
            connectionID: attachment.connectionID))
    }

    /// Without the `SessionStart` hook the helper keeps one session for its whole life, so `/clear`
    /// will not give a fresh browser session. The app cannot see the hook, only its absence.
    private func warnLaterIfNoHook(connectionID: Int, sessionID: String?, parent: Int) {
        guard sessionID != nil else { return }
        let context = self.context
        Task {
            try? await Task.sleep(for: context.hookGrace)
            guard context.ledger.isMissingHook(connectionID: connectionID) else { return }
            context.logger.warning("no SessionStart hook seen for Claude process \(parent, privacy: .public) (connection \(connectionID, privacy: .public)): one session per helper, so /clear keeps the same browser session")
        }
    }

    // MARK: Session events

    /// A `SessionStart` hook reported a session id. Replies with what the app did with it.
    private func receive(_ sessionEvent: SessionStartEvent, replyingTo event: xpc_object_t) {
        guard ClaudeSessionID.isAcceptable(sessionEvent.sessionID) else {
            refuse("the session id is not a valid Claude session id (letters, digits, - _ . : and at most \(ClaudeSessionID.maximumLength) characters)",
                   replyingTo: event)
            return
        }
        let (result, switches) = context.ledger.applySessionStartClosingBrowsers(sessionEvent)
        closeBrowsers(switches)
        let source = sessionEvent.source
        switch result.outcome {
        case .unmatched:
            let pids = sessionEvent.ancestorPIDs.map(String.init).joined(separator: ",")
            context.logger.warning("session-event \(source, privacy: .public) for session \(sessionEvent.sessionID, privacy: .public): no live helper under process \(pids, privacy: .public); ignored")
        case .rebound:
            context.logger.info("session-event \(source, privacy: .public): helper moved from session \(result.previousSessionID ?? "none", privacy: .public) (detached) to \(result.sessionID, privacy: .public)")
        case .unchanged:
            context.logger.info("session-event \(source, privacy: .public): session \(result.sessionID, privacy: .public) already current")
        }
        if let reply = WireMessage.jsonReply(to: event, json: WireMessage.encode(result)) {
            xpc_connection_send_message(peer, reply)
        }
    }

    // MARK: Profiles

    /// The profile part of the hello's log line: the profile's name and step, or the refused step and a reason with no
    /// value or path in it. A folder profile's name holds only the folder's last component.
    static func profileLogText(_ resolution: ProfileResolution) -> String {
        switch resolution {
        case .resolved(let profile): "profile \(profile.name) (\(profile.source.rawValue))"
        case .refused(let problem): "profile refused (\(problem.source.rawValue)): \(problem.reason)"
        }
    }

    private func closeBrowsers(_ switches: [AttachmentLedger.ProfileSwitch]) {
        guard !switches.isEmpty else { return }
        for closed in switches {
            context.logger.info("""
            profile: session \(closed.claudeSessionID, privacy: .public) attached with profile \(closed.to ?? "none", privacy: .public) \
            while its browser was on \(closed.from, privacy: .public); closing that browser (\(closed.tabCount, privacy: .public) tabs)
            """)
        }
        context.closeBrowsers(switches)
    }

    /// `offstage-mcp profile`: which profile a helper with this hello would get, attaching nothing.
    private func answerProfilePreview(_ json: String, replyingTo event: xpc_object_t) {
        let body: String
        if let hello = try? JSONDecoder().decode(HelperHello.self, from: Data(json.utf8)) {
            body = WireMessage.encode(context.ledger.profiles.preview(ProfileRequest(hello)))
        } else {
            body = WireMessage.encode(["error": "the profile-preview command carries no readable hello"])
        }
        if let reply = WireMessage.jsonReply(to: event, json: body) { xpc_connection_send_message(peer, reply) }
    }

    private func startServer(on transport: XPCTransport, for caller: CallerIdentity) {
        let factory = context.servers
        let logger = context.logger
        serverTask = Task {
            let server = await factory.makeServer(for: caller)
            do {
                try await server.start(transport: transport)
                try await server.waitUntilFinished()
            } catch {
                logger.error("server for connection \(caller.connectionID, privacy: .public) failed: \(String(describing: error), privacy: .public)")
            }
            await server.stop()
        }
    }

    // MARK: Commands

    private func answer(command: String, replyingTo event: xpc_object_t) {
        switch command {
        case "ping":
            if let reply = xpc_dictionary_create_reply(event) {
                xpc_dictionary_set_int64(reply, "pid", Int64(getpid()))
                xpc_connection_send_message(peer, reply)
            }
        case "status":
            if let reply = WireMessage.jsonReply(to: event, json: currentStatus().jsonString()) {
                xpc_connection_send_message(peer, reply)
            }
        case StatusReportCommand.plain, StatusReportCommand.withWindows:
            answerStatusReport(includeWindows: command == StatusReportCommand.withWindows, replyingTo: event)
        case _ where command.hasPrefix(ProfilePreview.commandPrefix):
            answerProfilePreview(String(command.dropFirst(ProfilePreview.commandPrefix.count)), replyingTo: event)
        default:
            answerThroughHost(command: command, replyingTo: event)
        }
    }

    /// Builds the report off the listener's queue, because the engine's answers are asynchronous.
    private func answerStatusReport(includeWindows: Bool, replyingTo event: xpc_object_t) {
        nonisolated(unsafe) let event = event
        let reporter = context.statusReporter
        let peer = peer
        Task {
            let json = await reporter?.report(includeWindows: includeWindows).jsonString()
                ?? WireMessage.encode(["error": "this host builds no status report"])
            if let reply = WireMessage.jsonReply(to: event, json: json) { xpc_connection_send_message(peer, reply) }
        }
    }

    /// Asks the app's answerer; a command nobody knows gets an error reply, so the caller does not
    /// wait out its timeout. A command the answerer takes later is answered from a task, off the listener's queue.
    private func answerThroughHost(command: String, replyingTo event: xpc_object_t) {
        if let later = context.commands?.answerLater(command: command) {
            nonisolated(unsafe) let event = event
            let peer = peer
            Task {
                let json = await later()
                if let reply = WireMessage.jsonReply(to: event, json: json) { xpc_connection_send_message(peer, reply) }
            }
            return
        }
        let json = context.commands?.answer(command: command)
        if json == nil {
            context.logger.error("unknown command \(command, privacy: .public) from pid \(self.peerPID, privacy: .public)")
        }
        let body = json ?? WireMessage.encode(["error": "unknown command \(command)"])
        if let reply = WireMessage.jsonReply(to: event, json: body) { xpc_connection_send_message(peer, reply) }
    }

    private func currentStatus() -> HostStatus {
        let snapshot = context.ledger.snapshot()
        return HostStatus(appPID: Int(getpid()), liveConnections: snapshot.liveConnections,
                          refusals: snapshot.refusals, sessions: snapshot.sessions)
    }

    // MARK: Goodbye

    /// Tells an attached helper that the user quit the app, and calls `completion` once the
    /// message has left this process. A connection that never said hello (a status or launch
    /// check) is not a helper, so it gets nothing and `completion` runs at once. Runs on the
    /// listener's queue.
    func sendGoodbye(completion: @escaping @Sendable () -> Void) {
        guard attachment != nil else { return completion() }
        xpc_connection_send_message(peer, WireMessage.goodbye.xpcMessage())
        xpc_connection_send_barrier(peer, completion)
    }

    // MARK: End

    private func end(description: String) {
        defer { onEnded() }
        guard let attachment else {
            recordEndWithoutHello(description: description)
            return
        }
        context.ledger.detach(connectionID: attachment.connectionID)
        context.connectionEnded(attachment.connectionID)
        transport?.peerClosed()
        context.logger.info("detach: connection \(attachment.connectionID, privacy: .public) helper \(self.peerPID, privacy: .public) (\(description, privacy: .public)); the session stays")
    }

    /// A connection that ends before its hello was either refused by the signature check, or
    /// was a command-only client (`--status`, the launch check) that finished.
    private func recordEndWithoutHello(description: String) {
        guard description.contains("Forbidden") else { return }
        context.ledger.recordRefusal()
        context.logger.error("refused peer pid \(self.peerPID, privacy: .public): \(description, privacy: .public)")
    }
}

private extension WireMessage {
    var isPing: Bool {
        if case .command("ping") = self { return true }
        return false
    }

    var isHandOver: Bool {
        if case .handOver = self { return true }
        return false
    }
}
