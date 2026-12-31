import Foundation
import HostShell
import MCP
import MCPTools
import OffstageEngine
import RelayWire
import Synchronization
import Testing
@testable import MCPHost

/// A private state folder for one test, under the temporary directory, removed when the test ends: never the person's.
private final class OptOutScratch {
    let base: URL
    let state: StateDirectory

    init() throws {
        base = FileManager.default.temporaryDirectory.appending(path: "offstage-optout-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        state = StateDirectory(root: base.appending(path: "Offstage", directoryHint: .isDirectory))
        try state.prepare()
    }

    deinit { try? FileManager.default.removeItem(at: base) }

    func map() -> ProfileStoreMap {
        let state = state
        return ProfileStoreMap(file: state.root.appending(path: ProfileStoreMap.fileName)) { try state.write($0, named: ProfileStoreMap.fileName) }
    }

    var mapExists: Bool { FileManager.default.fileExists(atPath: state.root.appending(path: ProfileStoreMap.fileName).path) }
}

/// What the registry told the record of Offstage's stores, in order.
private final class StoreCalls: DataStoreRecording, Sendable {
    private let calls = Mutex<[String]>([])
    var all: [String] { calls.withLock { $0 } }
    func willOpen(_ store: UUID, purpose: DataStorePurpose) throws { calls.withLock { $0.append("open \(purpose.rawValue) \(store)") } }
    func released(_ store: UUID) throws { calls.withLock { $0.append("released \(store)") } }
}

/// Lines a `ProfileStorage` logged.
private final class OptOutLog: Sendable {
    private let lines = Mutex<[String]>([])
    func record(_ line: String) { lines.withLock { $0.append(line) } }
    var all: [String] { lines.withLock { $0 } }
}

/// One fixed policy for every profile.
private struct FixedPolicy: ProfilePolicyProviding {
    let policy: ProfilePolicy
    func policy(for profile: ResolvedProfile) -> ProfilePolicy { policy }
}

/// The saved-logins opt-out (ofs-5mq.3): `navigate`'s `saved_logins: false` before the browser opens, a profile's
/// `savedLogins` setting, settings that cannot be read, and what each leaves: a non-persistent store, no store map entry,
/// no record of a store, and status that says why. Over the scripted `PageEngine` and a scratch state folder.
@Suite("Saved logins: the opt-out (ofs-5mq.3)")
struct SavedLoginsOptOutTests {
    private static let one = PageEngine.Page(url: URL(string: "https://a.test/one")!, title: "One", text: "first")
    private static let two = PageEngine.Page(url: URL(string: "https://a.test/two")!, title: "Two", text: "second")

    private struct Rig {
        let scratch: OptOutScratch
        let engine = PageEngine()
        let registry: SessionRegistry
        let calls = StoreCalls()
        let log = OptOutLog()

        init(policy: ProfilePolicy = .standard) throws {
            let scratch = try OptOutScratch()
            self.scratch = scratch
            let log = log
            registry = SessionRegistry(engine: engine, ledger: AttachmentLedger(),
                                       storage: ProfileStorage(stores: scratch.map(), record: calls, log: { log.record($0) }),
                                       policies: FixedPolicy(policy: policy))
        }

        @discardableResult
        func attach(_ id: String, profile: String = "work", testEphemeral: String? = nil) -> CallerIdentity {
            let hello = HelperHello(claudeSessionID: id, claudeProjectDirectory: "/work/project", currentDirectory: "/work/project",
                                    parentProcessID: 4000, helperProcessID: 5000, profileFlag: profile, testEphemeral: testEphemeral)
            let attachment = registry.ledger.attach(hello)
            return CallerIdentity(claudeSessionID: id, projectDirectory: "/work/project", connectionID: attachment.connectionID)
        }

        func navigate(_ arguments: [String: Value], as caller: CallerIdentity) async throws -> ToolReply {
            try await NavigateTool(engine: engine, tabs: registry).run(ToolCall(tool: .navigate, arguments: arguments, caller: caller))
        }

        /// The call as the agent sees it: through the contract handler and the registry's gate, notices included.
        func rendered(_ arguments: [String: Value], as caller: CallerIdentity) async throws -> (text: String, isError: Bool) {
            let handler = ContractToolHandler(runner: ToolRouter.standard(engine: engine, tabs: registry),
                                              contract: ResponseContract(redaction: RedactionSet()), gate: registry)
            let result = try await handler.handle(ToolCall(tool: .navigate, arguments: arguments, caller: caller))
            let text = result.content.compactMap { if case .text(let text, _, _) = $0 { text } else { nil } }.joined(separator: "\n")
            return (text, result.isError == true)
        }

        func record(_ id: String) -> AttachmentLedger.SessionRecord? { registry.ledger.record(for: id) }

        func status(_ id: String) async -> SessionStatus? {
            await StatusReporter(ledger: registry.ledger, registry: nil, commands: nil).report(includeWindows: false)
                .sessions.first { $0.claudeSessionId == id }
        }
    }

    // MARK: The agent's opt-out

    @Test("saved_logins false before the browser opens: a non-persistent store, no store entry or record, and the reply and status say so")
    func optOutBeforeBrowser() async throws {
        let rig = try Rig()
        await rig.engine.serve(Self.one)
        let caller = rig.attach("claude-a")

        let reply = try await rig.navigate(["url": "https://a.test/one", "saved_logins": false], as: caller)

        #expect(!reply.isError)
        #expect(reply.outcome == "Opened the page. This session keeps no saved logins: its browser starts signed out, and its "
            + "cookies and site data are gone when the session ends.")
        #expect(await rig.engine.createdOptions == [SessionOptions(storage: .ephemeral)])
        #expect(!rig.scratch.mapExists, "the profile's store was not made")
        #expect(rig.calls.all.isEmpty, "no store was opened, so none was recorded")
        #expect(rig.record("claude-a")?.savedLoginsOff == .agent && rig.record("claude-a")?.isPersistent == false)
        let status = try #require(await rig.status("claude-a"))
        #expect(status.savedLogins == false && status.savedLoginsOff == "agent")
        #expect(rig.log.all == ["saved logins: a browser on profile work keeps none (the agent asked for none)"])

        let again = try await rig.navigate(["url": "https://a.test/one", "saved_logins": false], as: caller)
        #expect(again.outcome == "Opened the page. This session already keeps no saved logins.")
        #expect(await rig.engine.createdOptions.count == 1)
    }

    @Test("saved_logins false alone loads nothing and opens no browser; the browser the next call opens keeps nothing")
    func optOutAlone() async throws {
        let rig = try Rig()
        await rig.engine.serve(Self.one)
        let caller = rig.attach("claude-a")

        let reply = try await rig.navigate(["saved_logins": false], as: caller)
        #expect(!reply.isError && reply.page == nil)
        #expect(reply.outcome.hasPrefix("This session keeps no saved logins"), "\(reply.outcome)")
        #expect(await rig.engine.createdOptions.isEmpty && rig.record("claude-a")?.engineSessionID == nil)
        #expect(await rig.status("claude-a")?.savedLoginsOff == "agent", "status says so before the browser opens")

        _ = try await rig.navigate(["url": "https://a.test/one"], as: caller)
        #expect(await rig.engine.createdOptions == [SessionOptions(storage: .ephemeral)])
    }

    @Test("once the browser is open on the profile's saved logins, saved_logins false loads no page and changes nothing")
    func tooLate() async throws {
        let rig = try Rig()
        await rig.engine.serve(Self.one)
        await rig.engine.serve(Self.two)
        let caller = rig.attach("claude-a")
        _ = try await rig.navigate(["url": "https://a.test/one"], as: caller)
        let session = try #require(rig.record("claude-a")?.engineSessionID)

        let reply = try await rig.navigate(["url": "https://a.test/two", "saved_logins": false, "session_name": "Research"], as: caller)

        #expect(reply.isError)
        #expect(reply.outcome.hasPrefix(SavedLoginsText.tooLate(profile: "work")), "\(reply.outcome)")
        #expect(reply.outcome.contains("Named this browser session \"Research\""), "the name was still applied and reported")
        #expect(try await rig.engine.tabs(in: session).map(\.url) == [Self.one.url], "the page was not loaded")
        #expect(rig.record("claude-a")?.savedLoginsOff == nil && rig.record("claude-a")?.isPersistent == true)
        #expect(await rig.engine.createdOptions.count == 1)
    }

    @Test("saved_logins true is refused: nothing turns saved logins back on")
    func cannotTurnOn() async throws {
        let rig = try Rig()
        await rig.engine.serve(Self.one)
        let caller = rig.attach("claude-a")
        _ = try await rig.navigate(["saved_logins": false], as: caller)

        let refused = try await rig.rendered(["url": "https://a.test/one", "saved_logins": true], as: caller)
        #expect(refused.isError)
        #expect(refused.text.contains(SavedLoginsText.cannotTurnOn), "\(refused.text)")
        #expect(rig.record("claude-a")?.savedLoginsOff == .agent)
        #expect(await rig.engine.createdOptions.isEmpty, "no page and no browser")
    }

    @Test("a test session keeps none already: the opt-out answers so and records no reason")
    func testSession() async throws {
        let rig = try Rig()
        let caller = rig.attach("e2e-a", testEphemeral: "1")
        #expect(try await rig.registry.turnOffSavedLogins(for: caller) == .alreadyOff)
        #expect(rig.record("e2e-a")?.savedLoginsOff == nil)
    }

    @Test("an opt-out beats the dev hook's store")
    func optOutBeatsDevStore() async throws {
        let rig = try Rig()
        let caller = rig.attach("claude-a")
        try await rig.registry.useDevStore(UUID(), forClaudeSession: "claude-a")
        #expect(try await rig.registry.turnOffSavedLogins(for: caller) == .applied)
        _ = try await rig.registry.engineSession(for: caller)
        #expect(await rig.engine.createdOptions == [SessionOptions(storage: .ephemeral)])
        #expect(rig.calls.all.isEmpty)
    }

    @Test("a browser being created when the opt-out comes is waited for: on the profile's store, the opt-out is too late")
    func creationInFlight() async throws {
        let rig = try Rig()
        let caller = rig.attach("claude-a")
        let registry = rig.registry
        async let created = registry.engineSession(for: caller)
        async let optOut = registry.turnOffSavedLogins(for: caller)
        _ = try await created
        let answer = try await optOut
        let persistent = rig.record("claude-a")?.isPersistent == true
        // Either order is a valid race; the answer must match the store the browser got.
        #expect(answer == (persistent ? .browserOpen(profile: "work") : .applied), "\(answer), persistent \(persistent)")
    }

    // MARK: The profile's setting and unreadable settings

    @Test("a profile set to keep no saved logins: a non-persistent store, the next reply says so once, status says profile")
    func profileSetting() async throws {
        let rig = try Rig(policy: ProfilePolicy(keepsSavedLogins: false))
        await rig.engine.serve(Self.one)
        let caller = rig.attach("claude-a")

        let first = try await rig.rendered(["url": "https://a.test/one"], as: caller)
        #expect(!first.isError)
        #expect(first.text.contains("saved logins: profile \"work\" is set to keep no saved logins, so this session's browser "
            + "starts signed out and keeps no cookies or site data after the session ends."), "\(first.text)")
        let second = try await rig.rendered(["url": "https://a.test/one"], as: caller)
        #expect(!second.text.contains("saved logins:"), "said once")
        #expect(await rig.engine.createdOptions == [SessionOptions(storage: .ephemeral)])
        #expect(!rig.scratch.mapExists && rig.calls.all.isEmpty)
        #expect(await rig.status("claude-a")?.savedLoginsOff == "profile")
        #expect(try await rig.registry.turnOffSavedLogins(for: caller) == .alreadyOff)
        #expect(rig.log.all == ["saved logins: a browser on profile work keeps none (its savedLogins setting is off)"])
    }

    @Test("settings that cannot be read keep every new browser from saved logins, and the reply names the problem")
    func unreadableSettings() async throws {
        let problem = ProfilePolicy.UnreadableSettings(problem: "settings.json is not a JSON object", place: "Offstage Settings, General")
        let rig = try Rig(policy: ProfilePolicy(unreadableSettings: problem))
        await rig.engine.serve(Self.one)
        let caller = rig.attach("claude-a")

        let reply = try await rig.rendered(["url": "https://a.test/one"], as: caller)
        #expect(reply.text.contains("saved logins: this session's browser keeps no saved logins, because Offstage's settings can't "
            + "be read (settings.json is not a JSON object)"), "\(reply.text)")
        #expect(reply.text.contains("Offstage Settings, General shows the problem"))
        #expect(await rig.engine.createdOptions == [SessionOptions(storage: .ephemeral)])
        #expect(await rig.status("claude-a")?.savedLoginsOff == "settings")
    }

    @Test("a profile switch drops the old profile's reason, and the agent's own opt-out stays")
    func profileSwitch() async throws {
        let rig = try Rig(policy: ProfilePolicy(keepsSavedLogins: false))
        let a = rig.attach("claude-a")
        _ = try await rig.registry.engineSession(for: a)
        #expect(rig.record("claude-a")?.savedLoginsOff == .profile)
        let moved = rig.registry.ledger.attach(HelperHello(claudeSessionID: "claude-a", claudeProjectDirectory: "/work/project",
                                                           currentDirectory: "/work/project", parentProcessID: 4000, helperProcessID: 5001,
                                                           profileFlag: "other"))
        if let closed = moved.profileSwitch { await rig.registry.retireBrowser(closed) }
        #expect(rig.record("claude-a")?.savedLoginsOff == nil)

        let b = rig.attach("claude-b")
        #expect(try await rig.registry.turnOffSavedLogins(for: b) == .applied)
        let movedB = rig.registry.ledger.attach(HelperHello(claudeSessionID: "claude-b", claudeProjectDirectory: "/work/project",
                                                            currentDirectory: "/work/project", parentProcessID: 4000, helperProcessID: 5002,
                                                            profileFlag: "other"))
        #expect(movedB.profileSwitch == nil, "no browser yet, nothing to close")
        #expect(rig.record("claude-b")?.savedLoginsOff == .agent)
    }

    // MARK: Sharing, the record of stores, and the end

    @Test("a session that keeps no saved logins is neither told of the profile's sessions nor counted by them")
    func sharesNothing() async throws {
        let rig = try Rig()
        let kept = rig.attach("claude-kept")
        let optedOut = rig.attach("claude-out")
        _ = try await rig.registry.turnOffSavedLogins(for: optedOut)
        _ = try await rig.registry.engineSession(for: kept)
        _ = try await rig.registry.engineSession(for: optedOut)
        let keptRecord = try #require(rig.record("claude-kept"))
        let outRecord = try #require(rig.record("claude-out"))
        #expect(rig.registry.ledger.peerIDs(of: keptRecord).isEmpty)
        #expect(rig.registry.ledger.peerIDs(of: outRecord).isEmpty)
        #expect(await rig.registry.takeNotices(for: optedOut).isEmpty)
    }

    @Test("each persistent store is recorded before it opens: a profile's as profile, the dev hook's as dev; forgetting releases it")
    func storesRecorded() async throws {
        let rig = try Rig()
        let a = rig.attach("claude-a")
        _ = try await rig.registry.engineSession(for: a)
        let profileStore = try #require(rig.scratch.map().existingStoreID(for: "name:work"))
        let dev = UUID()
        let b = rig.attach("claude-b", profile: "other")
        try await rig.registry.useDevStore(dev, forClaudeSession: "claude-b")
        _ = try await rig.registry.engineSession(for: b)
        #expect(try await rig.registry.forgetProfileStore(ofClaudeSession: "claude-a") == profileStore)
        #expect(rig.calls.all == ["open profile \(profileStore)", "open dev \(dev)", "released \(profileStore)"])
    }

    @Test("ending a session that kept no saved logins ends its engine session, which leaves nothing")
    func endingEndsEngineSession() async throws {
        let engine = RecordingEngine()
        let scratch = try OptOutScratch()
        let registry = SessionRegistry(engine: engine, ledger: AttachmentLedger(), storage: ProfileStorage(stores: scratch.map(), log: { _ in }))
        let attachment = registry.ledger.attach(.fake(session: "claude-a", profile: "work"))
        let caller = CallerIdentity(claudeSessionID: "claude-a", projectDirectory: "/work/project", connectionID: attachment.connectionID)
        #expect(try await registry.turnOffSavedLogins(for: caller) == .applied)
        let session = try await registry.engineSession(for: caller)
        try await registry.endKnownSession("claude-a")
        #expect(await engine.createdOptions == [SessionOptions(storage: .ephemeral)])
        #expect(await engine.unloaded == [session], "the engine's end (a hard unload, then the store let go) ran")
        #expect(registry.ledger.record(for: "claude-a") == nil)
        #expect(!scratch.mapExists, "no store entry was ever made")
    }
}
