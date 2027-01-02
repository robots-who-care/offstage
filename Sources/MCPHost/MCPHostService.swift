import Foundation
import MCP
import MCPTools
import OffstageIdentity
import RelayWire
import os
@preconcurrency import XPC

/// The app's MCP front door: listens on the Mach service and runs one MCP server per helper.
///
/// ```
/// helper (offstage-mcp) --XPC--> HelperListener --> HelperConnection --> XPCTransport --> Server
/// ```
///
/// Peers must satisfy `peerRequirement`: the helper's identifier plus the app's team, or on a build
/// without a team the helper's identifier and recorded code hash (`AppPeerRequirements`). Each
/// accepted helper gets its own `Server` with the frozen v1 tools; a helper that goes away is
/// recorded as a detach in the `AttachmentLedger`.
public final class MCPHostService: @unchecked Sendable {
    private let queue = DispatchQueue(label: "offstage.mcp.host")
    let ledger: AttachmentLedger
    let callActivity: ToolCallActivity
    private let listener: HelperListener

    /// - Parameters:
    ///   - peerRequirement: The code-signing requirement every connecting process must meet. Nil
    ///     accepts anyone and exists for tests; the app always passes one.
    ///   - fullAccessRequirement: The narrower requirement for hello, MCP frames, status and session
    ///     events. A peer admitted by `peerRequirement` that fails it may only ping. Nil gives every
    ///     admitted peer full access.
    ///   - handler: Runs the tool calls. The default answers "not implemented yet".
    ///   - registry: The session registry whose ledger records attaches and detaches. Without one the
    ///     service keeps a ledger of its own, and no engine sessions exist.
    ///   - commands: Answers helper commands that need app state (the counters, dev hooks).
    ///   - ownAppRequirement: The app's own identity (`AppPeerRequirements.ownApp`). An admitted peer that fails
    ///     `fullAccessRequirement` and meets this may ping and hand over a person's launch (ofs-y16); one that meets
    ///     neither may only ping. Nil leaves such a peer ping-only.
    ///   - handOver: Takes the hand-over of a person's launch; nil refuses every hand-over.
    public init(
        peerRequirement: PeerRequirement?,
        fullAccessRequirement: PeerRequirement? = nil,
        handler: any ToolHandling = NotImplementedToolHandler(),
        registry: SessionRegistry? = nil,
        commands: (any HostCommandAnswering)? = nil,
        ownAppRequirement: PeerRequirement? = nil,
        handOver: HandOverHandler? = nil
    ) {
        let ledger = registry?.ledger ?? AttachmentLedger()
        let logger = Logger(subsystem: OffstageIdentity.logSubsystem, category: "mcp")
        var hostingMode: (@Sendable (String?) async -> String)?
        if let registry { hostingMode = { claudeSessionID in await registry.hostingModeLabel(ofClaudeSession: claudeSessionID) } }
        // Each call but `close` is counted for the registry, so `close` never cuts one short (ofs-3jg.12).
        let servers = ConnectionServerFactory(handler: handler, ledger: ledger, hostingMode: hostingMode,
                                              runningCalls: registry?.runningCalls)
        var context = HostContext(
            ledger: ledger, servers: servers, logger: logger, commands: commands,
            statusReporter: StatusReporter(ledger: ledger, registry: registry, commands: commands))
        context.handOver = handOver
        if let registry {
            context.closeBrowsers = { switches in
                for closed in switches { Task { await registry.retireBrowser(closed) } }
            }
            context.connectionEnded = { connectionID in Task { await registry.connectionEnded(connectionID) } }
        }
        self.ledger = ledger
        self.callActivity = servers.activity
        // A call in flight holds its session's idle clock, and the end of the last one begins a new idle period (ofs-3jg.4).
        if let idle = registry?.idle {
            servers.activity.sessionCalls.setObserver { session, began in began ? idle.callBegan(session) : idle.callEnded(session) }
        }
        let classify: PeerClassifier = { pid in
            guard let fullAccessRequirement else { return .full }
            if fullAccessRequirement.isSatisfied(byProcess: pid) { return .full }
            if let ownAppRequirement, ownAppRequirement.isSatisfied(byProcess: pid) { return .ownApp }
            return .pingOnly
        }
        self.listener = HelperListener(
            requirement: peerRequirement, classify: classify, context: context, queue: queue)
    }

    /// Sets the one handler called whenever a call starts, ends or changes phase, a helper attaches or
    /// detaches, or a session moves or ends. It runs on whatever thread the change happened on, with no
    /// lock held, and must only enqueue work (ofs-ml8.1).
    public func setActivityChangeHandler(_ handler: (@Sendable () -> Void)?) {
        ledger.changes.setHandler(handler)
        callActivity.changes.setHandler(handler)
    }

    /// Starts accepting helpers on the app's Mach service. Only the process launchd started for
    /// the launch agent may call this; any other process is refused the service name.
    public func start() {
        listener.start(on: .machService(OffstageIdentity.machServiceName))
    }

    /// Tells every attached helper that the user quit the app, so they stand down instead of
    /// relaunching it, and calls `completion` once the messages have left (or after one second).
    public func announceQuit(completion: @escaping @Sendable () -> Void) {
        listener.announceQuit(completion: completion)
    }
}
