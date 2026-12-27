import Foundation
import OffstageIdentity

/// What `AgentRegistrar.ensureRegistered` did.
public struct RegistrationReport: Codable, Equatable, Sendable {
    public let statusBefore: AgentServiceStatus
    public let statusAfter: AgentServiceStatus
    /// How many times the agent was unregistered and registered again to get a working launch.
    public let reregistrations: Int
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
public struct AgentRegistrar: Sendable {
    /// Cycles tried before giving up. Spike 5a needed two at most.
    public static let defaultMaximumReregistrations = 3
    /// Time for launchd to drop the old job after an unregister.
    public static let defaultSettleInterval: TimeInterval = 0.5

    private let service: any AgentService
    private let verifier: LaunchVerifier
    private let timing: Timing
    private let maximumReregistrations: Int
    private let settleInterval: TimeInterval

    public init(
        service: any AgentService,
        verifier: LaunchVerifier = LaunchVerifier(),
        timing: Timing = .real,
        maximumReregistrations: Int = AgentRegistrar.defaultMaximumReregistrations,
        settleInterval: TimeInterval = AgentRegistrar.defaultSettleInterval
    ) {
        self.service = service
        self.verifier = verifier
        self.timing = timing
        self.maximumReregistrations = maximumReregistrations
        self.settleInterval = settleInterval
    }

    /// The registrar for the running app's own bundle.
    public static func forRunningApp() throws(AgentRegistrationError) -> AgentRegistrar {
        AgentRegistrar(service: try SystemAgentService())
    }

    public var status: AgentServiceStatus { service.status }

    /// Registers the agent when it is not, then (when `verifyLaunch`) makes launchd start the app
    /// and repeats unregister and register until it does.
    public func ensureRegistered(verifyLaunch: Bool) throws(AgentRegistrationError) -> RegistrationReport {
        let statusBefore = service.status
        try registerIfNeeded()
        var reregistrations = 0
        var launch = verifyLaunch ? try verifier.verify() : .notChecked
        while !launch.isHealthy {
            guard reregistrations < maximumReregistrations else {
                throw .launchRefused(cycles: reregistrations, detail: launch.detail ?? launch.outcome.rawValue)
            }
            try service.unregister()
            timing.pause(settleInterval)
            try registerIfNeeded()
            reregistrations += 1
            launch = try verifier.verify()
        }
        return RegistrationReport(
            statusBefore: statusBefore, statusAfter: service.status,
            reregistrations: reregistrations, launch: launch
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
