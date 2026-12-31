import Foundation
import HostShell
import MCPHost
import MCPTools
import RelayWire
import OffstageEngine
import OffstageIdentity
import Testing
import ToolSpill

@testable import MCPHost
@testable import Offstage

/// A private state folder for one test, never the person's own.
private func scratchState() throws -> StateDirectory {
    let base = FileManager.default.temporaryDirectory.appending(path: "offstage-settings-wiring-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
    let state = StateDirectory(root: base.appending(path: "Offstage", directoryHint: .isDirectory))
    try state.prepare()
    return state
}

/// The app's side of the Settings window (ofs-ml8.19): the stored switches as the registry's policy provider, and the
/// Profiles pane's source over the profile map.
@MainActor
@Suite("Settings wiring in the app (ofs-ml8.19)")
struct SettingsWiringTests {
    private let work = ResolvedProfile(name: "work", source: .map, identity: .named("work"))
    private let site = ResolvedProfile(name: "site~3f9a2c1d5e6b", source: .folder, identity: .folder(key: "/a/site"))
    private let otherSite = ResolvedProfile(name: "site~3f9a2c1d5e6b", source: .folder, identity: .folder(key: "/b/site"))

    @Test("every profile allows evaluate by default, and a refusal names the Settings pane")
    func defaultPolicy() throws {
        let policies = StoredProfilePolicies(settings: SettingsStore(stateDirectory: try scratchState()))
        #expect(policies.policy(for: work) == ProfilePolicy(allowsEvaluate: true, settingsPlace: "Offstage Settings, Profiles, work"))
        #expect(policies.policy(for: site).allowsEvaluate)
    }

    @Test("a switch changed in the store applies at the next read, keyed by identity, not by name")
    func switchAppliesAtNextRead() throws {
        let settings = SettingsStore(stateDirectory: try scratchState())
        let policies = StoredProfilePolicies(settings: settings)
        try settings.update { $0.profiles[site.identity.storeKey] = ProfileToolSettings(name: site.name, allowsEvaluate: false) }
        #expect(!policies.policy(for: site).allowsEvaluate)
        #expect(policies.policy(for: otherSite).allowsEvaluate, "another folder whose name happens to match keeps its own switch")
        #expect(policies.policy(for: work).allowsEvaluate)
        try settings.update { $0.profiles[site.identity.storeKey]?.allowsEvaluate = true }
        #expect(policies.policy(for: site).allowsEvaluate)
    }

    @Test("a profile's savedLogins setting reaches the policy, keyed by identity; unreadable settings keep none (ofs-5mq.3)")
    func savedLoginsSetting() throws {
        let state = try scratchState()
        let settings = SettingsStore(stateDirectory: state)
        let policies = StoredProfilePolicies(settings: settings)
        #expect(policies.policy(for: site).keepsSavedLogins && !policies.policy(for: site).keepsNoSavedLogins)
        try settings.update { $0.profiles[site.identity.storeKey] = ProfileToolSettings(name: site.name, keepsSavedLogins: false) }
        #expect(policies.policy(for: site).keepsNoSavedLogins)
        #expect(!policies.policy(for: otherSite).keepsNoSavedLogins, "another folder whose name happens to match keeps its own")

        try state.write(Data("not json".utf8), named: SettingsStore.fileName)
        let unreadable = StoredProfilePolicies(settings: SettingsStore(stateDirectory: state))
        #expect(unreadable.policy(for: work).keepsNoSavedLogins, "a profile set to keep none can't be told apart, so none is kept")
    }

    /// The refusal every switched tool gets while settings.json can't be used, whatever the profile.
    private func expectRefusesEverySwitchedTool(_ policies: StoredProfilePolicies, problem words: String,
                                                sourceLocation: SourceLocation = #_sourceLocation) {
        for profile in [work, site, otherSite] {
            let policy = policies.policy(for: profile)
            #expect(policy.unreadableSettings?.place == "Offstage Settings, General", sourceLocation: sourceLocation)
            #expect(policy.unreadableSettings?.problem.contains(words) == true,
                    "\(policy.unreadableSettings?.problem ?? "no problem")", sourceLocation: sourceLocation)
            for toolSwitch in ProfileToolSwitch.allCases {
                #expect(!policy.allows(toolSwitch), "\(toolSwitch) allowed for \(profile.name)", sourceLocation: sourceLocation)
                guard case .settingsUnreadable(toolSwitch, let problem, "Offstage Settings, General")? =
                        policy.refusal(for: toolSwitch, profile: profile.name) else {
                    Issue.record("\(toolSwitch) for \(profile.name): \(String(describing: policy.refusal(for: toolSwitch, profile: profile.name)))",
                                 sourceLocation: sourceLocation)
                    continue
                }
                #expect(problem.contains(words), sourceLocation: sourceLocation)
            }
        }
    }

    @Test("while settings.json can't be used, every switched tool is refused for every profile, naming the problem and the General pane (ofs-dc5)")
    func unusableFileRefuses() throws {
        #expect(ProfileToolSwitch.allCases.map(\.tool) == [.evaluate], "the switch list changed: check the Profiles pane and this test")
        for (contents, words) in [("not json", "not a JSON object"), (#"{"version": 2, "profiles": {}}"#, #""version" is not 1"#),
                                  (#"["version", 1]"#, "not a JSON object")] {
            let state = try scratchState()
            try state.write(Data(contents.utf8), named: SettingsStore.fileName)
            expectRefusesEverySwitchedTool(StoredProfilePolicies(settings: SettingsStore(stateDirectory: state)), problem: words)
        }

        // A file that exists but cannot be opened.
        let state = try scratchState()
        try state.write(Data(#"{"version": 1}"#.utf8), named: SettingsStore.fileName)
        let file = state.root.appending(path: SettingsStore.fileName).path
        #expect(chmod(file, 0) == 0)
        defer { chmod(file, 0o600) }
        expectRefusesEverySwitchedTool(StoredProfilePolicies(settings: SettingsStore(stateDirectory: state)), problem: "cannot be read")

        // A dangling symbolic link: something is there, so it is not the first run (stat-based checks read it as missing).
        let linked = try scratchState()
        let link = linked.root.appending(path: SettingsStore.fileName).path
        #expect(symlink(linked.root.appending(path: "gone.json").path, link) == 0)
        expectRefusesEverySwitchedTool(StoredProfilePolicies(settings: SettingsStore(stateDirectory: linked)), problem: "cannot be read")
    }

    @Test("a missing settings.json is the first run, not a problem: the defaults allow every switched tool, and nothing is written")
    func missingFileAllows() throws {
        let settings = SettingsStore(stateDirectory: try scratchState())
        let policies = StoredProfilePolicies(settings: settings)
        for profile in [work, site] {
            let policy = policies.policy(for: profile)
            #expect(policy.unreadableSettings == nil)
            for toolSwitch in ProfileToolSwitch.allCases {
                #expect(policy.allows(toolSwitch) && policy.refusal(for: toolSwitch, profile: profile.name) == nil)
            }
        }
        #expect(!FileManager.default.fileExists(atPath: settings.fileURL.path))
    }

    @Test("a file fixed by hand applies at the next call, its switches with it; one removed while broken gives the defaults")
    func fixedFileAllowsAgain() throws {
        let state = try scratchState()
        let settings = SettingsStore(stateDirectory: state)
        let policies = StoredProfilePolicies(settings: settings)
        try state.write(Data("{\"version\": 1,".utf8), named: SettingsStore.fileName)
        expectRefusesEverySwitchedTool(policies, problem: "not a JSON object")

        try state.write(Data(#"{"version": 1, "profiles": {"name:work": {"name": "work", "tools": {"evaluate": false}}}}"#.utf8),
                        named: SettingsStore.fileName)
        #expect(policies.policy(for: site).unreadableSettings == nil)
        #expect(policies.policy(for: site).allows(.evaluate), "the fixed file applies at the next call")
        #expect(policies.policy(for: work).refusal(for: .evaluate, profile: "work")
                == .evaluateOff(profile: "work", settingsPlace: "Offstage Settings, Profiles, work"), "and so do its switches")
        #expect(settings.problem == nil)

        // Once read, the file is kept in memory as before: the app is its only writer.
        try state.write(Data("broken".utf8), named: SettingsStore.fileName)
        #expect(policies.policy(for: site).allows(.evaluate))

        // A store that meets the broken file, then sees it removed.
        let removed = StoredProfilePolicies(settings: SettingsStore(stateDirectory: state))
        expectRefusesEverySwitchedTool(removed, problem: "not a JSON object")
        try FileManager.default.removeItem(at: settings.fileURL)
        #expect(removed.policy(for: work).allows(.evaluate) && removed.policy(for: work).unreadableSettings == nil)
    }

    @Test("the pane's map: entries and problems as listed; a malformed file is locked with the reason")
    func mapConversion() {
        let loaded = ProfileMapListing(state: .loaded, entries: [.init(key: "~/a", profile: "a"), .init(key: "/b", profile: nil)],
                                       problems: ["one problem"])
        #expect(SettingsProfilesWiring.map(loaded) == SettingsProfiles.Map(
            rows: [.init(folder: "~/a", profile: "a"), .init(folder: "/b", profile: nil)], problems: ["one problem"]))
        let malformed = SettingsProfilesWiring.map(ProfileMapListing(state: .malformed(reason: "its \"version\" is not 1"), entries: [], problems: []))
        #expect(malformed.rows.isEmpty)
        #expect(malformed.lockedReason?.contains("its \"version\" is not 1") == true)
        #expect(SettingsProfilesWiring.map(nil).lockedReason != nil)
    }

    @Test("the pane's profiles: valid names in the map first, then the sessions' profiles, marked as used by a session")
    func profilesConversion() {
        let listing = ProfileMapListing(state: .loaded, entries: [.init(key: "/x", profile: "Acme"), .init(key: "/y", profile: "bad name")],
                                        problems: [])
        let profiles = SettingsProfilesWiring.profiles(listing: listing, sessions: [work, site])
        #expect(profiles.map(\.storeKey) == ["name:acme", "name:work", "folder:/a/site"])
        #expect(profiles.map(\.name) == ["acme", "work", "site~3f9a2c1d5e6b"])
        #expect(profiles.map(\.isUsedBySession) == [false, true, true], "a rename leaves a session's profile its switches (ofs-m15)")
    }

    @Test("the source writes profiles.json in the state folder, keeping its other keys, and the selector reads it")
    func sourceWritesMap() throws {
        let state = try scratchState()
        let mapURL = state.root.appending(path: ProfileSelector.mapFileName)
        try state.write(Data(#"{"version": 1, "note": "kept", "folders": {"/old": "old"}}"#.utf8), named: ProfileSelector.mapFileName)
        let selector = ProfileSelector(mapFile: mapURL, homeDirectory: "/private/var/empty/someone")
        var sessions: [ResolvedProfile] = []
        let source = SettingsProfilesWiring.source(selector: selector, sessionProfiles: { sessions }, stateDirectory: state)
        #expect(source.map().rows == [.init(folder: "/old", profile: "old")])
        try source.saveMap([.init(folder: "/srv/work", profile: "work")])
        let written = try #require(try JSONSerialization.jsonObject(with: Data(contentsOf: mapURL)) as? [String: Any])
        #expect(written["note"] as? String == "kept")
        #expect(written["folders"] as? [String: String] == ["/srv/work": "work"])
        var status = stat()
        #expect(stat(mapURL.path, &status) == 0 && status.st_mode & 0o777 == 0o600)
        #expect(source.map().rows == [.init(folder: "/srv/work", profile: "work")])
        #expect(source.profiles().map(\.name) == ["work"])
        sessions = [site]
        #expect(source.profiles().map(\.name) == ["work", "site~3f9a2c1d5e6b"], "the sessions' profiles are read each time")
        #expect(source.validateName("Work") == "work" && source.validateName("not valid!") == nil)
        #expect(source.storeKey("work") == ProfileIdentity.named("work").storeKey && source.storeKey("work") == work.identity.storeKey,
                "a named profile's switches are found by the identity the policy provider reads (ofs-m15)")
    }

    @Test("the source reads and moves saved logins in the tool host's store map, which the registry reads for the next browser (ofs-5mq.2)")
    func sourceMovesSavedLogins() async throws {
        let state = try scratchState()
        let selector = ProfileSelector(mapFile: state.root.appending(path: ProfileSelector.mapFileName), homeDirectory: "/private/var/empty/someone")
        let stores = ToolHost.storeMap(in: state)
        let site = try stores.storeID(for: ProfileIdentity.named("site").storeKey)
        let source = SettingsProfilesWiring.source(selector: selector, sessionProfiles: { [] }, stateDirectory: state, stores: stores)
        #expect(source.savedStore(source.storeKey("site")) == site)
        #expect(source.savedStore(source.storeKey("work")) == nil)
        try source.setSavedStores([source.storeKey("work"): site, source.storeKey("site"): nil])
        #expect(ToolHost.storeMap(in: state).existingStoreID(for: ProfileIdentity.named("work").storeKey) == site)
        #expect(ToolHost.storeMap(in: state).existingStoreID(for: ProfileIdentity.named("site").storeKey) == nil)
        var status = stat()
        #expect(stat(state.root.appending(path: ProfileStoreMap.fileName).path, &status) == 0 && status.st_mode & 0o777 == 0o600)

        let without = SettingsProfilesWiring.source(selector: selector, sessionProfiles: { [] }, stateDirectory: state)
        #expect(without.savedStore(source.storeKey("work")) == nil, "a run without a store map shows no saved logins")
        try without.setSavedStores([source.storeKey("other"): UUID()])
        #expect(ToolHost.storeMap(in: state).existingStoreID(for: ProfileIdentity.named("other").storeKey) == nil)
    }
}

/// The store map of the registry `ToolHost` builds (ofs-5mq.2): in the tool host's state folder, read for each browser.
@MainActor
@Suite("The tool host's saved logins (ofs-5mq.2)")
struct ToolHostStoreWiringTests {
    @Test("the registry ToolHost builds gives a session on a profile that profile's store from profile-stores.json in its state folder")
    func registryUsesStoreMap() async throws {
        let state = try scratchState()
        let engine = OptionsRecorder()
        let toolHost = ToolHost(engine: engine, stateDirectory: state, settings: SettingsStore(stateDirectory: state))
        let hello = HelperHello(
            claudeSessionID: "claude-store", claudeProjectDirectory: "/work/p", currentDirectory: "/work/p", parentProcessID: 4000,
            helperProcessID: 5000, isReconnect: false, profileFlag: "work", profileEnvironment: nil)
        let attachment = toolHost.registry.ledger.attach(hello)
        let caller = CallerIdentity(claudeSessionID: "claude-store", projectDirectory: "/work/p", connectionID: attachment.connectionID)
        _ = try await toolHost.registry.engineSession(for: caller)
        let saved = try #require(toolHost.stores.existingStoreID(for: ProfileIdentity.named("work").storeKey))
        #expect(await engine.options == [SessionOptions(storage: .persistent(profile: saved))])
        #expect(FileManager.default.fileExists(atPath: state.root.appending(path: ProfileStoreMap.fileName).path))
    }

    @Test("the registry ToolHost builds records each store before it opens, in data-stores.json in its state folder (ofs-5mq.3)")
    func registryRecordsStores() async throws {
        let state = try scratchState()
        let toolHost = ToolHost(engine: OptionsRecorder(), stateDirectory: state, settings: SettingsStore(stateDirectory: state))
        let hello = HelperHello(
            claudeSessionID: "claude-record", claudeProjectDirectory: "/work/p", currentDirectory: "/work/p", parentProcessID: 4000,
            helperProcessID: 5000, isReconnect: false, profileFlag: "work", profileEnvironment: nil)
        let attachment = toolHost.registry.ledger.attach(hello)
        let caller = CallerIdentity(claudeSessionID: "claude-record", projectDirectory: "/work/p", connectionID: attachment.connectionID)
        _ = try await toolHost.registry.engineSession(for: caller)
        let saved = try #require(toolHost.stores.existingStoreID(for: ProfileIdentity.named("work").storeKey))
        #expect(try toolHost.storeRecord.entries()[saved]?.purpose == .profile)
        #expect(toolHost.storeRecord.isInUse(saved))
        #expect(FileManager.default.fileExists(atPath: state.root.appending(path: DataStoreRecord.fileName).path))
    }

    @Test("the launch sweep is built only for Offstage's bundle, over its WebKit folders under the home passed in (ofs-5mq.3)")
    func sweepRoots() throws {
        let state = try scratchState()
        let home = state.root.deletingLastPathComponent().appending(path: "home", directoryHint: .isDirectory)
        let record = DataStoreRecord(stateDirectory: state)
        let stores = ToolHost.storeMap(in: state)
        let quiet: @Sendable (String) -> Void = { _ in }
        let other = ToolHost.storeSweep(state: state, record: record, stores: stores, home: home, bundleIdentifier: "com.example.other", log: quiet)
        let none = ToolHost.storeSweep(state: state, record: record, stores: stores, home: home, bundleIdentifier: nil, log: quiet)
        #expect(other == nil && none == nil)
        let offstage = ToolHost.storeSweep(state: state, record: record, stores: stores, home: home,
                                           bundleIdentifier: OffstageIdentity.bundleIdentifier, log: quiet)
        let sweep = try #require(offstage)
        #expect(sweep.roots.data.path.hasPrefix(home.path + "/Library/WebKit/"))
        #expect(sweep.roots.caches.path.hasPrefix(home.path + "/Library/Caches/"))
        let report = sweep.run()
        #expect(report.skipped == nil && report.moved.isEmpty && report.unrecognized.isEmpty, "the scratch home has no stores: \(report)")
        #expect(!FileManager.default.fileExists(atPath: home.path), "the sweep made nothing in the home folder")
    }
}

/// An engine that records the options of the sessions it is asked to create, and does nothing else.
private actor OptionsRecorder: BrowserEngine, SessionAudioControl, SessionHostingControl {
    private(set) var options: [SessionOptions] = []
    private func unused() -> EngineError { .capabilityUnavailable("the recorder has no browser") }
    func setAudioMuted(_ isMuted: Bool, for session: SessionID) async throws(EngineError) { throw unused() }
    func isAudioMuted(of session: SessionID) async throws(EngineError) -> Bool { throw unused() }
    func silenceDiagnostics(of session: SessionID) async throws(EngineError) -> SilenceDiagnostics { throw unused() }
    func setHostingMode(_ mode: HostingMode, for session: SessionID) async throws(EngineError) { throw unused() }
    func hostingMode(of session: SessionID) async throws(EngineError) -> HostingMode { throw unused() }
    func createSession(_ options: SessionOptions) async throws(EngineError) -> SessionID {
        self.options.append(options)
        return SessionID(UUID().uuidString)
    }
    func openTab(in session: SessionID) async throws(EngineError) -> TabID { throw unused() }
    func closeTab(_ tab: TabID) async throws(EngineError) { throw unused() }
    func tabs(in session: SessionID) async throws(EngineError) -> [TabSummary] { [] }
    func navigate(_ tab: TabID, to target: NavigationTarget, timeout: Duration) async throws(EngineError) -> NavigationOutcome { throw unused() }
    func read(_ tab: TabID, as mode: ReadMode, timeout: Duration) async throws(EngineError) -> OffstageEngine.PageContent { throw unused() }
    func perform(_ action: PageAction, in tab: TabID, timeout: Duration) async throws(EngineError) -> ActionOutcome { throw unused() }
    func evaluate(_ script: String, arguments: [String: ScriptValue], world: ScriptWorld, in tab: TabID,
                  timeout: Duration) async throws(EngineError) -> ScriptValue { throw unused() }
    func fillLock(blocking tab: TabID) async throws(EngineError) -> FillLock? { nil }
    func screenshot(_ target: ScreenshotTarget, in tab: TabID, timeout: Duration) async throws(EngineError) -> Screenshot { throw unused() }
    func exportState(of session: SessionID) async throws(EngineError) -> SessionState { throw unused() }
    func importState(_ state: SessionState, into session: SessionID, timeout: Duration) async throws(EngineError) { throw unused() }
    func unload(_ session: SessionID, depth: UnloadDepth) async throws(EngineError) {}
    func flushPersistentState(timeout: Duration) async -> PersistentStateFlush {
        PersistentStateFlush(method: .nothingToWrite, stores: 0, elapsed: .zero)
    }
    func events(for session: SessionID) async throws(EngineError) -> AsyncStream<EngineEvent> { AsyncStream { $0.finish() } }
    func takePageNotices(in session: SessionID) async throws(EngineError) -> PageNotices { throw unused() }
    func answeringDialogs<Value: Sendable>(
        _ preAnswer: DialogPreAnswer, in tab: TabID, during body: @Sendable () async throws(EngineError) -> Value
    ) async throws(EngineError) -> Value { try await body() }
}

/// The spill folders of the registry `ToolHost` builds (ofs-3jg.22): its pruner works in the tool host's state folder.
@MainActor
@Suite("The tool host's spill pruning (ofs-3jg.22)")
struct ToolHostSpillWiringTests {
    @Test("the registry ToolHost builds deletes an ended session's spill folder, and its pruner ages out the same folder")
    func registryPrunesSpill() async throws {
        let state = try scratchState()
        let toolHost = ToolHost(engine: InertEngine(), stateDirectory: state, settings: SettingsStore(stateDirectory: state))
        let registry = toolHost.registry
        let hello = HelperHello(
            claudeSessionID: "claude-spill", claudeProjectDirectory: "/work/p", currentDirectory: "/work/p", parentProcessID: 4000,
            helperProcessID: 5000, isReconnect: false, profileFlag: nil, profileEnvironment: nil)
        _ = registry.ledger.attach(hello)
        let store = StateSpillStore(state: state)
        let ended = try store.spill("page text", session: "claude-spill", label: "read")
        let old = try store.spill("page text", session: "claude-gone", label: "read")
        try FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(-8 * 86_400)], ofItemAtPath: old.path)

        await registry.end(claudeSessionID: "claude-spill")
        #expect(!FileManager.default.fileExists(atPath: URL(fileURLWithPath: ended.path).deletingLastPathComponent().path))

        let report = toolHost.spillPruner.ageOut(activeKeys: { registry.activeSpillKeys() })
        #expect(report.removedFiles == 1 && report.removedFolders == 1)
        #expect(!FileManager.default.fileExists(atPath: old.path))
    }
}

/// A `BrowserEngine` with no browser, enough to build the registry and the tool host. Nothing calls it.
private actor InertEngine: BrowserEngine, SessionAudioControl, SessionHostingControl {
    func setAudioMuted(_ isMuted: Bool, for session: SessionID) async throws(EngineError) { throw unused() }
    func isAudioMuted(of session: SessionID) async throws(EngineError) -> Bool { throw unused() }
    func silenceDiagnostics(of session: SessionID) async throws(EngineError) -> SilenceDiagnostics { throw unused() }
    func setHostingMode(_ mode: HostingMode, for session: SessionID) async throws(EngineError) { throw unused() }
    func hostingMode(of session: SessionID) async throws(EngineError) -> HostingMode { throw unused() }
    private func unused() -> EngineError { .capabilityUnavailable("the inert engine has no browser") }
    func createSession(_ options: SessionOptions) async throws(EngineError) -> SessionID { throw unused() }
    func openTab(in session: SessionID) async throws(EngineError) -> TabID { throw unused() }
    func closeTab(_ tab: TabID) async throws(EngineError) { throw unused() }
    func tabs(in session: SessionID) async throws(EngineError) -> [TabSummary] { throw unused() }
    func navigate(_ tab: TabID, to target: NavigationTarget, timeout: Duration) async throws(EngineError) -> NavigationOutcome { throw unused() }
    func read(_ tab: TabID, as mode: ReadMode, timeout: Duration) async throws(EngineError) -> OffstageEngine.PageContent { throw unused() }
    func perform(_ action: PageAction, in tab: TabID, timeout: Duration) async throws(EngineError) -> ActionOutcome { throw unused() }
    func evaluate(_ script: String, arguments: [String: ScriptValue], world: ScriptWorld, in tab: TabID,
                  timeout: Duration) async throws(EngineError) -> ScriptValue { throw unused() }
    func fillLock(blocking tab: TabID) async throws(EngineError) -> FillLock? { nil }
    func screenshot(_ target: ScreenshotTarget, in tab: TabID, timeout: Duration) async throws(EngineError) -> Screenshot { throw unused() }
    func exportState(of session: SessionID) async throws(EngineError) -> SessionState { throw unused() }
    func importState(_ state: SessionState, into session: SessionID, timeout: Duration) async throws(EngineError) { throw unused() }
    func unload(_ session: SessionID, depth: UnloadDepth) async throws(EngineError) { throw unused() }
    func flushPersistentState(timeout: Duration) async -> PersistentStateFlush {
        PersistentStateFlush(method: .nothingToWrite, stores: 0, elapsed: .zero)
    }
    func events(for session: SessionID) async throws(EngineError) -> AsyncStream<EngineEvent> { throw unused() }
    func takePageNotices(in session: SessionID) async throws(EngineError) -> PageNotices { throw unused() }
    func answeringDialogs<Value: Sendable>(
        _ preAnswer: DialogPreAnswer, in tab: TabID, during body: @Sendable () async throws(EngineError) -> Value
    ) async throws(EngineError) -> Value { try await body() }
}

@MainActor
@Suite("The tool host's registry follows the stored settings (ofs-ml8.19)")
struct ToolHostSettingsWiringTests {
    @Test("the registry ToolHost builds reads the store for the profile switch on each call and the keep time at each detach")
    func registryFollowsStore() async throws {
        let state = try scratchState()
        let settings = SettingsStore(stateDirectory: state)
        let selector = ProfileSelector(mapFile: state.root.appending(path: ProfileSelector.mapFileName))
        let registry = ToolHost.makeRegistry(engine: InertEngine(), profiles: selector, settings: settings, sessionNamed: {})
        let hello = HelperHello(
            claudeSessionID: "claude-wiring", claudeProjectDirectory: "/work/p", currentDirectory: "/work/p", parentProcessID: 4000,
            helperProcessID: 5000, isReconnect: false, profileFlag: "work", profileEnvironment: nil)
        let attachment = registry.ledger.attach(hello)
        let caller = CallerIdentity(claudeSessionID: "claude-wiring", projectDirectory: "/work/p", connectionID: attachment.connectionID)

        #expect(try await registry.profilePolicy(for: caller).policy.allowsEvaluate)
        try settings.update { $0.profiles[ProfileIdentity.named("work").storeKey] = ProfileToolSettings(name: "work", allowsEvaluate: false) }
        let off = try await registry.profilePolicy(for: caller)
        #expect(!off.policy.allowsEvaluate)
        #expect(off.policy.settingsPlace == StoredProfilePolicies.settingsPlace(for: "work"))

        #expect(registry.ledger.detachedRetention() == DetachedKeep.standard.seconds)
        try settings.update { $0.detachedKeep = .eightHours }
        #expect(registry.ledger.detachedRetention() == 28_800)
    }

    @Test("evaluate through the registry ToolHost builds: refused while settings.json can't be used, nothing run; runs once it is fixed")
    func evaluateRefusedWhileUnusable() async throws {
        let state = try scratchState()
        try state.write(Data("not json".utf8), named: SettingsStore.fileName)
        let settings = SettingsStore(stateDirectory: state)
        let selector = ProfileSelector(mapFile: state.root.appending(path: ProfileSelector.mapFileName))
        let registry = ToolHost.makeRegistry(engine: InertEngine(), profiles: selector, settings: settings, sessionNamed: {})
        let hello = HelperHello(
            claudeSessionID: "claude-unusable", claudeProjectDirectory: "/work/p", currentDirectory: "/work/p", parentProcessID: 4000,
            helperProcessID: 5000, isReconnect: false, profileFlag: "work", profileEnvironment: nil)
        let attachment = registry.ledger.attach(hello)
        let caller = CallerIdentity(claudeSessionID: "claude-unusable", projectDirectory: "/work/p", connectionID: attachment.connectionID)
        let evaluate = EvaluateTool(engine: InertEngine(), tabs: registry, policies: registry)
        let call = ToolCall(tool: .evaluate, arguments: ["script": "return 1"], caller: caller)

        do {
            _ = try await evaluate.run(call)
            Issue.record("evaluate ran while settings.json could not be used")
        } catch let refusal as ProfilePolicyRefusal {
            #expect(refusal == .settingsUnreadable(.evaluate, problem: "settings.json is not a JSON object", place: "Offstage Settings, General"))
            #expect(refusal.description.hasPrefix(
                "evaluate is refused for every profile while Offstage's settings can't be read (settings.json is not a JSON object)"))
            #expect(refusal.description.contains("Offstage Settings, General shows the problem"))
        }

        try state.write(Data(#"{"version": 1}"#.utf8), named: SettingsStore.fileName)
        // Past the policy, the call reaches the tab, which the inert engine cannot open: the switch let it through.
        await #expect(throws: EngineError.self) { _ = try await evaluate.run(call) }
        #expect(try await registry.profilePolicy(for: caller).policy == ProfilePolicy(settingsPlace: "Offstage Settings, Profiles, work"))
    }
}
