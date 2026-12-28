/// The monotonic time providers measure deadlines, approval windows and idle time with. Injectable, so tests can
/// run a 60-second approval wait without waiting 60 seconds.
public protocol CredentialClock: Sendable {
    /// Time since an arbitrary fixed origin; never goes backwards.
    func now() -> Duration
    /// Returns once `now()` has reached `deadline`; throws `CancellationError` if the task is cancelled first.
    func sleep(until deadline: Duration) async throws
}

/// `ContinuousClock`, which keeps counting while the Mac sleeps (a deadline passed during sleep has passed).
public struct SystemCredentialClock: CredentialClock {
    private static let origin = ContinuousClock.now

    public init() {}

    public func now() -> Duration {
        Self.origin.duration(to: .now)
    }

    public func sleep(until deadline: Duration) async throws {
        try await ContinuousClock().sleep(until: Self.origin.advanced(by: deadline), tolerance: .milliseconds(10))
    }
}
