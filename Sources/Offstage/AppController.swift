import AppKit
import Credentials
import History
import HostShell
import LaunchAgent
import MCPHost
import MCPTools
import OffstageEngine
import OnePasswordCredentials
import RelayWire
import SPIGuard
import ToolSpill
import WebKitEngine
import os
import Synchronization

/// Runs the launch sequence shared by the app, `--shell-report` and `--capabilities`, so each
/// report describes a real launch: beep suppression, the host shell (state folder, counters,
/// status item), the SPI availability snapshot (which honors `OFFSTAGE_SPI_DISABLE`), then the
/// launch probe. `--capabilities` skips the shell: it never shows anything.
@MainActor
final class AppController: NSObject, NSApplicationDelegate {
    private let options: LaunchOptions
    private let logger = HostLog.host
    private let serviceListener: ServiceListener
    private let shell: HostShell?
    private let engine: WebKitEngine
    /// The credential provider (ofs-57v.2): 1Password, the one place the app names it, behind a selection that a dev
    /// build's hook can switch to the fixture provider (ofs-57v.3, `DevCredentialProviders`), and every value it resolves
    /// registered in `RedactionSet.shared` before the caller gets it (ofs-57v.6, `AppCredentials`). Constructing them
    /// creates no client and reads nothing; the first credential call does (sign_in, ofs-57v.8; fill_totp comes with .9).
    private let credentials: AppCredentials
    /// The person's pause of every session (ofs-ml8.13): read by every tool call, changed from the status menu (and the
    /// dev hook), kept in settings.json.
    private let pause: AppPause
    /// The sessions the person has open in a reveal window (ofs-ml8.3): read by every tool call, which refuses a revealed
    /// session's actions; changed only by the person's reveal (`AppReveal`).
    private let reveals = SessionReveals()
    /// The person's approvals (ofs-ml8.8): sign_in and fill_totp wait here before a login's first fill in each Claude
    /// session; the status menu shows each question under its session's row and the person's answer goes back here. A
    /// pause ends the questions waiting, and a session that ends forgets its allows.
    private let approvals: PersonApprovals
    /// The session registry, which the reveal asks for a session's current tab.
    private let registry: SessionRegistry
    /// The history store (ofs-5mq.6): opened at launch, closed at quit; nil in the report runs, which write no history.
    private let history: HistoryStore?
    /// Ends detached sessions when their keep time runs out; made for the app's own launch only.
    private var sweeper: DetachedSessionSweeper?
    /// The person's reveal of a session from the status menu (ofs-ml8.3); nil without a shell.
    private var reveal: AppReveal?
    /// The handoffs to the person (ofs-ml8.6): `request_human` waits here; the menu's handoff card reads each one's reason
    /// and deadline, and the reveal's end hands the page back.
    private let handoffs: HumanHandoffs
    /// The reveal window's Hand Back, Couldn't Do It and tab list, the human lease and the held-page reminder (ofs-ml8.6,
    /// ofs-ml8.4); nil without a shell.
    private var handoff: AppHandoff?
    /// The system's notification center the shell was given, for the held-page reminder; nil until it is, and in a process
    /// with none.
    private var notificationCenter: (any NotificationPosting)?
    /// What `offstage-mcp --dev-handback` does after it ends a handoff, set with the reveal.
    private let devHandBack = DevHandBackTarget()
    private var quit = QuitState()
    private var terminateRequests = 0
    /// When NSWorkspace last announced a logout, restart or shutdown (`followPowerOff`).
    private var powerOffAnnouncedAt: ContinuousClock.Instant?
    private var quitPreparation: QuitPreparation?
    /// Set on the listener's queue once the helpers' goodbye has gone out, by whichever path sent it.
    private let goodbyeSent = Signal()
    /// Writes the stores and exits on SIGTERM (ofs-285.10); set by `handleSIGTERM()`, for the app itself only.
    private var sigtermHandler: SIGTERMHandler?
    /// True once the SIGTERM path has written the stores and asks AppKit to terminate, for the terminate line.
    private var terminateAskedBySIGTERM = false
    /// The hand-over a copy a person started makes to launchd's copy, at launch or later by stepping aside (ofs-y16); nil
    /// in launchd's copy and the report runs.
    private var personHandOver: PersonCopyHandOver?
    /// launchd's copy's side of the hand-over (ofs-y16); nil in every other copy.
    private var handOverReceiver: HandOverReceiver?
    /// The other copies of Offstage running now (ofs-y16).
    private let copies = WorkspaceCopies()
    /// launchd's copy shows its icon only once no other copy holds the menu bar (ofs-y16).
    private lazy var iconGate = IconGate(copies: copies)
    /// The icon is up, the launch checks have finished, and both: the launch's first run, links and hand-overs then run
    /// (`runWhenReady`).
    private var isIconShown = false
    private var isLaunchFinished = false
    private var isReady = false
    /// A reopen Launch Services sent launchd's copy while its icon waited for another copy to quit; answered once it shows.
    private var isReopenWaiting = false
    /// The `offstage://` links a person opens (ofs-ml8.28): each does what its menu item does. Made on first use, which
    /// can be the link that started the app, before `applicationDidFinishLaunching`.
    private lazy var links = AppLinks(seams: AppLinks.Seams(
        sessions: { [weak self] in
            self?.serviceListener.activity().sessions.map {
                LinkSessionCandidate(claudeSessionID: $0.claudeSessionID, sessionName: $0.sessionName)
            } ?? []
        },
        // The status menu row's action, the same reveal (`AppReveal.show`).
        reveal: { [weak self] claudeSessionID in await self?.reveal?.show(claudeSessionID) },
        showSettings: { [weak self] pane in self?.shell?.showSettings(pane: pane) },
        // What the menu's Pause Agents does, logged as coming from a link. No link resumes.
        pauseAll: { [weak self] in
            guard let self else { return }
            self.pause.setPaused(true, from: .link)
            self.shell?.refreshStatusIcon()
        },
        beginPersonAction: { [weak self] in self?.shell?.beginLink() },
        endPersonAction: { [weak self] in self?.shell?.endLink() }))

    /// How long a quit waits for the persistent stores to reach disk. The cookie flush takes about
    /// a millisecond (26 ms with 250 cookies), so the limit matters only when WebKit does not
    /// answer, or on a macOS without the flush, where the engine waits for the network process's
    /// own write instead: measured 1.97-2.09 s after a change, so 2.5 s (ofs-1t4.22).
    static let storeFlushBudget: Duration = .milliseconds(2500)

    /// The backstop for the whole quit preparation: the goodbye (at most a second) and the store
    /// flush run side by side, so this is the flush budget plus margin.
    static let quitPreparationDeadline: Duration = .seconds(4)

    /// The bound on the wait inside `applicationShouldTerminate` for a logout, restart or shutdown
    /// (ofs-285.11): the goodbye and the flush side by side, normally a few milliseconds. It equals
    /// `storeFlushBudget`, so that on a macOS without the flush the fallback can still outlast the
    /// network process's 2 s write delay. How long loginwindow waits for an app before it gives up
    /// is not measured; a person-run step logs this wait at a real logout.
    static let sessionEndBudget: Duration = storeFlushBudget

    /// How long after a SIGTERM the process exits whatever it is doing (ofs-285.10, `SIGTERMHandler`): the store flush's
    /// budget plus margin for AppKit's terminate, as `quitPreparationDeadline`. Well inside the 10 s that
    /// scripts/lib/app-process.zsh waits for the pid to go. launchd's exit timeout, after which a bootout sends SIGKILL, is
    /// system-defined (the agent's plist sets none) and not measured.
    static let sigtermBackstop: Duration = quitPreparationDeadline

    init(options: LaunchOptions) {
        self.options = options
        LaunchClock.mark("controller init")
        let shell = options.showsStatusItem ? HostShell(version: Self.bundleVersion) : nil
        self.shell = shell
        LaunchClock.mark("shell made")
        let engine = WebKitEngine(redactingWith: { RedactionSet.shared.redact($0) })
        // A hidden page that waits on rendering, or one on a site listed as stalling while hidden, goes live in place on its
        // own, never shown (ofs-57v.15).
        engine.goesLiveOnDemand = true
        self.engine = engine
        LaunchClock.mark("engine made")
        let onePassword = OnePasswordProvider(
            stateFolder: (shell?.stateDirectory ?? .standard()).root, appVersion: Self.bundleVersion,
            events: { HostLog.credentials.info("\($0, privacy: .public)") })
        let appCredentials = AppCredentials(default: onePassword, alternatives: DevCredentialProviders.alternatives())
        self.credentials = appCredentials
        let credentials = appCredentials.selectable
        LaunchClock.mark("credentials made")
        // The stored settings (ofs-ml8.19) are read lazily: nothing touches settings.json until a tool call, a detach,
        // the Settings window or the pause's first read (the icon's first refresh as the shell starts, ofs-ml8.13) needs it.
        let stateDirectory = shell?.stateDirectory ?? .standard()
        history = options == .app ? HistoryWiring.store(stateFolder: stateDirectory.root) : nil
        // Each session saves its downloads in a folder of its own here (ofs-xqd.7).
        engine.downloadsRoot = stateDirectory.downloadsRoot
        let settings = shell?.settings ?? SettingsStore(stateDirectory: stateDirectory)
        let pause = AppPause(settings: settings)
        self.pause = pause
        let approvals = PersonApprovals(isPaused: { pause.pause.isPaused }, log: { HostLog.host.notice("\($0, privacy: .public)") })
        self.approvals = approvals
        pause.whenPaused { approvals.pauseBegan() }
        let handoffs = HumanHandoffs(reveals: reveals, log: { HostLog.host.notice("\($0, privacy: .public)") })
        self.handoffs = handoffs
        // A handoff beginning, taken over or ending changes its session's menu row at once.
        handoffs.setChangeHandler { [weak shell] in Task { @MainActor in shell?.refreshStatusIcon() } }
        // A new session name reaches the menu at once, not at the shell's next once-a-second refresh.
        LaunchClock.mark("settings ready")
        // sign_in fills from the provider that registers every password it resolves for redaction (ofs-57v.6, .8).
        // The app's own WebKit folder tells a moved folder's store with data from an empty one (ofs-bkw).
        let toolHost = ToolHost(engine: engine, stateDirectory: stateDirectory, settings: settings, pause: pause.pause,
                                reveals: reveals, credentials: appCredentials.provider, approvals: approvals, handoffs: handoffs,
                                sessionNamed: { [weak shell] in Task { @MainActor in shell?.refreshStatusIcon() } },
                                home: FileManager.default.homeDirectoryForCurrentUser, bundleIdentifier: Bundle.main.bundleIdentifier)
        LaunchClock.mark("tool host made")
        let registry = toolHost.registry
        self.registry = registry
        // Agent-owned passkeys (ofs-0y0.19): every session's pages answer navigator.credentials from its profile's storage,
        // after the person's approval in the menu. Nothing queries the Keychain until the agent has made a passkey here.
        let passkeyVault = PasskeyWiring.appVault(stateFolder: stateDirectory.root)
        engine.passkeys = PasskeyWiring.authenticators(
            vault: passkeyVault, approvals: approvals, claudeSession: { registry.claudeSession(ofEngineSession: $0) },
            isPaused: { pause.pause.isPaused }, log: { HostLog.credentials.notice("\($0, privacy: .public)") })
        let passkeyStores = toolHost.stores
        // A public page's navigation to a local address that the local network fence refused asks the person (ofs-e3o), through
        // the same approvals: the menu's card and a notification, or the session window's sidebar while it is open.
        engine.localNavigationQuestions = { session in
            LocalNavigationPersonApproval(approver: approvals, session: { registry.claudeSession(ofEngineSession: session) },
                                          isPaused: { pause.pause.isPaused })
        }
        // Spill files older than 7 days go at launch, off the launch path, before the state folder's mode walk; a folder a
        // session or connection uses now stays even when empty. Only the app itself prunes: a report run (`--shell-report`)
        // knows none of a running app's sessions, so it deletes nothing.
        let spillPruner = toolHost.spillPruner
        if options == .app {
            shell?.addStateMaintenance { spillPruner.ageOut(activeKeys: { registry.activeSpillKeys() }) }
            // Downloads older than 7 days go the same way (ofs-xqd.7).
            let downloadsRoot = stateDirectory.downloadsRoot
            shell?.addStateMaintenance {
                let result = DownloadsAgeOut.run(root: downloadsRoot)
                if result.removedFiles > 0 || result.removedFolders > 0 {
                    HostLog.host.info("downloads: launch age-out removed \(result.removedFiles, privacy: .public) files and \(result.removedFolders, privacy: .public) folders, skipped \(result.skipped, privacy: .public)")
                }
            }
            // Orphaned data stores go to the state folder's store-holding at launch, and what was held 7 days is deleted
            // (ofs-5mq.3). Only stores Offstage recorded opening, that no profile names, that this process has not opened and
            // that nothing changed for a day; at most 10 per launch, each logged by name and size.
            if let sweep = ToolHost.storeSweep(state: stateDirectory, record: toolHost.storeRecord, stores: toolHost.stores,
                                               home: FileManager.default.homeDirectoryForCurrentUser,
                                               bundleIdentifier: Bundle.main.bundleIdentifier,
                                               log: { HostLog.host.notice("\($0, privacy: .public)") }) {
                shell?.addStateMaintenance { _ = sweep.run() }
            } else {
                HostLog.host.notice("store sweep: off, since this process is not Offstage's bundle")
            }
            // Detached sessions end when their keep time runs out: every minute, and at once when the General pane's keep
            // time changes. A session the person has open in a reveal window waits until it is hidden. A report run knows
            // no sessions of a running app and ends nothing.
            let reveals = self.reveals
            let sweeper = DetachedSessionSweeper(
                registry: registry, isShown: { reveals.isRevealed($0) }, log: { HostLog.host.info("\($0, privacy: .public)") })
            settings.onDetachedKeepChange { Task { await sweeper.keepTimeChanged() } }
            sweeper.start()
            self.sweeper = sweeper
            // Idle sessions reach their tiers (ofs-3jg.4): tier 1 returns their live pages to hidden hosting (ofs-3jg.5).
            registry.startIdleClock()
            // Tier 2 records each session's tabs in the state folder (ofs-3jg.8); sessions recorded within their keep time come
            // back unloaded (ofs-3jg.19), and the other records are pruned now.
            registry.keepSessionRecords(in: SessionRecordsFile(file: stateDirectory.root.appending(path: SessionRecordsFile.fileName)) { data in
                try stateDirectory.write(data, named: SessionRecordsFile.fileName)
            })
        }
        var profilesSource = SettingsProfilesWiring.source(
            selector: toolHost.profiles, sessionProfiles: { registry.knownProfiles() }, stateDirectory: stateDirectory,
            stores: toolHost.stores)
        // The offers of a moved folder's saved logins, on the new folder's row until answered (ofs-507); an answer there
        // goes through the same handler as the offer's notification's.
        profilesSource.loginOffers = { CarryOverWiring.rows(of: registry.savedLoginsOffers()) }
        profilesSource.answerLoginOffer = { [weak shell] offer, choice in CarryOverWiring.answerLater(offer, choice, registry: registry, shell: shell) }
        shell?.setProfilesSource(profilesSource)
        shell?.setPasswordsSource(SettingsPasswordsWiring.source(provider: onePassword, stateDirectory: stateDirectory))
        shell?.setPasskeysSource(PasskeyWiring.settingsSource(vault: passkeyVault, stores: passkeyStores))
        let reveals = self.reveals
        let devHandBack = self.devHandBack
        serviceListener = ServiceListener(toolHost: toolHost, commands: shell.map { shell in
            let registry = toolHost.registry
            return AppHostCommands(
                shell: shell, version: Self.bundleVersion,
                switchHosting: { mode, claudeSessionID in try await registry.setHostingMode(mode, ofClaudeSession: claudeSessionID) },
                sessionHooks: AppHostCommands.SessionHooks(
                    useStore: { store, claudeSessionID in try await registry.useDevStore(store, forClaudeSession: claudeSessionID) },
                    endSession: { claudeSessionID in try await registry.endKnownSession(claudeSessionID) },
                    pinInputRoute: { pin, claudeSessionID in try await registry.pinDevInputRoute(pin, forClaudeSession: claudeSessionID) },
                    forgetProfileStore: { claudeSessionID in try await registry.forgetProfileStore(ofClaudeSession: claudeSessionID) },
                    loginOffer: { claudeSessionID in registry.savedLoginsOffer(ofClaudeSession: claudeSessionID) },
                    idle: { request, claudeSessionID in try await registry.applyIdleRequest(request, ofClaudeSession: claudeSessionID) },
                    answerLoginOffer: { offer, choice in
                        let outcome = await CarryOverWiring.answer(offer, choice, registry: registry)
                        await MainActor.run { shell.refreshStatusIcon() }
                        return outcome
                    }),
                credentials: AppHostCommands.CredentialHooks(
                    status: {
                        let provider = credentials.selected
                        let state = provider.state()
                        return CredentialStatus(provider: provider.name, state: state.name, detail: state.detail)
                    },
                    selfTest: { OnePasswordProvider.sdkCoreSelfTestJSON() },
                    available: credentials.availableNames,
                    select: { name throws(CredentialSelectionError) in
                        let previous = try credentials.select(name)
                        HostLog.credentials.notice("credential provider: \(name, privacy: .public) selected through the dev hook (was \(previous, privacy: .public))")
                        return previous
                    },
                    provider: appCredentials.provider),
                pause: pause, reveals: reveals, approvals: approvals,
                passkeys: { PasskeyWiring.status(of: passkeyVault, names: PasskeyWiring.profileNames(stores: passkeyStores)) },
                handBack: DevHandBackHook(handoffs: handoffs, afterEnd: devHandBack.hook))
        })
        LaunchClock.mark("listener made")
    }

    private static var bundleVersion: String {
        Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "dev"
    }

    /// One Offstage runs at a time, launchd's copy (ofs-y16; `LaunchPlan`). A copy a person started hands its launch to
    /// launchd's copy and exits before the shell starts, unless launchd cannot start its copy (the first run, or the login
    /// item off), or the hand-over does not go through; then it runs as the app always has.
    func applicationDidFinishLaunching(_ notification: Notification) {
        LaunchClock.mark("did finish launching")
        let origin = LaunchOrigin.classify(
            options, isLaunchedByAgent: AgentRegistrar.isLaunchedByAgent, environment: ProcessInfo.processInfo.environment)
        let openedByLink = launchedForLink()
        if options == .app {
            let isPersonLaunch = origin == .person || origin == .suppressed
            let agent = isPersonLaunch ? AgentReadiness.current() : .notReady("not a person's launch")
            switch LaunchPlan.decide(origin: origin, agent: agent, openedByLink: openedByLink) {
            case .handOver(let action):
                handOverAtLaunch(action, origin: origin, openedByLink: openedByLink)
                return
            case .runHere(let reason) where isPersonLaunch:
                logger.notice("launch: this copy, which a person started, runs: \(reason, privacy: .public)")
                makePersonHandOver()
            case .runHere, .serve:
                break
            }
        }
        continueLaunch(origin: origin, openedByLink: openedByLink)
    }

    /// The launch as the app always ran it. launchd's copy listens as soon as its files are private, so that the message
    /// that woke it is consumed at once, and takes hand-overs; its icon waits while another copy holds the menu bar
    /// (`IconGate`). The report runs and a person's copy are not the agent's process and never listen.
    private func continueLaunch(origin: LaunchOrigin, openedByLink: Bool) {
        followPowerOff()
        LaunchClock.mark("power-off followed")
        shell?.startWithoutStatusItem()
        LaunchClock.mark("shell started")
        // After the state folder's root is private; the open and its migrations run on the store's queue.
        history?.open()
        followRegistryWithIcon()
        refreshOnActivityChanges()
        LaunchClock.mark("activity followed")
        prepareFirstRun(origin: origin, openedByLink: openedByLink)
        LaunchClock.mark("first run decided")
        if options == .app, origin == .agent {
            serveHandOvers()
            serviceListener.start()
            LaunchClock.markListening()
            iconGate.whenAlone { [weak self] in self?.showIcon() }
        } else {
            showIcon()
        }
        startNotifications()
        Task { await finishLaunching() }
    }

    /// Gives the shell the system's notification center (ofs-ml8.5), in the app itself only: a report run never posts, and
    /// a process that is not a bundled app has no center. This reads the permission and asks nothing: the person is asked
    /// when the first wait on them begins. Before the first tool call, so no wait can begin without it.
    private func startNotifications() {
        guard options == .app, let shell,
              let center = SystemNotificationCenter.makeIfUsable(log: { HostLog.host.notice("\($0, privacy: .public)") }) else { return }
        shell.startNotifications(center)
        notificationCenter = center
        LaunchClock.mark("notifications ready")
    }

    private func showIcon() {
        shell?.showStatusItem()
        isIconShown = true
        runWhenReady()
    }

    /// Once the icon is up and the launch checks have finished: the first run or the launch's reopen, then the links that
    /// came with the launch, then a reopen and the hand-overs that waited for the icon (launchd's copy).
    private func runWhenReady() {
        guard options == .app, isIconShown, isLaunchFinished, !isReady else { return }
        isReady = true
        shell?.presentPendingFirstRun()
        // The links that started the app (or came while it launched) run now, then the launch's span ends.
        links.launchFinished()
        shell?.finishLinkLaunch()
        if isReopenWaiting {
            isReopenWaiting = false
            shell?.handleReopen()
        }
        handOverReceiver?.becameReady()
    }

    // MARK: One copy (ofs-y16)

    /// Hands the launch over to launchd's copy; if that does not go through, the launch goes on here.
    private func handOverAtLaunch(_ action: HandOverRequest.Action, origin: LaunchOrigin, openedByLink: Bool) {
        let handOver = makePersonHandOver()
        let requests = PersonCopyHandOver.requests(for: action, links: links.pendingLinks, processID: Int(getpid()))
        handOver.handOverAtLaunch(requests) { [weak self] _ in
            self?.continueLaunch(origin: origin, openedByLink: openedByLink)
        }
    }

    /// The hand-over of a copy a person started, and what makes it step aside later: the person done with Offstage's
    /// windows and menu, another copy starting, the launch agent registered (`registerLaunchAgentIfNeeded`).
    @discardableResult
    private func makePersonHandOver() -> PersonCopyHandOver {
        let shell = shell
        let handOver = PersonCopyHandOver(seams: PersonCopyHandOver.Seams(
            channel: XPCHandOverChannel(requirement: serviceListener.ownAppRequirement),
            agentReadiness: { AgentReadiness.current() },
            waitUntilActive: { limit, then in ActivationWait.appKit(limit, then) },
            activate: { ActivationHandBack.System.appKit.activate(pid_t($0)) },
            exitNow: { exit(0) },
            quit: { NSApp.terminate(nil) },
            isPersonIdle: { shell?.isPersonIdle ?? true },
            uptime: { ProcessInfo.processInfo.systemUptime }))
        personHandOver = handOver
        shell?.setPersonIdleHandler { [weak handOver] in
            handOver?.considerSteppingAside("the person is done with Offstage's windows and menu")
        }
        let copies = copies
        copies.onChange { [weak handOver] in
            guard !copies.others().isEmpty else { return }
            handOver?.considerSteppingAside("another copy of Offstage started")
        }
        return handOver
    }

    /// launchd's copy takes the hand-overs of copies a person started: a reopen or links, done here as if Launch Services
    /// had sent them (`HandOverReceiver`).
    private func serveHandOvers() {
        let shell = shell
        let receiver = HandOverReceiver(seams: HandOverReceiver.Seams(
            reopen: { shell?.handleReopen() },
            presentFirstRunIfNeverShown: { shell?.presentFirstRunIfNeverShown() ?? false },
            openLinks: { [weak self] urls, sender in self?.links.receive(urls, sender: sender) },
            beginPersonAction: { shell?.beginLink() },
            endPersonAction: { shell?.endLink() },
            waitUntilActive: { limit, then in ActivationWait.appKit(limit, then) },
            uptime: { ProcessInfo.processInfo.systemUptime },
            after: { delay, body in
                DispatchQueue.main.asyncAfter(deadline: .now() + delay.asSeconds) { MainActor.assumeIsolated { body() } }
            }))
        handOverReceiver = receiver
        serviceListener.setHandOverHandler { request, pid in
            await MainActor.run { receiver.take(request, from: pid) }
        }
    }

    /// Decides the first run before anything else runs on the main thread, so that the activation macOS gives a launch a
    /// person started lands inside the person-initiated span it opens (ofs-ml8.18). A launchd launch, a command-line mode
    /// and a suppressed launch skip it, and nothing at all is shown for them. The window comes after the launch checks.
    ///
    /// A launch Launch Services made to open an `offstage://` link (`openedByLink`, ofs-ml8.28) is still a person's: the
    /// first run shows on the first one, and a later one is answered by the link's action instead of a reopen.
    private func prepareFirstRun(origin: LaunchOrigin, openedByLink: Bool) {
        guard let shell else { return }
        let link = openedByLink && origin == .person ? ", opened by a link" : ""
        switch shell.prepareFirstRun(origin: origin, openedByLink: openedByLink) {
        case .show: logger.notice("first run: showing it after the launch checks (launch origin \(origin.rawValue, privacy: .public)\(link, privacy: .public))")
        case .skip(let reason): logger.info("first run: not shown: \(reason, privacy: .public)\(link, privacy: .public)")
        }
    }

    /// Whether Launch Services started the app to open a link (ofs-ml8.28): AppKit has delivered one already, since it
    /// handles a launch's open event between `applicationWillFinishLaunching` and this point, as it does a launch's
    /// documents. `NSApplicationLaunchIsDefaultLaunchKey` is not used: it is also false when AppKit has saved window
    /// state, and a launch from Finder must still be answered as a reopen then.
    private func launchedForLink() -> Bool {
        options == .app && links.hasPending
    }

    /// Launch Services hands the app its `offstage://` links here (`kAEGetURL`, ofs-ml8.28): a Shortcut's Open URL, a link a
    /// person clicked in another app, `open offstage://...`. When the app is running, the running copy gets them (the
    /// launchd one included, as a reopen does); otherwise Launch Services starts the app first, as a person's launch. Only
    /// the app itself acts on them; the report runs ignore them. Pages cannot send one: no web view hands an address to
    /// Launch Services (`NavigationSchemePolicy` in the engine).
    func application(_ application: NSApplication, open urls: [URL]) {
        guard options == .app else {
            logger.notice("link ignored: \(urls.count, privacy: .public) link(s) sent to a report run")
            return
        }
        let sender = LinkSender.current()
        links.receive(urls, sender: sender)
        // A copy handing its launch over (ofs-y16) forwards links that come meanwhile as well. They also wait in `links`,
        // so they run here if the hand-over does not go through.
        if let personHandOver, personHandOver.phase == .handingOver {
            for request in PersonCopyHandOver.requests(for: .links, links: urls.map { ($0, sender) }, processID: Int(getpid())) {
                personHandOver.addDuringHandOver(request)
            }
        }
    }

    /// A person opened the app again from Finder, Spotlight or `open -a` while it runs: show the status menu, or the
    /// fallback window when the icon is not in the menu bar (ofs-ml8.18). Only the app itself answers; returning false
    /// keeps AppKit's own handling (opening an untitled document) out of it. launchd never sends this.
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        guard options == .app, let shell else { return false }
        // A copy handing its launch over (ofs-y16) forwards the reopen to launchd's copy; its own shell has not started.
        if let personHandOver, personHandOver.addDuringHandOver(HandOverRequest(action: .reopen, processID: Int(getpid()))) {
            logger.notice("reopened by a person while handing the launch over; forwarding it")
            return false
        }
        logger.notice("reopened by a person (Finder, Spotlight or open -a)")
        // launchd's copy waiting for another copy to quit has no icon to open the menu from yet (ofs-y16).
        if AgentRegistrar.isLaunchedByAgent, !isIconShown {
            isReopenWaiting = true
            return false
        }
        shell.handleReopen()
        return false
    }

    /// Points the menubar at the registry: the icon follows the sessions, the calls in flight and
    /// the helpers' health, and the menu lists the sessions with their badges.
    private func followRegistryWithIcon() {
        let listener = serviceListener
        let pause = pause
        let approvals = approvals
        shell?.setIconInputs {
            let activity = listener.activity()
            return StatusIconInputs(
                sessionCount: activity.sessionCount, callsInFlight: activity.callsInFlight,
                sessionsNeedingYou: ApprovalWiring.sessionsNeedingYou(activity, pending: approvals.pending()),
                isPausedByUser: pause.pause.isPaused, deadHelperPIDs: activity.deadHelperPIDs)
        }
        // Choosing a session's row shows it to the person (ofs-ml8.3): the one way a session's pages reach a display.
        if let shell {
            let rowTitle: @MainActor (String) -> String = { claudeSessionID in
                Self.shownTitles(of: listener.activity().sessions)[claudeSessionID] ?? "Offstage"
            }
            var seams = AppReveal.product(engine: engine, registry: registry, shell: shell, title: rowTitle)
            // The session window's answers and Turn Off Read-Only (ofs-0rs), as the menu's, recorded as made in the window.
            seams.answer = { [weak shell] id, choice in
                approvals.answer(id, with: ApprovalWiring.approvalChoice(choice), from: "the session window")
                shell?.refreshStatusIcon()
            }
            let registry = registry
            seams.turnOffReadOnly = { claudeSessionID in
                Task {
                    let wasOn = (try? await registry.turnOffReadOnly(ofClaudeSession: claudeSessionID)) ?? false
                    HostLog.host.notice("read-only: the person turned it off in the session window (it was \(wasOn ? "on" : "already off", privacy: .public))")
                }
            }
            // The session window's handoff (ofs-ml8.6, ofs-ml8.4): the controller made below.
            seams.connect(to: { [weak self] in self?.handoff })
            let reveal = AppReveal(reveals: reveals, seams: seams)
            self.reveal = reveal
            shell.setRevealHandler { claudeSessionID in Task { await reveal.show(claudeSessionID) } }
            let reminder = HeldPageReminder(seams: .product(center: { [weak self] in self?.notificationCenter }, shell: shell, title: rowTitle))
            handoff = AppHandoff(handoffs: handoffs, reveals: reveals, seams: AppHandoff.product(reveal: reveal, engine: engine, registry: registry,
                                                                                                shell: shell), reminder: reminder)
            devHandBack.afterEnd = { [weak reveal, weak shell] claudeSessionID in
                _ = reveal?.hide(claudeSessionID)
                shell?.refreshStatusIcon()
            }
        }
        let reveal = reveal
        let handoff = handoff
        let registry = registry
        let settings = shell?.settings
        let handoffs = handoffs
        shell?.setSessionRows {
            let now = Date()
            let (stored, settingsProblem) = settings?.snapshot ?? (OffstageSettings(), nil)
            let paused = pause.pause.isPaused
            let questions = ApprovalWiring.rowsBySession(approvals.pending())
            let sessions = listener.activity().sessions
            return sessions.map { summary in
                let id = summary.claudeSessionID
                var facts = SessionMenuFacts(
                    summary, isPaused: paused, canReveal: registry.revealTarget(ofClaudeSession: id) != nil,
                    isRevealed: reveal?.isShown(id) ?? false, approvals: questions[id] ?? [],
                    profileLogins: summary.profileStoreKey.map { key in
                        SessionProfileLogins(
                            storeKey: key, name: summary.profile, folder: ProfileIdentity(storeKey: key)?.folderName,
                            keepsSavedLogins: stored.keepsSavedLogins(storeKey: key),
                            isEditable: settings != nil && settingsProblem == nil)
                    }, revealNote: reveal?.note(for: id), handoff: handoffs.pending(in: id))
                // The page the person holds in its window, and how often the agent tried it meanwhile (ofs-ml8.4).
                facts.heldPage = handoff?.heldPage(id).map {
                    SessionHeldPage(since: $0.since, agentTries: $0.agentTries, firstTry: $0.firstTry, lastTry: $0.lastTry)
                }
                // Unload Now (ofs-3jg.10): offered while the session has a browser loaded.
                facts.canUnload = registry.canUnloadNow(ofClaudeSession: id)
                return SessionMenuRow(facts, now: now)
            }
        }
        // Carry Over and Not Now on an offer of a moved folder's saved logins (ofs-bkw, ofs-507): the person's answer on the
        // offer's notification, chosen in a person action. Its span ends when this handler returns, so the answer runs
        // after it, in the task; it opens no window and needs no span. The notification and Settings follow once it is done.
        shell?.setLoginOfferHandler { [weak shell] offer, choice in
            CarryOverWiring.answerLater(offer, choice, registry: registry, shell: shell)
        }
        // A read-only session's Turn Off Read-Only (ofs-5uz.32): the one way read-only goes off, the person's choice.
        shell?.setReadOnlyOffHandler { claudeSessionID in
            Task {
                let wasOn = (try? await registry.turnOffReadOnly(ofClaudeSession: claudeSessionID)) ?? false
                HostLog.host.notice("read-only: the person turned it off from the menu (it was \(wasOn ? "on" : "already off", privacy: .public))")
            }
        }
        // The menu's End Session (ofs-ml8.9): the person's own end of the session, as `/clear` ends one, with its reveal
        // window taken down first. The agent's next call is told the person ended it.
        shell?.setEndSessionHandler { claudeSessionID in
            Task { @MainActor in
                handoff?.endSessionByPerson(claudeSessionID)
                let ended = await registry.endByPerson(claudeSessionID: claudeSessionID)
                HostLog.host.notice("session: the person ended it from the menu (\(ended ? "ended" : "already gone", privacy: .public))")
            }
        }
        // The menu's Unload Now (ofs-3jg.10): the session goes to idle tier 3 at once. No window opens.
        shell?.setUnloadNowHandler { claudeSessionID in
            Task { await registry.unloadNow(ofClaudeSession: claudeSessionID, by: "the person, from the menu") }
        }
        // The menu's Keep submenu on a detached session (ofs-3jg.17): the session's end moves later, into its record too.
        shell?.setKeepSessionHandler { [weak shell] claudeSessionID, choice in
            let until = choice.until(from: Date())
            let kept = registry.keepSession(ofClaudeSession: claudeSessionID, until: until) != nil
            HostLog.host.notice("session: the person kept a detached session for \(choice.days, privacy: .public) day(s) from the menu (\(kept ? "kept" : "already gone", privacy: .public))")
            shell?.refreshStatusIcon()
        }
        // The menu's saved-logins item (ofs-ml8.9): the profile's `savedLogins` setting, which each new browser on the
        // profile reads when it is created. Not written while settings.json cannot be used (the item is dimmed then).
        shell?.setSavedLoginsHandler { [weak shell] logins, keeps in
            guard let settings, settings.problem == nil else { return }
            do {
                try settings.update { stored in
                    var entry = stored.profiles[logins.storeKey] ?? ProfileToolSettings(name: logins.name)
                    entry.keepsSavedLogins = keeps
                    stored.profiles[logins.storeKey] = entry
                }
                HostLog.host.notice("saved logins: the person set a profile to \(keeps ? "keep" : "keep no", privacy: .public) saved logins from the menu")
            } catch {
                HostLog.host.error("saved logins: the profile's setting could not be written: \(String(describing: error), privacy: .public)")
            }
            shell?.refreshStatusIcon()
        }
        // The answers under a session's question (ofs-ml8.8), and the same answers in a question's notification (ofs-ab4):
        // the person's choice goes to the approvals, recorded with where it was made, and the menu and the icon follow at
        // once.
        shell?.setApprovalHandler { [weak shell] id, choice, source in
            approvals.answer(id, with: ApprovalWiring.approvalChoice(choice), from: source.phrase)
            shell?.refreshStatusIcon()
        }
        // The menu's Pause Agents and Resume Agents (ofs-ml8.13); the icon above shows the pause over every
        // other state.
        shell?.setPauseSwitch(HostShell.PauseSwitch(
            isPaused: { pause.pause.isPaused }, setPaused: { pause.setPaused($0, from: .menu) }))
        // Every wait on the person posts a system notification (ofs-ml8.5): the questions under the rows and the handoffs,
        // each titled with the session's name as its row shows it.
        shell?.setPersonWaits {
            let sessions = listener.activity().sessions
            let titles = Self.shownTitles(of: sessions)
            return NotificationWiring.waits(
                sessions: sessions, pending: approvals.pending(),
                title: { titles[$0.claudeSessionID] ?? SessionMenuRow(SessionMenuFacts($0), now: Date()).title },
                isRevealed: { reveal?.isShown($0) ?? false },
                isTakenOver: { handoffs.pending(in: $0)?.isTakenOver ?? false })
                // Each offer of a moved folder's saved logins is announced once (ofs-507).
                + CarryOverWiring.rows(of: registry.savedLoginsOffers()).map(PersonWait.loginOffer)
        }
        // The person's Quit warns while a session has a helper attached (ofs-aua); it reads the sessions when asked.
        shell?.setQuitWarningSessions {
            listener.activity().sessions.map { QuitWarningSession(SessionMenuFacts($0)) }
        }
    }

    /// Makes the icon and the menu's session rows follow a call starting, ending or changing phase, a helper
    /// attaching or detaching and a session ending as it happens, not at the shell's next once-a-second tick,
    /// which stays as the backstop (ofs-ml8.1). The signal arrives on any thread; `CoalescedRefresh` turns a burst into
    /// one refresh on the main queue, and that refresh only updates the status item (no window, no activation).
    private func refreshOnActivityChanges() {
        guard let shell else { return }
        let refresh = CoalescedRefresh { [weak shell] in
            MainActor.assumeIsolated { shell?.refreshStatusIcon() }
        }
        serviceListener.setActivityChangeHandler { refresh.request() }
        // A question asked, answered or ended (ofs-ml8.8) shows in the menu at once too, and holds or restarts its session's
        // idle clock (ofs-3jg.4).
        let (approvals, idle) = (approvals, registry.idle)
        approvals.setChangeHandler { [weak approvals] in
            refresh.request()
            idle?.questionsChanged { Set(approvals?.pending().map(\.request.session) ?? []) }
        }
    }

    /// Answers every terminate request. Who asks decides how (ofs-285.11; the full table is on
    /// `QuitDecision`):
    ///
    /// - **A quit from the menubar** (or `dev-quit`, or a quit event with no reason) first tells
    ///   the attached helpers goodbye, so they stand down instead of relaunching the app the moment
    ///   its connections drop, and writes the persistent stores to disk, so a cookie set in the last
    ///   2 s is not lost (ofs-1t4.22). Both run side by side. The first request is canceled while
    ///   they run (at most `storeFlushBudget`, normally a few milliseconds past the goodbye); when
    ///   both are done the app asks to terminate again, and that second request goes through.
    ///   `.terminateLater` is not used: the nested run loop AppKit enters for it did not service the
    ///   main queue in the live check (ofs-gck), so the reply never came and the app stayed up.
    ///   Most likely because that request came from a main-queue block (`dev-quit`), inside which
    ///   Core Foundation does not drain the main queue again (shown in `MainRunLoopWaitTests`).
    /// - **A logout, restart or shutdown** (a quit Apple Event carrying `kAEQuitReason`, or a
    ///   request within `QuitOrigin.powerOffWindow` of `willPowerOffNotification`) must not be
    ///   canceled: loginwindow would most likely stop the logout and report that Offstage
    ///   canceled it. So the goodbye and the flush run inside this call and it returns
    ///   `.terminateNow` on the first request. The wait runs the main run loop (`MainRunLoopWait`)
    ///   and depends on nothing that needs the main queue: WebKit's flush completions come through
    ///   the run loop and the goodbye's on the listener's queue, so it finishes even when this
    ///   request runs inside a main-queue block (measured:
    ///   `CookieDurabilityTests`, and the `quit-reason` end-to-end check). It is bounded by
    ///   `sessionEndBudget`. The goodbye is kept: helpers can outlive the app by a moment at a
    ///   logout, and one that reconnected would make launchd start the app again in the middle of it.
    ///   What else may run during the wait, and why none of it can end the app early, is on
    ///   `QuitDecision`.
    /// - **The SIGTERM path** (ofs-285.10, `handleSIGTERM()`) writes the stores first and then asks
    ///   to terminate with the phase `prepared`, so its request is answered at once and no goodbye
    ///   goes out. A request that arrives while it writes is canceled.
    ///
    /// The quit warning (ofs-aua) never decides anything here. It comes before the person's Quit
    /// asks AppKit to terminate at all (`HostShell.requestQuit()`), so by the time a request of the
    /// person's arrives it has been answered. Any request that arrives while it is up (a logout, a
    /// `dev-quit`, a quit event from another process) takes it down first and is then answered
    /// exactly as it would be with no alert.
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        terminateRequests += 1
        let facts = QuitEventFacts(NSAppleEventManager.shared().currentAppleEvent)
        let powerOffAge = powerOffAnnouncedAt.map { ContinuousClock.now - $0 }
        let origin = QuitOrigin.classify(facts, powerOffAge: powerOffAge)
        shell?.closeQuitWarning(because: "terminate request \(terminateRequests), origin \(origin.description)")
        let phase = quit.phase
        let decision = quit.request(from: origin)
        let placement = facts.placement.map { " (\($0.rawValue))" } ?? ""
        let announcement = powerOffAge.map(Self.describePowerOffAge) ?? ""
        let delivery = QuitEventSender.isSending ? "; delivered inside the dev hook's send" : ""
        let asker = terminateAskedBySIGTERM ? "; asked by the SIGTERM handler" : ""
        logger.notice("terminate request \(self.terminateRequests, privacy: .public): origin \(origin.description, privacy: .public)\(placement, privacy: .public), phase \(phase.rawValue, privacy: .public): \(decision.description, privacy: .public)\(announcement, privacy: .public)\(delivery, privacy: .public)\(asker, privacy: .public)")
        switch decision {
        case .prepareThenAskAgain:
            prepareToQuit()
            return .terminateCancel
        case .cancel:
            return .terminateCancel
        case .answerNow(let sayGoodbye):
            answerNow(sayingGoodbye: sayGoodbye)
            return .terminateNow
        case .terminate:
            return .terminateNow
        }
    }

    private func prepareToQuit() {
        logger.notice("quit requested: telling attached helpers goodbye and writing the stores")
        let goodbye = "goodbye", stores = "stores"
        let preparation = QuitPreparation(steps: [goodbye, stores], deadline: Self.quitPreparationDeadline) { [logger] unfinished in
            if unfinished.isEmpty {
                logger.notice("quit prepared: terminating")
            } else {
                logger.error("quit preparation ran out of time (\(unfinished.joined(separator: ", "), privacy: .public)): terminating")
            }
            // A system request that took over meanwhile keeps its phase (`afterPreparation`), so
            // the request below is then canceled and that request terminates.
            self.quit.preparationFinished()
            // Out of the step's callback, as before: terminating ends the process.
            DispatchQueue.main.async { MainActor.assumeIsolated { NSApp.terminate(nil) } }
        }
        quitPreparation = preparation
        // The signal is raised on the listener's queue before the hop to the main actor, so that a
        // logout arriving meanwhile can wait for this goodbye without the main queue.
        serviceListener.announceQuit { [goodbyeSent, logger] in
            goodbyeSent.raise()
            Task { @MainActor in
                logger.notice("goodbye sent")
                preparation.finish(goodbye)
            }
        }
        let engine = engine
        Task { [logger] in
            let flush = await engine.flushPersistentState(timeout: Self.storeFlushBudget)
            Self.logStores(flush, logger: logger)
            preparation.finish(stores)
        }
    }

    /// The system path: the goodbye and the store flush, side by side, finished or timed out
    /// before this returns. When the menubar preparation already started the goodbye
    /// (`sayGoodbye` false), this waits for that one instead of sending a second. Nothing here
    /// waits for the main queue: the goodbye's completion raises `goodbyeSent` on the listener's
    /// queue, and the flush waits on the run loop for WebKit (`flushPersistentStateNow`). A block
    /// queued on the main queue at the start records whether the main queue drained during the
    /// wait: it does when the quit event was dispatched from the event loop or a run-loop callout,
    /// and not inside a main-queue block.
    private func answerNow(sayingGoodbye sayGoodbye: Bool) {
        let clock = ContinuousClock()
        let started = clock.now
        if sayGoodbye {
            serviceListener.announceQuit { [goodbyeSent] in goodbyeSent.raise() }
        }
        let mainQueue = MainQueueProbe()
        DispatchQueue.main.async { MainActor.assumeIsolated { mainQueue.ran = true } }

        let flush = engine.flushPersistentStateNow(timeout: Self.sessionEndBudget)
        Self.logStores(flush, logger: logger)
        let goodbyeSent = goodbyeSent
        let sent = MainRunLoopWait.run(until: started + Self.sessionEndBudget) { goodbyeSent.isRaised }
        let elapsed = Int(((clock.now - started) / .milliseconds(1)).rounded())
        let goodbyeText = sent ? (sayGoodbye ? "goodbye sent" : "goodbye sent by the menubar preparation") : "goodbye not confirmed in time"
        let queueText = mainQueue.ran ? "drained" : "not drained"
        logger.notice("quit answered on the first request in \(elapsed, privacy: .public) ms (\(goodbyeText, privacy: .public); main queue \(queueText, privacy: .public) during the wait): terminating")
        quit.answeredNow()
    }

    /// From now on a SIGTERM writes the persistent stores and exits, within `sigtermBackstop`, with no goodbye (ofs-285.10;
    /// the whole behavior is on `SIGTERMHandler`). main.swift calls this for the app itself before the run loop starts;
    /// the report runs keep SIGTERM's default action.
    ///
    /// The stores are written with `flushPersistentStateNow` inside the main-queue block, as a logout's quit writes them,
    /// so no main-actor work (a `dev-quit`, the menubar preparation) runs in between, and the terminate request that
    /// follows comes with the phase `prepared` and is answered at once (`QuitDecision`). No path here calls
    /// `serviceListener.announceQuit`: attached helpers see the link drop and reconnect, as they did before.
    func handleSIGTERM() {
        guard sigtermHandler == nil else { return }
        let logger = logger
        let steps = SIGTERMHandler.Steps(
            onMain: { body in DispatchQueue.main.async(execute: body) },
            begin: {
                MainActor.assumeIsolated {
                    // A SIGTERM wins over a quit warning that is up (ofs-aua): the alert goes, the signal's path is
                    // unchanged.
                    self.shell?.closeQuitWarning(because: "SIGTERM")
                    return self.quit.signalReceived()
                }
            },
            writeStores: { budget in
                MainActor.assumeIsolated { Self.logStores(self.engine.flushPersistentStateNow(timeout: budget), logger: logger) }
            },
            terminate: {
                MainActor.assumeIsolated {
                    self.quit.signalStoresWritten()
                    self.terminateAskedBySIGTERM = true
                    NSApp.terminate(nil)
                }
            },
            exitNow: { status in _exit(status) },
            after: SIGTERMHandler.afterOnGlobalQueue,
            log: { line, isError in
                if isError {
                    logger.error("\(line, privacy: .public)")
                } else {
                    logger.notice("\(line, privacy: .public)")
                }
            })
        let handler = SIGTERMHandler(budget: Self.storeFlushBudget, backstop: Self.sigtermBackstop, steps: steps)
        handler.install()
        sigtermHandler = handler
    }

    private static func logStores(_ flush: PersistentStateFlush, logger: Logger) {
        if flush.failures.isEmpty {
            logger.notice("stores written before quit: \(flush.description, privacy: .public)")
        } else {
            logger.error("stores written before quit: \(flush.description, privacy: .public)")
        }
    }

    /// Notes when NSWorkspace announces a logout, restart or shutdown, so a terminate request
    /// without a readable quit reason within `QuitOrigin.powerOffWindow` is still answered at once
    /// (`QuitOrigin.system(nil)`). AppKit posts it while handling a quit event with the reason as an
    /// attribute, just before `applicationShouldTerminate` (measured with the dev hook). It starts
    /// no flush: the flush takes milliseconds, and a cookie can still change between the
    /// announcement and the quit, so the quit must flush anyway.
    private func followPowerOff() {
        NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.willPowerOffNotification, object: nil, queue: .main
        ) { [weak self, logger] _ in
            let window = Int(QuitOrigin.powerOffWindow / .seconds(1))
            logger.notice("NSWorkspace announced a logout, restart or shutdown: a terminate request in the next \(window, privacy: .public) s is answered at once")
            MainActor.assumeIsolated { self?.powerOffAnnouncedAt = .now }
        }
    }

    /// The terminate line's note of the announcement, for example `; power-off announced 0 ms before`.
    /// The sitting step reads the gap a real logout leaves between the two from it.
    private static func describePowerOffAge(_ age: Duration) -> String {
        let milliseconds = Int((age / .milliseconds(1)).rounded())
        let stale = age > QuitOrigin.powerOffWindow ? ", too long ago to count" : ""
        return "; power-off announced \(milliseconds) ms before\(stale)"
    }

    func applicationWillTerminate(_ notification: Notification) {
        logger.info("terminating")
        // Each session's record on disk as it stands now, so the next launch brings the sessions back (ofs-3jg.19).
        registry.recordSessionsAtQuit()
        // Every session window closes before the process ends (ofs-ml8.2): the live pages leave their windows in place.
        engine.closeSessionWindows()
        history?.close(waitingAtMost: HistoryWiring.closeBudget)
        shell?.stop()
    }

    private func finishLaunching() async {
        // Before the launch probe's web view or any session's: no page may reach the system clipboard (ofs-vhe.32).
        // The factory installs it too; here a failure is logged at launch, and the menubar shows it.
        let clipboardGate = PasteboardGate.install()
        if !clipboardGate.isProtecting {
            logger.error("clipboard gate not in place: \(clipboardGate.detail, privacy: .public); no page will open")
        }
        // Likewise before any web view: no page's clipboard read may open WebKit's native Paste menu (ofs-vhe.34).
        let domPasteGate = DOMPasteRefusal.ensureInstalled()
        if domPasteGate.isProtecting {
            logger.info("DOM paste gate: \(domPasteGate.layers.map(\.rawValue).joined(separator: ", "), privacy: .public)")
        } else {
            logger.error("DOM paste gate not in place: \(domPasteGate.detail, privacy: .public); no page will open")
        }
        let forcedFailures = LaunchProbe.forcedFailures()
        let runsProbe = options != .capabilities(runsProbe: false)
        if runsProbe {
            await LaunchProbe.run(forcing: forcedFailures)
            // The probe's web view makes AppKit create a text-input window (ofs-iz7); it gets the
            // same policy as every other window of the app.
            HostWindowPolicy.adoptStrayWindows()
        }
        let report = CapabilityReport.current(forcedProbeFailures: forcedFailures, didRunProbe: runsProbe)
        shell?.showCapabilities(report)
        switch options {
        case .app:
            log(report)
            isLaunchFinished = true
            runWhenReady()
            registerLaunchAgentIfNeeded()
        case .shellReport(let seconds, let forcesActivation):
            await printShellReportAndExit(afterSeconds: seconds, forcingActivation: forcesActivation)
        case .capabilities: printAndExit(report)
        case .agent: preconditionFailure("agent commands run in main.swift, before the application starts")
        }
    }

    /// Registers the launch agent when someone other than launchd started the app, so the next
    /// helper connection can start it from here. A launch through the agent proves it works, so
    /// that case does nothing. The launch check is left to `--register`: it would start a second
    /// copy of the app. Once the agent is enabled, this copy steps aside for launchd's as soon as the
    /// person is done with it (ofs-y16).
    private func registerLaunchAgentIfNeeded() {
        guard !AgentRegistrar.isLaunchedByAgent else { return }
        let logger = self.logger
        let handOver = personHandOver
        Task.detached { [weak handOver] in
            do {
                let report = try AgentRegistrar.forRunningApp().ensureRegistered(verifyLaunch: false)
                logger.info("launch agent: \(report.statusAfter.rawValue, privacy: .public)")
                if report.statusAfter == .enabled {
                    await MainActor.run { handOver?.considerSteppingAside("the launch agent is registered") }
                }
            } catch AgentRegistrationError.notInAppBundle(let path) {
                logger.info("launch agent not registered: \(path, privacy: .public) is not in an app bundle")
            } catch {
                logger.error("launch agent registration failed: \(String(describing: error), privacy: .public)")
            }
        }
    }

    /// Logs each unavailable feature, so a degraded launch is visible in Console.
    private func log(_ report: CapabilityReport) {
        let unavailable = report.features.filter { $0.state == .unavailable }
        logger.info("SPI: \(report.features.count - unavailable.count, privacy: .public) of \(report.features.count, privacy: .public) features usable")
        for feature in unavailable {
            logger.error("SPI feature \(feature.identifier, privacy: .public) unavailable: \(feature.reasons.joined(separator: "; "), privacy: .public)")
        }
    }

    private func printAndExit(_ report: CapabilityReport) -> Never {
        do {
            FileHandle.standardOutput.write(try report.jsonData() + Data("\n".utf8))
            exit(0)
        } catch {
            FileHandle.standardError.write(Data("Offstage: cannot encode the capability report: \(error)\n".utf8))
            exit(1)
        }
    }

    /// Lets the shell run and prints what it saw. `forcingActivation` posts the notification the
    /// system sends when the app becomes active, once, so the counting path can be tested where a
    /// real activation is impossible: macOS refuses to activate a background app on a locked screen,
    /// and a real one would steal the user's focus.
    private func printShellReportAndExit(afterSeconds seconds: Double, forcingActivation: Bool) async -> Never {
        if forcingActivation { NotificationCenter.default.post(name: NSApplication.didBecomeActiveNotification, object: NSApp) }
        await Wait.observing(for: .seconds(seconds))
        guard let shell else { preconditionFailure("--shell-report starts the shell") }
        do {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
            FileHandle.standardOutput.write(try encoder.encode(shell.report()) + Data("\n".utf8))
            exit(0)
        } catch {
            FileHandle.standardError.write(Data("Offstage: cannot encode the shell report: \(error)\n".utf8))
            exit(1)
        }
    }
}

extension AppController {
    /// Each session's title as its row in the status menu shows it (ofs-4jv): its name, else its project folder, with the
    /// start of its id only where two rows would read the same. Notifications and reveal windows use the same words.
    static func shownTitles(of sessions: [HostSessionSummary]) -> [String: String] {
        let rows = SessionMenuRow.distinguished(sessions.map { SessionMenuRow(SessionMenuFacts($0), now: Date()) })
        var titles: [String: String] = [:]
        for row in rows { if let id = row.claudeSessionID, titles[id] == nil { titles[id] = row.title } }
        return titles
    }
}

extension SessionMenuFacts {
    /// The host's summary of a session, as the menu row wants it, with whether every session is paused (ofs-ml8.13),
    /// whether the person can show it and has it shown (ofs-ml8.3), and the questions its calls wait on (ofs-ml8.8).
    init(_ summary: HostSessionSummary, isPaused: Bool = false, canReveal: Bool = false, isRevealed: Bool = false,
         approvals: [SessionApprovalRow] = [], profileLogins: SessionProfileLogins? = nil,
         revealNote: SessionRevealNote? = nil, handoff pending: PendingHandoff? = nil) {
        self.init(
            claudeSessionID: summary.claudeSessionID, sessionName: summary.sessionName, projectFolder: summary.projectFolder,
            profile: summary.profile,
            tabTitle: summary.tabTitle, isDetached: summary.isDetached, keepUntil: summary.keepUntil,
            callsWorking: summary.callsWorking, callsWaitingForHuman: summary.callsWaitingForHuman, isPaused: isPaused,
            canReveal: canReveal, isRevealed: isRevealed, isReadOnly: summary.isReadOnly, approvals: approvals,
            profileLogins: profileLogins, revealNote: revealNote,
            // A call waiting for the person to take the page over makes the handoff card (ofs-l9d), with the agent's
            // reason and, until the person takes over, the deadline (ofs-ml8.6).
            handoff: AppHandoff.row(for: pending) ?? (summary.callsWaitingForHandoff > 0 ? SessionHandoffRow() : nil))
    }
}

/// A flag raised once from any thread and read on the main thread: the goodbye has gone out.
private final class Signal: Sendable {
    private let state = Mutex(false)

    func raise() { state.withLock { $0 = true } }
    var isRaised: Bool { state.withLock { $0 } }
}

/// Whether a block queued on the main queue ran during the logout quit's wait (`answerNow`).
@MainActor
private final class MainQueueProbe: Sendable {
    var ran = false
}
