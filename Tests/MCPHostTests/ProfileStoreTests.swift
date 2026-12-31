import Foundation
import HostShell
import MCPTools
import OffstageEngine
import RelayWire
import Synchronization
import Testing
@testable import MCPHost

/// A private state folder for one test, under the temporary directory, removed when the test ends: never the person's.
private final class ScratchState {
    let base: URL
    let state: StateDirectory

    init() throws {
        base = FileManager.default.temporaryDirectory.appending(path: "offstage-profile-stores-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        state = StateDirectory(root: base.appending(path: "Offstage", directoryHint: .isDirectory))
        try state.prepare()
    }

    deinit { try? FileManager.default.removeItem(at: base) }

    var file: URL { state.root.appending(path: ProfileStoreMap.fileName) }

    /// A map over this folder's file, written as the app writes it.
    func map() -> ProfileStoreMap {
        let state = state
        return ProfileStoreMap(file: file) { try state.write($0, named: ProfileStoreMap.fileName) }
    }

    func write(_ text: String) throws {
        try state.write(Data(text.utf8), named: ProfileStoreMap.fileName)
    }

    func bytes() -> Data? { FileManager.default.contents(atPath: file.path) }

    func mode() throws -> Int {
        let attributes = try FileManager.default.attributesOfItem(atPath: file.path)
        return try #require(attributes[.posixPermissions] as? Int)
    }

    /// The file's top level, as written.
    func top() throws -> [String: Any] {
        let data = try #require(bytes())
        let object = try JSONSerialization.jsonObject(with: data)
        return try #require(object as? [String: Any])
    }

    /// The file's `stores`, as written.
    func stores() throws -> [String: String] {
        try #require(try top()["stores"] as? [String: String])
    }
}

/// Lines a `ProfileStorage` logged.
private final class LogLines: Sendable {
    private let lines = Mutex<[String]>([])
    func record(_ line: String) { lines.withLock { $0.append(line) } }
    var all: [String] { lines.withLock { $0 } }
}

/// A folder key with a recognizable path in it, which must never reach a log line, a notice or a failure.
private let secretFolderKey = "folder:/users/someone/clients/acme-secret-path"

@Suite("Saved logins: the store map in the state folder (ofs-5mq.2)")
struct ProfileStoreMapTests {
    @Test("created on first use, 0600 through the state folder's writer; one identifier per key, stable across a reload")
    func firstUseAndReload() throws {
        let scratch = try ScratchState()
        let map = scratch.map()
        #expect(map.existingStoreID(for: "name:work") == nil)
        #expect(scratch.bytes() == nil, "asking for an existing entry makes no file")

        let work = try map.storeID(for: "name:work")
        #expect(try scratch.mode() == 0o600)
        #expect(try map.storeID(for: "name:work") == work, "the same key keeps its store")
        let folder = try map.storeID(for: secretFolderKey)
        #expect(folder != work, "another profile gets another store")
        #expect(try scratch.stores() == ["name:work": work.uuidString, secretFolderKey: folder.uuidString])
        #expect(!FileManager.default.fileExists(atPath: scratch.state.root.appending(path: ".\(ProfileStoreMap.fileName).writing").path),
                "the write's temporary file was renamed into place")

        let reloaded = scratch.map()
        #expect(reloaded.existingStoreID(for: "name:work") == work)
        #expect(try reloaded.storeID(for: secretFolderKey) == folder, "a new map over the same file finds the same stores")
        #expect(try scratch.mode() == 0o600)
    }

    @Test("entries lists every key's store, and is empty without a file or with one it cannot use (ofs-0y0.19)")
    func entries() throws {
        let scratch = try ScratchState()
        let map = scratch.map()
        #expect(map.entries().isEmpty)
        #expect(scratch.bytes() == nil, "listing makes no file")
        let work = try map.storeID(for: "name:work")
        let folder = try map.storeID(for: secretFolderKey)
        #expect(map.entries() == ["name:work": work, secretFolderKey: folder])
        try scratch.write("not json")
        #expect(scratch.map().entries().isEmpty)
    }

    @Test("every identifier the file names, for the store sweep: none for no file; an unusable file throws (ofs-5mq.3)")
    func allStoreIDs() throws {
        let scratch = try ScratchState()
        let map = scratch.map()
        #expect(try map.allStoreIDs().isEmpty)
        #expect(scratch.bytes() == nil, "asking makes no file")
        let work = try map.storeID(for: "name:work")
        let folder = try map.storeID(for: secretFolderKey)
        #expect(try map.allStoreIDs() == [work, folder])
        try scratch.write("not json")
        #expect(throws: ProfileStoreMap.Failure.self) { try map.allStoreIDs() }
    }

    @Test("update moves and removes entries in one write and keeps the file's other keys")
    func updateKeepsOtherKeys() throws {
        let scratch = try ScratchState()
        let kept = UUID()
        try scratch.write(#"{"version": 1, "stores": {"name:old": "\#(kept.uuidString)"}, "later": {"x": 1}}"#)
        let map = scratch.map()
        try map.update(["name:new": kept, "name:old": nil])
        #expect(try scratch.stores() == ["name:new": kept.uuidString])
        #expect((try scratch.top()["later"] as? [String: Int]) == ["x": 1], "a key for a later version is kept")
        #expect(try scratch.mode() == 0o600)

        let before = scratch.bytes()
        try map.update(["name:gone": nil])
        #expect(scratch.bytes() == before, "nothing to change writes nothing")
    }

    @Test("a file that cannot be used is never written over: every call fails, and the file stays byte for byte")
    func unusableFileKept() throws {
        let valid = UUID().uuidString
        let broken = [
            ("not JSON", "this is not json", "it is not a JSON object"),
            ("an array", "[1, 2]", "it is not a JSON object"),
            ("another version", #"{"version": 2, "stores": {}}"#, #"its "version" is not 1"#),
            ("a boolean version", #"{"version": true, "stores": {}}"#, #"its "version" is not 1"#),
            ("no stores", #"{"version": 1}"#, #"it has no "stores" object"#),
            ("a value that is no identifier", #"{"version": 1, "stores": {"name:a": "\#(valid)", "name:b": "nope"}}"#,
             #"an entry of "stores" is not a store identifier"#),
        ]
        for (label, text, reason) in broken {
            let scratch = try ScratchState()
            try scratch.write(text)
            let map = scratch.map()
            #expect(throws: ProfileStoreMap.Failure.unusable(reason), "\(label)") { try map.storeID(for: "name:work") }
            #expect(throws: ProfileStoreMap.Failure.unusable(reason), "\(label)") { try map.update(["name:work": UUID()]) }
            #expect(map.existingStoreID(for: "name:a") == nil, "\(label)")
            #expect(scratch.bytes() == Data(text.utf8), "\(label): the file was written over")
        }
    }

    @Test("a file too large to read is unusable, and left alone")
    func tooLarge() throws {
        let scratch = try ScratchState()
        let text = #"{"version": 1, "stores": {}, "pad": ""# + String(repeating: "x", count: ProfileStoreMap.maximumBytes) + #""}"#
        try scratch.write(text)
        #expect(throws: ProfileStoreMap.Failure.unusable("it is larger than 1024 KiB")) { try scratch.map().storeID(for: "name:work") }
        #expect(scratch.bytes()?.count == text.utf8.count)
    }

    @Test("a write that fails keeps nothing, and its description names no path, key or identifier")
    func writeFailure() throws {
        let scratch = try ScratchState()
        let path = scratch.state.root.appending(path: ".profile-stores.json.writing").path
        let map = ProfileStoreMap(file: scratch.file) { _ in
            throw StateDirectory.Failure.system(operation: "open", path: path, code: EACCES)
        }
        do {
            _ = try map.storeID(for: secretFolderKey)
            Issue.record("the write did not fail")
        } catch {
            #expect(error == .notWritten("Permission denied"))
            let text = String(describing: error)
            #expect(!text.contains(path) && !text.contains("acme-secret-path") && !text.contains("/Users"), "\(text)")
        }
        #expect(scratch.bytes() == nil)
        #expect(map.existingStoreID(for: secretFolderKey) == nil, "the identifier that could not be saved was not kept")
    }
}

@Suite("Saved logins: each profile's browsers on its own store (ofs-5mq.2)")
struct ProfileStorageRegistryTests {
    /// A registry over the recording engine with a store map in a scratch state folder.
    private struct Rig {
        let scratch: ScratchState
        let engine = RecordingEngine()
        let registry: SessionRegistry
        let lines = LogLines()

        init(map: ProfileStoreMap? = nil) throws {
            let scratch = try ScratchState()
            self.scratch = scratch
            let lines = lines
            registry = SessionRegistry(engine: engine, ledger: AttachmentLedger(),
                                       storage: ProfileStorage(stores: map ?? scratch.map(), log: { lines.record($0) }))
        }

        @discardableResult
        func attach(_ id: String, profile: String? = nil, project: String = "/work/project", testEphemeral: String? = nil) -> CallerIdentity {
            let hello = HelperHello(claudeSessionID: id, claudeProjectDirectory: project, currentDirectory: project,
                                    parentProcessID: 4000, helperProcessID: 5000, profileFlag: profile, testEphemeral: testEphemeral)
            let attachment = registry.ledger.attach(hello)
            return CallerIdentity(claudeSessionID: id, projectDirectory: project, connectionID: attachment.connectionID)
        }

        func record(_ id: String) -> AttachmentLedger.SessionRecord? { registry.ledger.record(for: id) }

        func createdStores() async -> [UUID?] {
            await engine.createdOptions.map { if case .persistent(let store) = $0.storage { store } else { nil } }
        }
    }

    @Test("sessions on one profile get its one persistent store, made on the first browser; another profile gets its own")
    func oneStorePerProfile() async throws {
        let rig = try Rig()
        let a = rig.attach("claude-a", profile: "work")
        let b = rig.attach("claude-b", profile: "Work")
        let c = rig.attach("claude-c", profile: "other")
        let folder = rig.attach("claude-d", project: "/work/site")
        #expect(rig.scratch.bytes() == nil, "attaching makes no store")
        for caller in [a, b, c, folder] { _ = try await rig.registry.engineSession(for: caller) }
        let stores = await rig.createdStores()
        #expect(stores.allSatisfy { $0 != nil }, "every browser is persistent: \(stores)")
        #expect(stores[0] == stores[1], "the same profile, named in another case, shares its store")
        #expect(Set(stores.compactMap(\.self)).count == 3, "work, other and the folder profile each have their own")
        #expect(rig.record("claude-a")?.isPersistent == true && rig.record("claude-d")?.isPersistent == true)
        let file = try rig.scratch.stores()
        #expect(file["name:work"] == stores[0]?.uuidString && file["name:other"] == stores[2]?.uuidString)
        #expect(file.keys.contains { $0.hasPrefix("folder:") && $0.hasSuffix("/work/site") }, "the folder profile is keyed by its identity")
        #expect(rig.lines.all.isEmpty, "nothing to log when the stores are there")
    }

    @Test("ending a session, or closing its browser for a profile change, keeps the profile's store for the next session")
    func storeOutlivesSessions() async throws {
        let rig = try Rig()
        let first = rig.attach("claude-a", profile: "work")
        _ = try await rig.registry.engineSession(for: first)
        try await rig.registry.endKnownSession("claude-a")
        let again = rig.attach("claude-b", profile: "work")
        _ = try await rig.registry.engineSession(for: again)

        // The same session attaches again on another profile: its browser is closed, and the next is on the other store.
        let switching = rig.attach("claude-c", profile: "work")
        _ = try await rig.registry.engineSession(for: switching)
        let moved = rig.registry.ledger.attach(HelperHello(claudeSessionID: "claude-c", claudeProjectDirectory: "/work/project",
                                                           currentDirectory: "/work/project", parentProcessID: 4000, helperProcessID: 5001,
                                                           profileFlag: "other"))
        if let closed = moved.profileSwitch { await rig.registry.retireBrowser(closed) }
        _ = try await rig.registry.engineSession(for: CallerIdentity(claudeSessionID: "claude-c", projectDirectory: "/work/project",
                                                                      connectionID: moved.connectionID))
        let stores = await rig.createdStores()
        #expect(stores.count == 4)
        #expect(stores[0] == stores[1] && stores[1] == stores[2], "work's store survived the end and served the next sessions")
        #expect(stores[3] != stores[0], "the session's new browser is on the other profile's store")
        let reloaded = rig.scratch.map()
        #expect(reloaded.existingStoreID(for: "name:work") == stores[0], "the mapping is on disk for the next launch")
    }

    @Test("a test harness's session (OFFSTAGE_TEST_EPHEMERAL=1) stays non-persistent and leaves no entry; other values do not count")
    func testSessionsStayEphemeral() async throws {
        let rig = try Rig()
        let harness = rig.attach("e2e-a", profile: "e2e-flag", testEphemeral: "1")
        let folder = rig.attach("e2e-b", project: "/private/tmp/offstage-e2e-x/session", testEphemeral: "1")
        _ = try await rig.registry.engineSession(for: harness)
        _ = try await rig.registry.engineSession(for: folder)
        #expect(await rig.engine.createdOptions == [SessionOptions(storage: .ephemeral), SessionOptions(storage: .ephemeral)])
        #expect(rig.record("e2e-a")?.isPersistent == false)
        #expect(rig.scratch.bytes() == nil, "no store map entry was made")
        #expect(rig.lines.all == ["saved logins: a test session on profile e2e-flag keeps none (OFFSTAGE_TEST_EPHEMERAL)",
                                  "saved logins: a test session on profile session~\(folderHash("/private/tmp/offstage-e2e-x/session")) keeps none (OFFSTAGE_TEST_EPHEMERAL)"])

        let notOne = rig.attach("claude-x", profile: "work", testEphemeral: "true")
        _ = try await rig.registry.engineSession(for: notOne)
        #expect(rig.record("claude-x")?.isPersistent == true, "only 1 asks for it")
    }

    @Test("a hook moving a test helper to a new session keeps it non-persistent")
    func movedTestSession() async throws {
        let rig = try Rig()
        let hello = HelperHello(claudeSessionID: "e2e-old", claudeProjectDirectory: "/work/project", currentDirectory: "/work/project",
                                parentProcessID: 4321, helperProcessID: 5000, testEphemeral: "1")
        let attachment = rig.registry.ledger.attach(hello)
        let outcome = rig.registry.ledger.applySessionStart(
            SessionStartEvent(sessionID: "e2e-new", source: "clear", currentDirectory: "/work/project", transcriptPath: nil, ancestorPIDs: [4321]))
        #expect(outcome.outcome == .rebound)
        let caller = CallerIdentity(claudeSessionID: "e2e-new", projectDirectory: "/work/project", connectionID: attachment.connectionID)
        _ = try await rig.registry.engineSession(for: caller)
        #expect(await rig.engine.createdOptions == [SessionOptions(storage: .ephemeral)])
    }

    @Test("without a store map every browser is non-persistent, as before")
    func noMap() async throws {
        let engine = RecordingEngine()
        let registry = SessionRegistry(engine: engine, ledger: AttachmentLedger())
        let attachment = registry.ledger.attach(.fake(session: "claude-a", profile: "work"))
        _ = try await registry.engineSession(for: CallerIdentity(claudeSessionID: "claude-a", projectDirectory: "/work/project",
                                                                 connectionID: attachment.connectionID))
        #expect(await engine.createdOptions == [SessionOptions(storage: .ephemeral)])
    }

    @Test("a store map that cannot be used: the browser keeps no logins, the next reply says so once, the log says why, no path or key")
    func unusableMap() async throws {
        let rig = try Rig()
        try rig.scratch.write("not json")
        let folder = rig.attach("claude-a", project: "/users/someone/clients/acme-secret-path")
        _ = try await rig.registry.engineSession(for: folder)
        #expect(await rig.engine.createdOptions == [SessionOptions(storage: .ephemeral)])
        #expect(rig.record("claude-a")?.isPersistent == false)
        let notices = await rig.registry.takeNotices(for: folder)
        let name = try #require(rig.record("claude-a")?.profile)
        #expect(notices == ["saved logins: this session's browser on profile \"\(name)\" keeps no logins after it ends, because "
            + "profile-stores.json cannot be used: it is not a JSON object. Ask the person using this Mac to look at that file in "
            + "Offstage's state folder."])
        #expect(await rig.registry.takeNotices(for: folder).isEmpty, "said once")
        #expect(rig.lines.all == ["saved logins: a browser on profile \(name) keeps no logins, because profile-stores.json cannot be "
            + "used: it is not a JSON object"])
        for line in rig.lines.all + notices {
            #expect(!line.contains("/users/someone") && !line.contains("folder:"), "\(line)")
        }
        #expect(rig.scratch.bytes() == Data("not json".utf8), "the file was left as it was")
    }

    @Test("a dev store still overrides the profile's store")
    func devStoreOverrides() async throws {
        let rig = try Rig()
        let dev = UUID()
        let a = rig.attach("claude-a", profile: "work")
        try await rig.registry.useDevStore(dev, forClaudeSession: "claude-a")
        _ = try await rig.registry.engineSession(for: a)
        #expect(await rig.createdStores() == [dev])
        #expect(rig.scratch.bytes() == nil, "the profile's own store was not made")
    }

    @Test("forgetting a session's profile store ends the session and removes the entry; the next browser gets a new store")
    func forgetProfileStore() async throws {
        let rig = try Rig()
        let a = rig.attach("claude-a", profile: "e2e-login")
        let session = try await rig.registry.engineSession(for: a)
        let created = await rig.createdStores()
        let first = try #require(created.first ?? nil)
        #expect(try await rig.registry.forgetProfileStore(ofClaudeSession: "claude-a") == first)
        #expect(await rig.engine.unloaded == [session])
        #expect(rig.record("claude-a") == nil)
        #expect(try rig.scratch.stores().isEmpty)

        let b = rig.attach("claude-b", profile: "e2e-login")
        #expect(try await rig.registry.forgetProfileStore(ofClaudeSession: "claude-b") == nil, "no entry yet: nothing to forget")
        let c = rig.attach("claude-c", profile: "e2e-login")
        _ = try await rig.registry.engineSession(for: c)
        #expect(await rig.createdStores().last != first)
        _ = b
        await #expect(throws: SessionRegistryError.unknownSession("nobody")) {
            try await rig.registry.forgetProfileStore(ofClaudeSession: "nobody")
        }
    }
}

/// The 12 hex digits a folder profile's name ends with.
private func folderHash(_ path: String) -> String {
    String(FolderProfileName.name(for: CanonicalFolder.canonical(path)!).split(separator: "~").last!)
}

@Suite("Saved logins: the test-session variable on the wire (ofs-5mq.2)")
struct TestEphemeralWireTests {
    @Test("the hello carries OFFSTAGE_TEST_EPHEMERAL from the helper's environment under its own key, and leaves it out when unset")
    func helloCarriesVariable() throws {
        let marked = HelperHello.forCurrentProcess(environment: [HelperHello.testEphemeralVariable: "1"], profileFlag: nil)
        #expect(marked.testEphemeral == "1")
        #expect(WireMessage.encode(marked).contains(#""OFFSTAGE_TEST_EPHEMERAL":"1""#))
        let plain = HelperHello.forCurrentProcess(environment: [:], profileFlag: nil)
        #expect(plain.testEphemeral == nil && !WireMessage.encode(plain).contains("OFFSTAGE_TEST_EPHEMERAL"))
        let old = #"{"CLAUDE_CODE_SESSION_ID":"s","CLAUDE_PROJECT_DIR":"/p","cwd":"/p","helper_pid":2,"ppid":1,"reconnect":false}"#
        #expect(try JSONDecoder().decode(HelperHello.self, from: Data(old.utf8)).testEphemeral == nil, "an older helper's hello still decodes")
        #expect(ProfileRequest(marked).testEphemeral == true)
        #expect(ProfileRequest(plain).testEphemeral == nil)
        #expect(ProfileRequest(HelperHello.forCurrentProcess(environment: [HelperHello.testEphemeralVariable: "0"], profileFlag: nil))
            .testEphemeral == nil, "only 1 asks for it")
    }

    @Test("status shows saved_logins for a session with a browser: true on a profile's store, false for a test session")
    func statusShowsSavedLogins() async throws {
        let scratch = try ScratchState()
        let engine = RecordingEngine()
        let ledger = AttachmentLedger()
        let registry = SessionRegistry(engine: engine, ledger: ledger, storage: ProfileStorage(stores: scratch.map(), log: { _ in }))
        func attach(_ id: String, testEphemeral: String?) -> CallerIdentity {
            let hello = HelperHello(claudeSessionID: id, claudeProjectDirectory: "/work/p", currentDirectory: "/work/p",
                                    parentProcessID: 4000, helperProcessID: 5000, profileFlag: "work", testEphemeral: testEphemeral)
            return CallerIdentity(claudeSessionID: id, projectDirectory: "/work/p", connectionID: ledger.attach(hello).connectionID)
        }
        let kept = attach("claude-kept", testEphemeral: nil)
        let test = attach("claude-test", testEphemeral: "1")
        _ = attach("claude-idle", testEphemeral: nil)
        _ = try await registry.engineSession(for: kept)
        _ = try await registry.engineSession(for: test)
        let report = await StatusReporter(ledger: ledger, registry: nil, commands: nil).report(includeWindows: false)
        let byID = Dictionary(uniqueKeysWithValues: report.sessions.map { ($0.claudeSessionId, $0) })
        #expect(byID["claude-kept"]?.savedLogins == true)
        #expect(byID["claude-test"]?.savedLogins == false)
        #expect(byID["claude-idle"]?.savedLogins == nil, "no browser yet: nothing to say")
        let encoded = String(decoding: try JSONEncoder().encode(byID["claude-kept"]), as: UTF8.self)
        #expect(encoded.contains(#""saved_logins":true"#))
    }
}
