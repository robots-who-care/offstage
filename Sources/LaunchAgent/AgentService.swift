import Foundation
import OffstageIdentity
import ServiceManagement

/// `SMAppService.Status`, as plain values that tests can construct.
public enum AgentServiceStatus: String, Codable, Equatable, Sendable {
    case notRegistered
    case enabled
    case requiresApproval
    case notFound
}

/// The launch agent's registration with the system. `SystemAgentService` is the real one; tests
/// use a fake.
public protocol AgentService: Sendable {
    var status: AgentServiceStatus { get }
    func register() throws(AgentRegistrationError)
    func unregister() throws(AgentRegistrationError)
}

/// The agent plist inside the running app's bundle, registered through `SMAppService`.
public struct SystemAgentService: AgentService {
    private let plistName: String

    /// Fails when the running executable is not inside an `.app` bundle, because `SMAppService`
    /// only finds plists in the main bundle's `Contents/Library/LaunchAgents`.
    public init(plistName: String = OffstageIdentity.launchAgentPlistName) throws(AgentRegistrationError) {
        guard Bundle.main.bundleURL.pathExtension == "app" else {
            throw .notInAppBundle(path: Bundle.main.bundleURL.path)
        }
        self.plistName = plistName
    }

    public var status: AgentServiceStatus {
        switch SMAppService.agent(plistName: plistName).status {
        case .notRegistered: .notRegistered
        case .enabled: .enabled
        case .requiresApproval: .requiresApproval
        case .notFound: .notFound
        @unknown default: .notFound
        }
    }

    public func register() throws(AgentRegistrationError) {
        do {
            try SMAppService.agent(plistName: plistName).register()
        } catch {
            throw .serviceFailed(operation: "register", message: error.localizedDescription)
        }
    }

    public func unregister() throws(AgentRegistrationError) {
        do {
            try SMAppService.agent(plistName: plistName).unregister()
        } catch {
            throw .serviceFailed(operation: "unregister", message: error.localizedDescription)
        }
    }
}
