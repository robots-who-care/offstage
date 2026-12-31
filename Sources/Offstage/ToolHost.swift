import Credentials
import Foundation
import HostShell
import MCPHost
import MCPTools
import OffstageEngine
import ToolSpill
import WebKitEngine

/// The product's tool stack: one engine, the session registry over it, and the handler that runs
/// every `tools/call` through the response contract, a steps call's steps included.
///
/// The engine is asked for everything the host will need of it: pages, session audio (every
/// session starts muted) and hosting (hidden unless a tool asks for live). `AppController` builds
/// one and hands the registry and handler to the MCP service.
@MainActor
struct ToolHost {
    let registry: SessionRegistry
    let handler: any ToolHandling
    /// Chooses each session's profile, from the state folder's profile map among others; the Settings window's Profiles
    /// pane lists and edits the map through it.
    let profiles: ProfileSelector
    /// Each profile's saved logins: its persistent store's identifier, in the state folder's `profile-stores.json`
    /// (ofs-5mq.2). The registry reads it when a browser is created; the Profiles pane moves an entry when it renames a
    /// profile.
    let stores: ProfileStoreMap
    /// The record of the persistent stores Offstage opens (`data-stores.json`, ofs-5mq.3): the registry notes each store
    /// before the engine opens it, and the launch's store sweep moves only stores listed there.
    let storeRecord: DataStoreRecord
    /// Deletes spilled output: the registry calls it when a session ends for good or a connection ends, and the app adds
    /// its launch age-out to the shell's state folder check.
    let spillPruner: StateSpillPruner

    /// - Parameters:
    ///   - engine: The browser engine; `WebKitEngine` in the app.
    ///   - stateDirectory: Where oversized tool output is spilled (`spill/<session>/`, deleted when its session ends for
    ///     good), where the profile map lives (`profiles.json`, ofs-5mq.1), and where each profile's store identifier is
    ///     kept (`profile-stores.json`, ofs-5mq.2; created by the first browser that needs it, 0600).
    ///   - settings: The Settings window's stored settings (ofs-ml8.19): the per-profile tool switches, read on every call,
    ///     and the keep time for detached sessions, read at each detach. A change applies without a restart.
    ///   - pause: The person's pause of every session (ofs-ml8.13): while it is on, every action call is refused before it
    ///     reaches the session gate or a page, and a running steps call stops before its next step.
    ///   - reveals: The sessions the person has open in a reveal window (ofs-ml8.3): while one is, its action calls are
    ///     refused ("human active") before they reach the session gate or a page; reads still work.
    ///   - credentials: The credential provider sign_in fills from (ofs-57v.8): the app's, which registers every password it
    ///     resolves for redaction (`AppCredentials.provider`). Without one, sign_in is not implemented.
    ///   - approvals: The person's approvals (ofs-ml8.8): sign_in and fill_totp ask before a login's first fill in each
    ///     Claude session, and a session that ends forgets its allows.
    ///   - sessionNamed: Called (off the main actor) when a session gets a new name, so the menu
    ///     can show it at once.
    init(
        engine: any BrowserEngine & SessionAudioControl & SessionHostingControl, stateDirectory: StateDirectory,
        settings: SettingsStore, pause: SessionPause = SessionPause(), reveals: SessionReveals = SessionReveals(),
        credentials: (any CredentialProvider)? = nil, approvals: PersonApprovals = PersonApprovals(),
        sessionNamed: @escaping @Sendable () -> Void = {}
    ) {
        // Each session's profile is chosen when its helper attaches: --profile, OFFSTAGE_PROFILE, the state folder's
        // profile map, else the project folder's own.
        let profiles = ProfileSelector(mapFile: stateDirectory.root.appending(path: ProfileSelector.mapFileName))
        // Each profile's browsers share its one persistent store (ofs-5mq.2), found through this map.
        let stores = Self.storeMap(in: stateDirectory)
        let storeRecord = DataStoreRecord(stateDirectory: stateDirectory)
        let spillPruner = StateSpillPruner(state: stateDirectory, log: { HostLog.host.info("\($0, privacy: .public)") })
        let registry = Self.makeRegistry(engine: engine, profiles: profiles, settings: settings, stores: stores,
                                         storeRecord: storeRecord, spill: spillPruner,
                                         sessionNamed: sessionNamed, sessionEnded: { approvals.endSession($0) })
        let contract = ResponseContract(spillStore: StateSpillStore(state: stateDirectory))
        self.registry = registry
        self.profiles = profiles
        self.stores = stores
        self.storeRecord = storeRecord
        self.spillPruner = spillPruner
        // The steps tool (ofs-5uz.10) runs each step through the handler every other call goes to.
        // A file the session downloaded can go back out through the upload tool (ofs-xqd.6, ofs-xqd.7).
        let router = ToolRouter.standard(engine: engine, tabs: registry, credentials: credentials, approvals: approvals,
                                         redaction: contract.redaction,
                                         extraUploadRoots: Self.uploadRoots(downloadsRoot: stateDirectory.downloadsRoot))
        handler = StepsToolHandler(around: ContractToolHandler(runner: router,
                                                               contract: contract, gate: registry, pause: pause,
                                                               reveals: reveals))
    }

    /// The registry the product runs, wired to the stored settings: the per-profile policy answers from the store on
    /// every call and the keep time is read at each detach; `spill` deletes a session's spill folder when it ends for
    /// good. A function of its own so a test can build it over a stand-in engine and a scratch store, and so `init`
    /// cannot drift from what the test checks.
    static func makeRegistry(
        engine: any BrowserEngine, profiles: ProfileSelector, settings: SettingsStore, stores: ProfileStoreMap? = nil,
        storeRecord: DataStoreRecord? = nil, spill: (any SpillPruning)? = nil, sessionNamed: @escaping @Sendable () -> Void,
        sessionEnded: @escaping @Sendable (String) -> Void = { _ in }
    ) -> SessionRegistry {
        SessionRegistry(
            engine: engine, policies: StoredProfilePolicies(settings: settings), profiles: profiles,
            storage: ProfileStorage(stores: stores, record: storeRecord.map(RecordedDataStores.init)),
            detachedRetention: { settings.detachedKeepSeconds }, spill: spill, sessionNamed: sessionNamed, sessionEnded: sessionEnded)
    }

    /// The extra folder a session's uploads may come from: that session's own downloads folder, the one the engine saves its
    /// downloads in (`DownloadPolicy.sessionFolder`), never the downloads root or another session's folder, which may hold
    /// a statement saved from another profile's logged-in page.
    nonisolated static func uploadRoots(downloadsRoot: URL) -> @Sendable (SessionID) -> [String] {
        { session in [DownloadPolicy.sessionFolder(in: downloadsRoot, for: session).path] }
    }

    /// The store sweep the app runs once per launch (ofs-5mq.3), over Offstage's own WebKit folders, or nil when this
    /// process is not Offstage's bundle (`StoreSweep.Roots.app`). It moves nothing a profile names, nothing the record does
    /// not list, nothing opened in this process and nothing changed in the last day. The home folder and bundle identifier
    /// have no defaults: only the app passes the real ones, so a test cannot reach the person's folders by leaving them out.
    nonisolated static func storeSweep(state: StateDirectory, record: DataStoreRecord, stores: ProfileStoreMap,
                                       home: URL, bundleIdentifier: String?,
                                       log: @escaping @Sendable (String) -> Void) -> StoreSweep? {
        guard let roots = StoreSweep.Roots.app(home: home, bundleIdentifier: bundleIdentifier) else { return nil }
        return StoreSweep(roots: roots, state: state, record: record, profileStores: { try stores.allStoreIDs() }, log: log)
    }

    /// The state folder's store map, written as every state file is (0600, renamed into place).
    static func storeMap(in stateDirectory: StateDirectory) -> ProfileStoreMap {
        ProfileStoreMap(file: stateDirectory.root.appending(path: ProfileStoreMap.fileName)) { data in
            try stateDirectory.write(data, named: ProfileStoreMap.fileName)
        }
    }
}

/// The registry's view of the record of Offstage's own stores (ofs-5mq.3).
struct RecordedDataStores: DataStoreRecording {
    let record: DataStoreRecord

    func willOpen(_ store: UUID, purpose: DataStorePurpose) throws {
        try record.willOpen(store, purpose: purpose == .dev ? .dev : .profile)
    }

    func released(_ store: UUID) throws {
        try record.released(store)
    }
}
