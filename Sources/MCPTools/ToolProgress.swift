/// Lets a long tool call send MCP progress notifications (ofs-ml8.6): the connection that runs the call binds `report` to the
/// request's progress (`notifications/progress` for the request's progress token), and `request_human` reports through it
/// while it waits for the person, so the client's idle timeout for a quiet call does not end it. Unbound (tests, a call
/// outside a connection) it does nothing, and a request that carried no progress token gets no notification: the protocol
/// has no other way to send one.
public enum ToolProgress {
    /// Sends one progress notification: the progress so far, the total when known, and a short message.
    @TaskLocal public static var report: (@Sendable (_ progress: Double, _ total: Double?, _ message: String?) async -> Void)?
}
