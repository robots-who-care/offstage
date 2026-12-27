import Foundation
import OffstageIdentity
import RelayWire
@preconcurrency import XPC

/// Opens XPC connections to the app's Mach service with the app peer check applied.
enum AppConnection {
    /// An inactive connection to the app. The caller sets its event handler and activates it. A
    /// connection to a service that is not running makes launchd start the app on first use.
    static func make(
        queue: DispatchQueue,
        serviceName: String = OffstageIdentity.machServiceName,
        requirement: PeerRequirement? = .forAppPeer(),
        log: any RelayLog
    ) -> xpc_connection_t {
        let connection = xpc_connection_create_mach_service(serviceName, queue, 0)
        if let requirement {
            let status = xpc_connection_set_peer_code_signing_requirement(connection, requirement.text)
            log.event("peer-requirement", [
                "requirement": requirement.text, "weak": String(requirement.isWeak), "status": String(status),
            ])
        }
        return connection
    }
}

/// The real link: one XPC connection to the app.
final class XPCAppLink: AppLink, @unchecked Sendable {
    private let queue: DispatchQueue
    private let serviceName: String
    private let requirement: PeerRequirement?
    private let log: any RelayLog
    private var connection: xpc_connection_t?

    init(queue: DispatchQueue, serviceName: String, requirement: PeerRequirement?, log: any RelayLog) {
        self.queue = queue
        self.serviceName = serviceName
        self.requirement = requirement
        self.log = log
    }

    func open(
        hello: HelperHello,
        onFrame: @escaping @Sendable (Data) -> Void,
        onLost: @escaping @Sendable (String) -> Void,
        onGoodbye: @escaping @Sendable () -> Void,
        completion: @escaping @Sendable (Result<HelloAcknowledgement, LinkFailure>) -> Void
    ) {
        let connection = AppConnection.make(queue: queue, serviceName: serviceName, requirement: requirement, log: log)
        self.connection = connection
        xpc_connection_set_event_handler(connection) { event in
            switch xpc_get_type(event) {
            case XPC_TYPE_DICTIONARY:
                switch try? WireMessage(xpc: event) {
                case .data(let frame)?: onFrame(frame)
                case .goodbye?: onGoodbye()
                default: break
                }
            case XPC_TYPE_ERROR:
                onLost(WireMessage.errorDescription(of: event))
            default:
                break
            }
        }
        xpc_connection_activate(connection)
        xpc_connection_send_message_with_reply(connection, WireMessage.hello(hello).xpcMessage(), queue) { reply in
            completion(Self.acknowledgement(in: reply))
        }
    }

    func send(_ frame: Data) {
        guard let connection else { return }
        xpc_connection_send_message(connection, WireMessage.data(frame).xpcMessage())
    }

    func flush(completion: @escaping @Sendable () -> Void) {
        guard let connection else { return completion() }
        xpc_connection_send_barrier(connection) { completion() }
    }

    func close() {
        guard let connection else { return }
        self.connection = nil
        xpc_connection_set_event_handler(connection) { _ in }
        xpc_connection_cancel(connection)
    }

    private static func acknowledgement(in reply: xpc_object_t) -> Result<HelloAcknowledgement, LinkFailure> {
        guard xpc_get_type(reply) == XPC_TYPE_DICTIONARY else {
            return .failure(LinkFailure(reason: "no hello acknowledgement: \(WireMessage.errorDescription(of: reply))"))
        }
        guard let json = WireMessage.json(inReply: reply),
              let acknowledgement = try? JSONDecoder().decode(HelloAcknowledgement.self, from: Data(json.utf8)) else {
            return .failure(LinkFailure(reason: "unreadable hello acknowledgement"))
        }
        return .success(acknowledgement)
    }
}

/// Makes `XPCAppLink`s for the app's Mach service.
struct XPCAppLinkFactory: AppLinkFactory {
    var serviceName: String = OffstageIdentity.machServiceName
    var requirement: PeerRequirement? = .forAppPeer()
    var log: any RelayLog

    func makeLink(queue: DispatchQueue) -> any AppLink {
        XPCAppLink(queue: queue, serviceName: serviceName, requirement: requirement, log: log)
    }
}
