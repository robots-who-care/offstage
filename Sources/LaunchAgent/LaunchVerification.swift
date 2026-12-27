/// The result of checking that launchd can start the app.
public struct LaunchVerification: Codable, Equatable, Sendable {
    public enum Outcome: String, Codable, Equatable, Sendable {
        /// The check was not asked for.
        case notChecked
        /// The app was already running, so launchd had started it before.
        case alreadyRunning
        /// A connection to the Mach service started the app.
        case started
        /// launchd reported that it refused to spawn the app.
        case refused
        /// Neither happened before the deadline.
        case timedOut
    }

    public let outcome: Outcome
    /// Milliseconds from the connection to the job running (`started`), or to the verdict.
    public let elapsedMilliseconds: Int
    public let processIdentifier: Int32?
    public let detail: String?

    public init(outcome: Outcome, elapsedMilliseconds: Int = 0, processIdentifier: Int32? = nil, detail: String? = nil) {
        self.outcome = outcome
        self.elapsedMilliseconds = elapsedMilliseconds
        self.processIdentifier = processIdentifier
        self.detail = detail
    }

    public static let notChecked = LaunchVerification(outcome: .notChecked)

    /// True when the check does not show a launch problem.
    public var isHealthy: Bool {
        switch outcome {
        case .notChecked, .alreadyRunning, .started: true
        case .refused, .timedOut: false
        }
    }
}
