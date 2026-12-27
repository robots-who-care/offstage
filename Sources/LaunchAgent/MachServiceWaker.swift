import Foundation
import OffstageIdentity

/// Keeps a wake-up connection open. Dropping the token closes the connection.
public final class WakeToken: @unchecked Sendable {
    private let cancel: @Sendable () -> Void

    public init(cancel: @escaping @Sendable () -> Void = {}) {
        self.cancel = cancel
    }

    deinit { cancel() }
}

/// Makes launchd start the agent app the way a helper does: by sending a message to its Mach service.
public protocol LaunchWaking: Sendable {
    func wake() -> WakeToken
}

/// Connects to the app's Mach service and sends one `ping`. Nothing here depends on the app
/// answering: launchd starts the job as soon as a message is waiting for its port.
public struct MachServiceWaker: LaunchWaking {
    private let serviceName: String

    public init(serviceName: String = OffstageIdentity.machServiceName) {
        self.serviceName = serviceName
    }

    public func wake() -> WakeToken {
        nonisolated(unsafe) let connection = xpc_connection_create_mach_service(serviceName, nil, 0)
        xpc_connection_set_event_handler(connection) { _ in }
        xpc_connection_activate(connection)
        let message = xpc_dictionary_create(nil, nil, 0)
        xpc_dictionary_set_string(message, "cmd", "ping")
        xpc_connection_send_message(connection, message)
        return WakeToken { xpc_connection_cancel(connection) }
    }
}
