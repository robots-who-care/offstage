import Credentials
import Foundation
import OffstageEngine
import SPIGuard
import WebKit

/// One browser session: a data store, its tabs in opening order, and its event listeners.
@MainActor
final class WebKitSession: TabLifecycleHandling {
    let id: SessionID
    let dataStore: WKWebsiteDataStore
    /// The SPI availability the session's web views, configurations and store calls read: the engine's
    /// (`WebKitEngine.spiFeatures`).
    let spiFeatures: SPIFeatures
    private(set) var tabs: [WebKitTab] = []
    /// Every session starts muted and stays muted until `setAudioMuted(false)`; tabs opened
    /// later take the current state, and revealing a session never changes it.
    private(set) var isAudioMuted = true
    /// Whether a tab opened by `openTabFollowingHosting` becomes the session's live tab: set by a session-level switch to
    /// live, cleared by one to hidden (ofs-3jg.3, `HostingSwitch.swift`).
    var opensTabsLive = false
    /// `.live` while a tab is live or the next tab opens live; `.hidden` otherwise, and from creation.
    var hostingMode: HostingMode { opensTabsLive || tabs.contains { $0.hostingMode == .live } ? .live : .hidden }
    /// The hosting switch's state: one switch at a time, and the tabs page calls wait for while one runs.
    let hostingSwitches = HostingSwitchState()
    /// The session's one host window (ofs-ml8.2): it holds every live view of the session, and exists only while one does.
    let sessionWindow = SessionWindow()
    private var listeners: [UUID: AsyncStream<EngineEvent>.Continuation] = [:]
    private var stopwatch = HostingStopwatch()
    /// How long a confirm or prompt is held before it is dismissed; tests shorten it.
    let dialogHoldLimit: Duration
    /// Where the session's downloads are saved (ofs-xqd.7); nil refuses them.
    let downloadsFolder: URL?
    /// The most bytes one download may be.
    let downloadByteLimit: Int64
    /// Answers the `navigator.credentials` passkey calls of the session's pages, popups included (ofs-0y0.18,
    /// `PasskeyShim`); nil installs no shim.
    let passkeys: PasskeyAuthenticator?
    /// How the session's tabs, popups included, route input (ofs-vhe.10). A dev pin replaces it (`setInputRouter`).
    private(set) var inputRouter: InputRouter
    /// The dev pin the router came from (ofs-5uz.3), or nil for the engine's own routing.
    private(set) var inputPin: InputRoutePin?
    /// How long the session's tabs wait for an element to become actionable (ofs-vhe.13); tests shorten it.
    let actionabilityCap: Duration
    /// The session's side of the clipboard capture (ofs-vhe.32): its page calls, whether it has pages, its policy.
    let clipboard: ClipboardCapture.Sink
    /// Whether the clipboard gate is in place. No page opens, and no call reaches one, unless it is (fail closed).
    /// Tests report it failed for one engine (`WebKitEngine.clipboardGate`).
    let clipboardGate: @MainActor () -> PasteboardGate.Status
    /// The DOM paste gate's status, read by the factory before each of the session's web views, popups included
    /// (ofs-vhe.34). Tests leave the request switch on, or report the gate failed, for one engine (`WebKitEngine.domPasteGate`).
    let domPasteGate: WebViewFactory.DOMPasteGateStatus
    /// How long after its timeout an agent script call the page did not end may keep a hidden page's process awake
    /// before the view is replaced (ofs-zrb, `AbandonedCalls.swift`); tests shorten it.
    let abandonedCallGrace: Duration
    /// The hosting switches the session made on its own (the abandoned-call fallback, a screenshot's detour, going live on
    /// demand), newest last, for `status`.
    var automaticSwitches: [HostingSwitchReport] = []
    /// Going live on demand (ofs-57v.15, `LiveOnDemand.swift`): the hosts listed as stalling while hidden when it is on, nil
    /// when it is off. The engine sets it as it makes the session (`WebKitEngine.goesLiveOnDemand`).
    var liveOnDemand: StallingHosts?
    /// Flushes the store's cookies shortly after each change while a page is open (ofs-9q7). Nil for a non-persistent
    /// store, and when the engine's change flush is off.
    private(set) var cookieChanges: CookieChangeFlush?
    /// The read-only switch (ofs-5uz.32, `ReadOnly.swift`): off from creation. Its layers go on every view the session
    /// makes while it is on, popups and replacement views included, before their first load.
    let readOnly = ReadOnlyMode()
    /// How long an action of this session waits for the person to hand its page back before the engine refuses it while the
    /// pages are in their window (the human lease, ofs-ml8.4): `defaultHumanLeaseWait` in the product; the engine sets it as
    /// it makes the session (`WebKitEngine.humanLeaseWait`), and tests shorten it.
    var humanLeaseWait = WebKitSession.defaultHumanLeaseWait
    /// What the local network fence treats as local in the session's tabs (ofs-1r4): the product's lists; set by the engine
    /// as it makes the session (`WebKitEngine.localNetwork`), for tests.
    var localNetwork = LocalNetworkRules.Targets.product
    /// Whom the session asks about its pages' refused navigations to local addresses (ofs-e3o): the engine's
    /// (`WebKitEngine.localNavigationQuestions`), set as it makes the session; nil asks nobody.
    var localNavigationAsker: (any LocalNavigationAsking)?
    /// The questions waiting on the person, the hosts a denial keeps quiet, and how many questions each tab's page has
    /// asked (`LocalNavigationQuestions.swift`).
    var localQuestions = LocalNavigationQuestionBook()
    /// How long an allowed address waits to open while a secret fill types into the page that asked, or a dialog holds
    /// it, before the question is withdrawn instead (`WebKitSession.defaultLocalQuestionOpenWait`); tests shorten it.
    var localQuestionOpenWait = WebKitSession.defaultLocalQuestionOpenWait
    /// Whether a view is in the person's session window now; tests stand in for the reveal.
    var isShownToPerson: @MainActor (WKWebView) -> Bool = { NativePopupSuppression.isRevealed($0) }
    /// Whether the session's window is open in front of the person now (`isRevealed`), whichever of its tabs it shows:
    /// the window's sidebar then carries the session's questions, and no notification is posted. Tests stand in for it.
    var isWindowShownToPerson: @MainActor (WebKitSession) -> Bool = { $0.isRevealed }

    /// `dataStore` is the engine's (`WebKitEngine.dataStore(for:)`): a fresh non-persistent store, or the one object the
    /// engine keeps for a persistent identifier and shares with every session on it. `redactor` is the engine's: the
    /// clipboard capture runs it over a write's whole text before cutting it.
    init(id: SessionID, dataStore: WKWebsiteDataStore, spiFeatures: SPIFeatures = .processWide,
         dialogHoldLimit: Duration = TabDialogs.defaultHoldLimit,
         inputRouter: InputRouter = .standard, actionabilityCap: Duration = ActionabilityLoop.defaultCap,
         clipboardGate: @escaping @MainActor () -> PasteboardGate.Status = { ClipboardCapture.shared.ensureInstalled() },
         domPasteGate: @escaping WebViewFactory.DOMPasteGateStatus = { DOMPasteRefusal.ensureInstalled() },
         abandonedCallGrace: Duration = WebKitSession.defaultAbandonedCallGrace,
         cookieChangeFlush: CookieFlushPlan.Schedule? = nil,
         isCookieFlushUsable: @escaping @MainActor () -> Bool = { SPIRegistry.isUsable(.cookieFlush) },
         redactor: @escaping @Sendable (String) -> String = { $0 },
         downloadsFolder: URL? = nil, downloadByteLimit: Int64 = DownloadPolicy.maximumBytes, passkeys: PasskeyAuthenticator? = nil) {
        self.id = id
        self.spiFeatures = spiFeatures
        self.passkeys = passkeys
        self.downloadsFolder = downloadsFolder
        self.downloadByteLimit = downloadByteLimit
        self.abandonedCallGrace = abandonedCallGrace
        self.dialogHoldLimit = dialogHoldLimit
        self.inputRouter = inputRouter
        self.actionabilityCap = actionabilityCap
        self.clipboardGate = clipboardGate
        self.domPasteGate = domPasteGate
        clipboard = ClipboardCapture.shared.register(label: id.rawValue, redactingWith: redactor)
        self.dataStore = dataStore
        readOnly.session = self
        if let schedule = cookieChangeFlush, dataStore.isPersistent {
            cookieChanges = CookieChangeFlush(dataStore: dataStore, schedule: schedule, features: spiFeatures,
                                              isUsable: isCookieFlushUsable) { [weak self] askedAt in
                self?.noteCookieFlush(askedAt: askedAt)
            }
        }
    }

    /// The store stops being observed before the change flush goes with the session.
    isolated deinit {
        cookieChanges?.stopObserving(flushingLast: false)
    }

    var hasLoadedPages: Bool { !tabs.isEmpty }

    /// Set while idle tier 2 has released tabs of the session that a restore will open again (ofs-3jg.8,
    /// `IdleRelease.swift`); cleared by the restore. The session's store holds its session-only cookies meanwhile, in the
    /// shared network process, so a hard unload of another session must not end that process (`keepsNetworkProcess`).
    var holdsReleasedTabs = false

    /// Whether the shared network process must keep running for this session: it has a page loaded, or idle tier 2 released
    /// its pages and keeps its store for their restore (session-only cookies live only in that process).
    var keepsNetworkProcess: Bool { hasLoadedPages || holdsReleasedTabs }

    /// Routes the session's input by `router` from now on, in its open tabs and the tabs it opens later (ofs-5uz.3).
    func setInputRouter(_ router: InputRouter, pin: InputRoutePin?) {
        inputRouter = router
        inputPin = pin
        for tab in tabs { tab.inputRouter = router }
    }

    /// True when the session's cookies and site data outlive the app.
    var isPersistent: Bool { dataStore.isPersistent }

    /// The last moment something could have changed the store's cookies: now while a page is
    /// open, otherwise when the last page closed or cookies were imported. Nil if neither ever
    /// happened. A quit without the cookie flush waits until this is old enough for the network
    /// process to have written it (`CookieWriteWindow`).
    var lastCookieActivity: ContinuousClock.Instant? {
        hasLoadedPages ? .now : lastCookieActivityMark
    }
    private var lastCookieActivityMark: ContinuousClock.Instant?

    /// Records a cookie change made without a page, such as an import.
    func noteCookieActivity() {
        lastCookieActivityMark = .now
    }

    /// When the last flush of this store that WebKit confirmed was asked for. Nil if none was.
    private(set) var lastConfirmedCookieFlush: ContinuousClock.Instant?

    /// Records a flush WebKit confirmed, by the moment it was asked for: a change made while it
    /// ran may have missed it, so only changes before that moment count as written.
    func noteCookieFlush(askedAt instant: ContinuousClock.Instant) {
        lastConfirmedCookieFlush = max(lastConfirmedCookieFlush ?? instant, instant)
    }

    /// True when something may have changed the store's cookies since the last confirmed flush:
    /// a page is open, or the last cookie activity came after that flush was asked for. False for a
    /// store nothing ever touched, and for one an unload flushed with nothing changing since.
    var hasUnflushedCookieActivity: Bool {
        guard let activity = lastCookieActivity else { return false }
        guard let flushed = lastConfirmedCookieFlush else { return true }
        return activity > flushed
    }

    /// Tabs one session may hold. A page that keeps calling `window.open` gets null past this.
    static let maximumTabs = 24

    /// A new tab hosted `hosting`. The hosting switch's rule (at most one live page) is the caller's: `openTabFollowingHosting`.
    /// `id` and `index` are a restore's (ofs-3jg.11): the released tab's own id, put back at its place among the tabs; a new
    /// tab gets a fresh id and goes last.
    func openTab(hosting: HostingMode = .hidden, id: TabID? = nil, at index: Int? = nil) throws(EngineError) -> WebKitTab {
        try requireClipboardGate()
        if let id, tab(id) != nil { throw .invalidRequest("tab \(id) is open already") }
        let tab = try WebKitTab(id: id ?? Self.newTabID(), dataStore: dataStore, startsMuted: isAudioMuted,
                                hosting: hosting, lifecycle: self, dialogHoldLimit: dialogHoldLimit, domPasteGate: domPasteGate,
                                features: spiFeatures, prepare: readOnly.prepare, sessionWindow: sessionWindow, emit: eventSink)
        tab.inputRouter = inputRouter
        tab.actionabilityCap = actionabilityCap
        if let passkeys { PasskeyShim.install(on: tab.webView, authenticator: passkeys) }
        register(tab, at: index)
        return tab
    }

    private static func newTabID() -> TabID { TabID(UUID().uuidString.lowercased()) }

    private var eventSink: EventSink { { [weak self] event in self?.broadcast(event) } }

    private func register(_ tab: WebKitTab, at index: Int? = nil) {
        tab.onScriptCallAbandoned = { [weak self] tab, call in
            if let self { self.scriptCallAbandoned(call, on: tab) } else { tab.sendEnd(for: call) }
        }
        tab.readOnly = readOnly
        // A refusal on a page in the person's window may be their own click (the agent's actions wait while they hold it),
        // so its notice says so (ofs-4h1). Each refusal asks the person whether to open it (ofs-e3o): in the window's
        // sidebar while the session's window is open, whether or not it shows this tab, since the sidebar carries every
        // question of the session and no notification is posted meanwhile.
        tab.onLocalNavigationRefused = { [weak self, weak tab] refusal, attempt in
            guard let self else { return }
            var refusal = refusal
            if let tab {
                refusal.whileRevealed = self.isShownToPerson(tab.webView)
                let inWindow = refusal.whileRevealed || self.isWindowShownToPerson(self)
                refusal.waitsOnPerson = self.askAboutLocalNavigation(attempt, in: tab, inSessionWindow: inWindow)
                refusal.askedInSessionWindow = refusal.waitsOnPerson && inWindow
            }
            self.record(.localNavigationRefused(refusal))
        }
        tab.allowsLocalHost = { [weak self] host in self?.allowsLocalHost(host) ?? false }
        if localNetwork != .product { tab.localNetwork = localNetwork }
        // A commit may take the tab live on demand, or back to hidden (ofs-57v.15), and withdraws a question about a local
        // navigation its earlier page asked (ofs-e3o).
        tab.onDocumentCommit = { [weak self] tab in
            self?.mainFrameCommitted(in: tab)
            self?.localQuestionsPageCommitted(in: tab)
        }
        // The request log notes the requests sent while a fill lock blocks the page (the requests tool, ofs-xqd.3).
        tab.settle.requests.fillLockHeld = { [weak self, weak tab] in
            guard let self, let tab else { return false }
            return self.fillLock(blocking: tab) != nil
        }
        if let index { tabs.insert(tab, at: min(max(index, 0), tabs.count)) } else { tabs.append(tab) }
        noteHostingState()
        // The page can change cookies from now on (ofs-9q7).
        cookieChanges?.startObserving()
    }

    // MARK: Popups

    /// A page opened a window. It becomes a tab of this session, built by the factory like any other and hosted like its
    /// opener (hidden, or live with a live opener: the two share a process and an opener link, and the opener's own input
    /// may need its window), and the session's listeners hear `tabOpened` before its first navigation event. A live popup
    /// enters the session window at the front, covering its opener (ofs-ml8.2).
    func tab(_ opener: TabID, wantsPopupWith configuration: WKWebViewConfiguration) -> WKWebView? {
        guard tabs.count < Self.maximumTabs, clipboardGate().isProtecting,
              let webView = try? WebViewFactory.makePopupWebView(configuration: configuration, startsMuted: isAudioMuted,
                                                                 domPasteGate: domPasteGate, features: spiFeatures,
                                                                 prepare: readOnly.prepare)
        else { return nil }
        // The factory gave the popup a fresh user content controller, so the shim goes on again before its first load.
        if let passkeys { PasskeyShim.install(on: webView, authenticator: passkeys) }
        let tab = WebKitTab(id: Self.newTabID(), webView: webView, hosting: self.tab(opener)?.hostingMode ?? .hidden, lifecycle: self,
                            openedBy: opener, dialogHoldLimit: dialogHoldLimit, sessionWindow: sessionWindow, emit: eventSink)
        tab.inputRouter = inputRouter
        tab.actionabilityCap = actionabilityCap
        register(tab)
        broadcast(.tabOpened(tab.id, openedBy: opener))
        return webView
    }

    func tabWindowDidClose(_ id: TabID) {
        closeTab(id)
    }

    /// Mutes or unmutes every tab, and the ones opened afterward.
    func setAudioMuted(_ isMuted: Bool) throws(EngineError) {
        for tab in tabs { try tab.setAudioMuted(isMuted) }
        isAudioMuted = isMuted
    }

    /// Time spent hidden, live and with no page open, for the session diagnostics.
    var hostingTimes: HostingTimes { stopwatch.times() }

    func noteHostingState() {
        stopwatch.enter(tabs.isEmpty ? .unloaded : .hosted(hostingMode))
        clipboard.setHasPages(!tabs.isEmpty)
    }

    // MARK: Clipboard (ofs-vhe.32)

    /// Refuses when the clipboard gate is not in place.
    func requireClipboardGate() throws(EngineError) {
        let status = clipboardGate()
        guard status.isProtecting else { throw ClipboardCapture.refusal(status) }
    }

    func pageResumed() {
        clipboard.noteActivity()
    }

    /// The session's silence state and the beeps its tabs swallowed.
    var silenceDiagnostics: SilenceDiagnostics {
        SilenceDiagnostics(isAudioMuted: isAudioMuted, audioMuteMethod: PageAudioMuting.method(in: spiFeatures),
                           beepsSuppressed: tabs.reduce(0) { $0 + $1.suppressedBeepCount })
    }

    func tab(_ id: TabID) -> WebKitTab? {
        tabs.first { $0.id == id }
    }

    /// Closes the tab. A dialog it holds is dismissed and reported with `reason`.
    func closeTab(_ id: TabID, because reason: DialogDismissal = .tabClosed) {
        guard let index = tabs.firstIndex(where: { $0.id == id }) else { return }
        tabs.remove(at: index).close(because: reason)
        localQuestionsTabClosed(id)
        noteCookieActivity()  // the page could set cookies until now
        // No page is left to change them: stop observing, and flush once more for a change still on its way (an unload
        // flushes at once instead: `WebKitEngine.unload`).
        if tabs.isEmpty { cookieChanges?.stopObserving(flushingLast: true) }
        noteHostingState()
        broadcast(.tabClosed(id))
    }

    /// Releases the tab for idle tier 2 (ofs-3jg.8): it closes as `closeTab` closes it (a dialog held is dismissed as an
    /// unload, which the release's checks rule out, its delegates detached, its waits ended), so its view goes and WebKit ends
    /// the page's process once its last page is gone; but no `tabClosed` goes to the listeners, since the tab is not gone
    /// for the agent: a restore opens it again with the same id.
    func releaseTab(_ id: TabID) {
        guard let index = tabs.firstIndex(where: { $0.id == id }) else { return }
        tabs.remove(at: index).close(because: .sessionUnloaded)
        localQuestionsTabClosed(id)
        noteCookieActivity()
        if tabs.isEmpty { cookieChanges?.stopObserving(flushingLast: true) }
        noteHostingState()
    }

    /// A new stream of this session's events. Each caller gets its own stream.
    func makeEventStream() -> AsyncStream<EngineEvent> {
        let (stream, continuation) = AsyncStream<EngineEvent>.makeStream(bufferingPolicy: .bufferingNewest(256))
        let key = UUID()
        listeners[key] = continuation
        continuation.onTermination = { [weak self] _ in
            Task { @MainActor in self?.listeners[key] = nil }
        }
        return stream
    }

    /// Ends every event stream, as `unload` promises. Later `makeEventStream` calls start new ones.
    func finishEventStreams() {
        for continuation in listeners.values { continuation.finish() }
        listeners.removeAll()
    }

    private func broadcast(_ event: EngineEvent) {
        for continuation in listeners.values { continuation.yield(event) }
    }

    // MARK: Page policies (ofs-vhe.17)

    /// The most notices one reply carries; later ones are counted, not kept.
    static let maximumNotices = 20

    private var notices: [PageNotice] = []
    private var droppedNotices = 0
    var dialogWatchers: [UUID: @MainActor (PageDialog) -> Void] = [:]

    func record(_ notice: PageNotice) {
        // The same native surface asked again before the reply is one notice with a count (ofs-5uz.15).
        if case .surfaceRefused(let refusal) = notice,
           let index = notices.lastIndex(where: { if case .surfaceRefused(let queued) = $0 { refusal.isRepeat(of: queued) } else { false } }),
           case .surfaceRefused(var queued) = notices[index] {
            queued.count += refusal.count
            notices[index] = .surfaceRefused(queued)
            return
        }
        // Local navigations the fence refused before the reply are one notice per tab, with a count (ofs-4h1); those on a page
        // the person was shown are one of their own.
        if case .localNavigationRefused(let refusal) = notice,
           let index = notices.lastIndex(where: { if case .localNavigationRefused(let queued) = $0 { queued.joins(refusal) } else { false } }),
           case .localNavigationRefused(var queued) = notices[index] {
            queued.absorb(refusal)
            notices[index] = .localNavigationRefused(queued)
            return
        }
        // So is the same write refused again (ofs-5uz.32): a page that retries a POST in a loop fills no reply.
        if case .writeRefused(let refusal) = notice,
           let index = notices.lastIndex(where: { if case .writeRefused(let queued) = $0 { refusal.isRepeat(of: queued) } else { false } }),
           case .writeRefused(var queued) = notices[index] {
            queued.count += refusal.count
            notices[index] = .writeRefused(queued)
            return
        }
        // A passkey request that ended before any reply replaces its waiting notice (ofs-5uz.34).
        if case .passkey(let step) = notice, case .ended = step.phase {
            notices.removeAll { queued in
                if case .passkey(let earlier) = queued, case .waiting = earlier.phase { step.isStep(of: earlier) } else { false }
            }
        }
        guard notices.count < Self.maximumNotices else {
            droppedNotices += 1
            return
        }
        notices.append(notice)
    }

    func dialogHeld(_ dialog: PageDialog) {
        for watcher in dialogWatchers.values { watcher(dialog) }
    }

    private var lastDialogID = 0

    func newDialogID() -> Int {
        lastDialogID += 1
        return lastDialogID
    }

    /// The open dialogs of every tab and the notices since the last take, which it clears. Notices
    /// outlive their tab and an unload: the next reply still reports a dialog dismissed by either.
    func takeNotices() -> PageNotices {
        defer {
            notices.removeAll()
            droppedNotices = 0
        }
        let open = tabs.flatMap(\.dialogs.openDialogs).sorted { $0.id < $1.id }
        let choosers = tabs.flatMap(\.fileChoosers.openChoosers).sorted { $0.id < $1.id }
        let downloads = tabs.flatMap(\.downloads.openDownloads).sorted { $0.id < $1.id }
        return PageNotices(openDialogs: open, openFileChoosers: choosers, openDownloads: downloads, events: notices,
                           droppedEvents: droppedNotices)
    }

    /// The held dialog that pauses `tab`'s page: its own oldest, or one held by a tab whose page
    /// shares its web content process. A page blocked in a dialog blocks every page of its process,
    /// as a popup and its opener do. Process sharing is read from the pids when both are known, and
    /// otherwise assumed between tabs related by opening (a popup, its opener, their other popups).
    func blockingDialog(for tab: WebKitTab) -> PageDialog? {
        if let own = tab.dialogs.openDialogs.first { return own }
        return tabs.lazy.filter { $0 !== tab }.compactMap { other in
            guard let held = other.dialogs.openDialogs.first, self.sharesProcess(other, tab) else { return nil }
            return held
        }.first
    }

    func dialog(_ dialog: PageDialog, pauses tab: WebKitTab) -> Bool {
        if dialog.tab == tab.id { return true }
        guard let owner = self.tab(dialog.tab) else { return false }
        return sharesProcess(owner, tab)
    }

    private func sharesProcess(_ first: WebKitTab, _ second: WebKitTab) -> Bool {
        if let one = first.webContentProcessIdentifier, let two = second.webContentProcessIdentifier { return one == two }
        return rootOpener(of: first) == rootOpener(of: second)
    }

    // MARK: Fill locks (the seam, ofs-5uz.7)

    /// What the fill locks of the tabs `tab`'s page can reach looked like at one moment: how many times each has engaged,
    /// and how many actions carrying a secret each has begun (ofs-57v.5).
    struct FillLockMark {
        var engagements: [TabID: Int] = [:]
        var secretFills: [TabID: Int] = [:]
    }

    /// The tabs whose pages `tab`'s page can reach by script, itself included: every tab with the same root opener (a
    /// popup reaches its opener through `window.opener`, an opener its popups by name). Unlike `blockingDialog`, sharing
    /// a process says nothing here: unrelated pages in one process cannot script each other.
    private func scriptReachable(from tab: WebKitTab) -> [WebKitTab] {
        let root = rootOpener(of: tab)
        return tabs.filter { $0 === tab || rootOpener(of: $0) == root }
    }

    /// The fill lock that blocks `tab`: its own, or one held by a tab its page can reach. A lock that lets reads through
    /// after a one-time code that did not take (ofs-fwl) answers `FillLock.Reason.rejectedCode`, and with `reading` (a read,
    /// in any mode) it does not block at all.
    func fillLock(blocking tab: WebKitTab, reading: Bool = false) -> FillLock? {
        let holder = ([tab] + scriptReachable(from: tab)).first { page in
            page.fillLockState.isHeld && !(reading && page.fillLockState.letsReadsThrough)
        }
        return holder.map { FillLock(tab: $0.id, reason: $0.fillLockState.letsReadsThrough ? .rejectedCode : .awaitingSubmit) }
    }

    /// The fill lock that blocks `tab`, once every lock in its opener family that guards nothing any more has been lifted
    /// (ofs-57v.7): each held lock's page is asked, within `timeout`, whether a field it holds still has a filled secret
    /// (`WebKitTab.releaseFillLockIfSpent`), and a page a held dialog pauses is not asked (it could not answer; its lock
    /// stays). No page is asked while no lock is held. Reads, evaluate and screenshots check this before they start; a read
    /// passes `reading`.
    func fillLock(blocking tab: WebKitTab, liftingSpentWithin timeout: Duration, reading: Bool = false) async -> FillLock? {
        guard fillLock(blocking: tab) != nil else { return nil }
        for page in scriptReachable(from: tab) where page.fillLockState.isHeld && blockingDialog(for: page) == nil {
            await page.releaseFillLockIfSpent(timeout: timeout)
        }
        return fillLock(blocking: tab, reading: reading)
    }

    /// What a read of `tab` that the fill locks let through must be scrubbed of (ofs-fwl): the one-time codes of every lock
    /// in its opener family that lets reads through, or nil when none does.
    func rejectedCodeScrub(for tab: WebKitTab) -> OneTimeCodeScrub? {
        let easing = scriptReachable(from: tab).filter { $0.rejectedCodeScrub != nil }
        return OneTimeCodeScrub(codes: easing.flatMap(\.documentSecrets.codes))
    }

    /// The mark to compare against when a call that reads the page ends.
    func fillLockMark(for tab: WebKitTab) -> FillLockMark {
        let reachable = scriptReachable(from: tab)
        return FillLockMark(engagements: Dictionary(reachable.map { ($0.id, $0.fillLockState.engagements) }, uniquingKeysWith: max),
                            secretFills: Dictionary(reachable.map { ($0.id, $0.secretFills.started) }, uniquingKeysWith: max))
    }

    /// The fill lock that blocks `tab` now, or one that engaged on a tab its page can reach since `mark` was taken and
    /// has been released since: a call that ran meanwhile may have read the secret, so its result must not come back.
    /// An action carrying a secret that began on such a tab since counts the same way (`FillLock.Reason.filledField`,
    /// ofs-57v.5). A tab that became reachable since (a new popup) counts from zero.
    func fillLock(blocking tab: WebKitTab, engagedSince mark: FillLockMark, reading: Bool = false) -> FillLock? {
        if let held = fillLock(blocking: tab, reading: reading) { return held }
        let reachable = scriptReachable(from: tab)
        if let engaged = reachable.first(where: { $0.fillLockState.engagements > mark.engagements[$0.id, default: 0] }) {
            return FillLock(tab: engaged.id)
        }
        return reachable.first { $0.secretFills.started > mark.secretFills[$0.id, default: 0] }.map { FillLock(tab: $0.id, reason: .filledField) }
    }

    /// The lock a field still holding a filled secret puts on `tab` (ofs-57v.5): the first tab `tab`'s page can reach whose
    /// page may still hold one (`WebKitTab.holdsFilledSecret`), or nil. Asks only tabs that have run an action carrying a
    /// secret, each within `timeout`. Evaluate checks it before the script runs, after a sign-in that failed without
    /// clearing its fields too, when no fill lock is held any more.
    func filledFieldLock(blocking tab: WebKitTab, timeout: Duration) async -> FillLock? {
        for page in scriptReachable(from: tab) where page.secretFills.started > 0 {
            if await page.holdsFilledSecret(timeout: timeout) { return FillLock(tab: page.id, reason: .filledField) }
        }
        return nil
    }

    /// The tab at the root of `tab`'s opener chain: `tab` itself unless a page opened it.
    func rootOpener(of tab: WebKitTab) -> TabID {
        openerChain(of: tab).last?.id ?? tab.id
    }

    /// Runs a call that needs `tab`'s page, so that it never waits on a page a dialog pauses
    /// (the rule is "never hang"). A call made while such a dialog is
    /// held fails at once with `blockedByDialog`. A call in flight when one is held ends at once with
    /// `ifDialogOpens(dialog)`, by default the same error, and `operation` is canceled: its sleeps
    /// and polls end early, but a WebKit callback it waits on still runs until WebKit answers it or
    /// its own timeout passes, and its result is dropped. Canceling the caller cancels `operation`
    /// too, as when it ran in the caller's own task.
    ///
    /// `kind` is what the clipboard capture counts the call as (ofs-vhe.35, `ClipboardCapture.CallKind`): `.read` only
    /// for Offstage's own pure reads. A read counts as pure only if its operation returned a value before the call ended;
    /// one that threw, or that a dialog cut off before it returned, ends as a `.mayAct` call (its operation may go on
    /// sending scripts once the dialog is answered).
    ///
    /// `observesOnly` marks a call that only reads or watches the page (a read, a wait, a screenshot): it runs while the
    /// session's pages are in the person's window (ofs-ml8.3). Every other call waits there for the person to hand the page
    /// back (the human lease, ofs-ml8.4): `humanLeaseWait`, or the call's own limit when its tool bound one
    /// (`PersonHandBack.limit`: a credential fill the person approved while the window was open). It goes on if the window
    /// closes meanwhile and is otherwise refused with `humanActive`, before anything reaches the page and after the hosting
    /// switch or reveal it waited for, so a call that arrived while a reveal was moving its page never acts in the person's
    /// window.
    ///
    /// A hosting change a main-frame commit asked for while the call ran (going live on demand on a listed host, or back to
    /// hidden: ofs-57v.15) is made once the call has ended, before this returns. So is one that waited on this call from a
    /// tab up `tab`'s opener chain: a return to hidden moves the tab's live popups with it, so a call running in a popup
    /// holds it back until that call ends.
    ///
    /// A page whose process ended on its own (ofs-3jg.13, `PageCrash.swift`): a call that reaches a tab still marked as
    /// crashed (a revealed session, which the recovery leaves to the person, or a process that ended after the recovery
    /// ran) is refused with the crash, in its `failsAs` kind, before anything is sent, unless it loads a page
    /// (`failsAs: .navigation`), which starts a new process. A call whose page's process ends while it runs fails with the
    /// crash in that kind, whatever WebKit's error or a timeout made of it.
    func whileUnblocked<Value: Sendable>(
        _ tab: WebKitTab,
        kind: ClipboardCapture.CallKind = .mayAct,
        observesOnly: Bool = false,
        failsAs crashKind: PageCrashLog.CallKind = .script,
        ifDialogOpens resolve: @escaping @MainActor (PageDialog) -> Result<Value, EngineError> = { .failure(.blockedByDialog($0)) },
        _ operation: @escaping @MainActor () async throws(EngineError) -> Value
    ) async throws(EngineError) -> Value {
        let result: Result<Value, EngineError>
        let crashesBefore = tab.crashCount
        do {
            result = .success(try await runUnblocked(tab, kind: kind, observesOnly: observesOnly, crashKind: crashKind,
                                                     ifDialogOpens: resolve, operation))
        } catch {
            result = .failure(tab.crashCount > crashesBefore
                ? PageCrashLog.crashError(replacing: error, as: crashKind, revealed: isRevealed) : error)
        }
        if tab.pendingHostingChange != nil { await applyPendingHostingChange(of: tab) }
        for opener in openerChain(of: tab) where opener.pendingHostingChange != nil { await applyPendingHostingChange(of: opener) }
        return try result.get()
    }

    /// The tabs up `tab`'s opener chain, nearest first, `tab` left out; a tab already closed, or a loop, ends it.
    private func openerChain(of tab: WebKitTab) -> [WebKitTab] {
        var chain: [WebKitTab] = []
        var seen: Set<TabID> = [tab.id]
        var current = tab
        while let opener = current.openedBy, let parent = self.tab(opener), seen.insert(opener).inserted {
            chain.append(parent)
            current = parent
        }
        return chain
    }

    /// `whileUnblocked` without the pending hosting change.
    private func runUnblocked<Value: Sendable>(
        _ tab: WebKitTab,
        kind: ClipboardCapture.CallKind,
        observesOnly: Bool,
        crashKind: PageCrashLog.CallKind,
        ifDialogOpens resolve: @escaping @MainActor (PageDialog) -> Result<Value, EngineError>,
        _ operation: @escaping @MainActor () async throws(EngineError) -> Value
    ) async throws(EngineError) -> Value {
        var handBackStarted: ContinuousClock.Instant?
        while true {
            // A hosting switch moving this tab finishes first (ofs-3jg.3); the call then runs on the tab's view as it is.
            if await hostingSwitches.waitUntilSettled(tab.id), self.tab(tab.id) !== tab { throw .unknownTab(tab.id) }
            // Checked after the wait, with nothing awaited before the call is counted as running, which a reveal waits for.
            guard isRevealed, !observesOnly else { break }
            // The human lease (ofs-ml8.4): the call waits for the person to hand the page back, then settles again.
            let started = handBackStarted ?? ContinuousClock.now
            handBackStarted = started
            guard await awaitHandBack(until: started + (PersonHandBack.limit ?? humanLeaseWait)) else { throw .humanActive }
        }
        if let handBackStarted, PersonHandBack.limit != nil { PersonHandBack.waited?(ContinuousClock.now - handBackStarted) }
        // A page whose process is gone gets nothing but a load (ofs-3jg.13): checked after the wait, which a crash recovery
        // moving the tab holds, so a call that waited for one finds the page reloaded.
        if tab.crash != nil, crashKind != .navigation { throw PageCrashLog.refusal(as: crashKind, revealed: isRevealed) }
        if let dialog = blockingDialog(for: tab) { throw .blockedByDialog(dialog) }
        try requireClipboardGate()
        // A network process that ended since leaves the store unobserved until it is observed again (ofs-9q7).
        cookieChanges?.resumeIfNetworkProcessEnded()
        // Every call into a page may give it a gesture, and so the means to write the clipboard: the capture counts it. A
        // WebKit callback a read stopped waiting for may run its script, with its gesture, after the read has ended: the
        // capture hears of it (`CallbackTimeouts`), also from a read a dialog cut short. Only reads listen: every other
        // call counts as one that may act anyway, and its operation may start tasks that outlive it (they would inherit
        // the observer), so the observer is cleared for them.
        let call = clipboard.beginCall(kind)
        var failed = true
        defer { clipboard.endCall(call, failed: failed) }
        var leftCallPending: (@MainActor @Sendable (String) -> Void)?
        if kind == .read {
            let clipboard = clipboard
            leftCallPending = { [weak clipboard] _ in clipboard?.leftCallPending(call) }
        }
        // A viewless native surface (a context menu) is tied to the one tab with a call open (ofs-5uz.15).
        tab.surfaces.pageCallBegan()
        defer { tab.surfaces.pageCallEnded() }
        let race = FirstResult<Result<Value, EngineError>>()
        let finished = OperationFinish()
        let running = CallbackTimeouts.$observer.withValue(leftCallPending) {
            Task { @MainActor in
                do throws(EngineError) {
                    let value = try await operation()
                    finished.succeeded = true
                    race.finish(.success(value))
                } catch {
                    race.finish(.failure(error))
                }
            }
        }
        let key = UUID()
        dialogWatchers[key] = { [weak self, weak tab] dialog in
            guard let self, let tab, self.dialog(dialog, pauses: tab) else { return }
            race.finish(resolve(dialog))
            running.cancel()
        }
        defer { dialogWatchers[key] = nil }
        let result = await withTaskCancellationHandler {
            await race.value()
        } onCancel: {
            running.cancel()
        }
        failed = !finished.succeeded
        return try result.get()
    }
}

/// Whether a call's operation returned a value by the time the call ended (`WebKitSession.whileUnblocked`): not when it
/// threw, or when a dialog ended the call first.
@MainActor
private final class OperationFinish {
    var succeeded = false
}

/// The first of several results, delivered once to one waiter; later ones are dropped.
@MainActor
final class FirstResult<Value: Sendable> {
    private var result: Value?
    private var waiter: CheckedContinuation<Value, Never>?
    private var isFinished = false

    func finish(_ value: Value) {
        guard !isFinished else { return }
        isFinished = true
        if let waiter {
            self.waiter = nil
            waiter.resume(returning: value)
        } else {
            result = value
        }
    }

    func value() async -> Value {
        if let result { return result }
        return await withCheckedContinuation { waiter = $0 }
    }
}
