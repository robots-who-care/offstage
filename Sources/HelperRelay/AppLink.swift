import Foundation
import RelayWire

/// Why a link to the app could not be opened.
struct LinkFailure: Error, Equatable, Sendable {
    var reason: String
}

/// One connection from the helper to the app.
///
/// All callbacks arrive on the queue the link was made for, so the relay core needs no locks.
/// A link carries one connection: after `close()` or `onLost`, a new link is made.
protocol AppLink: AnyObject, Sendable {
    /// Connects, sends `hello`, and reports the app's acknowledgement through `completion`. After
    /// that, every frame the app sends reaches `onFrame`, and the end of the connection `onLost`.
    /// `onGoodbye` fires when the app says the user quit it; `onLost` follows as the app exits.
    func open(
        hello: HelperHello,
        onFrame: @escaping @Sendable (Data) -> Void,
        onLost: @escaping @Sendable (String) -> Void,
        onGoodbye: @escaping @Sendable () -> Void,
        completion: @escaping @Sendable (Result<HelloAcknowledgement, LinkFailure>) -> Void
    )

    /// Sends one frame to the app. Frames reach the app in the order they were sent.
    func send(_ frame: Data)

    /// Calls `completion` once every frame sent so far has left this process.
    func flush(completion: @escaping @Sendable () -> Void)

    /// Ends the connection. No callback fires afterwards.
    func close()
}

/// Makes a fresh link for each connection attempt.
protocol AppLinkFactory: Sendable {
    func makeLink(queue: DispatchQueue) -> any AppLink
}
