import Foundation

/// The time providers measure deadlines, approval windows and idle time with, and the date one-time codes count from.
/// Injectable, so tests can run a 60-second approval wait without waiting 60 seconds, and compute a one-time code at a
/// fixed date.
public protocol CredentialClock: Sendable {
    /// Time since an arbitrary fixed origin; never goes backwards.
    func now() -> Duration
    /// Returns once `now()` has reached `deadline`; throws `CancellationError` if the task is cancelled first.
    func sleep(until deadline: Duration) async throws
    /// The wall-clock date, which one-time codes count their periods from (RFC 6238 counts from the Unix epoch, as
    /// `OneTimeCode.remaining(at:)` does). Unlike `now()`, it jumps when the Mac's time is set. The default is `Date()`.
    func currentDate() -> Date
}

extension CredentialClock {
    public func currentDate() -> Date { Date() }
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
