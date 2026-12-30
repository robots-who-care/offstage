import Credentials
import Synchronization

/// Why a call through the shared client failed, before the provider turns it into a `CredentialError`.
enum CallFailure: Error, Equatable {
    /// 1Password's approval lapsed or was revoked; the client was retired. The provider waits for a new approval.
    case needsApproval(String)
    /// Anything else, final.
    case failed(CredentialError)
}

/// One account's DesktopAuth client (ofs-57v.2; one per listed account since ofs-o8t), so one 1Password approval per
/// account covers every session.
///
/// - **One account.** Each instance is bound to the account it was made for; the provider holds one per listed account
///   and closes the instance of an account taken off the list (`close()`).
/// - **Lazy.** Nothing is created until a call needs a client; creation is single-flight (concurrent callers wait for
///   the one creation) and runs under the caller's approval window, because creating a client is what makes 1Password
///   ask the person.
/// - **Leases.** Every call holds a lease on the client for as long as its bridge call runs (`inFlight`).
/// - **Retirement.** A client whose call timed out, or whose approval lapsed or was revoked, or whose 1Password went
///   away, is retired: the next call creates a new one (and 1Password asks again). A retired client is released when
///   its last call returns, so a stuck call keeps its client until it finally comes back, and its late result is
///   dropped without being delivered or logged.
final class SharedClient: Sendable {
    /// A call's hold on the client.
    struct Lease: Equatable, Sendable {
        let handle: UInt64
        /// The client has not succeeded for `possibleLapseAfter`, so 1Password may ask again inside this call (the SDK
        /// re-authorizes a lapsed client within the call, spike 4); the call then gets what is left of the approval
        /// window as its deadline, not the read deadline.
        let mayPrompt: Bool
    }

    private struct State {
        var live: UInt64?
        /// Set by `close()`: no new client is created, and one that comes from a creation already running is released.
        var closed = false
        var inFlight: [UInt64: Int] = [:]
        var retired: Set<UInt64> = []
        var creation: Task<Result<Void, CallFailure>, Never>?
        var lastSuccess: Duration?
        /// What the last failed call or creation left for `state()`; cleared by a success.
        var problem: CredentialProviderState?
        var created = 0
        var released: [UInt64] = []
    }

    private let state = Mutex(State())
    /// The account every client this instance creates is for. Personal: never logged.
    let account: String
    private let bridge: any OnePasswordBridging
    private let runner: DeadlineRunner
    private let clock: any CredentialClock
    private let possibleLapseAfter: Duration
    private let events: @Sendable (String) -> Void

    init(account: String, bridge: any OnePasswordBridging, runner: DeadlineRunner, clock: any CredentialClock, possibleLapseAfter: Duration,
         events: @escaping @Sendable (String) -> Void) {
        self.account = account
        self.bridge = bridge
        self.runner = runner
        self.clock = clock
        self.possibleLapseAfter = possibleLapseAfter
        self.events = events
    }

    // MARK: Calls

    /// Runs `operation` on the shared client, creating it first if there is none (within `approvalEnd`), under the
    /// read deadline, or under what is left of the approval window when 1Password may ask again inside the call.
    /// `check` runs before every bridge call that could reach 1Password (the provider's lock check).
    func call<Value: Sendable>(
        approvalEnd: Duration, readDeadline: Duration,
        check: @Sendable () throws(CredentialError) -> Void,
        _ operation: @escaping @Sendable (_ client: UInt64, _ deadline: Duration) -> Result<Value, BridgeFailure>
    ) async throws(CallFailure) -> Value {
        let lease = try await self.lease(approvalEnd: approvalEnd, check: check)
        do {
            try check()
        } catch {
            complete(lease.handle, retire: false, succeeded: false)
            throw .failed(error)
        }
        let deadline: Duration
        if lease.mayPrompt {
            deadline = approvalEnd - clock.now()
            guard deadline > .zero else {
                complete(lease.handle, retire: false, succeeded: false)
                throw .failed(.approvalRequired(OnePasswordProvider.approvalMessage))
            }
        } else {
            deadline = readDeadline
        }
        let handle = lease.handle
        let outcome = await runner.run(deadline: deadline, { operation(handle, deadline) }, late: { [weak self] result in
            // Dropped, not delivered and not logged: only the lease is settled.
            let retires = if case .failure(let failure)? = result { failure.retiresClient } else { false }
            self?.complete(handle, retire: retires, succeeded: false)
        })
        switch outcome {
        case .finished(.success(let value)):
            complete(handle, retire: false, succeeded: true)
            return value
        case .finished(.failure(let failure)):
            complete(handle, retire: failure.retiresClient, succeeded: false)
            throw settle(failure, mayPrompt: lease.mayPrompt, deadline: deadline)
        case .timedOut:
            retire(handle)
            setProblem(.needsApproval("the last 1Password call did not answer in time; the next call asks 1Password for approval again"))
            events("a 1Password call did not answer within \(Self.seconds(deadline)); its client is retired and released when the call returns")
            if lease.mayPrompt { throw .failed(.approvalRequired(OnePasswordProvider.approvalMessage)) }
            throw .failed(.timedOut("1Password did not answer within \(Self.seconds(deadline)); try again (1Password will ask for approval again)"))
        case .cancelled:
            throw .failed(.cancelled)
        }
    }

    /// Takes a lease on the live client, waiting for or starting its creation.
    private func lease(approvalEnd: Duration, check: @Sendable () throws(CredentialError) -> Void) async throws(CallFailure) -> Lease {
        enum Step {
            case leased(Lease)
            case wait(Task<Result<Void, CallFailure>, Never>)
            case failed(CallFailure)
        }
        while true {
            do {
                try check()
            } catch {
                throw .failed(error)
            }
            let window = approvalEnd - clock.now()
            let now = clock.now()
            let step: Step = state.withLock { state in
                if state.closed { return .failed(.failed(.unavailable(Self.removedAccount))) }
                if let live = state.live {
                    state.inFlight[live, default: 0] += 1
                    let idle = state.lastSuccess.map { now - $0 }
                    return .leased(Lease(handle: live, mayPrompt: idle.map { $0 >= possibleLapseAfter } ?? true))
                }
                if let creation = state.creation { return .wait(creation) }
                guard window > .zero else { return .failed(.failed(.approvalRequired(OnePasswordProvider.approvalMessage))) }
                let creation = Task { await self.create(deadline: window) }
                state.creation = creation
                return .wait(creation)
            }
            switch step {
            case .leased(let lease): return lease
            case .failed(let failure): throw failure
            case .wait(let creation):
                // A cancelled caller stops waiting at once; the creation goes on for the others.
                guard let result = await DeadlineRunner.value(of: creation) else { throw .failed(.cancelled) }
                if case .failure(let failure) = result { throw failure }
            }
        }
    }

    /// Creates the client: 1Password shows its approval panel, and this waits at most `deadline` for the person.
    private func create(deadline: Duration) async -> Result<Void, CallFailure> {
        let bridge = bridge
        let account = account
        let started = clock.now()
        events("asking 1Password for approval (a new client), waiting at most \(Self.seconds(deadline))")
        let outcome = await runner.run(deadline: deadline, { bridge.createClient(account: account, deadline: deadline) }, late: { result in
            // A client that came after its caller stopped waiting is released at once and never used.
            if case .success(let handle)? = result { bridge.releaseClient(handle) }
        })
        let result: Result<Void, CallFailure>
        switch outcome {
        case .finished(.success(let handle)):
            let now = clock.now()
            let kept: Bool = state.withLock { state in
                state.creation = nil
                state.created += 1
                // The account was taken off the list while 1Password asked: the client is never used.
                guard !state.closed else {
                    state.released.append(handle)
                    return false
                }
                state.live = handle
                state.inFlight[handle] = 0
                state.lastSuccess = now
                state.problem = nil
                return true
            }
            guard kept else {
                releaseClient(handle)
                return .failure(.failed(.unavailable(Self.removedAccount)))
            }
            events("1Password approved a new client in \(Self.seconds(now - started))")
            return .success(())
        case .finished(.failure(let failure)):
            result = .failure(.failed(Self.creationError(failure)))
        case .timedOut:
            events("1Password's approval did not come within \(Self.seconds(deadline))")
            result = .failure(.failed(.approvalRequired(OnePasswordProvider.approvalMessage)))
        case .cancelled:
            result = .failure(.failed(.cancelled))
        }
        let problem: CredentialProviderState? = switch result {
        case .failure(.failed(.unavailable(let text))): .unavailable(text)
        case .failure(.failed(.approvalRequired)): .needsApproval("1Password's approval was not given; the next call asks again")
        default: nil
        }
        state.withLock { state in
            state.creation = nil
            if let problem { state.problem = problem }
        }
        return result
    }

    /// The error of a creation that 1Password answered with a failure.
    private static func creationError(_ failure: BridgeFailure) -> CredentialError {
        switch failure.code {
        case BridgeFailure.needsApproval, BridgeFailure.timeout: .approvalRequired(OnePasswordProvider.approvalMessage)
        case BridgeFailure.unavailable: .unavailable("1Password is not available: \(failure.message)")
        case BridgeFailure.rateLimited: .rateLimited("1Password refused for too many requests: \(failure.message)")
        default: failure.isBadRequest
            ? .failed("the 1Password bridge refused the client request: \(failure.message)")
            : .failed("1Password could not create a client: \(failure.message)")
        }
    }

    /// The failure a finished call's bridge error becomes.
    private func settle(_ failure: BridgeFailure, mayPrompt: Bool, deadline: Duration) -> CallFailure {
        switch failure.code {
        case BridgeFailure.needsApproval:
            setProblem(.needsApproval("1Password's approval lapsed or was revoked; the next call asks again"))
            events("1Password's approval lapsed or was revoked; its client is retired")
            return .needsApproval(failure.message)
        case BridgeFailure.timeout:
            setProblem(.needsApproval("the last 1Password call did not answer in time; the next call asks 1Password for approval again"))
            return mayPrompt ? .failed(.approvalRequired(OnePasswordProvider.approvalMessage))
                : .failed(.timedOut("1Password did not answer within \(Self.seconds(deadline)); try again (1Password will ask for approval again)"))
        case BridgeFailure.unavailable:
            let text = "1Password is not available: \(failure.message)"
            setProblem(.unavailable(text))
            return .failed(.unavailable(text))
        case BridgeFailure.notFound: return .failed(.notFound(failure.message))
        case BridgeFailure.rateLimited: return .failed(.rateLimited("1Password refused for too many requests: \(failure.message)"))
        case BridgeFailure.totpFailed: return .failed(.failed(failure.message))
        default:
            return .failed(.failed(failure.isBadRequest ? "the 1Password bridge refused the request: \(failure.message)"
                : "1Password failed: \(failure.message)"))
        }
    }

    // MARK: Leases

    /// Ends a lease. `retire` retires the client; a retired client is released once no lease holds it.
    private func complete(_ handle: UInt64, retire: Bool, succeeded: Bool) {
        let now = clock.now()
        let release: Bool = state.withLock { state in
            state.inFlight[handle, default: 1] -= 1
            if succeeded, state.live == handle {
                state.lastSuccess = now
                state.problem = nil
            }
            if retire { Self.retire(handle, in: &state) }
            return Self.takeReleasable(handle, from: &state)
        }
        if release { releaseClient(handle) }
    }

    /// Retires the client without ending a lease (a call that timed out still holds its lease until it returns).
    private func retire(_ handle: UInt64) {
        let release: Bool = state.withLock { state in
            Self.retire(handle, in: &state)
            return Self.takeReleasable(handle, from: &state)
        }
        if release { releaseClient(handle) }
    }

    private static func retire(_ handle: UInt64, in state: inout State) {
        if state.live == handle { state.live = nil }
        state.retired.insert(handle)
    }

    private static func takeReleasable(_ handle: UInt64, from state: inout State) -> Bool {
        guard state.retired.contains(handle), state.inFlight[handle, default: 0] <= 0 else { return false }
        state.retired.remove(handle)
        state.inFlight[handle] = nil
        state.released.append(handle)
        return true
    }

    private func releaseClient(_ handle: UInt64) {
        bridge.releaseClient(handle)
    }

    private func setProblem(_ problem: CredentialProviderState) {
        state.withLock { $0.problem = problem }
    }

    // MARK: Closing

    /// Drops this account's client for good (the account was taken off the list): the live client is retired and
    /// released once no call holds it, a creation still waiting for 1Password releases its client when it comes, and
    /// every later call fails at once without asking 1Password.
    func close() {
        let release: UInt64? = state.withLock { state in
            state.closed = true
            guard let live = state.live else { return nil }
            Self.retire(live, in: &state)
            return Self.takeReleasable(live, from: &state) ? live : nil
        }
        if let release { releaseClient(release) }
    }

    /// Whether `close()` ran.
    var isClosed: Bool { state.withLock { $0.closed } }

    // MARK: State

    /// The approval part of `state()`: never creates a client or calls the bridge.
    func approvalState() -> CredentialProviderState {
        let now = clock.now()
        return state.withLock { state in
            if state.closed { return .unavailable(Self.removedAccount) }
            if state.creation != nil { return .needsApproval("waiting for approval in 1Password") }
            if let problem = state.problem { return problem }
            guard state.live != nil, let last = state.lastSuccess else { return Self.noApprovalYet }
            let idle = now - last
            if idle >= possibleLapseAfter {
                return .needsApproval("unused for \(idle.components.seconds / 60) minutes; 1Password asks again after 10 idle minutes")
            }
            return .ready
        }
    }

    /// The live client's handle while `approvalState` is `ready` (approved, and used within the lapse margin); nil
    /// otherwise. The item overview cache serves a list only to the client this names.
    func readyClient() -> UInt64? {
        guard approvalState() == .ready else { return nil }
        return state.withLock { $0.live }
    }

    /// For tests and diagnostics: clients created, the live handle, leases held, and handles released.
    var snapshot: (created: Int, live: UInt64?, inFlight: [UInt64: Int], released: [UInt64]) {
        state.withLock { ($0.created, $0.live, $0.inFlight.filter { $0.value > 0 }, $0.released) }
    }

    /// The state of an account with no client yet, and of one whose client never came.
    static let noApprovalYet = CredentialProviderState.needsApproval("no 1Password approval yet in this run of Offstage; the first call asks for one")

    /// What a call on a closed instance fails with: its account was taken off the list while the call ran.
    static let removedAccount = "this 1Password account was taken off the list in Offstage Settings > General > Passwords"

    static func seconds(_ duration: Duration) -> String {
        let value = Double(duration.components.seconds) + Double(duration.components.attoseconds) / 1e18
        return value == value.rounded() ? "\(Int(value)) s" : String(format: "%.1f s", value)
    }
}
