import OffstageEngine
import Synchronization

/// How long a credential fill waited for the person to hand the page back (the human lease, ofs-ml8.4): `sign_in` and
/// `fill_totp` run their fill, submit and settle inside `allowing`, so a fill the person approved while they had the session's
/// window open waits, up to the call's own limit, for them to close it, instead of being refused, and the reply says it
/// waited (`line`).
final class HandBackWaits: Sendable {
    private let total = Mutex<Duration?>(nil)

    /// How long the call waited in all, or nil when it never waited.
    var waited: Duration? { total.withLock { $0 } }

    /// The reply's line when the call waited; nil otherwise.
    var line: String? {
        waited.map { "Waited \(RequestHumanTool.spoken($0)) for the person to hand the page back before filling." }
    }

    func add(_ duration: Duration) {
        total.withLock { $0 = ($0 ?? .zero) + duration }
    }

    /// Runs `body` with the engine's page calls allowed to wait up to `limit` for the person's hand-back
    /// (`PersonHandBack.limit`), each wait recorded here.
    func allowing<Value: Sendable>(limit: Duration, _ body: () async throws(EngineError) -> Value) async throws(EngineError) -> Value {
        do {
            return try await PersonHandBack.$limit.withValue(limit) {
                try await PersonHandBack.$waited.withValue({ [self] in add($0) }) { try await body() }
            }
        } catch let error as EngineError {
            throw error
        } catch {
            // `body` throws only engine errors; a cancellation is the one other error that can come through.
            throw .timedOut(operation: "the fill, which was canceled")
        }
    }
}

/// An engine refusal for the human lease (`EngineError.humanActive`) that a tool turns into its reply instead of throwing it,
/// as the credential tools do with their fill, submit and settle (ofs-ml8.4): `note` tells the reveal's lease, which counts
/// it as `ContractToolHandler` counts a refusal thrown to it ("the agent tried 3 times"). The handler binds `counter` around
/// each tool's run. A tool calls `note` at most once per call, and never for a refusal it throws.
enum LeaseRefusals {
    @TaskLocal static var counter: (@Sendable () -> Void)?

    /// Counts one refused action when any of `errors` is `humanActive`.
    static func note(_ errors: [EngineError]) {
        guard errors.contains(where: { if case .humanActive = $0 { true } else { false } }) else { return }
        counter?()
    }
}
