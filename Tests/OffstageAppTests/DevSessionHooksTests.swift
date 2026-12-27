import Foundation
import HostShell
import Testing

@testable import Offstage

/// `dev-store=<uuid>:<claude session id>` and `dev-end-session=<claude session id>`: the hooks the
/// cookie end-to-end check (ofs-1t4.22) uses to give a session a persistent store and to end it
/// with a hard unload.
@MainActor
@Suite("Dev session hooks")
struct DevSessionHooksTests {
    /// Records what the commands routed to the registry.
    private final class Routed: @unchecked Sendable {
        private let lock = NSLock()
        private var calls: [String] = []
        func record(_ call: String) { lock.withLock { calls.append(call) } }
        var all: [String] { lock.withLock { calls } }
    }

    private struct HookFailure: Error, CustomStringConvertible { var description: String }

    private func commands(hooksAreEnabled: Bool, routed: Routed, failure: String? = nil) -> AppHostCommands {
        AppHostCommands(
            shell: HostShell(stateDirectory: StateDirectory(root: URL(fileURLWithPath: "/nonexistent-offstage-test")), version: "test"),
            version: "test", hooksAreEnabled: { hooksAreEnabled },
            sessionHooks: AppHostCommands.SessionHooks(
                useStore: { store, session in
                    routed.record("store \(store.uuidString) \(session)")
                    if let failure { throw HookFailure(description: failure) }
                },
                endSession: { session in
                    routed.record("end \(session)")
                    if let failure { throw HookFailure(description: failure) }
                }))
    }

    private let store = "0B7C2E4A-5D6F-4A1B-9C3D-2E1F0A9B8C7D"

    @Test("both hooks fail closed in a build that is not Apple Development signed, and route nothing")
    func refusedWithoutDevHooks() {
        let routed = Routed()
        let target = commands(hooksAreEnabled: false, routed: routed)
        #expect(target.answer(command: "dev-store=\(store):claude-1") == #"{"error":"dev hooks are disabled in this build"}"#)
        #expect(target.answer(command: "dev-end-session=claude-1") == #"{"error":"dev hooks are disabled in this build"}"#)
        #expect(routed.all.isEmpty)
    }

    @Test("dev-store routes the store and the Claude session id; dev-end-session routes the id")
    func routes() {
        let routed = Routed()
        let target = commands(hooksAreEnabled: true, routed: routed)
        #expect(target.answer(command: "dev-store=\(store.lowercased()):id:with:colons") == "{\"store\":\"\(store)\"}")
        #expect(target.answer(command: "dev-end-session=claude-1") == #"{"ended":true}"#)
        #expect(routed.all == ["store \(store) id:with:colons", "end claude-1"])
    }

    @Test("a store that is no UUID, or a missing session id, is an error and routes nothing")
    func malformed() {
        let routed = Routed()
        let target = commands(hooksAreEnabled: true, routed: routed)
        for command in ["dev-store=", "dev-store=\(store)", "dev-store=\(store):", "dev-store=not-a-uuid:claude-1"] {
            #expect(target.answer(command: command)?.contains("dev-store needs") == true, "\(command)")
        }
        #expect(target.answer(command: "dev-end-session=")?.contains("needs a claude session id") == true)
        #expect(routed.all.isEmpty)
    }

    @Test("a registry refusal comes back as an error with the reason")
    func failure() {
        let target = commands(hooksAreEnabled: true, routed: Routed(), failure: "no Offstage session for Claude session x")
        #expect(target.answer(command: "dev-store=\(store):x") == #"{"error":"no Offstage session for Claude session x"}"#)
        #expect(target.answer(command: "dev-end-session=x") == #"{"error":"no Offstage session for Claude session x"}"#)
    }
}
