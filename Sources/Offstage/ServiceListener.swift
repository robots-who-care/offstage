import MCPHost
import OffstageIdentity

/// Starts the app's MCP front door on the Mach service launchd started the app for, so messages
/// waiting at the port are consumed instead of relaunching the app each time it exits.
///
/// Peers must be signed as the relay helper, or as this app's own executable acting as a client
/// (`Offstage --check-launch`), and by this app's team when it has one. Only the helper gets more
/// than `ping`: the app's own identity needs nothing else. The MCP listener, the
/// peer handling and the per-connection servers live in `MCPHost`.
@MainActor
final class ServiceListener {
    private let service: MCPHostService

    /// - Parameters:
    ///   - toolHost: The registry and handler that run the tools.
    ///   - commands: Answers the helper commands that need app state (counters, dev hooks).
    init(toolHost: ToolHost, commands: (any HostCommandAnswering)?) {
        service = MCPHostService(
            peerRequirement: ServiceListener.peerRequirement(),
            fullAccessRequirement: PeerRequirement.forHelperPeers(), handler: toolHost.handler,
            registry: toolHost.registry, commands: commands)
    }

    private static func peerRequirement() -> PeerRequirement {
        PeerRequirement(
            team: PeerRequirement.ownTeamIdentifier(),
            identifiers: [OffstageIdentity.helperIdentifier, OffstageIdentity.bundleIdentifier]
        )
    }

    /// What the registry is doing now, for the menubar icon.
    func activity() -> HostActivity {
        service.activity()
    }

    /// Starts accepting connections. Only the process launchd started for the agent may call this;
    /// any other process is refused the service name.
    func start() {
        service.start()
    }

    /// Tells attached helpers the user quit, then calls `onSent` on the listener's own queue, not
    /// the main actor: a logout's quit waits for it inside `applicationShouldTerminate`, where a
    /// main-actor task may not run until that returns (ofs-285.11). At most a second.
    func announceQuit(onSent: @escaping @Sendable () -> Void) {
        service.announceQuit(completion: onSent)
    }
}
