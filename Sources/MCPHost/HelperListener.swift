import Foundation
import OffstageIdentity
import RelayWire
import os
@preconcurrency import XPC

/// Listens for helper connections and applies the peer code-signing check to each.
///
/// With a requirement, XPC itself turns away any process that does not satisfy it: its connection
/// is invalidated with "Peer Forbidden" before a message is delivered. The refusal is logged and
/// counted when that event reaches the connection (`HelperConnection`), because XPC offers no
/// earlier hook. Without a requirement (tests only) every peer is accepted.
/// What an admitted peer may ask for.
enum PeerAccess: Sendable, Equatable {
    /// The helper: hello, MCP frames, status, session events. Never the hand-over, which only the app itself sends.
    case full
    /// The app's own signed identity (`AppPeerRequirements.ownApp`): `ping` (`Offstage --check-launch`) and the hand-over
    /// of a person's launch (ofs-y16). Anything else is refused with an error reply.
    case ownApp
    /// Only `ping`. Anything else is refused with an error reply.
    case pingOnly
}

/// Decides a connecting process's access from its pid.
typealias PeerClassifier = @Sendable (_ pid: Int) -> PeerAccess

final class HelperListener: @unchecked Sendable {
    enum Endpoint {
        case machService(String)
        /// An in-process listener reachable through `endpoint`, for tests.
        case anonymous
    }

    private let queue: DispatchQueue
    private let requirement: PeerRequirement?
    private let classify: PeerClassifier
    private let context: HostContext
    private var listener: xpc_connection_t?
    private var connections: [ObjectIdentifier: HelperConnection] = [:]

    /// - Parameters:
    ///   - requirement: Admits a peer at all; nil admits anyone (tests only).
    ///   - classify: Narrows an admitted peer's access; the default gives everyone full access.
    init(requirement: PeerRequirement?, classify: @escaping PeerClassifier = { _ in .full },
         context: HostContext, queue: DispatchQueue) {
        self.requirement = requirement
        self.classify = classify
        self.context = context
        self.queue = queue
    }

    /// Starts listening. For `.anonymous`, returns the endpoint a client connects through.
    @discardableResult
    func start(on endpoint: Endpoint) -> xpc_endpoint_t? {
        let listener: xpc_connection_t
        switch endpoint {
        case .machService(let name):
            listener = xpc_connection_create_mach_service(name, queue, UInt64(XPC_CONNECTION_MACH_SERVICE_LISTENER))
        case .anonymous:
            listener = xpc_connection_create(nil, queue)
        }
        xpc_connection_set_event_handler(listener) { [self] event in
            guard xpc_get_type(event) == XPC_TYPE_CONNECTION else { return }
            nonisolated(unsafe) let peer = event
            accept(peer)
        }
        xpc_connection_activate(listener)
        self.listener = listener
        if case .anonymous = endpoint { return xpc_endpoint_create(listener) }
        return nil
    }

    /// Sends goodbye to every attached helper, then calls `completion` once each message has left
    /// this process or `timeout` has passed, whichever comes first. `completion` runs exactly once.
    func announceQuit(timeout: DispatchTimeInterval = .seconds(1), completion: @escaping @Sendable () -> Void) {
        queue.async { [self] in
            let finish = RunOnce(completion)
            let group = DispatchGroup()
            for connection in connections.values {
                group.enter()
                connection.sendGoodbye { group.leave() }
            }
            group.notify(queue: queue) { finish.run() }
            queue.asyncAfter(deadline: .now() + timeout) { finish.run() }
        }
    }

    func stop() {
        guard let listener else { return }
        xpc_connection_cancel(listener)
        self.listener = nil
    }

    /// Runs on `queue`: the listener's event handler fires there.
    private func accept(_ peer: xpc_connection_t) {
        if let requirement {
            if requirement.isWeak {
                context.logger.warning("peer check is weak: \(requirement.weakness ?? "no team identifier", privacy: .public)")
            }
            let status = xpc_connection_set_peer_code_signing_requirement(peer, requirement.text)
            if status != 0 {
                // Fail closed: a peer we cannot check is not served.
                context.logger.error("cannot set the peer requirement (status \(status, privacy: .public)); refusing the peer")
                xpc_connection_set_event_handler(peer) { _ in }
                xpc_connection_set_target_queue(peer, queue)
                xpc_connection_activate(peer)
                xpc_connection_cancel(peer)
                return
            }
        }
        // A peer connection does not inherit the listener's queue.
        xpc_connection_set_target_queue(peer, queue)
        let key = ObjectIdentifier(peer)
        let access = classify(Int(xpc_connection_get_pid(peer)))
        let connection = HelperConnection(peer: peer, access: access, context: context) { [weak self] in
            guard let listener = self else { return }
            listener.queue.async { listener.connections[key] = nil }
        }
        connections[key] = connection
        xpc_connection_set_event_handler(peer) { event in
            nonisolated(unsafe) let event = event
            connection.handle(event)
        }
        xpc_connection_activate(peer)
    }
}

/// Runs a closure the first time `run()` is called and never again.
private final class RunOnce: @unchecked Sendable {
    private let lock = NSLock()
    private var action: (@Sendable () -> Void)?

    init(_ action: @escaping @Sendable () -> Void) { self.action = action }

    func run() {
        lock.lock()
        let pending = action
        action = nil
        lock.unlock()
        pending?()
    }
}
