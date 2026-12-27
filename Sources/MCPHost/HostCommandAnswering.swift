/// Answers the helper commands that need app state the host does not own, such as the invisibility
/// counters. The app passes one to `MCPHostService`; `ping` and `status` stay built in.
///
/// Commands arrive on the listener's queue, from a peer that already passed the code-signing check.
public protocol HostCommandAnswering: Sendable {
    /// The JSON reply for `command`, or nil when this answerer does not know it.
    func answer(command: String) -> String?
}
