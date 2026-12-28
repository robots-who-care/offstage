import Foundation
import OffstageIdentity

/// What `AgentRegistrar.ensureRegistered` did.
public struct RegistrationReport: Codable, Equatable, Sendable {
    public let statusBefore: AgentServiceStatus
    public let statusAfter: AgentServiceStatus
    /// How many times the agent was unregistered and registered again to get a working launch.
    public let reregistrations: Int
    /// Seconds spent waiting for launchd to update its launch constraint after refused launches.
    public let waitedSeconds: Double
    public let launch: LaunchVerification
}

/// Registers the launch agent so a connection to the Mach service starts the app from wherever
/// it is installed, and repairs the registration when launchd stops accepting the app.
///
/// What spike 5a learned (`spikes/05-launch/README.md`):
/// - an ad-hoc rebuild makes launchd refuse the app (EX_CONFIG) until the agent is unregistered and
///   registered again, and the first cycle sometimes keeps the old launch constraint, so cycles repeat;
/// - an Apple Development rebuild keeps launching with no re-registration, so a registered agent
///   that launches is never touched.
///
/// What ofs-7cz.19 measured (2026-12-28, five ad hoc rebuilds under a throwaway bundle id): the first
/// launch of a rebuilt app is always refused ("needs LWCR update"), even a minute after the rebuild, and
/// that refusal starts launchd's update of the constraint. Registering again 15 s or more after a refused
/// launch worked every time; 10 s never did, and each refused try seemed to start the wait over. So the
/// registrar waits `refusalWaitInterval` after a refused launch before the next cycle, and never cycles
/// quickly.
public struct AgentRegistrar: Sendable {
    /// Cycles tried before giving up. Spike 5a needed two at most; ofs-7cz.19 needed one after its wait.
    public static let defaultMaximumReregistrations = 3
    /// Time for launchd to drop the old job after an unregister.
    public static let defaultSettleInterval: TimeInterval = 0.5
    /// Wait after a refused launch before registering again: over the 7 to 12 s that separated failures
    /// from successes in ofs-7cz.19, with margin.
    public static let defaultRefusalWaitInterval: TimeInterval = 15

    /// Told before each wait after a refused launch: the cycle about to start (1-based), the maximum,
    /// the wait in seconds, and launchd's reason.
    public typealias RetryNotice = @Sendable (_ cycle: Int, _ maximum: Int, _ wait: TimeInterval, _ reason: String) -> Void

    private let service: any AgentService
    private let verifier: LaunchVerifier
    private let timing: Timing
    private let maximumReregistrations: Int
    private let settleInterval: TimeInterval
    private let refusalWaitInterval: TimeInterval
    private let retryNotice: RetryNotice

    public init(
        service: any AgentService,
        verifier: LaunchVerifier = LaunchVerifier(),
        timing: Timing = .real,
        maximumReregistrations: Int = AgentRegistrar.defaultMaximumReregistrations,
        settleInterval: TimeInterval = AgentRegistrar.defaultSettleInterval,
        refusalWaitInterval: TimeInterval = AgentRegistrar.defaultRefusalWaitInterval,
        retryNotice: @escaping RetryNotice = { _, _, _, _ in }
    ) {
        self.service = service
        self.verifier = verifier
        self.timing = timing
        self.maximumReregistrations = maximumReregistrations
        self.settleInterval = settleInterval
        self.refusalWaitInterval = refusalWaitInterval
        self.retryNotice = retryNotice
    }

    /// The registrar for the running app's own bundle.
    public static func forRunningApp(retryNotice: @escaping RetryNotice = { _, _, _, _ in }) throws(AgentRegistrationError) -> AgentRegistrar {
        AgentRegistrar(service: try SystemAgentService(), retryNotice: retryNotice)
    }

    public var status: AgentServiceStatus { service.status }

    /// Registers the agent when it is not, then (when `verifyLaunch`) makes launchd start the app,
    /// and after a refused launch waits `refusalWaitInterval` and repeats unregister and register until
    /// it starts or the cycles run out.
    public func ensureRegistered(verifyLaunch: Bool) throws(AgentRegistrationError) -> RegistrationReport {
        let statusBefore = service.status
        try registerIfNeeded()
        var reregistrations = 0
        var waited: TimeInterval = 0
        var launch = verifyLaunch ? try verifier.verify() : .notChecked
        while !launch.isHealthy {
            let reason = launch.detail ?? launch.outcome.rawValue
            guard reregistrations < maximumReregistrations else {
                throw .launchRefused(cycles: reregistrations, detail: reason)
            }
            // A refused launch is what starts launchd's constraint update; registering again before it
            // finishes is refused too and seems to start it over (ofs-7cz.19), so wait first.
            if launch.outcome == .refused {
                retryNotice(reregistrations + 1, maximumReregistrations, refusalWaitInterval, reason)
                timing.pause(refusalWaitInterval)
                waited += refusalWaitInterval
            }
            try service.unregister()
            timing.pause(settleInterval)
            try registerIfNeeded()
            reregistrations += 1
            launch = try verifier.verify()
        }
        return RegistrationReport(
            statusBefore: statusBefore, statusAfter: service.status,
            reregistrations: reregistrations, waitedSeconds: waited, launch: launch
        )
    }

    /// Removes the registration. The running app, if any, is left alone.
    public func unregister() throws(AgentRegistrationError) {
        guard service.status != .notRegistered else { return }
        try service.unregister()
    }

    private func registerIfNeeded() throws(AgentRegistrationError) {
        if service.status != .enabled { try service.register() }
        switch service.status {
        case .enabled: return
        case .requiresApproval: throw .approvalRequired
        case .notRegistered, .notFound:
            throw .serviceFailed(operation: "register", message: "status is \(service.status.rawValue) after registering")
        }
    }
}

extension AgentRegistrar {
    /// True when launchd started this process through the agent's Mach service, which proves the
    /// registration works and means nothing needs registering.
    public static var isLaunchedByAgent: Bool {
        ProcessInfo.processInfo.environment["XPC_SERVICE_NAME"] == OffstageIdentity.launchAgentLabel
    }
}
