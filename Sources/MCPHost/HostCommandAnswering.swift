/// Answers the helper commands that need app state the host does not own, such as the invisibility
/// counters. The app passes one to `MCPHostService`; `ping` and `status` stay built in.
///
/// Commands arrive on the listener's queue, from a peer that already passed the code-signing check.
public protocol HostCommandAnswering: Sendable {
    /// The JSON reply for `command`, or nil when this answerer does not know it.
    func answer(command: String) -> String?

    /// For a command whose answer may take long (it waits on something outside the app, such as a password manager's
    /// approval prompt): the work that builds its JSON reply, which the connection runs off the listener's queue so other
    /// helpers' frames keep flowing. Nil when this answerer answers `command` through `answer(command:)` or not at all.
    func answerLater(command: String) -> (@Sendable () async -> String)?
}

extension HostCommandAnswering {
    public func answerLater(command: String) -> (@Sendable () async -> String)? { nil }
}
