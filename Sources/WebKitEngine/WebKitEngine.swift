import Credentials
import Foundation
import OffstageEngine
import SPIGuard
import WebKit

/// The WKWebView engine: the only `BrowserEngine` conformer.
@MainActor
public final class WebKitEngine: BrowserEngine, SessionAudioControl, SessionHostingControl, SessionClipboardControl, SessionInputRouteControl {
    private(set) var sessions: [SessionID: WebKitSession] = [:]

    /// Applied to the summary and error text of every ordinary action, and to the agent's script
    /// results and errors (`evaluate`): pass the app's redaction set, so a registered secret that
    /// WebKit quotes back is replaced.
    let redactor: @Sendable (String) -> String

    /// Whether the guarded cookie flush may be called: `persistence.cookie-flush` in the engine's SPI view (`spiFeatures`).
    /// Tests turn it off for one engine, to run the public fallback without changing the process-wide SPI snapshot under
    /// other suites.
    var isCookieFlushUsable: @MainActor () -> Bool = { SPIRegistry.isUsable(.cookieFlush) }

    /// The pids of the network processes WebKit runs for this app, or nil when they cannot be listed (`process.info`
    /// unavailable). The quit's flush reads it to tell a store with no network process left (ofs-e1k); tests replace it.
    var listNetworkProcesses: @MainActor () -> [pid_t]? = { try? SPIProcesses.networkingProcesses().map(\.pid) }

    /// When a persistent session's cookie changes are flushed while it has a page open (ofs-9q7, `CookieChangeFlush`), for
    /// sessions created after it is set; nil turns the change flush off. The product keeps `.standard`; tests turn it off
    /// for one engine to see the unload's and the quit's flushes alone, or to measure the loss without it.
    var cookieChangeFlush: CookieFlushPlan.Schedule? = .standard

    /// How the quit's public fallback waits for the network process's own write. Tests record the
    /// wait it asks for: the time it takes also counts whatever else holds the main actor.
    var fallbackSleep: @MainActor (Duration) async -> Void = { try? await Task.sleep(for: $0) }

    /// The folder under which each session saves its downloads, in a folder of its own (ofs-xqd.7), for sessions created
    /// after it is set. The app sets it to `downloads` in its state folder; an engine with none refuses every download, and
    /// a navigation to one is `EngineError.downloadBlocked`.
    public var downloadsRoot: URL?

    /// The agent-owned passkey authenticator a new session's pages answer `navigator.credentials` from (ofs-0y0.18,
    /// `PasskeyShim`), asked once per session as it is created, with the session's id (so its approvals can find the
    /// session's owner, ofs-0y0.19) and its storage (so a persistent profile keeps its passkeys and a non-persistent
    /// session's go with it). Nil, the default, or a nil answer installs no shim: the session's pages keep WebKit's own
    /// WebAuthn, which refuses an app without Apple's browser entitlement. The app sets it for every session.
    public var passkeys: (@MainActor (SessionID, SessionOptions.Storage) -> PasskeyAuthenticator?)?

    /// Whom a new session asks about a public page's navigation to a local address that the local network fence refused
    /// (ofs-e3o, `LocalNavigationQuestions.swift`), asked once per session as it is created, with the session's id (so the
    /// question can find the session's owner). Nil, the default, or a nil answer asks nobody: the fence refuses as before.
    /// The app sets it for every session.
    public var localNavigationQuestions: (@MainActor (SessionID) -> (any LocalNavigationAsking)?)?

    /// The most bytes one download may be, for sessions created after it is set (`DownloadPolicy.maximumBytes`).
    var downloadByteLimit: Int64 = DownloadPolicy.maximumBytes

    /// How long a confirm or prompt is held before it is dismissed, for sessions created after it is
    /// set. Tests shorten it; the product keeps the 10 minutes (ofs-vhe.17).
    var dialogHoldLimit: Duration = TabDialogs.defaultHoldLimit

    /// How tabs route input (ofs-vhe.10), for sessions created after it is set. The product keeps `.standard` (SPI, then
    /// script, each when the capability record lets it, with fallthrough); tests force one route, report the interaction
    /// SPI missing or inject a failing driver for one engine, without touching the process-wide registry.
    var inputRouter = InputRouter.standard

    /// How long an action at a ref waits for its element to become actionable (ofs-vhe.13, `ActionabilityLoop`), for
    /// sessions created after it is set: 5 s in the product, never more than the action's own timeout. Tests shorten it for
    /// one engine; `.zero` runs every check once and fails at the first finding, with no wait.
    var actionabilityCap = ActionabilityLoop.defaultCap

    /// How long an action of a session whose pages are in the person's window waits for them to hand the page back before it
    /// is refused (the human lease, ofs-ml8.4), for sessions created after it is set: 2 s in the product
    /// (`WebKitSession.defaultHumanLeaseWait`); tests shorten it for one engine.
    var humanLeaseWait = WebKitSession.defaultHumanLeaseWait

    /// Whether the clipboard gate is in place (ofs-vhe.32), for sessions created after it is set. The product installs
    /// `PasteboardGate` and reads its status; tests report it failed for one engine, to see every page call refused.
    var clipboardGate: @MainActor () -> PasteboardGate.Status = { ClipboardCapture.shared.ensureInstalled() }

    /// The DOM paste gate's status (ofs-vhe.34), for sessions created after it is set: the factory applies the layers it
    /// names before each web view and makes none when it is not protecting. The product installs `DOMPasteGate` with the
    /// engine's predicate; tests leave the request switch on (to see the backstop alone) or report the gate failed.
    var domPasteGate: WebViewFactory.DOMPasteGateStatus = { DOMPasteRefusal.ensureInstalled() }

    /// How long after its timeout an agent script call the page did not end may keep a hidden page's process awake before
    /// its view is replaced (ofs-zrb), for sessions created after it is set: 10 s in the product; tests shorten it.
    var abandonedCallGrace: Duration = WebKitSession.defaultAbandonedCallGrace

    /// Whether a hidden tab whose page needs rendering goes live on its own, in place, for sessions created after it is set
    /// (ofs-57v.15, ofs-24d, `LiveOnDemand.swift`): a page that waits on animation frames or animation ends, when an action's
    /// role or text target is missing or not ready, a condition wait is still unmet, a settle reached its cap, a screenshot is
    /// taken or an action fills a secret (a read alone never), and a page on a listed host (`stallingHosts`) as it loads. The
    /// app turns it on. It is off by default so the dev tools and the engine's own measurements see hidden hosting alone; tests
    /// turn it on for one engine.
    public var goesLiveOnDemand = false

    /// The hosts whose pages take a tab live as they load when going live on demand is on, for sessions created after it is
    /// set: the built-in list in the product; tests list their own loopback host.
    var stallingHosts = StallingHosts.builtIn

    /// What the local network fence treats as local (ofs-1r4), for sessions created after it is set: the product's lists. Tests
    /// set `LocalNetworkRules.Targets.testing` to stand a loopback name in for a local address.
    var localNetwork = LocalNetworkRules.Targets.product

    /// Every engine alive in this process, held weakly. They all share one network process, so a hard unload ends it
    /// only when none of them has a page loaded: the app runs a second engine during a dev gate run (ofs-vhe.21), and a
    /// test process runs many.
    private static let liveEngines = NSHashTable<WebKitEngine>.weakObjects()

    /// The SPI availability the engine's sessions read (`SPIFeatures`): the guards on each web view it makes, its sessions'
    /// configurations and stores, and its own checks. The product keeps the process-wide registry; a test gives an engine
    /// a view of its own (`SPIFeatures()`, which reads the registry until stubbed) and stubs that, so nothing else in the
    /// process sees the stub. The input router's capability record is set apart (`inputRouter`).
    let spiFeatures: SPIFeatures

    public init(redactingWith redactor: @escaping @Sendable (String) -> String = { $0 }, spiFeatures: SPIFeatures = .processWide) {
        self.redactor = redactor
        self.spiFeatures = spiFeatures
        isCookieFlushUsable = { spiFeatures.isUsable(.cookieFlush) }
        Self.liveEngines.add(self)
    }

    // MARK: Sessions and tabs

    /// The persistent stores the engine has opened, one object per identifier: every session on that identifier gets this
    /// same object, and no unload, at either depth, lets it go, nor does a session's end. A store object that is released
    /// takes its session-only cookies with it (spike 7, tier 3), and a profile's sessions share one live jar (ofs-5mq.2), so
    /// closing one session must not close the store under the others. Only idle tier 3 lets an object go
    /// (`releaseStoreWhenIdle`, `IdleStoreRelease.swift`), and only once no session of the engine holds it.
    private var persistentStores: [UUID: WKWebsiteDataStore] = [:]

    /// The store objects tier 3 let go, held weakly until WebKit frees them: a new session on the identifier before then gets
    /// the same object back, so the engine never has two objects for one store (the release of an old object while a new one
    /// runs is where ofs-3jg.18 dropped a cookie from the running store).
    private var releasedStores: [UUID: WeakStore] = [:]

    /// A store object held weakly.
    final class WeakStore {
        weak var store: WKWebsiteDataStore?
        init(_ store: WKWebsiteDataStore) { self.store = store }
    }

    /// The store a new session on `storage` uses: a fresh non-persistent store, or the one kept object for a persistent
    /// identifier, opened on first use, or opened again after tier 3 let it go (the object tier 3 let go while WebKit still
    /// holds it, else a new one, which reads the store from disk).
    func dataStore(for storage: SessionOptions.Storage) -> WKWebsiteDataStore {
        switch storage {
        case .ephemeral:
            return .nonPersistent()
        case .persistent(let identifier):
            if let kept = persistentStores[identifier] { return kept }
            let store = releasedStores.removeValue(forKey: identifier)?.store ?? WKWebsiteDataStore(forIdentifier: identifier)
            persistentStores[identifier] = store
            return store
        }
    }

    /// The kept store object for a persistent identifier, or nil before a session opened it and after tier 3 let it go. For
    /// tests.
    func keptStore(for identifier: UUID) -> WKWebsiteDataStore? {
        persistentStores[identifier]
    }

    /// The persistent sessions `endSession` ended, which stay in `sessions` as after any unload. Idle tier 3 forgets those on
    /// the store it releases, since they would otherwise hold its object open for good.
    private var endedSessions: Set<SessionID> = []

    /// Forgets the session and lets go of its store object (idle tier 3). A persistent store's object leaves the kept ones
    /// and is held weakly until WebKit frees it: another live session on it (a profile's other session) keeps it open while
    /// it lives, and a new session on the identifier meanwhile gets it back. Sessions ended for good on the same object go
    /// with it. Returns whether a live session of the engine still holds the object.
    func forgetSessionAndStore(_ session: WebKitSession) -> Bool {
        let store = session.dataStore
        sessions[session.id] = nil
        for (id, other) in sessions where other.dataStore === store && endedSessions.contains(id) {
            sessions[id] = nil
            endedSessions.remove(id)
        }
        endedSessions.remove(session.id)
        if let identifier = persistentStores.first(where: { $0.value === store })?.key {
            persistentStores[identifier] = nil
            releasedStores[identifier] = WeakStore(store)
        }
        releasedStores = releasedStores.filter { $0.value.store != nil }
        return sessions.values.contains { $0.dataStore === store }
    }

    /// The store object tier 3 let go for a persistent identifier while something still holds it, for tests: nil once WebKit
    /// freed it.
    func releasedStore(for identifier: UUID) -> WKWebsiteDataStore? {
        releasedStores[identifier]?.store
    }

    /// Whether a session of any engine in this process has a page loaded or released tabs waiting (`keepsNetworkProcess`).
    static var networkProcessInUse: Bool { anyEngineHasLoadedPages }

    public func createSession(_ options: SessionOptions) async throws(EngineError) -> SessionID {
        // The local network rule list goes on every view the factory makes, so it is compiled before the first (ofs-1r4).
        try await LocalNetworkRules.prepare(localNetwork)
        let id = SessionID(UUID().uuidString.lowercased())
        sessions[id] = WebKitSession(id: id, dataStore: dataStore(for: options.storage), spiFeatures: spiFeatures,
                                     dialogHoldLimit: dialogHoldLimit, inputRouter: inputRouter,
                                     actionabilityCap: actionabilityCap, clipboardGate: clipboardGate, domPasteGate: domPasteGate,
                                     abandonedCallGrace: abandonedCallGrace, cookieChangeFlush: cookieChangeFlush,
                                     isCookieFlushUsable: { [weak self] in self?.isCookieFlushUsable() ?? false }, redactor: redactor,
                                     downloadsFolder: downloadsRoot.map { DownloadPolicy.sessionFolder(in: $0, for: id) },
                                     downloadByteLimit: downloadByteLimit, passkeys: passkeys?(id, options.storage))
        if goesLiveOnDemand { sessions[id]?.liveOnDemand = stallingHosts }
        sessions[id]?.humanLeaseWait = humanLeaseWait
        sessions[id]?.localNetwork = localNetwork
        sessions[id]?.localNavigationAsker = localNavigationQuestions?(id)
        return id
    }

    /// Hidden, unless a session-level switch to live made new tabs the session's live one (`setHostingMode(.live, for:)`).
    public func openTab(in session: SessionID) async throws(EngineError) -> TabID {
        try await self.session(session).openTabFollowingHosting().id
    }

    /// Refused (`humanActive`) while the session's pages are in the person's window (ofs-ml8.3), once the human lease's brief
    /// wait for the hand-back has passed (ofs-ml8.4): closing a tab is an action, and the tab may be the one they are looking at.
    public func closeTab(_ tab: TabID) async throws(EngineError) {
        let session = try owner(of: tab)
        if await session.isHeldByPersonAfterLease() { throw .humanActive }
        session.closeTab(tab)
    }

    public func tabs(in session: SessionID) async throws(EngineError) -> [TabSummary] {
        try self.session(session).tabs.map(\.summary)
    }

    // MARK: Pages

    // Every call that needs the page runs through `WebKitSession.whileUnblocked`: while a held dialog
    // pauses the page it fails at once, naming the dialog, instead of waiting (ofs-vhe.17).

    public func navigate(_ tab: TabID, to target: NavigationTarget, timeout: Duration) async throws(EngineError) -> NavigationOutcome {
        let (session, page) = try lookup(tab)
        return try await session.whileUnblocked(page, failsAs: .navigation) { () async throws(EngineError) in
            try await page.navigate(to: target, timeout: timeout)
        }
    }

    /// A pure read: the clipboard capture counts it only while it runs and briefly after (ofs-vhe.35,
    /// `ClipboardCapture.CallKind.read`), since its scripts run in the agent world and no page code runs inside them.
    ///
    /// The fill lock applies as it does to `evaluate` (ofs-57v.7), in every mode: a lock held on the tab or on a tab its page
    /// can reach (its opener family) refuses the read before it starts, once the locks that guard nothing any more have been
    /// lifted (`WebKitSession.fillLock(blocking:liftingSpentWithin:)`), and a lock that engaged while the read ran (a
    /// secret fill that began meanwhile) drops what it read. A page script that copies a filled value into visible text in
    /// any encoding therefore gets nothing read between the fill and the commit of the document its submit loads, or the
    /// fields' clearing; the reader's scrubbing of filled fields (ofs-57v.5) still applies after the lock lifts.
    ///
    /// A read never takes a tab live (ofs-24d): on a hidden tab whose page waits on rendering it returns what the page shows
    /// with the wait (`PageContent.renderingWait`). With going live on demand on, the wait says what would take the tab
    /// live, so the reply can: `goesLiveOnDemand` (an action on something missing or not ready, a wait for it) and
    /// `screenshotGoesLive` (a screenshot, when the engine renders for screenshots); while the person has the session's
    /// window open nothing does, and the wait says so instead (`stayedHiddenBecause`). Nearly every real page asks for a
    /// frame now and then, and a read that went live for that left most pages live from their first read, unsuspended until
    /// idle hosting loaded them again.
    public func read(_ tab: TabID, as mode: ReadMode, timeout: Duration) async throws(EngineError) -> PageContent {
        let (session, target) = try lookup(tab)
        var content = try await readOnce(target, in: session, as: mode, timeout: timeout)
        guard session.liveOnDemand != nil, content.renderingWait != nil else { return content }
        if session.isRevealed {
            content.renderingWait?.stayedHiddenBecause = Self.readWhileRevealed
        } else {
            content.renderingWait?.goesLiveOnDemand = true
            content.renderingWait?.screenshotGoesLive = rendersForScreenshots
        }
        return content
    }

    /// Why a read's rendering wait says nothing takes the tab live: the person has the session's window open (ofs-24d).
    static let readWhileRevealed = "the person has this session's window open, and nothing takes the tab live while they do"

    /// The least time an action tried again after its tab went live on demand gets, whatever its own timeout left
    /// (ofs-57v.15).
    static let callAfterGoingLive: Duration = .seconds(5)

    /// One read, with the fill-lock checks around it. A lock that lets reads through after a one-time code that did not take
    /// (ofs-fwl, `allowReadsAfterRejectedCode`) does not refuse it; the read then comes back with every run of the code's
    /// characters scrubbed (`OneTimeCodeScrub`), as well as the filled field's value left out, as every read leaves it.
    private func readOnce(_ target: WebKitTab, in session: WebKitSession, as mode: ReadMode,
                          timeout: Duration) async throws(EngineError) -> PageContent {
        if let lock = await session.fillLock(blocking: target, liftingSpentWithin: min(timeout, Self.filledFieldCheckLimit), reading: true) {
            throw .fillLocked(lock)
        }
        let mark = session.fillLockMark(for: target)
        let outcome: Result<PageContent, EngineError>
        do {
            outcome = .success(try await session.whileUnblocked(target, kind: .read, observesOnly: true) { () async throws(EngineError) in
                try await target.read(as: mode, timeout: timeout)
            })
        } catch {
            outcome = .failure(error)
        }
        if let lock = session.fillLock(blocking: target, engagedSince: mark, reading: true) { throw .fillLocked(lock) }
        let content = try outcome.get()
        return session.rejectedCodeScrub(for: target)?.scrub(content) ?? content
    }

    public func perform(_ action: PageAction, in tab: TabID, timeout: Duration) async throws(EngineError) -> ActionOutcome {
        try await perform(action, sensitivity: .ordinary, in: tab, timeout: timeout)
    }

    /// The input router (ofs-vhe.10) picks the route and moves the action to the next one when a route cannot do it
    /// (`InputRouter`); the outcome names the route that ran and any that failed first.
    ///
    /// A role or text target is resolved to one ref first, against a new read that becomes the tab's held read
    /// (`WebKitTab.perform`, ofs-vhe.12); the router then sees the ref, and the outcome names it (`resolvedTarget`).
    ///
    /// A confirm or prompt the action raises that no pre-answer covers ends the action at once, with
    /// the dialog in `ActionOutcome.openedDialog`: the page is paused, so WebKit would not report the
    /// action done until the dialog is answered. That outcome names the route that was running when the dialog opened,
    /// and any that failed before it (`InputAttempt`); the cut-short call tries no other route.
    ///
    /// What the page wrote to the clipboard during the action, and the session alone could have written, comes back in
    /// `ActionOutcome.clipboardWrites`, its text through the redactor (ofs-vhe.32): the capture redacts the whole text
    /// before cutting it, and this passes the kept text through again, for a secret registered since. A failed action's
    /// writes, and any the engine cannot tie to this session alone, wait for the next `takePageNotices`.
    ///
    /// Going live on demand (ofs-57v.15, ofs-24d): an ordinary action on a hidden tab whose page waits on rendering, when
    /// its role or text target is not in the page, or its target is there but not ready in a way a frame can change (not
    /// visible, out of view, disabled, moving, covered, its input taken: `goesLiveFor`), makes the tab live in place, lets
    /// the page run what it waited on and tries the action once more, with what is left of its timeout (at least
    /// `callAfterGoingLive`); the session's next reply says so. When the switch cannot be made the not-found error carries
    /// the wait and the reason (`TargetNotFound.renderingWait`); a not-actionable error is as it was. An action carrying a
    /// secret is never tried again; it goes live before it acts instead, when the page waits on rendering (ofs-24d,
    /// `goLiveForCredential`), so it runs once, on the page as it renders, within its own timeout.
    public func perform(_ action: PageAction, sensitivity: ActionSensitivity, in tab: TabID,
                        timeout: Duration) async throws(EngineError) -> ActionOutcome {
        let (session, target) = try lookup(tab)
        // Home, End, PageUp or PageDown on a hidden tab goes live first (ofs-cmq, `goLiveForPress`).
        try await session.goLiveForPress(action, in: target)
        let started = ContinuousClock.now
        if sensitivity == .carriesSecret { await session.goLiveForCredential(target) }
        let failure: EngineError
        do {
            return try await performOnce(action, sensitivity: sensitivity, on: target, in: session,
                                         timeout: max(timeout - started.duration(to: .now), .zero))
        } catch {
            failure = error
        }
        guard sensitivity == .ordinary, session.liveOnDemand != nil, Self.goesLiveFor(failure),
              let wait = await session.renderingWaitAsCall(of: target) else {
            throw failure
        }
        if let stayed = await session.goLiveOnDemand(target, because: .renderingWait(wait), trigger: .action) {
            guard case .targetNotFound(var miss) = failure else { throw failure }
            var reported = wait
            reported.stayedHiddenBecause = stayed
            miss.renderingWait = reported
            throw .targetNotFound(miss)
        }
        await session.letPageRender(target)
        let left = timeout - started.duration(to: .now)
        return try await performOnce(action, sensitivity: sensitivity, on: target, in: session, timeout: max(left, Self.callAfterGoingLive))
    }

    /// Whether an ordinary action's failure on a hidden page that waits on rendering takes the tab live (ofs-24d): its
    /// target is missing, or an actionability check failed on something a frame can change (no box or not visible, out of
    /// view, disabled, moving, covered or its input taken), as the page found it. A read-only field, a clipped target and a
    /// finding judged from the read stay as they are.
    static func goesLiveFor(_ failure: EngineError) -> Bool {
        switch failure {
        case .targetNotFound: return true
        case .notActionable(let failure) where !failure.judgedFromRead:
            switch failure.finding {
            case .noBox, .outOfView, .hidden, .disabled, .unstable, .covered, .intercepted: return true
            case .notEditable, .clipped, .unreachable, .identityMismatch, .frameUnmapped: return false
            }
        default: return false
        }
    }

    /// One try of `perform(_:sensitivity:in:timeout:)`.
    private func performOnce(_ action: PageAction, sensitivity: ActionSensitivity, on target: WebKitTab, in session: WebKitSession,
                             timeout: Duration) async throws(EngineError) -> ActionOutcome {
        let redactor = redactor
        let attempt = InputAttempt(firstRoute: target.firstInputRoute(for: action))
        let started = ContinuousClock.now
        let outcome = try await session.whileUnblocked(target, failsAs: .action, ifDialogOpens: { dialog in
            .success(ActionOutcome(summary: nil, openedDialog: dialog, route: attempt.route, failedRoutes: attempt.failures,
                                   resolvedTarget: attempt.resolved))
        }) { () async throws(EngineError) in
            try await target.perform(action, sensitivity: sensitivity, redact: redactor, timeout: timeout, attempt: attempt)
        }
        let delivery = await ClipboardCapture.shared.deliver(to: session.clipboard, since: started)
        guard !delivery.writes.isEmpty else { return outcome }
        return outcome.withClipboardWrites(delivery.writes.map { $0.redacted(by: redactor) })
    }

    /// Resolves a role or text target on `tab` as an action would (ofs-vhe.12, `WebKitTab.locate`): a new read, which
    /// becomes the tab's held read, then the one element the locator matches there. Runs like every call that needs the
    /// page. Internal: the tests, the targeting measurement and the actionability retries (ofs-vhe.13) call it.
    func resolveTarget(_ locator: ElementLocator, in tab: TabID, timeout: Duration) async throws(EngineError) -> ResolvedTarget {
        let (session, target) = try lookup(tab)
        return try await session.whileUnblocked(target, failsAs: .action) { () async throws(EngineError) in
            try await target.locate(locator, timeout: timeout)
        }
    }

    /// The route `perform` would try first for `action` on `tab` now; nil when no route can take it (ofs-vhe.10).
    func inputRoute(for action: PageAction, in tab: TabID) throws(EngineError) -> ActionRoute? {
        try self.tab(tab).firstInputRoute(for: action)
    }

    /// Pins the sessions created after this to one input route, with no fallthrough (`InputRouter.Mode.only`), so a
    /// measurement of that route measures it alone: `harness/refs.zsh --route spi`. Not part of the engine protocol.
    @_spi(Check)
    public func pinInputRoute(_ route: ActionRoute) {
        inputRouter.mode = .only(route)
    }

    /// Sets the actionability cap (ofs-vhe.13) for the sessions created after this: `.zero` checks once and waits for
    /// nothing, so a measurement of where clicks land sees each refusal at once instead of after 5 s
    /// (`harness/refs.zsh`). Not part of the engine protocol; the product keeps 5 s.
    @_spi(Check)
    public func setActionabilityCap(_ cap: Duration) {
        actionabilityCap = cap
    }

    /// Treats the private symbols `disableList` names as missing in this engine's capability record, for the sessions
    /// created after this, as a launch with `OFFSTAGE_SPI_DISABLE` naming them makes the input router see them: a route
    /// whose interaction feature needs one is ruled out before anything is sent. The process-wide `SPIRegistry` is left
    /// alone (ofs-faf.34), so nothing else in the process changes. `harness/gate.zsh --target app` uses it to prove the
    /// app target goes red without the interaction SPI (ofs-vhe.21). Not part of the engine protocol.
    @_spi(Check)
    public func treatAsMissing(_ disableList: SPIDisableList) {
        guard !disableList.entries.isEmpty else { return }
        let record = SPIAvailability.evaluate(disableList: disableList)
        inputRouter.isUsable = { feature in record.status(of: feature).isUsable && SPIRegistry.isUsable(feature) }
    }

    /// The agent's script (ofs-5uz.7), in the page world or in `WebViewFactory.evaluateWorld`, never the agent world.
    /// The fill lock is checked before the script runs and again after it ends, whatever the outcome: a lock that
    /// engaged meanwhile (a secret fill on this tab or one its page can reach) drops the result or the exception,
    /// either of which could hold the secret. A field that still holds a secret an action filled, on this tab or one its
    /// page can reach, refuses the script the same way, lock or no lock (`FillLock.Reason.filledField`, ofs-57v.5): after a
    /// sign-in that failed without clearing its fields, a script could otherwise read the value. The result's strings and
    /// keys and the error's text go through the redactor here, before the tool encodes the result as JSON (whose escapes
    /// would hide a secret holding a quote or a backslash from the response contract's redaction).
    public func evaluate(_ script: String, arguments: [String: ScriptValue], world: ScriptWorld, in tab: TabID,
                         timeout: Duration) async throws(EngineError) -> ScriptValue {
        try await evaluate(script, arguments: arguments, world: world, repeatable: false, in: tab, timeout: timeout).value
    }

    /// The longest evaluate's filled-field check (`WebKitSession.filledFieldLock`, ofs-57v.5) may take before the script.
    static let filledFieldCheckLimit: Duration = .seconds(5)

    /// The agent's script as above, and for a repeatable one, once more in the new document when the page loaded another
    /// while it ran and the call got no answer (ofs-5uz.4, `WebKitTab.evaluateAgentScript(_:arguments:world:repeatable:timeout:mayRunAgain:)`).
    /// The whole call is one call into the page, with the fill-lock checks around both runs: the engagement mark is taken
    /// before the first, and the lock is checked again before the second, so a script never runs again in a page a lock
    /// engaged on meanwhile.
    public func evaluate(_ script: String, arguments: [String: ScriptValue], world: ScriptWorld, repeatable: Bool, in tab: TabID,
                         timeout: Duration) async throws(EngineError) -> ScriptResult {
        let (session, target) = try lookup(tab)
        // Read-only (ofs-5uz.32): the page wrapper does not reach an isolated world, so the agent's scripts are refused in
        // both worlds.
        if session.readOnly.isOn { throw .readOnly(.script) }
        if let lock = await session.fillLock(blocking: target, liftingSpentWithin: min(timeout, Self.filledFieldCheckLimit)) {
            throw .fillLocked(lock)
        }
        let mark = session.fillLockMark(for: target)
        let outcome: Result<ScriptResult, EngineError>
        do {
            outcome = .success(try await session.whileUnblocked(target) { () async throws(EngineError) in
                // A field that still holds a filled secret refuses the script, as a fill lock does (ofs-57v.5).
                if let lock = await session.filledFieldLock(blocking: target, timeout: min(timeout, Self.filledFieldCheckLimit)) {
                    throw .fillLocked(lock)
                }
                return try await target.evaluateAgentScript(script, arguments: arguments, world: world, repeatable: repeatable, timeout: timeout) {
                    () throws(EngineError) in
                    if let lock = session.fillLock(blocking: target) { throw .fillLocked(lock) }
                }
            })
        } catch {
            outcome = .failure(error)
        }
        if let lock = session.fillLock(blocking: target, engagedSince: mark) { throw .fillLocked(lock) }
        switch outcome {
        case .success(let result):
            return ScriptResult(value: result.value.redacted(by: redactor), ranAgainAfterNavigation: result.ranAgainAfterNavigation)
        case .failure(let error): throw error.redacted(by: redactor)
        }
    }

    /// A script of Offstage's own in the agent world (`WebViewFactory.agentWorld`), where the reader script, the
    /// DOM-quiet observer and the point route's guards live: for the checks, the tests and the dev tools (the probe, the
    /// silence and web-view checks), which read those. Agent-supplied code goes through
    /// `evaluate(_:arguments:world:in:timeout:)` and never runs here; this is outside `BrowserEngine`, so the tools cannot
    /// reach it. No fill-lock check: nothing here runs in a product path. Fails at once while a held dialog pauses the page.
    @_spi(Check)
    public func evaluate(_ script: String, arguments: [String: ScriptValue], in tab: TabID,
                         timeout: Duration) async throws(EngineError) -> ScriptValue {
        let (session, target) = try lookup(tab)
        return try await session.whileUnblocked(target) { () async throws(EngineError) in
            try await target.evaluate(script, arguments: arguments, timeout: timeout)
        }
    }

    // MARK: Screenshot (ofs-5uz.11)

    /// Whether a screenshot whose area holds a video only a rendering page shows takes a hidden page live for the capture
    /// and back (`WebKitSession.screenshot`). The product keeps it on (decision on ofs-1t4.7); tests turn it off for one
    /// engine to see the hidden capture alone.
    var rendersForScreenshots = true

    /// The tab's viewport or one element's box, as a PNG of the page's own pixels (`WebKitSession.screenshot`,
    /// docs/architecture.md "The screenshot tool"), captured as the tab is hosted: `takeSnapshot` needs no window, so
    /// nothing is shown; a hidden page goes live in its parked window only for a video in the area. The fill lock is
    /// applied as `evaluate` applies it (the screenshot part of ofs-5uz.12): checked before the capture, and again after it
    /// against an engagement mark taken at the start, so an image taken while a lock engaged (and maybe released) is
    /// dropped before anything leaves the engine, and no file is ever written for it. Runs like every call that needs the
    /// page: a held dialog fails it at once.
    public func screenshot(_ target: ScreenshotTarget, in tab: TabID, timeout: Duration) async throws(EngineError) -> Screenshot {
        if case .element(let ref) = target, ref.allSatisfy(\.isWhitespace) {
            throw .invalidRequest("an element screenshot needs a ref from a read of the page")
        }
        let (session, page) = try lookup(tab)
        if let lock = await session.fillLock(blocking: page, liftingSpentWithin: min(timeout, Self.filledFieldCheckLimit)) {
            throw .fillLocked(lock)
        }
        let mark = session.fillLockMark(for: page)
        let outcome: Result<Screenshot, EngineError>
        do {
            outcome = .success(try await session.screenshot(target, of: page, rendersOnDemand: rendersForScreenshots, timeout: timeout))
        } catch {
            outcome = .failure(error)
        }
        if let lock = session.fillLock(blocking: page, engagedSince: mark) { throw .fillLocked(lock) }
        return try outcome.get()
    }

    // MARK: PDF (ofs-xqd.12)

    /// The tab's page or viewport as a PDF (`WebKitTab.makePDF`). The fill lock is applied as a screenshot applies it: checked
    /// before, and again against an engagement mark taken at the start, so a PDF made while a lock engaged is dropped before it
    /// leaves the engine, and no file is ever written for it. Runs like every call that needs the page: a held dialog fails it
    /// at once; it only reads, so it runs while the person's window shows the page.
    public func pdf(_ area: PDFArea, in tab: TabID, timeout: Duration) async throws(EngineError) -> PDFCapture {
        let (session, page) = try lookup(tab)
        if let lock = await session.fillLock(blocking: page, liftingSpentWithin: min(timeout, Self.filledFieldCheckLimit)) {
            throw .fillLocked(lock)
        }
        let mark = session.fillLockMark(for: page)
        let outcome: Result<PDFCapture, EngineError>
        do {
            outcome = .success(try await session.whileUnblocked(page, kind: .read, observesOnly: true) { () async throws(EngineError) in
                try await page.makePDF(area, timeout: timeout)
            })
        } catch {
            outcome = .failure(error)
        }
        if let lock = session.fillLock(blocking: page, engagedSince: mark) { throw .fillLocked(lock) }
        return try outcome.get()
    }

    // MARK: Console (ofs-5uz.30)

    /// The tab's console entries (`ConsoleCapture`, docs/architecture.md "The console tool"). The fill lock is applied as
    /// a screenshot applies it: checked before the read and again against an engagement mark taken at the start, so
    /// what the page logged while a lock engaged is dropped before it leaves the engine, and the cursor stays where it
    /// was. A read is allowed in the person's window (it only reads). Runs like every call that needs the page: a held
    /// dialog fails it at once.
    public func console(_ range: ConsoleRange, in tab: TabID, timeout: Duration) async throws(EngineError) -> ConsoleRead {
        let (session, page) = try lookup(tab)
        if let lock = await session.fillLock(blocking: page, liftingSpentWithin: min(timeout, Self.filledFieldCheckLimit)) {
            throw .fillLocked(lock)
        }
        let mark = session.fillLockMark(for: page)
        let cursorBefore = page.consoleCursor
        let outcome: Result<ConsoleRead, EngineError>
        do {
            outcome = .success(try await session.whileUnblocked(page, kind: .read, observesOnly: true) { () async throws(EngineError) in
                try await page.readConsole(range, timeout: timeout)
            })
        } catch {
            outcome = .failure(error)
        }
        if let lock = session.fillLock(blocking: page, engagedSince: mark) {
            page.consoleCursor = cursorBefore
            throw .fillLocked(lock)
        }
        return try outcome.get()
    }

    // MARK: Fill lock (the seam, ofs-5uz.7; engaged and released since ofs-57v.7)

    /// The lock a script or a screenshot would meet now: the locks of `tab`'s opener family that guard nothing any more are
    /// lifted first, as a read lifts them (`WebKitSession.fillLock(blocking:liftingSpentWithin:)`). A lock that lets reads
    /// through (ofs-fwl) is answered with `FillLock.Reason.rejectedCode`: it still holds.
    public func fillLock(blocking tab: TabID) async throws(EngineError) -> FillLock? {
        let (session, target) = try lookup(tab)
        return await session.fillLock(blocking: target, liftingSpentWithin: Self.filledFieldCheckLimit)
    }

    /// Lets reads of the tab's page through its fill lock after a one-time code that did not take (ofs-fwl): see
    /// `BrowserEngine.allowReadsAfterRejectedCode` and `WebKitTab.allowReadsAfterRejectedCode`.
    public func allowReadsAfterRejectedCode(in tab: TabID) async throws(EngineError) -> Bool {
        try lookup(tab).tab.allowReadsAfterRejectedCode()
    }

    /// What became of the fields secret fills went into on the tab's page (ofs-m0j): see `BrowserEngine.filledFieldsState`
    /// and `WebKitTab.filledFieldsState`. A page a held dialog pauses is not asked (`unknown`).
    public func filledFieldsState(in tab: TabID) async throws(EngineError) -> FilledFieldsState {
        let (session, page) = try lookup(tab)
        do {
            return try await session.whileUnblocked(page, kind: .read) { () async throws(EngineError) -> FilledFieldsState in
                await page.filledFieldsState(timeout: Self.filledFieldCheckLimit)
            }
        } catch .blockedByDialog {
            return .unknown
        }
    }

    /// Engages the fill lock on `tab`, as an action carrying a secret does (`WebKitTab.perform`). For tests.
    func engageFillLock(on tab: TabID) throws(EngineError) {
        try self.tab(tab).engageFillLock()
    }

    /// Releases it at once, as a main-frame commit does. For tests.
    func releaseFillLock(on tab: TabID) throws(EngineError) {
        try self.tab(tab).releaseFillLock()
    }

    // MARK: Dialogs and page policies (ofs-vhe.17)

    public func openDialogs(in tab: TabID) async throws(EngineError) -> [PageDialog] {
        try self.tab(tab).dialogs.openDialogs
    }

    /// Refused (`humanActive`) while the session's pages are in the person's window (ofs-ml8.3), once the human lease's brief
    /// wait for the hand-back has passed (ofs-ml8.4), as every call that acts on a page is.
    public func answerDialog(_ answer: DialogAnswer, in tab: TabID) async throws(EngineError) -> PageDialog {
        let (session, page) = try lookup(tab)
        if await session.isHeldByPersonAfterLease() { throw .humanActive }
        guard let dialog = page.dialogs.answer(answer) else {
            throw .invalidRequest("no confirm or prompt is open on tab \(tab)")
        }
        return dialog
    }

    public func openFileChoosers(in tab: TabID) async throws(EngineError) -> [HeldFileChooser] {
        try self.tab(tab).fileChoosers.openChoosers
    }

    /// Refused (`humanActive`) while the session's pages are in the person's window (ofs-ml8.3), once the human lease's brief
    /// wait for the hand-back has passed (ofs-ml8.4): the person's own panel answers there.
    public func answerFileChooser(_ answer: FileChooserAnswer, in tab: TabID) async throws(EngineError) -> HeldFileChooser {
        let (session, page) = try lookup(tab)
        if await session.isHeldByPersonAfterLease() { throw .humanActive }
        guard let chooser = page.fileChoosers.answer(answer.files) else {
            throw .invalidRequest("no file chooser is open on tab \(tab)")
        }
        return chooser
    }

    /// The watch starts before `body`, so a load the page begins at once (a form a dialog answer submits) is not
    /// missed. The load is read as it stands when `body` returns: none began, it had not committed, or how it ended
    /// (`WebKitTab.state(of:)`). A page paused by a dialog then is not asked for its title.
    public func watchingNextLoad<Value: Sendable>(
        in tab: TabID, during body: @Sendable () async throws(EngineError) -> Value
    ) async throws(EngineError) -> (value: Value, load: MainFrameLoad) {
        let (session, page) = try lookup(tab)
        let load = page.watchNextLoad()
        let value: Value
        do throws(EngineError) {
            value = try await body()
        } catch {
            page.stopWatching(load)
            throw error
        }
        page.stopWatching(load)
        return (value, await page.state(of: load, readingTitle: session.blockingDialog(for: page) == nil && !page.isClosed))
    }

    public func answeringDialogs<Value: Sendable>(
        _ preAnswer: DialogPreAnswer, in tab: TabID,
        during body: @Sendable () async throws(EngineError) -> Value
    ) async throws(EngineError) -> Value {
        let dialogs = try self.tab(tab).dialogs
        let token = dialogs.beginPreAnswer(preAnswer)
        defer { dialogs.endPreAnswer(token) }
        return try await body()
    }

    /// The session's notices, and the clipboard writes of its pages that no action outcome carried (ofs-vhe.32): text
    /// through the redactor, a write another session could have made counted as withheld.
    public func takePageNotices(in session: SessionID) async throws(EngineError) -> PageNotices {
        let target = try self.session(session)
        var notices = target.takeNotices()
        let delivery = await ClipboardCapture.shared.deliver(to: target.clipboard)
        notices.clipboardWrites = delivery.writes.map { $0.redacted(by: redactor) }
        notices.withheldClipboardWrites = delivery.withheld
        notices.droppedClipboardWrites = delivery.dropped
        return notices
    }

    // MARK: Clipboard (ofs-vhe.32)

    /// The policy follows the person's reveal of the session (ofs-ml8.14): `personClipboard` while the session is shown to
    /// them, `captureForAgent` otherwise, and only the reveal changes it. Asking for the policy the session has changes
    /// nothing; asking for another is refused.
    public func setClipboardPolicy(_ policy: ClipboardPolicy, for session: SessionID) async throws(EngineError) {
        let target = try self.session(session)
        guard policy == target.clipboard.policy else {
            throw .invalidRequest("the clipboard policy follows the person's reveal of the session, and only the reveal changes it")
        }
    }

    public func clipboardPolicy(of session: SessionID) async throws(EngineError) -> ClipboardPolicy {
        try self.session(session).clipboard.policy
    }

    public func clipboardReadPolicy(of session: SessionID) async throws(EngineError) -> ClipboardReadPolicy {
        try self.session(session).clipboardReadPolicy
    }

    // MARK: Settle (ofs-vhe.14)

    /// Runs inside `whileUnblocked`, like every call that needs the page: a dialog held when the wait starts, or
    /// opened during it, ends it at once with `.heldDialog`, describing the signals as they were. A tab that closes
    /// during the wait ends it with `.tabClosed` (`WebKitTab.close` closes its signals).
    ///
    /// Going live on demand (ofs-57v.15, ofs-24d): a wait that reached its cap on a hidden tab reads what the page waits on
    /// at its end; when the page waits on rendering the tab goes live in place and the page is settled again with the same
    /// request, capped at what is left of the cap (at least `settleAfterGoingLive`). The outcome is the second wait's, timed
    /// from the first's start; the session's next reply says the tab went live. When the switch cannot be made the outcome
    /// carries the wait and the reason (`SettleOutcome.renderingWait`). A wait that settled reads nothing and leaves the tab
    /// hidden, whatever frames the page asked for: a read after it reports them. A zero cap (a snapshot of the signals) reads
    /// nothing.
    public func waitForSettle(in tab: TabID, _ request: SettleRequest) async throws(EngineError) -> SettleOutcome {
        let (session, page) = try lookup(tab)
        let started = ContinuousClock.now
        let readsRendering = session.liveOnDemand != nil && request.cap > .zero
        var outcome = try await settleOnce(page, in: session, request, readingRendering: readsRendering)
        guard readsRendering, let wait = outcome.renderingWait else { return outcome }
        outcome.renderingWait = nil
        if let stayed = await session.goLiveOnDemand(page, because: .renderingWait(wait), trigger: .settle) {
            var reported = wait
            reported.stayedHiddenBecause = stayed
            outcome.renderingWait = reported
            return outcome
        }
        var again = request
        again.cap = max(request.cap - started.duration(to: .now), Self.settleAfterGoingLive)
        var settled = try await settleOnce(page, in: session, again, readingRendering: false)
        settled.request = request
        settled.startedAt = outcome.startedAt
        settled.elapsed = started.duration(to: .now)
        return settled
    }

    /// The least cap the settle after a tab went live on demand gets (ofs-57v.15).
    static let settleAfterGoingLive: Duration = .seconds(2)

    /// Network quiet (ofs-78w, `NetworkQuietWait`): inside a page call like the settle, so a dialog that pauses the page ends
    /// it at once, with the timer lease given back there and then.
    public func waitForNetworkQuiet(in tab: TabID, _ request: NetworkQuietRequest) async throws(EngineError) -> NetworkQuietOutcome {
        let (session, page) = try lookup(tab)
        let wait = page.settle.makeNetworkQuietWait(request)
        if let dialog = session.blockingDialog(for: page) { return wait.outcome(.heldDialog(dialog)) }
        do {
            return try await session.whileUnblocked(page, observesOnly: true, ifDialogOpens: { dialog in
                wait.endTimerLease()
                return .success(wait.outcome(.heldDialog(dialog)))
            }) { () async throws(EngineError) in
                await wait.run()
            }
        } catch .blockedByDialog(let dialog) {
            return wait.outcome(.heldDialog(dialog))
        } catch .unknownTab {
            return wait.outcome(.tabClosed)
        }
    }

    /// One settle wait; with `readingRendering`, a wait that reached its cap on a hidden tab also reads what the page waits
    /// on (`SettleOutcome.renderingWait`).
    private func settleOnce(_ page: WebKitTab, in session: WebKitSession, _ request: SettleRequest,
                            readingRendering: Bool) async throws(EngineError) -> SettleOutcome {
        let wait = page.settle.makeWait(request)
        if let dialog = session.blockingDialog(for: page) { return wait.outcome(endingWith: .heldDialog(dialog)) }
        return try await session.whileUnblocked(page, observesOnly: true, ifDialogOpens: { dialog in
            wait.endTimerLease()
            return .success(wait.outcome(endingWith: .heldDialog(dialog)))
        }) {
            () async throws(EngineError) in
            var outcome = await wait.run()
            if readingRendering, outcome.reason == .cap { outcome.renderingWait = await page.renderingWait() }
            return outcome
        }
    }

    // MARK: Condition wait and focus (ofs-vhe.20)

    /// The wait tool's engine half (`ConditionWait`): inside a page call like the settle, so a dialog that pauses the page
    /// ends it at once (the wait's observations and lease released there and then) and a canceled task ends it too.
    ///
    /// Going live on demand (ofs-57v.15): a condition still unmet on a hidden tab reads what the page waits on 300 ms in, then
    /// once a second and at the timeout (`ConditionWait.renderingCheck`); when the page waits on rendering the wait stops,
    /// the tab goes live in place and the wait goes on for what is left of the timeout (at least `waitAfterGoingLive`), its
    /// outcome timed from the start; the session's next reply says the tab went live. When the switch cannot be made the
    /// wait goes on hidden, and a timeout carries the wait and the reason (`RenderingWait.stayedHiddenBecause`).
    public func waitForCondition(_ condition: PageCondition, in tab: TabID, timeout: Duration) async throws(EngineError) -> ConditionOutcome {
        let (session, page) = try lookup(tab)
        let started = ContinuousClock.now
        let goesLive = session.liveOnDemand != nil && !condition.isEmpty
        let (outcome, waitingOn) = try await conditionWait(condition, on: page, in: session, timeout: timeout, checkingRendering: goesLive)
        guard let waitingOn else { return outcome }
        let stayed = await session.goLiveOnDemand(page, because: .renderingWait(waitingOn), trigger: .wait)
        let left = max(timeout - started.duration(to: .now), Self.waitAfterGoingLive)
        var (rest, _) = try await conditionWait(condition, on: page, in: session, timeout: left, checkingRendering: false)
        rest.elapsed = started.duration(to: .now)
        if let stayed, rest.end == .timedOut {
            var reported = rest.renderingWait ?? waitingOn
            reported.stayedHiddenBecause = stayed
            rest.renderingWait = reported
        }
        return rest
    }

    /// The least time a condition wait goes on for after its tab went live on demand, whatever its timeout left (ofs-57v.15).
    static let waitAfterGoingLive: Duration = .seconds(2)

    /// One condition wait; with `checkingRendering`, one that stops early when the hidden page waits on rendering, returning
    /// the wait it found.
    private func conditionWait(_ condition: PageCondition, on page: WebKitTab, in session: WebKitSession, timeout: Duration,
                               checkingRendering: Bool) async throws(EngineError) -> (ConditionOutcome, RenderingWait?) {
        let wait = ConditionWait(tab: page, condition: condition, timeout: timeout)
        if checkingRendering { wait.renderingCheck = { [weak page] in await page?.renderingWait() } }
        if let dialog = session.blockingDialog(for: page) { return (wait.outcome(endingWith: .heldDialog(dialog)), nil) }
        do {
            return try await session.whileUnblocked(page, observesOnly: true, ifDialogOpens: { dialog in
                wait.end(abortingSlices: false)
                return .success((wait.outcome(endingWith: .heldDialog(dialog)), nil))
            }) { () async throws(EngineError) in
                var outcome = await wait.run()
                if let stopped = wait.stoppedForRendering { return (outcome, stopped) }
                // A condition still unmet on a hidden page: say whether the page waits on rendering that will not come while
                // the tab stays hidden (ofs-od0).
                if outcome.end == .timedOut, !condition.isEmpty { outcome.renderingWait = await page.renderingWait() }
                return (outcome, nil)
            }
        } catch .blockedByDialog(let dialog) {
            return (wait.outcome(endingWith: .heldDialog(dialog)), nil)
        } catch .unknownTab {
            // The tab closed while a hosting switch it waited for ran.
            return (wait.outcome(endingWith: .tabClosed), nil)
        }
    }

    public func focusedElement(in tab: TabID) async throws(EngineError) -> FocusedElement? {
        let (session, page) = try lookup(tab)
        let webView = page.webView
        return try await session.whileUnblocked(page, kind: .read, observesOnly: true) { () async throws(EngineError) -> FocusedElement? in
            try await FocusedElementReader.read(in: webView)
        }
    }

    /// The tab's settle signals, for tests (the requests it saw, its count history).
    func settleSignals(of tab: TabID) throws(EngineError) -> SettleSignals {
        try self.tab(tab).settle
    }

    // MARK: Audio

    public func setAudioMuted(_ isMuted: Bool, for session: SessionID) async throws(EngineError) {
        try self.session(session).setAudioMuted(isMuted)
    }

    public func isAudioMuted(of session: SessionID) async throws(EngineError) -> Bool {
        try self.session(session).isAudioMuted
    }

    public func silenceDiagnostics(of session: SessionID) async throws(EngineError) -> SilenceDiagnostics {
        try self.session(session).silenceDiagnostics
    }

    // MARK: Hosting

    // The hosting switch (ofs-3jg.3): `HostingSwitch.swift`.

    public func setHostingMode(_ mode: HostingMode, for session: SessionID) async throws(EngineError) {
        _ = try await switchHosting(mode, ofSession: session, liveTab: nil)
    }

    public func hostingMode(of session: SessionID) async throws(EngineError) -> HostingMode {
        try self.session(session).hostingMode
    }

    public func switchHosting(_ mode: HostingMode, ofSession session: SessionID, liveTab: TabID?) async throws(EngineError) -> [HostingSwitchReport] {
        let target = try self.session(session)
        if let liveTab, target.tab(liveTab) == nil { throw .unknownTab(liveTab) }
        return try await target.switchSessionHosting(mode, liveTab: liveTab)
    }

    public func switchHosting(_ mode: HostingMode, ofTab tab: TabID) async throws(EngineError) -> [HostingSwitchReport] {
        let (session, page) = try lookup(tab)
        return try await session.switchHosting(mode, of: page)
    }

    public func hostingMode(ofTab tab: TabID) async throws(EngineError) -> HostingMode {
        try self.tab(tab).hostingMode
    }

    // MARK: The session window (ofs-ml8.2)

    /// Brings a live tab to the front of its session's window, so the window shows it (`SessionWindow`). No navigation.
    /// Refused for a tab hosted hidden.
    public func showTab(_ tab: TabID) async throws(EngineError) {
        let (session, page) = try lookup(tab)
        try await session.showTab(page)
    }

    /// The tab the session's window shows; nil when the session has no live page.
    public func shownTab(in session: SessionID) throws(EngineError) -> TabID? {
        try self.session(session).shownTab?.id
    }

    /// Takes every session's live tabs out of their windows in place, closing every session window: the app calls it at
    /// quit. No navigation.
    public func closeSessionWindows() {
        for session in sessions.values { session.closeSessionWindow() }
    }

    // MARK: Input route pin (dev, ofs-5uz.3)

    /// Pins one session's input route, from the engine's own router: the mode, the named symbols treated as missing in a
    /// capability record of the session's own, on top of the engine's (`treatAsMissing`), and the dev faults (ofs-57v.10).
    /// The process-wide registry is left alone. A default pin gives the session the engine's router back.
    public func pinInputRoute(_ route: ActionRoute?, treatingAsMissing missing: [String], faults: [InputFault],
                              for session: SessionID) async throws(EngineError) -> InputRoutePin {
        let target = try self.session(session)
        let pin = InputRoutePin(route: route, missing: missing, faults: faults)
        target.setInputRouter(Self.router(pinnedBy: pin, from: inputRouter), pin: pin.isDefault ? nil : pin)
        return pin
    }

    public func inputRoutePin(of session: SessionID) async throws(EngineError) -> InputRoutePin {
        try self.session(session).inputPin ?? InputRoutePin(route: nil, missing: [])
    }

    /// `base` with `pin`'s mode, its symbols treated as missing and its faults.
    static func router(pinnedBy pin: InputRoutePin, from base: InputRouter) -> InputRouter {
        var router = base
        router.mode = pin.route.map { .only($0) } ?? .automatic
        router.faults = Set(pin.faults)
        if !pin.missing.isEmpty {
            let record = SPIAvailability.evaluate(disableList: SPIDisableList(entries: pin.missing))
            let usable = base.isUsable
            router.isUsable = { feature in record.status(of: feature).isUsable && usable(feature) }
        }
        return router
    }

    // MARK: State and lifetime

    public func exportState(of session: SessionID) async throws(EngineError) -> SessionState {
        let session = try self.session(session)
        let cookieStore = session.dataStore.httpCookieStore
        let cookies: [CookieRecord]
        do {
            cookies = try await awaitCallback("cookie export", timeout: .seconds(5)) { done in
                cookieStore.getAllCookies { cookies in done(cookies.map(CookieRecord.init)) }
            }
        } catch {
            throw EngineError(error)
        }
        return SessionState(cookies: cookies, tabURLs: session.tabs.compactMap { $0.webView.url })
    }

    public func importState(_ state: SessionState, into session: SessionID, timeout: Duration) async throws(EngineError) {
        let target = try self.session(session)
        for record in state.cookies {
            guard let cookie = record.httpCookie else { throw .invalidRequest("cookie \(record.name) for \(record.domain) is malformed") }
            do {
                try await awaitCallback("cookie import", timeout: .seconds(5)) { done in
                    target.dataStore.httpCookieStore.setCookie(cookie) { done(()) }
                }
            } catch {
                throw EngineError(error)
            }
            target.noteCookieActivity()
            // No page may be open to make the store report it, so the import counts as a change itself (ofs-9q7).
            target.cookieChanges?.changed()
        }
        for url in state.tabURLs {
            let tab = try target.openTab()
            // A page call like any other for the clipboard capture (ofs-vhe.32): the load's title fallback runs a script.
            let call = target.clipboard.beginCall()
            defer { target.clipboard.endCall(call) }
            _ = try await tab.navigate(to: .url(url), timeout: timeout)
        }
    }

    public func unload(_ session: SessionID, depth: UnloadDepth) async throws(EngineError) {
        _ = try await unloadReportingNetwork(session, depth: depth)
    }

    /// Ends a session for good (ofs-5mq.3): a hard unload, then, for a session on a non-persistent store, its cookies and
    /// site data are removed and the session is forgotten, so the store object goes with it. Releasing a non-persistent
    /// store ends its network session and everything it held in memory; the removal comes first when the shared network
    /// process is still running for another page, in case anything else still holds the store. When the unload ended the
    /// network process, the store's data went with it, and asking for a removal would only start a new one. A persistent
    /// store is a profile's: it stays open (`persistentStores`), and so does the session, as after any unload.
    public func endSession(_ id: SessionID) async {
        guard let target = sessions[id] else { return }
        let networkKept = (try? await unloadReportingNetwork(id, depth: .terminateProcesses)) ?? nil
        guard !target.isPersistent else {
            endedSessions.insert(id)
            return
        }
        if networkKept == true { await Self.removeAllData(of: target.dataStore) }
        sessions[id] = nil
    }

    /// How long `endSession` waits for WebKit to remove a non-persistent store's data.
    static let endRemovalTimeout: Duration = .seconds(2)

    /// Removes every kind of website data from `store`, waiting at most `endRemovalTimeout`.
    static func removeAllData(of store: WKWebsiteDataStore) async {
        _ = try? await awaitCallback("store data removal", timeout: endRemovalTimeout) { (done: @escaping @Sendable (Bool) -> Void) in
            store.removeData(ofTypes: WKWebsiteDataStore.allWebsiteDataTypes(), modifiedSince: .distantPast) { done(true) }
        }
    }

    /// `unload`, returning for a hard unload whether the shared network process was left running for another page (nil
    /// for a soft one).
    private func unloadReportingNetwork(_ session: SessionID, depth: UnloadDepth) async throws(EngineError) -> Bool? {
        let target = try self.session(session)
        let isHard = depth == .terminateProcesses
        // An unload ends the session's claim on its released tabs (ofs-3jg.8): nothing restores them after it.
        target.holdsReleasedTabs = false
        closePages(of: target, endingProcesses: isHard)
        // The streams end with the pages, before the wait below: the session stays usable, and a
        // tab opened in it during the flush keeps its events.
        target.finishEventStreams()
        // Write the session's cookies now, at both depths (ofs-1t4.22). The pages are gone, so
        // nothing changes them after this; without it, a change made in the last 2 s lives only in
        // the network process, and a quit, a crash or releasing the store would discard it. When
        // the network process is ended below it writes the jar itself, but it is often kept
        // running for other sessions. A flush that fails or is unavailable is no reason to keep
        // the pages: the quit flushes or waits again (`flushPersistentState`). A confirmed flush
        // also spares the quit this store until something changes it again. The change flush's
        // pending flush is dropped: this one covers it, and it would otherwise come after a hard
        // unload's termination, with nothing left to write; WebKit would answer it at once and
        // start no network process (ofs-9q7, `CookieChangeFlushTests.flushWithNoNetworkProcess`).
        target.cookieChanges?.cancelPending()
        _ = await flushCookies(of: target, timeout: CookieWriteWindow.unloadFlushTimeout)
        // The network process serves every store of every engine in this process, so end it only
        // when no engine has a page loaded, checked after the wait.
        guard isHard else { return nil }
        let keep = Self.anyEngineHasLoadedPages
        lastHardUnloadKeptNetworkProcess = keep
        if !keep { try? SPIConfiguration.terminateNetworkProcess(of: target.dataStore, features: spiFeatures) }
        return keep
    }

    /// Whether a session of any engine in this process has a page loaded.
    /// A session whose pages idle tier 2 released counts too: its store keeps its session-only cookies in that process for
    /// the restore (ofs-3jg.8).
    private static var anyEngineHasLoadedPages: Bool {
        liveEngines.allObjects.contains { $0.sessions.values.contains(where: \.keepsNetworkProcess) }
    }

    /// The hard-unload result of the last `unload(.terminateProcesses)`, for tests.
    private(set) var lastWebContentEnding: WebContentEndingReport?

    /// Whether idle tier 2 ends the released views' web content processes at once (`IdleRelease.swift`); false leaves them
    /// to WebKit, which ends each once its last page is gone: only a test that measures the release alone sets it.
    var endsProcessesAtIdleRelease = true
    /// What the last idle tier 2 did with the released views' processes, for tests.
    var lastIdleReleaseEnding: WebContentEndingReport?

    /// Whether the last `unload(.terminateProcesses)` left the shared network process running because a page was
    /// loaded in some engine of this process (`false`: it asked for the process to end), for tests.
    private(set) var lastHardUnloadKeptNetworkProcess: Bool?

    /// What the last idle tier 3 did, for tests (`IdleStoreRelease.swift`).
    var lastStoreRelease: StoreRelease?

    /// Closes every tab of `target` (held dialogs dismissed as `sessionUnloaded`, delegates detached,
    /// pending waits ended), then, for a hard unload, ends their WebContent processes
    /// (`endWebContentProcesses`). Its own hold on the web views ends when it returns, before the
    /// unload's cookie flush, so WebKit can end a process the termination left (ofs-vhe.28).
    private func closePages(of target: WebKitSession, endingProcesses: Bool) {
        let views = target.tabs.map(\.webView)
        for tab in target.tabs { target.closeTab(tab.id, because: .sessionUnloaded) }
        guard endingProcesses else { return }
        let report = endWebContentProcesses(of: views)
        lastWebContentEnding = report
        Self.unloadLog.notice("hard unload of session \(target.id.rawValue, privacy: .public): \(report.summary, privacy: .public)")
    }

    // MARK: Events

    public func events(for session: SessionID) async throws(EngineError) -> AsyncStream<EngineEvent> {
        try self.session(session).makeEventStream()
    }

    // MARK: Checks

    /// The tab's web view, for harnesses that must host it themselves (scripts/test-silence.zsh
    /// puts it in a window that is never shown). Not part of the engine protocol: the web view
    /// factory owns hosting in the product.
    @_spi(Check)
    public func webView(of tab: TabID) throws(EngineError) -> WKWebView {
        try self.tab(tab).webView
    }

    /// File choosers the tab's pages asked for, each canceled at once (docs/architecture.md, "Page policies"): the count
    /// `harness/gate.zsh --target app` reads to see that a trusted click on a file input reached the chooser and was
    /// refused (ofs-vhe.21). Not part of the engine protocol; reporting a refusal to the agent is ofs-5uz.15's.
    @_spi(Check)
    public func refusedFileChoosers(in tab: TabID) throws(EngineError) -> Int {
        try self.tab(tab).refusedFileChoosers
    }

    // MARK: Reader

    /// The tab's reader bridge (ofs-vhe.3). Internal until the read and action tools use it (ofs-vhe.6, ofs-vhe.12).
    /// Refused while a held dialog pauses the page, like every other call that needs it.
    func readerBridge(for tab: TabID) throws(EngineError) -> ReaderBridge {
        let (session, target) = try lookup(tab)
        if let dialog = session.blockingDialog(for: target) { throw .blockedByDialog(dialog) }
        return target.reader
    }

    /// The stable check on a ref of the tab's held read (ofs-vhe.4, `ReaderBridge.stability(of:bound:timeout:)`), run like
    /// every call that needs the page: it fails at once while a held dialog pauses the page, and a dialog that opens during
    /// the check ends it with `blockedByDialog`. `timeout` limits the whole check. Internal and wired to nothing yet: the
    /// actionability loop (ofs-vhe.13) will call the bridge from inside an action.
    func stability(of ref: String, in tab: TabID, bound: Duration = StableCheck.defaultBound, timeout: Duration = StableCheck.defaultTimeout,
                   unthrottlesTimers: Bool = true) async throws(EngineError) -> ReaderStability {
        let (session, target) = try lookup(tab)
        return try await session.whileUnblocked(target) { () async throws(EngineError) in
            try await target.reader.stability(of: ref, bound: bound, timeout: timeout, unthrottlesTimers: unthrottlesTimers)
        }
    }

    // MARK: Lookup

    func session(_ id: SessionID) throws(EngineError) -> WebKitSession {
        guard let session = sessions[id] else { throw .unknownSession(id) }
        return session
    }

    private func owner(of tab: TabID) throws(EngineError) -> WebKitSession {
        guard let session = sessions.values.first(where: { $0.tab(tab) != nil }) else { throw .unknownTab(tab) }
        return session
    }

    func tab(_ id: TabID) throws(EngineError) -> WebKitTab {
        try lookup(id).tab
    }

    func lookup(_ id: TabID) throws(EngineError) -> (session: WebKitSession, tab: WebKitTab) {
        let session = try owner(of: id)
        guard let tab = session.tab(id) else { throw .unknownTab(id) }
        return (session, tab)
    }
}
