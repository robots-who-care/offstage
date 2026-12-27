import HostShell
import MCPHost
import MCPTools
import OffstageEngine
import ToolSpill

/// The product's tool stack: one engine, the session registry over it, and the handler that runs
/// every `tools/call` through the response contract.
///
/// The engine is asked for everything the host will need of it: pages, session audio (every
/// session starts muted) and hosting (hidden unless a tool asks for live). `AppController` builds
/// one and hands the registry and handler to the MCP service.
@MainActor
struct ToolHost {
    let registry: SessionRegistry
    let handler: any ToolHandling

    /// - Parameters:
    ///   - engine: The browser engine; `WebKitEngine` in the app.
    ///   - stateDirectory: Where oversized tool output is spilled (`spill/<session>/`), and where the
    ///     profile map lives (`profiles.json`, ofs-5mq.1).
    ///   - sessionNamed: Called (off the main actor) when a session gets a new name, so the menu
    ///     can show it at once.
    init(
        engine: any BrowserEngine & SessionAudioControl & SessionHostingControl, stateDirectory: StateDirectory,
        sessionNamed: @escaping @Sendable () -> Void = {}
    ) {
        // Every profile allows everything until profiles get settings (the Settings window, ofs-ml8.19, brings the
        // provider that reads the per-profile evaluate switch). Each session's profile is chosen when its helper
        // attaches: --profile, OFFSTAGE_PROFILE, the state folder's profile map, else the project folder's own.
        let profiles = ProfileSelector(mapFile: stateDirectory.root.appending(path: ProfileSelector.mapFileName))
        let registry = SessionRegistry(engine: engine, policies: StandardProfilePolicies(), profiles: profiles, sessionNamed: sessionNamed)
        let contract = ResponseContract(spillStore: StateSpillStore(state: stateDirectory))
        self.registry = registry
        handler = ContractToolHandler(runner: ToolRouter.standard(engine: engine, tabs: registry), contract: contract, gate: registry)
    }
}
