/// The requests Claude sent that the app has not answered yet.
///
/// When the app goes away they will never be answered, so the relay fails each with a retryable
/// error instead of leaving Claude waiting for its own timeout.
struct InFlightRequests {
    /// Long-lived by design: the subscription stream stays open for the whole session and has no
    /// answer to wait for. Failing it would make Claude Code think its subscription was refused.
    private static let untrackedMethods: Set<String> = ["subscriptions/listen"]

    /// A request the app has not answered, with its method: a `tools/call` that was waiting may already have acted.
    struct Pending: Equatable {
        let id: RequestID
        let method: String

        /// A tool call, which may have changed the page before the app went away.
        var isToolCall: Bool { method == "tools/call" }
    }

    private var pending: [Pending] = []

    var isEmpty: Bool { pending.isEmpty }

    mutating func track(_ info: FrameInfo) {
        guard case .request(let method) = info.kind, let id = info.id,
              !Self.untrackedMethods.contains(method) else { return }
        pending.append(Pending(id: id, method: method))
    }

    mutating func complete(_ info: FrameInfo) {
        guard info.kind == .response, let id = info.id else { return }
        pending.removeAll { $0.id == id }
    }

    /// Hands back every waiting request, oldest first, and forgets them.
    mutating func drain() -> [Pending] {
        defer { pending.removeAll() }
        return pending
    }
}
