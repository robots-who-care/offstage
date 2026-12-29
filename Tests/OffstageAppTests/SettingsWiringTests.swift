import Foundation
import HostShell
import MCPHost
import MCPTools
import RelayWire
import OffstageEngine
import Testing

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

    @Test("the pane's profiles: valid names in the map first, then the sessions' profiles")
    func profilesConversion() {
        let listing = ProfileMapListing(state: .loaded, entries: [.init(key: "/x", profile: "Acme"), .init(key: "/y", profile: "bad name")],
                                        problems: [])
        let profiles = SettingsProfilesWiring.profiles(listing: listing, sessions: [work, site])
        #expect(profiles.map(\.storeKey) == ["name:acme", "name:work", "folder:/a/site"])
        #expect(profiles.map(\.name) == ["acme", "work", "site~3f9a2c1d5e6b"])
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
    }
}

/// A `BrowserEngine` with no browser, enough to build the registry. Nothing calls it.
private actor InertEngine: BrowserEngine {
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
}
