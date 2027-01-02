import Foundation
import HostShell
import MCP
import OffstageEngine
import RelayWire
import Synchronization
import Testing
import ToolSpill
@testable import MCPHost
@testable import MCPTools

/// A runner that holds its call until the test lets it go, standing in for a long call of the session.
private final class HeldRunner: ToolRunning {
    private let gate = Mutex<CheckedContinuation<Void, Never>?>(nil)
    private let started = Mutex(false)
    var hasStarted: Bool { started.withLock { $0 } }

    func run(_ call: ToolCall) async throws -> ToolReply {
        started.withLock { $0 = true }
        await withCheckedContinuation { continuation in gate.withLock { $0 = continuation } }
        return ToolReply(outcome: "held call ended")
    }

    func release() { gate.withLock { $0?.resume(); $0 = nil } }
}

/// Answers every call with a note.
private struct NoteRunner: ToolRunning {
    func run(_ call: ToolCall) async throws -> ToolReply { .note("ran \(call.tool.rawValue)") }
}

/// Records, right after each reply is made, how many calls of its session the host still counts.
private final class AfterReply: ToolHandling {
    let inner: any ToolHandling
    let counter: SessionCallCounter
    private let counts = Mutex<[V1Tool: [Int]]>([:])

    init(inner: any ToolHandling, counter: SessionCallCounter) {
        self.inner = inner
        self.counter = counter
    }

    func handle(_ call: ToolCall) async throws -> CallTool.Result {
        let result = try await inner.handle(call)
        let running = counter.running(in: call.caller.claudeSessionID ?? "")
        counts.withLock { $0[call.tool, default: []].append(running) }
        return result
    }

    func seen(_ tool: V1Tool) -> [Int] { counts.withLock { $0[tool] ?? [] } }
}

/// The close tool (ofs-3jg.12) through the router, the response contract and the registry, over a scripted engine, a scratch
/// state folder (the real spill store and pruner) and a scratch store map (one persistent store per profile).
@Suite("the close tool")
struct CloseToolTests {
    private static let page = PageEngine.Page(url: URL(string: "http://127.0.0.1:18461/close-a.html")!, title: "Fixture close A",
                                              text: String(repeating: "page text, line after line\n", count: 400))
    private static let other = PageEngine.Page(url: URL(string: "http://127.0.0.1:18461/close-b.html")!, title: "Fixture close B", text: "fx-b")

    private final class Rig {
        let base: URL
        let state: StateDirectory
        let engine = PageEngine()
        let registry: SessionRegistry
        let reveals: SessionReveals
        let handoffs: HumanHandoffs
        let handler: ContractToolHandler

        init(leaseWait: Duration = .zero) throws {
            base = FileManager.default.temporaryDirectory.appending(path: "offstage-close-tool-\(UUID().uuidString)")
            try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
            let state = StateDirectory(root: base.appending(path: "Offstage", directoryHint: .isDirectory))
            try state.prepare()
            self.state = state
            let stores = ProfileStoreMap(file: state.root.appending(path: ProfileStoreMap.fileName)) {
                try state.write($0, named: ProfileStoreMap.fileName)
            }
            registry = SessionRegistry(engine: engine, ledger: AttachmentLedger(), storage: ProfileStorage(stores: stores),
                                       spill: StateSpillPruner(state: state))
            reveals = SessionReveals(leaseWait: leaseWait)
            handoffs = HumanHandoffs(reveals: reveals)
            let router = ToolRouter.standard(engine: engine, tabs: registry, handoffs: handoffs)
            handler = ContractToolHandler(runner: router, contract: ResponseContract(redaction: RedactionSet(),
                                                                                     spillStore: StateSpillStore(state: state)),
                                          gate: registry, reveals: reveals)
        }

        deinit { try? FileManager.default.removeItem(at: base) }

        func attach(_ id: String?, profile: String = "work") -> CallerIdentity {
            let hello = HelperHello.fake(session: id, project: "/work", profile: profile)
            return CallerIdentity(claudeSessionID: id, projectDirectory: "/work", connectionID: registry.ledger.attach(hello).connectionID)
        }

        func call(_ tool: V1Tool, _ arguments: [String: Value] = [:], as caller: CallerIdentity) async throws -> (text: String, isError: Bool) {
            let result = try await handler.handle(ToolCall(tool: tool, arguments: arguments, caller: caller))
            let text = result.content.compactMap { if case .text(let text, _, _) = $0 { text } else { nil } }.joined(separator: "\n")
            return (text, result.isError)
        }

        func navigate(_ page: PageEngine.Page, as caller: CallerIdentity) async throws {
            await engine.serve(page)
            let reply = try await call(.navigate, ["url": .string(page.url.absoluteString)], as: caller)
            #expect(!reply.isError, "\(reply.text)")
        }

        /// Reads the long page, which spills, and returns the spill file's path.
        func spilledPath(as caller: CallerIdentity) async throws -> String {
            let reply = try await call(.read, as: caller)
            return try #require(reply.text.split(separator: "\n").first { $0.hasPrefix("file: ") }.map { String($0.dropFirst(6)) })
        }

        func record(_ id: String) -> AttachmentLedger.SessionRecord? { registry.ledger.record(for: id) }
        func stores() async -> [UUID?] {
            await engine.createdOptions.map { if case .persistent(let store) = $0.storage { store } else { nil } }
        }
    }

    @Test("close releases every page: the engine session ends (processes exit), the tabs leave the record, the session stays attached")
    func releasesPages() async throws {
        let rig = try Rig()
        let caller = rig.attach("claude-a")
        try await rig.navigate(Self.page, as: caller)
        await rig.engine.serve(Self.other)
        let opened = try await rig.call(.tabs, ["action": "new", "url": .string(Self.other.url.absoluteString)], as: caller)
        #expect(!opened.isError, "\(opened.text)")
        let session = try #require(rig.record("claude-a")?.engineSessionID)
        #expect(rig.record("claude-a")?.tabs.count == 2)

        let reply = try await rig.call(.close, as: caller)

        #expect(!reply.isError)
        #expect(reply.text.hasPrefix("closed: released 2 tabs and ended their page processes."), "\(reply.text)")
        #expect(reply.text.contains("Logins are kept"), "\(reply.text)")
        #expect(reply.text.split(separator: "\n").count <= 2, "one or two lines: \(reply.text)")
        #expect(!reply.text.contains("<untrusted"), "no page text, so no untrusted block")
        #expect(await rig.engine.unloaded == [session], "a hard unload, which ends the WebContent processes")
        let record = try #require(rig.record("claude-a"), "the Claude session stays attached")
        #expect(record.engineSessionID == nil && record.tabs.isEmpty && record.currentTab == nil && record.state == .attached)
        let listed = try await rig.call(.tabs, as: caller)
        #expect(!listed.text.contains("close-a"), "\(listed.text)")
    }

    @Test("close prunes the session's spill folder and no other session's")
    func prunesSpill() async throws {
        let rig = try Rig()
        let a = rig.attach("claude-a")
        let b = rig.attach("claude-b")
        try await rig.navigate(Self.page, as: a)
        try await rig.navigate(Self.page, as: b)
        let pathA = try await rig.spilledPath(as: a)
        let pathB = try await rig.spilledPath(as: b)
        #expect(FileManager.default.fileExists(atPath: pathA) && FileManager.default.fileExists(atPath: pathB))

        _ = try await rig.call(.close, as: a)

        #expect(!FileManager.default.fileExists(atPath: pathA), "the closed session's spill file is gone")
        #expect(FileManager.default.fileExists(atPath: pathB), "another session's file stays")
        #expect(rig.record("claude-b")?.engineSessionID != nil)
        #expect(await rig.engine.unloaded.count == 1)
    }

    @Test("a later navigate in the same Claude session builds a new browser session on the same profile store")
    func navigateAfterClose() async throws {
        let rig = try Rig()
        let caller = rig.attach("claude-a")
        try await rig.navigate(Self.page, as: caller)
        let first = try #require(rig.record("claude-a")?.engineSessionID)
        _ = try await rig.call(.close, as: caller)

        try await rig.navigate(Self.other, as: caller)

        let record = try #require(rig.record("claude-a"))
        #expect(record.engineSessionID != nil && record.engineSessionID != first)
        #expect(record.tabs.count == 1 && record.isPersistent)
        let stores = await rig.stores()
        #expect(stores.count == 2 && stores[0] != nil && stores[0] == stores[1], "one store, so its cookies (the logins) are still there: \(stores)")
        let read = try await rig.call(.read, as: caller)
        #expect(!read.isError && read.text.contains("fx-b"), "\(read.text)")
    }

    @Test("close with no pages open says so and changes nothing; closing twice is harmless")
    func nothingOpen() async throws {
        let rig = try Rig()
        let caller = rig.attach("claude-a")
        let reply = try await rig.call(.close, as: caller)
        #expect(!reply.isError && reply.text.hasPrefix("closed: this session had no pages open."), "\(reply.text)")
        try await rig.navigate(Self.page, as: caller)
        _ = try await rig.call(.close, as: caller)
        let again = try await rig.call(.close, as: caller)
        #expect(!again.isError && again.text.hasPrefix("closed: this session had no pages open."), "\(again.text)")
        #expect(await rig.engine.unloaded.count == 1)
    }

    @Test("close refuses while a handoff is open: nothing is closed, and it works once the person hands the page back")
    func refusesDuringHandoff() async throws {
        let rig = try Rig()
        let caller = rig.attach("claude-a")
        try await rig.navigate(Self.page, as: caller)
        let handoffs = rig.handoffs
        let wait = Task { await handoffs.wait(session: "claude-a", reason: "solve the captcha", timeout: .seconds(30)) }
        while rig.handoffs.pending(in: "claude-a") == nil { try await Task.sleep(for: .milliseconds(5)) }

        let refused = try await rig.call(.close, as: caller)

        #expect(refused.isError && refused.text.contains("handoff"), "\(refused.text)")
        #expect(refused.text.contains("Nothing was closed"))
        #expect(await rig.engine.unloaded.isEmpty && rig.record("claude-a")?.tabs.count == 1)
        #expect(rig.handoffs.handBack("claude-a"))
        _ = await wait.value
        #expect(try await rig.call(.close, as: caller).isError == false)
        #expect(await rig.engine.unloaded.count == 1)
    }

    @Test("close is refused while the person has the session open in a window, as every action is")
    func refusesWhileRevealed() async throws {
        let rig = try Rig()
        let caller = rig.attach("claude-a")
        try await rig.navigate(Self.page, as: caller)
        rig.reveals.set(true, claudeSession: "claude-a")

        let refused = try await rig.call(.close, as: caller)

        #expect(refused.isError && refused.text.hasPrefix(SessionReveals.refusal), "\(refused.text)")
        #expect(await rig.engine.unloaded.isEmpty && rig.record("claude-a")?.tabs.count == 1)
        rig.reveals.set(false, claudeSession: "claude-a")
        #expect(try await rig.call(.close, as: caller).isError == false)
    }

    @Test("close refuses while the registry counts another call of the session, closing nothing; another session's close goes on")
    func refusesWhileCallRuns() async throws {
        let rig = try Rig()
        let caller = rig.attach("claude-a")
        let other = rig.attach("claude-b")
        try await rig.navigate(Self.page, as: caller)
        let first = rig.registry.runningCalls.began("claude-a")
        let second = rig.registry.runningCalls.began("claude-a")

        let refused = try await rig.call(.close, as: caller)
        #expect(refused.isError && refused.text.contains("close refused: 2 other calls of this session are still running"), "\(refused.text)")
        #expect(refused.text.contains("Nothing was closed") && rig.record("claude-a")?.tabs.count == 1)
        #expect(await rig.engine.unloaded.isEmpty)
        // Another session's close is not held up by them.
        let fine = try await rig.call(.close, as: other)
        #expect(!fine.isError, "\(fine.text)")

        second()
        let stillOne = try await rig.call(.close, as: caller)
        #expect(stillOne.isError && stillOne.text.contains("close refused: 1 other call of this session is still running"), "\(stillOne.text)")
        first()
        let closed = try await rig.call(.close, as: caller)
        #expect(!closed.isError && closed.text.hasPrefix("closed: released 1 tab"), "\(closed.text)")
        #expect(await rig.engine.unloaded.count == 1)
    }

    @Test("the host counts each call but close until its reply is made, a steps call once for all its steps; a running call holds close off")
    func hostCountsCalls() async throws {
        let rig = try Rig()
        let caller = rig.attach("claude-a")
        try await rig.navigate(Self.page, as: caller)
        let held = HeldRunner()
        let counter = rig.registry.runningCalls
        let router = ToolRouter([.wait: held, .read: NoteRunner(), .close: CloseTool(closer: rig.registry)])
        let handler = AfterReply(inner: StepsToolHandler(around: ContractToolHandler(
            runner: router, contract: ResponseContract(redaction: RedactionSet()))), counter: counter)
        let fixture = HostFixture(handler: handler, ledger: rig.registry.ledger, runningCalls: counter)
        let helper = fixture.connectHelper()
        _ = await helper.sayHello(.fake(session: "claude-a", project: "/work", profile: "work"))
        _ = try await helper.request(id: 0, method: "initialize",
                                     params: #"{"protocolVersion":"2025-11-25","capabilities":{},"clientInfo":{"name":"fake-claude","version":"1"}}"#)
        helper.send(#"{"jsonrpc":"2.0","method":"notifications/initialized"}"#)
        func call(_ id: Int, _ params: String) async throws -> (text: String, isError: Bool) {
            let frame = try await helper.request(id: id, method: "tools/call", params: params)
            let result = try #require(frame.object["result"] as? [String: Any], "\(frame.object)")
            let content = result["content"] as? [[String: Any]] ?? []
            return (content.compactMap { $0["text"] as? String }.joined(separator: "\n"), result["isError"] as? Bool ?? false)
        }

        let waiting = Task { try await helper.request(id: 1, method: "tools/call", params: #"{"name":"wait","arguments":{}}"#) }
        while !held.hasStarted { try await Task.sleep(for: .milliseconds(5)) }
        #expect(counter.running(in: "claude-a") == 1)
        let refused = try await call(2, #"{"name":"close","arguments":{}}"#)
        #expect(refused.isError && refused.text.contains("close refused: 1 other call of this session is still running"), "\(refused.text)")
        #expect(await rig.engine.unloaded.isEmpty && rig.record("claude-a")?.tabs.count == 1)
        held.release()
        _ = try await waiting.value

        let steps = try await call(3, #"{"name":"steps","arguments":{"steps":[{"tool":"read"},{"tool":"read"}]}}"#)
        #expect(!steps.isError, "\(steps.text)")
        #expect(handler.seen(.steps) == [1], "the steps call is counted once, for all its steps, until its reply is made")
        let closed = try await call(4, #"{"name":"close","arguments":{}}"#)
        #expect(!closed.isError && closed.text.hasPrefix("closed: released 1 tab"), "\(closed.text)")
        #expect(handler.seen(.close) == [1, 0], "close itself is not counted: the held wait while it ran, then nothing")
        #expect(handler.seen(.wait) == [1])
        #expect(counter.running(in: "claude-a") == 0)
    }

    @Test("close's reply does not repeat the profile-sharing notice: the record stays, so who shares the profile has not changed")
    func noRepeatedSharingNotice() async throws {
        let rig = try Rig()
        let a = rig.attach("claude-a")
        _ = rig.attach("claude-b")
        await rig.engine.serve(Self.page)
        let first = try await rig.call(.navigate, ["url": .string(Self.page.url.absoluteString)], as: a)
        #expect(first.text.contains("profile: Another session shares"), "the first reply names the peer: \(first.text)")

        let closed = try await rig.call(.close, as: a)

        #expect(!closed.isError && !closed.text.contains("profile: "), "\(closed.text)")
        #expect(closed.text.split(separator: "\n").count == 2, "\(closed.text)")
    }

    @Test("close takes no arguments, and needs a Claude session")
    func arguments() async throws {
        let rig = try Rig()
        let caller = rig.attach("claude-a")
        let anonymous = rig.attach(nil)
        let stray = try await rig.call(.close, ["tab": "tab-1"], as: caller)
        #expect(stray.isError && stray.text.contains("close takes no arguments, not tab"), "\(stray.text)")
        let none = try await rig.call(.close, as: anonymous)
        #expect(none.isError && none.text.contains("needs a Claude Code session"), "\(none.text)")
    }

    @Test("the reply: a session that keeps no saved logins is told its cookies went with its pages; tabs idle had unloaded are counted apart")
    func replyWording() {
        let reply = CloseTool.reply(SessionCloseResult(tabs: 1, keptLogins: false))
        #expect(reply.outcome == "closed: released 1 tab and ended its page process.")
        #expect(reply.details.count == 1 && reply.details[0].contains("keeps no saved logins"))
        let idle = CloseTool.reply(SessionCloseResult(tabs: 3, idleUnloadedTabs: 3, keptLogins: true))
        #expect(idle.outcome == "closed: dropped 3 tabs that idle had already unloaded.")
        #expect(idle.details == ["Logins are kept; the next navigate opens a fresh session on the same profile."])
        let oneLoaded = CloseTool.reply(SessionCloseResult(tabs: 3, idleUnloadedTabs: 2, keptLogins: true))
        #expect(oneLoaded.outcome == "closed: released 1 tab and ended its page process; 2 more had already been unloaded by idle.")
        let twoLoaded = CloseTool.reply(SessionCloseResult(tabs: 3, idleUnloadedTabs: 1, keptLogins: true))
        #expect(twoLoaded.outcome == "closed: released 2 tabs and ended their page processes; 1 more had already been unloaded by idle.")
        let none = CloseTool.reply(SessionCloseResult(tabs: 0, keptLogins: true, hadBrowser: false))
        #expect(none.outcome == "closed: this session had no pages open.")
    }

    @Test("tools/list carries close, with a one-sentence description and no arguments")
    func definition() throws {
        let definition = V1Tool.close.definition
        #expect(definition.name == "close" && V1Tool.definitions.map(\.name).contains("close"))
        #expect(definition.description == "Release this session's pages and free their memory. Logins are kept.")
        let schema = try #require(definition.inputSchema.objectValue)
        #expect(schema["properties"]?.objectValue?.isEmpty ?? true && schema["required"] == nil)
    }
}
