import Foundation
import MCPTools
import OffstageIdentity
import RelayWire
import os
@preconcurrency import XPC
@testable import MCPHost

/// An in-process listener with the product's per-connection servers, and a way to connect fake helpers.
final class HostFixture: @unchecked Sendable {
    let ledger: AttachmentLedger
    let activity: ToolCallActivity
    private let listener: HelperListener
    private let endpoint: xpc_endpoint_t

    /// `ledger` is a registry's when the calls reach one; `runningCalls` is the registry's count for `close`, nil counts none.
    init(handler: any ToolHandling = NotImplementedToolHandler(), requirement: PeerRequirement? = nil,
         access: PeerAccess = .full, activity: ToolCallActivity = ToolCallActivity(),
         connectionEnded: @escaping @Sendable (Int) -> Void = { _ in }, handOver: HandOverHandler? = nil,
         ledger: AttachmentLedger = AttachmentLedger(), runningCalls: SessionCallCounter? = nil) {
        self.activity = activity
        self.ledger = ledger
        var context = HostContext(
            ledger: ledger,
            servers: ConnectionServerFactory(handler: handler, activity: activity, ledger: ledger, serverVersion: "test",
                                             runningCalls: runningCalls),
            logger: Logger(subsystem: "io.github.robots-who-care.Offstage.tests", category: "host"))
        context.connectionEnded = connectionEnded
        context.handOver = handOver
        listener = HelperListener(requirement: requirement, classify: { _ in access }, context: context, queue: DispatchQueue(label: "host-test"))
        endpoint = listener.start(on: .anonymous)!
    }

    deinit { listener.stop() }

    func connectHelper() -> FakeHelper { FakeHelper(endpoint: endpoint) }

    /// Announces a menubar quit to every attached helper; returns once the messages have left.
    func announceQuit() async {
        await withCheckedContinuation { continuation in listener.announceQuit { continuation.resume() } }
    }

    /// Polls the ledger until `condition` holds.
    func waitForLedger(timeout: Duration = .seconds(5), _ condition: (AttachmentLedger) -> Bool) async -> Bool {
        let deadline = ContinuousClock.now + timeout
        while ContinuousClock.now < deadline {
            if condition(ledger) { return true }
            try? await Task.sleep(for: .milliseconds(10))
        }
        return condition(ledger)
    }
}
