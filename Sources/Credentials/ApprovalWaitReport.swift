/// How a caller hears that its own provider call is waiting on the person to approve Offstage in the password manager
/// (ofs-ml8.7), and how that wait ended.
///
/// The caller binds `observer` around its provider calls. It is a task-local, so each caller hears only the waits of its
/// own calls: another session's call, another account's client or a read of `CredentialProvider.state()` never reach it.
/// A provider reports each span in which a call of the current task may be waiting on the person (for a password
/// manager that asks when a client is created: the creation this call started or joined, and a read the password
/// manager may re-authorize inside) through `span`. Spans can overlap (a search across several accounts). A provider that
/// never asks the person reports nothing.
public enum ApprovalWaitReport {
    /// How one span ended.
    public enum End: Sendable, Equatable {
        /// The password manager answered: the approval came, or none was needed after all.
        case answered
        /// The approval window passed without an answer.
        case timedOut
        /// The password manager refused: the person denied, or the approval had lapsed.
        case refused
        /// It ended another way (canceled, the password manager went away, the Mac locked).
        case other
    }

    public struct Observer: Sendable {
        /// Called as a span begins; returns what is called, once, when that span ends.
        public var began: @Sendable () -> @Sendable (End) -> Void

        public init(began: @escaping @Sendable () -> @Sendable (End) -> Void) {
            self.began = began
        }
    }

    /// Bound by the caller around its provider calls; nil (the default) means nobody listens.
    @TaskLocal public static var observer: Observer?

    /// Runs `body` as one span of the current task's observer, if any, ended with `end(result)`.
    public static func span<Value>(_ body: () async -> Value, end: (Value) -> End) async -> Value {
        guard let observer else { return await body() }
        let ended = observer.began()
        let value = await body()
        ended(end(value))
        return value
    }
}
