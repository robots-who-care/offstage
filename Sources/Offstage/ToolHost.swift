import HostShell
import MCPHost
import MCPTools
import OffstageEngine
import ToolSpill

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
    /// Deletes spilled output: the registry calls it when a session ends for good or a connection ends, and the app adds
    /// its launch age-out to the shell's state folder check.
    let spillPruner: StateSpillPruner

    /// - Parameters:
    ///   - engine: The browser engine; `WebKitEngine` in the app.
    ///   - stateDirectory: Where oversized tool output is spilled (`spill/<session>/`, deleted when its session ends for
    ///     good), and where the profile map lives (`profiles.json`, ofs-5mq.1).
    ///   - settings: The Settings window's stored settings (ofs-ml8.19): the per-profile tool switches, read on every call,
    ///     and the keep time for detached sessions, read at each detach. A change applies without a restart.
    ///   - pause: The person's pause of every session (ofs-ml8.13): while it is on, every action call is refused before it
    ///     reaches the session gate or a page, and a running steps call stops before its next step.
    ///   - reveals: The sessions the person has open in a reveal window (ofs-ml8.3): while one is, its action calls are
    ///     refused ("human active") before they reach the session gate or a page; reads still work.
    ///   - sessionNamed: Called (off the main actor) when a session gets a new name, so the menu
    ///     can show it at once.
    init(
        engine: any BrowserEngine & SessionAudioControl & SessionHostingControl, stateDirectory: StateDirectory,
        settings: SettingsStore, pause: SessionPause = SessionPause(), reveals: SessionReveals = SessionReveals(),
        sessionNamed: @escaping @Sendable () -> Void = {}
    ) {
        // Each session's profile is chosen when its helper attaches: --profile, OFFSTAGE_PROFILE, the state folder's
        // profile map, else the project folder's own.
        let profiles = ProfileSelector(mapFile: stateDirectory.root.appending(path: ProfileSelector.mapFileName))
        let spillPruner = StateSpillPruner(state: stateDirectory, log: { HostLog.host.info("\($0, privacy: .public)") })
        let registry = Self.makeRegistry(engine: engine, profiles: profiles, settings: settings, spill: spillPruner,
                                         sessionNamed: sessionNamed)
        let contract = ResponseContract(spillStore: StateSpillStore(state: stateDirectory))
        self.registry = registry
        self.profiles = profiles
        self.spillPruner = spillPruner
        // The steps tool (ofs-5uz.10) runs each step through the handler every other call goes to.
        handler = StepsToolHandler(around: ContractToolHandler(runner: ToolRouter.standard(engine: engine, tabs: registry),
                                                               contract: contract, gate: registry, pause: pause,
                                                               reveals: reveals))
    }

    /// The registry the product runs, wired to the stored settings: the per-profile policy answers from the store on
    /// every call and the keep time is read at each detach; `spill` deletes a session's spill folder when it ends for
    /// good. A function of its own so a test can build it over a stand-in engine and a scratch store, and so `init`
    /// cannot drift from what the test checks.
    static func makeRegistry(
        engine: any BrowserEngine, profiles: ProfileSelector, settings: SettingsStore, spill: (any SpillPruning)? = nil,
        sessionNamed: @escaping @Sendable () -> Void
    ) -> SessionRegistry {
        SessionRegistry(
            engine: engine, policies: StoredProfilePolicies(settings: settings), profiles: profiles,
            detachedRetention: { settings.detachedKeepSeconds }, spill: spill, sessionNamed: sessionNamed)
    }
}
