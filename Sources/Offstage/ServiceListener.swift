import Foundation
import HostShell
import MCPHost
import OffstageIdentity
import RelayWire
import Synchronization

/// Starts the app's MCP front door on the Mach service launchd started the app for, so messages
/// waiting at the port are consumed instead of relaunching the app each time it exits.
///
/// Peers must be signed as the relay helper, or as this app's own executable acting as a client
/// (`Offstage --check-launch`, or a copy a person started handing over its launch): by this app's team
/// when it has one, otherwise pinned to the helper's recorded code hash and the app's own
/// (`AppPeerRequirements`). Only the helper gets the MCP traffic, status and session events; the app's
/// own identity may ping and hand over a person's launch (ofs-y16), nothing else. The MCP listener, the
/// peer handling and the per-connection servers live in `MCPHost`.
@MainActor
final class ServiceListener {
    private let service: MCPHostService
    private let requirements: AppPeerRequirements
    private let handOverTarget = HandOverTarget()

    /// - Parameters:
    ///   - toolHost: The registry and handler that run the tools.
    ///   - commands: Answers the helper commands that need app state (counters, dev hooks).
    init(toolHost: ToolHost, commands: (any HostCommandAnswering)?) {
        let requirements = AppPeerRequirements.forRunningApp()
        self.requirements = requirements
        let target = handOverTarget
        service = MCPHostService(
            peerRequirement: requirements.peer, fullAccessRequirement: requirements.fullAccess,
            handler: toolHost.handler, registry: toolHost.registry, commands: commands,
            ownAppRequirement: requirements.ownApp,
            handOver: { request, pid in await target.take(request, from: pid) })
    }

    /// The app's own identity, as launchd's copy checks a copy handing over and that copy checks launchd's.
    var ownAppRequirement: PeerRequirement { requirements.ownApp }

    /// Who takes a hand-over from a copy a person started (ofs-y16); until it is set, every hand-over is refused.
    func setHandOverHandler(_ handler: @escaping HandOverHandler) {
        handOverTarget.set(handler)
    }

    /// What the registry is doing now, for the menubar icon.
    func activity() -> HostActivity {
        service.activity()
    }

    /// Calls `handler` on every change to the calls in flight or the attached sessions; see
    /// `MCPHostService.setActivityChangeHandler`. Set it before `start()`.
    func setActivityChangeHandler(_ handler: (@Sendable () -> Void)?) {
        service.setActivityChangeHandler(handler)
    }

    /// Starts accepting connections. Only the process launchd started for the agent may call this;
    /// any other process is refused the service name.
    func start() {
        logPeerCheck()
        service.start()
    }

    /// Says once what the peer check pins. A bundled build without a team that could not pin the helper's
    /// hash falls back to identifiers only, so the user is not stranded, and says why at error level.
    private func logPeerCheck() {
        let peer = requirements.peer
        for problem in requirements.problems {
            HostLog.mcp.error("peer check falls back to identifiers only: \(problem, privacy: .public)")
        }
        if peer.isWeak {
            HostLog.mcp.warning("peer check is weak: \(peer.weakness ?? "unknown", privacy: .public)")
        } else {
            HostLog.mcp.info("peer check: \(peer.text, privacy: .public)")
        }
    }

    /// Tells attached helpers the user quit, then calls `onSent` on the listener's own queue, not
    /// the main actor: a logout's quit waits for it inside `applicationShouldTerminate`, where a
    /// main-actor task may not run until that returns (ofs-285.11). At most a second.
    func announceQuit(onSent: @escaping @Sendable () -> Void) {
        service.announceQuit(completion: onSent)
    }
}

/// Holds the hand-over handler, which the app sets after the listener is made.
private final class HandOverTarget: Sendable {
    private let handler = Mutex<HandOverHandler?>(nil)

    func set(_ handler: @escaping HandOverHandler) {
        self.handler.withLock { $0 = handler }
    }

    func take(_ request: HandOverRequest, from pid: Int) async -> HandOverAcknowledgment {
        guard let handler = handler.withLock({ $0 }) else {
            return HandOverAcknowledgment(accepted: false, appProcessID: Int(getpid()), reason: "Offstage is still starting")
        }
        return await handler(request, pid)
    }
}
