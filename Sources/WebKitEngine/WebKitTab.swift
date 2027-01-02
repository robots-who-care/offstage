import Foundation
import OffstageEngine
import SPIGuard
import WebKit

/// One tab: a windowless WKWebView and its delegates.
///
/// Pages are hidden by default and run under `.suspend`; spike 1 showed every input route
/// works there. `WebViewFactory` builds the web view and
/// `TabHost` moves it between hidden and live hosting.
///
/// The web view can change: a live page goes back to hidden in a fresh view (the hosting switch, ofs-3jg.3,
/// `HostingSwitch.swift`), because a view that has been live never reaches `suspended` again. The tab, its id, its
/// delegates, dialogs, reader bridge, input actor and settle signals stay; each moves to the new view.
@MainActor
final class WebKitTab {
    let id: TabID
    private(set) var webView: WKWebView
    /// The reader bridge (ofs-vhe.3): holds the tab's latest read and acts on its refs. Internal: the read and
    /// action tools reach it through ofs-vhe.6 and ofs-vhe.12.
    let reader: ReaderBridge
    /// Where the view lives: no window, or the session's one host window (`SessionWindow`, ofs-ml8.2).
    private let host: TabHost
    /// The SPI input driver's actor (ofs-vhe.7); the router reaches it through `SPIInputDriver`.
    let input: InputActor
    private let navigationTracker: NavigationTracker
    private let uiDelegate: TabUIDelegate
    /// The settle signals (ofs-vhe.14): loading state, requests in flight and DOM quiet. The resource-load observer
    /// goes on here, before the first load, so every request is counted.
    let settle: SettleSignals
    private var historyObserver: HistoryObserver?
    private var pageStateObserver: PageStateObserver?
    private let emit: EventSink
    /// Beeps swallowed on the views this tab had before the hosting switch replaced them.
    private var beepsOnReplacedViews = 0
    /// History items of the current view whose document came from a form POST (the method of the request that produced
    /// the document, after its redirects: `ResourceLoadTracker.lastCommittedDocumentMethod`): a restore would send them
    /// again, so the hosting switch never replaces a view whose history holds one (ofs-3jg.3). A POST answered 303 (or 301,
    /// 302) produced its page with a GET and is not one (ofs-3jg.21); one answered 307 or 308 is.
    private var formSubmissionItems = NSHashTable<WKBackForwardListItem>.weakObjects()
    /// Main-frame commits of this tab's views since it opened, page-cache restores included.
    private(set) var mainFrameCommits = 0
    /// Document responses WebKit has let into frames below the main frame of this tab's views since it opened, each counted
    /// before its frame can commit the document (`NavigationTracker.onSubframeResponse`). WebKit's public API does not say
    /// which frame a response is for, so a secret fill bound to a subframe stops at any that comes after its frame's
    /// document was confirmed (`SecretFillBinding.check`).
    private(set) var subframeResponses = 0
    /// Views this tab has had replaced by the hosting switch.
    private(set) var replacedViews = 0
    /// Whether the current view has been in the live host window. Such a view never reaches `suspended` again
    /// (the idle-transition spike), even hidden in place.
    private(set) var currentViewWasLive = false
    /// Set by `close`: a hosting switch that was waiting on the page stops before it touches the tab again.
    private(set) var isClosed = false
    /// Set while the tab's page process has ended on its own and no call has reloaded it yet (`PageCrash.swift`, ofs-3jg.13).
    var crash: PageCrash?
    /// How many times this tab's page process ended on its own.
    var crashCount = 0
    /// Why the tab is live, when Offstage made it live on demand (ofs-57v.15, `LiveOnDemand.swift`); nil for a hidden tab
    /// and for one made live otherwise (the dev hook, a reveal). Cleared whenever the tab goes hidden.
    var liveOnDemand: LiveOnDemandMark?
    /// A hosting change a main-frame commit asked for, made once no call into the page runs (ofs-57v.15).
    var pendingHostingChange: PendingHostingChange?
    /// True while the hosting switch restores a replaced view's history: that load's commit is the switch's own, not the
    /// page going somewhere, so going live on demand ignores it.
    var isRestoringView = false
    /// Told of each main-frame commit once the tab has noted it: the session's going live on demand (ofs-57v.15).
    var onDocumentCommit: (@MainActor (WebKitTab) -> Void)?
    /// The session's read-only switch (ofs-5uz.32): the navigation policy, the popup backstop, the rule list's reports and
    /// the observer backstop reach it through the tab's delegates and request tracker.
    var readOnly: ReadOnlyMode? {
        didSet {
            navigationTracker.readOnly = readOnly
            uiDelegate.readOnly = readOnly
            let id = id
            settle.requests.onSent = { [weak readOnly] event in readOnly?.requestSent(event, in: id) }
        }
    }

    /// What the local network fence treats as local in this tab (ofs-1r4): the product's lists, which the factory's rule list
    /// and page guard enforce; a test's lists (`LocalNetworkRules.Targets.testing`) also put that list, compiled beforehand by
    /// the engine, and that page guard on the view, and apply from the next load.
    var localNetwork: LocalNetworkRules.Targets {
        get { navigationTracker.localNetwork }
        set {
            navigationTracker.localNetwork = newValue
            guard newValue != .product else { return }
            if let list = LocalNetworkRules.compiledList(for: newValue) { webView.configuration.userContentController.add(list) }
            webView.configuration.userContentController.addUserScript(LocalNetworkPageGuard.userScript(for: newValue))
        }
    }

    /// The routes of the navigations the local network fence refused in this tab, and the loads WebKit reported its rule list
    /// blocked, for tests and diagnostics.
    var localNetworkRefusals: [LocalNetworkPolicy.Route] { navigationTracker.localNetworkRefusals }
    /// Told of each navigation the fence refuses, for the session's next reply (ofs-4h1) and the person's question (ofs-e3o).
    var onLocalNavigationRefused: (@MainActor (LocalNavigationRefusal, LocalNavigationAttempt) -> Void)? {
        get { navigationTracker.onLocalNavigationRefused }
        set { navigationTracker.onLocalNavigationRefused = newValue }
    }
    /// Whether the person allowed a local host for the rest of the session (ofs-e3o), which the fence lets through.
    var allowsLocalHost: (@MainActor (String) -> Bool)? {
        get { navigationTracker.allowsLocalHost }
        set { navigationTracker.allowsLocalHost = newValue }
    }
    /// The main frame's address at its last commit: the page the local network fence judges, and the page a question about a
    /// refused local navigation belongs to (ofs-e3o).
    var fencePage: URL? { navigationTracker.committedPageURL }
    var localNetworkBlockedLoads: Int { navigationTracker.localNetworkBlockedLoads }

    /// A tab around a web view the factory built, either fresh or for a popup. `openedBy` is the tab
    /// whose page opened this one; a popup shares its opener's web content process.
    /// `sessionWindow` is the session's host window, which every live view of the session shares (ofs-ml8.2).
    init(id: TabID, webView: WKWebView, hosting: HostingMode, lifecycle: (any TabLifecycleHandling)?,
         openedBy: TabID? = nil, dialogHoldLimit: Duration = TabDialogs.defaultHoldLimit, sessionWindow: SessionWindow = SessionWindow(),
         emit: @escaping EventSink) {
        self.id = id
        self.webView = webView
        host = TabHost(sessionWindow: sessionWindow)
        self.openedBy = openedBy
        self.emit = emit
        input = InputActor(webView: webView)
        reader = ReaderBridge(webView: webView, input: input)
        navigationTracker = NavigationTracker(tab: id, features: SPIFeatures.of(webView), emit: emit)
        let settle = SettleSignals(webView: webView)
        self.settle = settle
        let dialogs = TabDialogs(tab: id, holdLimit: dialogHoldLimit, reporter: lifecycle, emit: emit)
        self.dialogs = dialogs
        // A held dialog's page is gone with its process: dismiss it, so its handler is called. Its requests end too.
        let fileChoosers = TabFileChoosers(tab: id, reporter: lifecycle)
        self.fileChoosers = fileChoosers
        let downloads = TabDownloads(tab: id, reporter: lifecycle)
        self.downloads = downloads
        navigationTracker.downloads = downloads
        navigationTracker.onWebContentProcessTerminated = { [weak dialogs, weak fileChoosers, weak settle] in
            dialogs?.dismissAll(because: .processEnded)
            fileChoosers?.dismissAll(because: .processEnded)
            settle?.processEnded()
        }
        // Native surfaces (ofs-5uz.15): the delegates report through the tab's reporter, the app-side gates by view.
        let surfaces = SurfaceReports.Reporter(tab: id, policies: lifecycle)
        self.surfaces = surfaces
        navigationTracker.surfaces = surfaces
        uiDelegate = TabUIDelegate(tab: id, features: SPIFeatures.of(webView), lifecycle: lifecycle, dialogs: dialogs,
                                   fileChoosers: fileChoosers, surfaces: surfaces, emit: emit)
        uiDelegate.navigationTracker = navigationTracker
        // A commit ends every request the old document had open: WebKit reports no end for loads a page drops.
        navigationTracker.onMainFrameCommit = { [weak self, weak reader, weak settle, weak fileChoosers] in
            // The input a held chooser belonged to is gone with the old document (ofs-xqd.6).
            fileChoosers?.dismissAll(because: .navigated)
            reader?.mainFrameCommitted()
            settle?.mainFrameCommitted(url: self?.webView.url)
            self?.noteMainFrameCommit()
        }
        navigationTracker.onSubframeResponse = { [weak self] in self?.subframeResponses += 1 }
        attachDelegates()
        host.apply(hosting, to: webView)
        currentViewWasLive = hosting == .live
        // The tab is marked before anything waiting is ended, so a call those ends wake sees the crash (ofs-3jg.13); then
        // the loads the process was running end too, since WebKit reports no failure for them.
        let releasePending = navigationTracker.onWebContentProcessTerminated
        navigationTracker.onWebContentProcessTerminated = { [weak self] in
            self?.noteProcessEndedOnItsOwn()
            releasePending?()
            self?.navigationTracker.endForProcessEnd(with: .navigationFailed(PageCrashLog.inFlightMessage))
        }
    }

    /// Puts the tab's delegates, observers and surface reporter on its current web view: at creation, and on the view the
    /// hosting switch puts in place of the old one.
    private func attachDelegates() {
        webView.navigationDelegate = navigationTracker
        webView.uiDelegate = uiDelegate
        SurfaceReports.register(surfaces, for: webView)
        observeHistory(emit: emit)
    }

    /// Takes the tab's delegates, observers and registrations off `view`, which the tab is leaving (it closes, or the
    /// hosting switch replaced it). The navigation delegate becomes the shared
    /// `ClosedTabNavigationDelegate`, which only answers authentication challenges, so a challenge still on its way gets
    /// Offstage's answer and not WebKit's default handling (ofs-5uz.15); nothing the view reports reaches the tab again.
    private func detachDelegates(from view: WKWebView) {
        pageStateObserver?.invalidate()
        pageStateObserver = nil
        try? SPIWebView(view).setHistoryObserver(nil)
        historyObserver = nil
        view.navigationDelegate = ClosedTabNavigationDelegate.shared
        view.uiDelegate = nil
        SurfaceReports.unregister(view)
        beepsOnReplacedViews += BeepAttribution.suppressedBeepCount(for: view)
        BeepAttribution.untrack(view)
    }

    /// Counts the commit that just happened, tells the script runs waiting on one (`commitWatchers`), releases the fill lock
    /// (the document a secret was filled into is gone, ofs-57v.7) and records whether its document came from a form POST
    /// (see `formSubmissionItems`).
    ///
    /// The lock stays when an action carrying a secret is still running: WebKit reports a commit after the web process has
    /// made it, so that action's input may already have gone into the new document (a fill tool's secret has no frame
    /// binding, and per-key entry goes to whatever holds the focus). The filled-field check counts such an action as
    /// holding a secret too (`holdsFilledSecret`), and the lock then lifts at the first check after it ends that finds no
    /// filled field (`releaseFillLockIfSpent`), or at the next commit.
    ///
    /// The lock engages again when the commit is a history navigation back to a document a secret went into
    /// (`noteDocumentChange`, ofs-fph): restored from the back-forward cache, its fields may still hold the secret. It then
    /// lifts as an engaged lock does: at the first check that finds no filled field (a document loaded again from the
    /// network has none), or at the next commit.
    private func noteMainFrameCommit() {
        mainFrameCommits += 1
        lastCommittedURL = webView.url
        // A page that loads again (a recovery's reload, or the person's own) is no longer a crashed one.
        crash = nil
        defer { onDocumentCommit?(self) }
        // After the reader's commit counter moved on (`onMainFrameCommit` calls the reader first).
        let broughtBackSecretDocument = noteDocumentChange()
        if secretFills.inFlight == 0 { releaseFillLock() }
        if broughtBackSecretDocument { engageFillLock() }
        for watcher in commitWatchers.values { watcher() }
        guard settle.requests.lastCommittedDocumentMethod?.uppercased() == "POST", let item = webView.backForwardList.currentItem else { return }
        formSubmissionItems.add(item)
    }

    /// Whether the current view's history holds a page that came from a form POST; nil when Offstage cannot tell (the
    /// resource-load observer does not tell main-frame documents apart) and the view has any history.
    var historyHoldsFormSubmission: Bool? {
        let items = historyItems
        guard !items.isEmpty else { return false }
        if items.contains(where: formSubmissionItems.contains) { return true }
        return settle.requests.seesMainFrameDocuments ? false : nil
    }

    /// Whether the current history item's page came from a form POST.
    var currentPageCameFromFormSubmission: Bool {
        webView.backForwardList.currentItem.map(formSubmissionItems.contains) ?? false
    }

    /// Every item of the current view's back-forward list, oldest first.
    private var historyItems: [WKBackForwardListItem] {
        let list = webView.backForwardList
        return list.backList + [list.currentItem].compactMap { $0 } + list.forwardList
    }

    /// Moves the tab to `replacement`, a view the factory built from the current one's configuration, and returns the view
    /// it left. The old view is off every delegate, observer, registry and window when this returns, its page stopped; the
    /// caller drops it, which closes its page in WebKit. Refs handed out before go stale as a navigation makes them
    /// (`ReaderBridge.rebind`). The caller restores the page (`HostingSwitch.swift`). A dialog still held on the old page
    /// is dismissed first (`DialogDismissal.viewReplaced`), so no completion handler goes with the old view unanswered; the
    /// switch's last check keeps a page with a held dialog from getting here.
    func swapView(to replacement: WKWebView, hosting: HostingMode) -> WKWebView {
        let old = webView
        // A safety net: the switch's last check refuses a page with a held dialog, but a dialog left held here would keep
        // the old view's completion handler waiting on a page that is gone. Dismissed, it is answered and reported.
        if !dialogs.openDialogs.isEmpty {
            HostingSwitchLog.logger.fault("a view was replaced with \(self.dialogs.openDialogs.count, privacy: .public) dialog(s) held; dismissing them")
            dialogs.dismissAll(because: .viewReplaced)
        }
        // A held file chooser belongs to the old view's page: the page sees Cancel, and the next reply says so.
        fileChoosers.dismissAll(because: .viewReplaced)
        detachDelegates(from: old)
        // After the delegates: whatever the stop reports goes to the stand-in, not to this tab's tracker.
        old.stopLoading()
        NativePopupSuppression.forget(old)
        // A live view replaced by a live one keeps its place in the session window, which stays open (ofs-ml8.2); any other
        // old view leaves the window now.
        let keepsWindowPlace = host.mode == .live && hosting == .live
        if !keepsWindowPlace { host.tearDown(webView: old) }
        webView = replacement
        formSubmissionItems = NSHashTable<WKBackForwardListItem>.weakObjects()
        forgetDocumentHistory()
        input.rebind(to: replacement)
        reader.rebind(to: replacement)
        settle.rebind(to: replacement)
        attachDelegates()
        if keepsWindowPlace {
            host.replace(old, with: replacement, hosting: hosting)
        } else {
            host.apply(hosting, to: replacement)
        }
        currentViewWasLive = hosting == .live
        if hosting == .hidden { liveOnDemand = nil }
        pendingHostingChange = nil
        replacedViews += 1
        return old
    }

    /// Starts watching for the next main-frame load, for the restore in a replaced view.
    func watchRestoreLoad() -> NavigationTracker.NextLoad { navigationTracker.watchNextLoad() }

    /// The tab's hosting now.
    var hostingMode: HostingMode { host.mode }

    /// True while a call into this tab's page runs (`WebKitSession.whileUnblocked`): an action, a navigation, a read, a
    /// settle wait or a script. The hosting switch is refused then.
    var hasPageCallRunning: Bool { surfaces.openPageCalls > 0 }

    /// Open panels the person has not answered yet on a revealed page (ofs-ml8.3, `FileChooserPolicy`). A chooser held for
    /// the agent is not counted (`fileChoosers`).
    var openFileChoosers: Int { uiDelegate.openFileChoosers }

    /// Open panels shown to the person for this tab's revealed page (ofs-ml8.3).
    var shownFileChoosers: Int { uiDelegate.shownFileChoosers }

    convenience init(id: TabID, dataStore: WKWebsiteDataStore, startsMuted: Bool, hosting: HostingMode,
                     lifecycle: (any TabLifecycleHandling)?, dialogHoldLimit: Duration = TabDialogs.defaultHoldLimit,
                     domPasteGate: @escaping WebViewFactory.DOMPasteGateStatus = { DOMPasteRefusal.ensureInstalled() },
                     features: SPIFeatures = .processWide, prepare: WebViewFactory.Preparation = { _ in },
                     sessionWindow: SessionWindow = SessionWindow(), emit: @escaping EventSink) throws(EngineError) {
        let webView = try WebViewFactory.makeWebView(dataStore: dataStore, startsMuted: startsMuted, domPasteGate: domPasteGate,
                                                     features: features, prepare: prepare)
        self.init(id: id, webView: webView, hosting: hosting, lifecycle: lifecycle, dialogHoldLimit: dialogHoldLimit,
                  sessionWindow: sessionWindow, emit: emit)
    }

    /// Dismisses any held dialog (reporting `reason`), stops the page and detaches every delegate,
    /// so the web view can be released; the navigation delegate becomes the shared `ClosedTabNavigationDelegate`,
    /// which only answers authentication challenges. Every wait on a load ends here too, `navigate`'s, the hosting
    /// switch's restore (`followLoad`) and an action's load watch (`watchingNextLoad`), since WebKit reports nothing once
    /// the delegate is gone; a wait left
    /// open would hold this tab, and so its page and process, until its timeout (ofs-vhe.28).
    func close(because reason: DialogDismissal = .tabClosed) {
        isClosed = true
        liveOnDemand = nil
        pendingHostingChange = nil
        onDocumentCommit = nil
        dialogs.dismissAll(because: reason)
        fileChoosers.dismissAll(because: reason == .sessionUnloaded ? .sessionUnloaded : .tabClosed)
        downloads.cancelAll()
        reader.forget()
        navigationTracker.endForClosedTab(with: .navigationFailed("the tab closed before the page finished loading"))
        settle.close()
        webView.stopLoading()
        host.tearDown(webView: webView)
        // The navigation delegate is not nil afterward: a challenge still on its way gets Offstage's answer, not WebKit's
        // default handling (ofs-5uz.15).
        detachDelegates(from: webView)
    }

    /// Reports the native surfaces this tab's page asks for, and tracks its page calls for viewless ones (ofs-5uz.15).
    let surfaces: SurfaceReports.Reporter

    // MARK: Dialogs

    /// The page's JavaScript dialogs: held, answered and pre-answered here (ofs-vhe.17).
    let dialogs: TabDialogs

    /// The page's file chooser, held for the agent's files (ofs-xqd.6).
    let fileChoosers: TabFileChoosers

    /// The page's downloads, saved to the session's folder (ofs-xqd.7).
    let downloads: TabDownloads

    /// The tab whose page opened this one, for a page-opened popup.
    let openedBy: TabID?

    /// The pid of the web content process serving the page; nil before it has one or when the
    /// guarded call is unavailable.
    var webContentProcessIdentifier: pid_t? {
        guard let pid = try? SPIWebView(webView).webContentProcessIdentifier(), pid > 0 else { return nil }
        return pid
    }

    /// Mutes or unmutes this tab's page audio.
    func setAudioMuted(_ isMuted: Bool) throws(EngineError) {
        try PageAudioMuting.apply(isMuted, to: webView)
    }

    /// Moves the page into `mode` in place: the same web view, into the session window or out of it (ofs-ml8.2). The
    /// hosting switch (`WebKitSession.switchHosting`) decides when that is enough; it is not for a live page asked to go
    /// hidden when a replacement is safe, since that page would never be suspended. A view entering the window comes in at
    /// the front, so the window shows it.
    func moveInPlace(to mode: HostingMode) {
        // A closed tab is never hosted again (a switch that waited on its page can come back after the close).
        guard !isClosed else { return }
        host.apply(mode, to: webView)
        if mode == .live { currentViewWasLive = true } else { liveOnDemand = nil }
    }

    /// Whether the session window shows this tab: it is live and its view is the window's frontmost (ofs-ml8.2).
    var isShownInSessionWindow: Bool { host.isShown(webView) }

    /// Brings this live tab's view to the front of the session window, so the window shows it. No navigation, and no view
    /// moves in or out of the window. Returns whether the order changed; false for a hidden tab or one already shown.
    @discardableResult
    func showInSessionWindow() -> Bool {
        guard host.mode == .live else { return false }
        return SessionWindow.bringToFront(webView)
    }

    /// Alert beeps swallowed on this tab's pages, the views the hosting switch replaced included.
    var suppressedBeepCount: Int { beepsOnReplacedViews + BeepAttribution.suppressedBeepCount(for: webView) }

    /// File choosers this tab's pages asked for and Offstage canceled (`TabUIDelegate`).
    var refusedFileChoosers: Int { uiDelegate.refusedFileChoosers }

    var summary: TabSummary {
        TabSummary(tab: id, url: webView.url, title: webView.title.map(LoneSurrogates.repaired))
    }

    /// A main-frame load WebKit began for a navigation has not committed yet (`NavigationTracker.hasUncommittedLoad`): the
    /// view's `url` is then the address being loaded, not the document's. The condition wait reads it (ofs-vhe.20).
    var hasUncommittedLoad: Bool { navigationTracker.hasUncommittedLoad }

    /// The address of the document on screen, for the person's session window (ofs-0rs): the view's `url`, except while a
    /// main-frame load has not committed (`hasUncommittedLoad`), when that is already the address being loaded and this
    /// stays the address the current document committed at (nil before the first commit). A page that navigates to a
    /// server that never answers so never shows under the address it asked for.
    var committedURL: URL? { hasUncommittedLoad ? lastCommittedURL : webView.url }

    /// The view's `url` at the last main-frame commit (`committedURL`).
    private var lastCommittedURL: URL?

    // MARK: Navigation

    /// Starts the navigation and waits for it to finish. A page that committed but is still
    /// loading when the timeout comes is reported as such, not as a failure: its content is
    /// already usable.
    func navigate(to target: NavigationTarget, timeout: Duration) async throws(EngineError) -> NavigationOutcome {
        if let fragmentURL = sameDocumentTarget(of: target) { return try await moveWithinDocument(to: fragmentURL, timeout: timeout) }
        let historyDestination = historyDestination(of: target)
        let urlBeforeMove = webView.url
        guard let navigation = startNavigation(target) else {
            throw .invalidRequest("cannot go \(target) from \(webView.url?.absoluteString ?? "a blank tab")")
        }
        let requestedURL = target.requestedURL ?? webView.url
        do {
            let report = try await awaitCallback("navigation", timeout: timeout) { done in
                navigationTracker.wait(for: navigation, requestedURL: requestedURL, completion: done)
                if let historyDestination {
                    watchForSameDocumentMove(navigation, to: historyDestination, from: urlBeforeMove, completion: done)
                }
            }.get()
            return await outcome(for: report, isStillLoading: false)
        } catch let error as SPIError {
            guard case .timedOut = error, navigationTracker.didCommit(navigation) else { throw EngineError(error) }
            return await outcome(for: navigationTracker.report(for: navigation), isStillLoading: true)
        } catch let error as EngineError {
            throw error
        } catch {
            throw .navigationFailed(String(describing: error))
        }
    }

    // MARK: Loads the page starts (an action's load watch, ofs-vhe.15; the hosting switch's restore, ofs-3jg.3)

    /// Starts watching for the next main-frame load, before something that may start one (a dialog
    /// answer resumes the page). Read it with `state(of:)` or follow it with `followLoad`; `stopWatching` drops a watch
    /// that has not started.
    func watchNextLoad() -> NavigationTracker.NextLoad {
        navigationTracker.watchNextLoad()
    }

    func stopWatching(_ load: NavigationTracker.NextLoad) {
        navigationTracker.stopWatching(load)
    }

    /// Where the watched load stands now, without waiting (`BrowserEngine.watchingNextLoad`): none began, it began and
    /// has not committed, or how it ended, as `navigate` reports it (a commit still loading is usable). With
    /// `readingTitle` false the page is not asked for its title (a dialog pauses it), and WebKit's published title is
    /// used as it is.
    func state(of load: NavigationTracker.NextLoad, readingTitle: Bool = true) async -> MainFrameLoad {
        if let result = load.result {
            switch result {
            case .success(let report): return .loaded(await outcome(for: report, isStillLoading: false, readingTitle: readingTitle))
            case .failure(let error): return .failed(error)
            }
        }
        guard load.didStart else { return .none }
        guard load.didCommit else { return .pending }
        let report = load.navigation.map(navigationTracker.report(for:)) ?? NavigationTracker.Report(statusCode: nil, redirectedFrom: [])
        return .loaded(await outcome(for: report, isStillLoading: true, readingTitle: readingTitle))
    }

    /// How long the hosting switch's restore load may take to begin, then to finish (`followLoad`).
    struct LoadWait: Sendable, Equatable {
        /// How long a main-frame load may take to begin. None begun by then means none was started.
        var startWindow: Duration
        /// How long a load that began may take to finish. A load that committed but is still loading
        /// then is reported as still loading, as `navigate` reports it.
        var timeout: Duration
    }

    /// What a followed load did (`followLoad`).
    enum FollowedLoad: Sendable, Equatable {
        /// No main-frame load began within the start window.
        case noLoad
        /// A load began and finished, or committed and was still loading at the timeout.
        case loaded(NavigationOutcome)
        /// A load began and failed: a network error, an HTTP 4xx or 5xx page, a refused download, or no commit before
        /// the timeout.
        case loadFailed(EngineError)
        /// A dialog paused the page (`WebKitSession.raceAgainstDialogs`).
        case heldDialog(PageDialog)
    }

    /// Follows the watched load: up to `wait.startWindow` for it to begin, then up to `wait.timeout`
    /// for it to finish, ending as `navigate` does (a commit still loading at the timeout is usable).
    /// The hosting switch's restore in a replaced view (ofs-3jg.3) is the one caller; actions settle instead.
    func followLoad(_ load: NavigationTracker.NextLoad, wait: LoadWait) async -> FollowedLoad {
        do {
            try await awaitCallback("load start", timeout: wait.startWindow) { done in
                load.whenStarted { done(()) }
            }
        } catch {
            navigationTracker.stopWatching(load)
            return .noLoad
        }
        do {
            let report = try await awaitCallback("navigation", timeout: wait.timeout) { done in
                load.whenEnded { if let result = load.result { done(result) } }
            }.get()
            return .loaded(await outcome(for: report, isStillLoading: false))
        } catch let error as SPIError {
            guard case .timedOut = error, load.didCommit else { return .loadFailed(EngineError(error)) }
            let report = load.navigation.map(navigationTracker.report(for:)) ?? NavigationTracker.Report(statusCode: nil, redirectedFrom: [])
            return .loaded(await outcome(for: report, isStillLoading: true))
        } catch let error as EngineError {
            return .loadFailed(error)
        } catch {
            return .loadFailed(.navigationFailed(String(describing: error)))
        }
    }

    /// Where a back or forward move lands, from the history list; nil for other targets.
    private func historyDestination(of target: NavigationTarget) -> URL? {
        switch target {
        case .back: webView.backForwardList.backItem?.url
        case .forward: webView.backForwardList.forwardItem?.url
        case .url, .reload: nil
        }
    }

    /// A history move between `pushState` entries of one document loads nothing, so WebKit calls
    /// no navigation delegate method and the wait would run to its timeout. A URL that reaches
    /// `destination` with no load started or committed shortly after is the same-document case
    /// (ofs-28r). When the entries share one URL nothing changes to watch, so a
    /// short grace period decides instead.
    private func watchForSameDocumentMove(_ navigation: WKNavigation, to destination: URL, from startURL: URL?,
                                          completion: @escaping NavigationTracker.Completion) {
        let tracker = navigationTracker
        let resolveIfNoLoadStarted = { @Sendable in
            Task { @MainActor in
                try? await Task.sleep(for: Self.loadStartGracePeriod)
                guard !tracker.hasProgress(navigation) else { return }
                tracker.forget(navigation)
                completion(.success(NavigationTracker.Report(statusCode: nil, redirectedFrom: [])))
            }
        }
        guard startURL != destination else {
            Task { @MainActor in
                try? await Task.sleep(for: Self.sameURLGracePeriod)
                resolveIfNoLoadStarted()
            }
            return
        }
        pageStateObserver?.whenURL(is: destination, currentURL: webView.url) { resolveIfNoLoadStarted() }
    }

    /// How long a history move to an entry with the same URL waits for WebKit to start a load.
    private static let sameURLGracePeriod: Duration = .milliseconds(150)

    /// How long after the URL changes to a history entry the wait looks for a load before it
    /// calls the move same-document. A history move that restores a cached page may report its
    /// start and commit just after the URL changes; this covers that.
    private static let loadStartGracePeriod: Duration = .milliseconds(100)

    /// The target when it only changes the URL fragment of the loaded page. WebKit handles that
    /// without a load, so no delegate callback ends it.
    private func sameDocumentTarget(of target: NavigationTarget) -> URL? {
        guard case .url(let url) = target, url.fragment != nil, let current = webView.url, current != url else { return nil }
        let withoutFragment = { (url: URL) in url.absoluteString.prefix { $0 != "#" } }
        return withoutFragment(url) == withoutFragment(current) ? url : nil
    }

    private func moveWithinDocument(to url: URL, timeout: Duration) async throws(EngineError) -> NavigationOutcome {
        loadOwnAddress(url)
        do {
            try await awaitCallback("navigation", timeout: timeout) { done in
                pageStateObserver?.whenURL(is: url, currentURL: webView.url) { done(()) }
            }
        } catch {
            throw EngineError(error)
        }
        return NavigationOutcome(url: webView.url, title: await currentTitle())
    }

    private func outcome(for report: NavigationTracker.Report, isStillLoading: Bool, readingTitle: Bool = true) async -> NavigationOutcome {
        NavigationOutcome(url: webView.url, title: readingTitle ? await currentTitle() : webView.title, statusCode: report.statusCode,
                          redirectedFrom: report.redirectedFrom, isStillLoading: isStillLoading)
    }

    /// The page's title. WebKit can report a load finished before it has published the title to
    /// `webView.title` (seen on a first load in a cold process), so an empty title is read from
    /// the document, which is authoritative. A lone surrogate in it is repaired to U+FFFD (ofs-285.17).
    private func currentTitle() async -> String? {
        if let title = webView.title, !title.isEmpty { return LoneSurrogates.repaired(title) }
        let script = "return document.title"
        guard case .string(let documentTitle)? = try? await evaluate(script, arguments: [:], timeout: .seconds(2)),
              !documentTitle.isEmpty else { return webView.title.map(LoneSurrogates.repaired) }
        return LoneSurrogates.repaired(documentTitle)
    }

    private func startNavigation(_ target: NavigationTarget) -> WKNavigation? {
        let navigation = switch target {
        case .url(let url): webView.load(URLRequest(url: url))
        case .back: webView.goBack()
        case .forward: webView.goForward()
        case .reload: webView.reload()
        }
        navigationTracker.noteOwnNavigation(navigation)
        return navigation
    }

    /// Loads `url` as Offstage's own navigation: the local network fence lets it through (ofs-1r4), as it does the navigate
    /// tool's. For the restores' loads of a tab's recorded address.
    @discardableResult
    func loadOwnAddress(_ url: URL) -> WKNavigation? {
        let navigation = webView.load(URLRequest(url: url))
        navigationTracker.noteOwnNavigation(navigation)
        return navigation
    }

    // MARK: Reading

    /// Text: the agent world's `innerText` of every frame. Markdown: the markdown converter in every frame text mode
    /// reads (ofs-5uz.5). Snapshot: the reader bridge's read (ofs-vhe.3), which the bridge then holds, so refs from this
    /// read are the ones actions resolve against (ofs-vhe.6). Each lone surrogate in the page's text becomes U+FFFD
    /// (`LoneSurrogates`, ofs-285.17): text and markdown here, the snapshot's lines as the extraction's JSON is parsed.
    ///
    /// A read is a pure read, so one that loses its document to a navigation the page makes is read again, once, in the
    /// document that replaced it, within the same timeout (`readingAcrossNavigation`, ofs-5uz.4); the content says so
    /// (`PageContent.readAgainAfterNavigation`).
    func read(as mode: ReadMode, timeout: Duration) async throws(EngineError) -> PageContent {
        let clock = ContinuousClock()
        let started = clock.now
        var (content, readAgain) = try await readingAcrossNavigation("read", timeout: timeout) {
            (left: Duration) async throws(EngineError) -> PageContent in
            try await readOnce(as: mode, timeout: left)
        }
        content.readAgainAfterNavigation = readAgain
        // The rendering read is bounded by what is left of the read's own timeout (and its own limit), so a busy page cannot
        // stretch a read past it.
        let left = timeout - started.duration(to: clock.now)
        if left > .zero { content.renderingWait = await renderingWait(within: min(Self.renderingReadLimit, left)) }
        return content
    }

    /// How long the rendering read after a read or a wait may take (ofs-od0).
    static let renderingReadLimit: Duration = .seconds(1)

    /// What the page is waiting on that a hidden tab never does: animation frames it asked for and animations held at their
    /// start (ofs-od0, `RenderingWait`). Nil for a live tab, when nothing waits, and when the main frame did not answer in
    /// time. It reads in Offstage's own world only and changes nothing on the page but one skipped frame-request id.
    func renderingWait(within limit: Duration = renderingReadLimit) async -> RenderingWait? {
        guard hostingMode == .hidden, !isClosed else { return nil }
        return await DOMQuietReader(webView: webView, frameTimeout: limit).renderingWait(within: limit)?.wait
    }

    /// One attempt of `read(as:timeout:)`.
    private func readOnce(as mode: ReadMode, timeout: Duration) async throws(EngineError) -> PageContent {
        switch mode {
        case .text:
            let body = try await FrameTextReader(webView: webView).readText(timeout: timeout)
            return PageContent(url: webView.url, title: await currentTitle(), body: LoneSurrogates.repaired(body))
        case .markdown:
            // The page's URL as the reply gives it: relative link targets resolve against it.
            let url = webView.url
            let body = try await FrameTextReader(webView: webView).readMarkdown(base: url, timeout: timeout)
            return PageContent(url: url, title: await currentTitle(), body: LoneSurrogates.repaired(body))
        case .snapshot:
            let read = try await reader.read(timeout: timeout)
            // Built off the main actor (ofs-7xb): on a large page the snapshot's lines and text take a while.
            let built = await ReaderOffMain.snapshot(of: read.snapshotSource, viewport: webView.bounds.size)
            return PageContent(url: read.url ?? webView.url, title: await currentTitle(), body: built.text, snapshot: built.snapshot)
        }
    }

    // MARK: Actions

    /// How this tab routes input (ofs-vhe.10); the session sets it from the engine's.
    var inputRouter = InputRouter.standard

    /// The web view has WebKit's text extraction setting on, which the SPI route's input needs (whether or not the
    /// extraction call itself is usable, ofs-xqd.23).
    var isTextExtractionEnabled: Bool {
        SPIConfiguration.isTextExtractionSettingOn(in: webView.configuration.preferences, features: SPIFeatures.of(webView))
    }

    /// The window the web view is in: the session's host window, or nil while the tab is hosted hidden. The NSEvent route
    /// needs it (ofs-5uz.3).
    var hostWindow: NSWindow? { webView.window }

    /// The route the router would try first for `action` now; nil when no route can take it.
    func firstInputRoute(for action: PageAction) -> ActionRoute? {
        inputRouter.plan(for: action, textExtractionEnabled: isTextExtractionEnabled, hostWindow: hostWindow,
                         features: SPIFeatures.of(webView)).drivers.first?.route
    }

    /// The actionability cap (ofs-vhe.13, `ActionabilityLoop`); the session sets it from the engine's.
    var actionabilityCap = ActionabilityLoop.defaultCap

    /// Sends `action` by the input router (ofs-vhe.10): the SPI route when the capability record lets it, the script
    /// route when it does not or when the SPI route could not do the action and sent nothing. The outcome names the route
    /// that ran and any that failed first. `attempt` records the way as it goes, for a caller that may end the call early.
    ///
    /// A role or text target is resolved first, once (ofs-vhe.12, `locate`): a new read, which becomes the held read, and
    /// the one element the locator matches there, or `ambiguousTarget` / `targetNotFound` before anything is sent. The
    /// action then goes on at that ref, with what is left of the timeout; the outcome names the ref
    /// (`ActionOutcome.resolvedTarget`).
    ///
    /// An action at a ref waits for its element to be actionable first (ofs-vhe.13, `performChecked`): visible, enabled,
    /// editable, stable and receiving events as the action needs, retried until they pass or the actionability cap runs
    /// out, then the router, whose routes, fallthrough and refusals are those of a ref.
    ///
    /// An action carrying a secret is counted (`secretFills`), from its start to its end, for evaluate's filled-field check
    /// (ofs-57v.5): it may leave a field holding the secret. It engages the tab's fill lock before anything is sent
    /// (ofs-57v.7): reads, scripts and screenshots of this page and the pages that can reach it are refused until the
    /// fields it filled are cleared or the page loads another document (as a submit does). The document is remembered by
    /// its history items, so the lock engages again if a history navigation brings it back (`noteDocumentChange`, ofs-fph).
    /// `oneTimeCode` marks a fill whose text is a one-time code (`fillSecret`), which the document's record of its secrets
    /// keeps apart from every other secret (`DocumentSecrets`, ofs-fwl); any other action carrying a secret counts as other.
    func perform(_ action: PageAction, sensitivity: ActionSensitivity, redact: @escaping @Sendable (String) -> String,
                 timeout: Duration, attempt: InputAttempt? = nil, oneTimeCode: Bool = false) async throws(EngineError) -> ActionOutcome {
        let attempt = attempt ?? InputAttempt()
        attempt.oneTimeCode = oneTimeCode && sensitivity == .carriesSecret
        let endActivity = InputActivity.begin(InputActivity.name(of: action, secret: sensitivity == .carriesSecret, oneTimeCode: oneTimeCode))
        defer { endActivity() }
        if sensitivity == .carriesSecret {
            secretFills.started += 1
            secretFills.inFlight += 1
            documentHadSecretFill = true
            engageFillLock()
            noteSecretAction(action, oneTimeCode: oneTimeCode)
        }
        defer { if sensitivity == .carriesSecret { secretFills.inFlight -= 1 } }
        if sensitivity == .carriesSecret, let hook = secretActionHook { await hook() }
        // With no input route left the router fails at once, before anything is sent: no read and no check for a target it
        // cannot act on.
        guard firstInputRoute(for: action) != nil else {
            return try await inputRouter.perform(action, in: self, sensitivity: sensitivity, redact: redact, timeout: timeout, attempt: attempt)
        }
        let deadline = ContinuousClock.now + timeout
        var action = action
        var resolved: ResolvedTarget?
        if let locator = action.target?.locator {
            let found = try await locate(locator, timeout: timeout)
            attempt.resolved = found
            resolved = found
            action = action.retargeted(to: .ref(found.ref))
            guard ContinuousClock.now < deadline else { throw .timedOut(operation: "resolving the target") }
        }
        let outcome: ActionOutcome
        if case .ref(let ref)? = action.target {
            outcome = try await performChecked(action, at: ref, sensitivity: sensitivity, redact: redact, deadline: deadline, attempt: attempt)
        } else {
            outcome = try await inputRouter.perform(action, in: self, sensitivity: sensitivity, redact: redact,
                                                    timeout: ContinuousClock.now.duration(to: deadline), attempt: attempt)
        }
        return outcome.resolved(to: resolved)
    }

    // MARK: Script

    /// Runs the agent's script (`evaluate`, ofs-5uz.7) in `world` inside `AgentScript`'s wrapper, so an exception comes
    /// back with its name, message and place: `startAgentScript`, then `wait(for:timeout:stoppingAtCommit:)` for WebKit's
    /// answer. A repeatable script goes through `evaluateAgentScript(_:arguments:world:repeatable:timeout:mayRunAgain:)`
    /// instead (`NavigationRetry.swift`, ofs-5uz.4).
    ///
    /// A call Offstage gives up on at its timeout is ended from inside the page (ofs-zrb, `AgentScript.runner`): WebKit
    /// would otherwise keep it open, and the page's process in the foreground, until the awaited promise settles, which
    /// for a promise held in a global is never. The caller still gets `timedOut`; the end only lets WebKit's call
    /// complete, and the script itself goes on. `abandon(_:)` sends the end and hands the call to the session's fallback.
    func evaluateAgentScript(_ body: String, arguments: [String: ScriptValue], world: ScriptWorld,
                             timeout: Duration) async throws(EngineError) -> ScriptValue {
        let run = try startAgentScript(body, arguments: arguments, world: world)
        _ = try await wait(for: run, timeout: timeout, stoppingAtCommit: false)
        guard let outcome = run.outcome else { throw .timedOut(operation: "script") }
        return try outcome.get()
    }

    /// Sends the agent's script to the page and returns at once, with the run that will hold WebKit's answer. The argument
    /// names are checked first: WebKit binds them as parameters. The main frame's commit count is taken before the call,
    /// so a call WebKit ends because its awaited promise was collected can say whether the page was replacing its document
    /// meanwhile (a commit during the call, or a main-frame load still uncommitted when it ends), and WebKit's private
    /// message for the exception is read through SPIGuard (`AgentScript.failure`, ofs-5uz.23).
    func startAgentScript(_ body: String, arguments: [String: ScriptValue], world: ScriptWorld) throws(EngineError) -> AgentScriptRun {
        let names = Array(arguments.keys)
        try AgentScript.validate(argumentNames: names)
        let call = AgentScriptCall(world: world, view: webView)
        let run = AgentScriptRun(call: call)
        var javaScriptArguments = arguments.mapValues(\.javaScriptArgument)
        javaScriptArguments[AgentScript.endIdName] = call.id
        javaScriptArguments[AgentScript.endKeyName] = call.key
        let source = AgentScript.wrapped(body)
        let commitsBefore = mainFrameCommits
        let features = SPIFeatures.of(webView)
        webView.callAsyncJavaScript(ScriptSourceTap.sent(source), arguments: javaScriptArguments, in: nil, in: world.contentWorld) { [weak self] result in
            call.answered(result)
            self?.forgetAnswered(call)
            switch result {
            case .success(let reply):
                run.answered(AgentScript.outcome(of: reply, body: body), lostDocument: false)
            case .failure(let error):
                let documentChanged = self.map {
                    $0.mainFrameCommits != commitsBefore || $0.navigationTracker.hasUncommittedLoad
                } ?? false
                let failure = AgentScript.failure(error, body: body, argumentNames: names, world: world, documentChanged: documentChanged,
                                                  webKitMessage: SPIScriptErrors.exceptionMessage(of: error, features: features))
                run.answered(.failure(failure), lostDocument: AgentScript.lostItsDocument(failure, documentChanged: documentChanged))
            }
        }
        return run
    }

    /// How a wait for a script run ended (`wait(for:timeout:stoppingAtCommit:)`).
    enum AgentScriptWait: Sendable {
        /// WebKit answered the call: the run holds the answer.
        case answered
        /// The main frame committed a document while the call was unanswered (only when the wait stopped at a commit).
        case committed
    }

    /// Waits up to `timeout` for WebKit to answer `run`, and, when `stoppingAtCommit`, only until the main frame commits
    /// another document (`mainFrameCommits`, page-cache restores included), whichever comes first. An answer that comes
    /// after the wait stopped at a commit still reaches the run. At the timeout the call is abandoned (`abandon(_:)`) and
    /// the wait throws `timedOut`.
    func wait(for run: AgentScriptRun, timeout: Duration, stoppingAtCommit: Bool) async throws(EngineError) -> AgentScriptWait {
        if run.outcome != nil { return .answered }
        var watcher: Int?
        defer {
            run.onAnswer = nil
            if let watcher { commitWatchers[watcher] = nil }
        }
        do {
            return try await awaitCallback("script", timeout: timeout) { done in
                run.onAnswer = { done(.answered) }
                if stoppingAtCommit {
                    nextCommitWatcher += 1
                    watcher = nextCommitWatcher
                    commitWatchers[nextCommitWatcher] = { done(.committed) }
                }
            }
        } catch {
            if case .timedOut = error { abandon(run.call, because: .timeout) }
            throw EngineError(error)
        }
    }

    /// Called at each main-frame commit while a script run's wait stops at one, by key.
    private var commitWatchers: [Int: @MainActor () -> Void] = [:]
    private var nextCommitWatcher = 0

    /// Agent script calls Offstage gave up on (`abandon(_:)`: at their timeout, or a repeatable run's call left open by a
    /// commit) that WebKit still holds open (ofs-zrb), oldest first. A call leaves when WebKit answers it, or when its view
    /// is no longer the tab's (a replacement closes the old view's calls).
    var abandonedCalls: [AgentScriptCall] {
        openAbandonedCalls.removeAll { !$0.isOpen || $0.view !== webView }
        return openAbandonedCalls
    }
    private var openAbandonedCalls: [AgentScriptCall] = []
    /// The last few abandoned calls, answered or not, newest last: for tests and the fallback's report.
    private(set) var recentAbandonedCalls: [AgentScriptCall] = []
    /// Set by the session when it registers the tab: sends the end and watches the call for the fallback
    /// (`WebKitSession.scriptCallAbandoned`). Without it, the tab sends the end itself.
    var onScriptCallAbandoned: (@MainActor (WebKitTab, AgentScriptCall) -> Void)?

    /// Offstage gave up on `call`: at its timeout, or, for a repeatable script, when the page loaded another document while
    /// the call was unanswered and the evaluate it belonged to ended with the call still open (ofs-5uz.4). Unless WebKit
    /// answered it meanwhile, it is ended from inside the page (`sendEnd`) and the session watches it. Once per call.
    func abandon(_ call: AgentScriptCall, because reason: AgentScriptCall.Abandonment = .timeout) {
        guard call.isOpen, call.abandonedAt == nil, !isClosed else { return }
        call.abandoned(because: reason)
        openAbandonedCalls.append(call)
        recentAbandonedCalls.append(call)
        if recentAbandonedCalls.count > 8 { recentAbandonedCalls.removeFirst(recentAbandonedCalls.count - 8) }
        if let handler = onScriptCallAbandoned {
            handler(self, call)
        } else {
            sendEnd(for: call)
        }
    }

    private func forgetAnswered(_ call: AgentScriptCall) {
        openAbandonedCalls.removeAll { $0 === call }
    }

    /// Runs the call's end (`AgentScript.endSource`) in its world and main frame, on the view the call ran in. Fire and
    /// forget: WebKit answers it once the page runs it (at once on a page that is not busy), when the view closes, or
    /// never while the page stays busy; `answered` is called with the time either way, once.
    func sendEnd(for call: AgentScriptCall, answered: (@MainActor () -> Void)? = nil) {
        guard let view = call.view, view === webView, !isClosed else {
            answered?()
            return
        }
        call.endSent()
        view.callAsyncJavaScript(ScriptSourceTap.sent(AgentScript.endSource), arguments: ["id": call.id, "key": call.key], in: nil,
                                 in: call.world.contentWorld) { result in
            call.endAnswered(found: (try? result.get()) as? Bool ?? false)
            answered?()
        }
    }

    /// A script of Offstage's own in the agent world, unwrapped: the title fallback here, and the checks
    /// (`WebKitEngine.evaluate(_:arguments:in:timeout:)`). Never the agent's script.
    func evaluate(_ script: String, arguments: [String: ScriptValue], timeout: Duration) async throws(EngineError) -> ScriptValue {
        let javaScriptArguments = arguments.mapValues(\.javaScriptArgument)
        let result: Result<ScriptValue, EngineError>
        do {
            result = try await awaitCallback("script", timeout: timeout) { done in
                webView.callAsyncJavaScript(ScriptSourceTap.sent(script), arguments: javaScriptArguments, in: nil, in: WebViewFactory.agentWorld) { outcome in
                    switch outcome {
                    case .success(let value): done(.success(ScriptValue(javaScriptResult: value)))
                    case .failure(let error): done(.failure(.scriptFailed(error.localizedDescription)))
                    }
                }
            }
        } catch {
            throw EngineError(error)
        }
        return try result.get()
    }

    // MARK: Console (ofs-5uz.30, `ConsoleCapture.swift`)

    /// Where the last console read of this tab stopped: the id of the document its script made and the last entry number
    /// returned. The next "since last read" starts after it; another document starts at its first entry.
    var consoleCursor: (document: String, last: Int)?

    // MARK: Screenshot (ofs-5uz.11, `WebKitTab+Screenshot.swift`)

    /// Tests only (nil in the product): awaited at each `ScreenshotStage` of a capture, so a test can engage the fill lock
    /// while one runs.
    var screenshotProbe: (@MainActor (ScreenshotStage) async -> Void)?

    // MARK: Reads lost to a navigation (ofs-5uz.4, `NavigationRetry.swift`)

    /// Tests only (nil in the product): awaited after each attempt of a read that may be read again
    /// (`readingAcrossNavigation`), with the attempt's number from 1 and its error (nil when it returned), before the check
    /// of whether the page loaded another document meanwhile, so a test can let a navigation land inside a read and see how
    /// each attempt ended.
    var readAttemptHook: (@MainActor (Int, EngineError?) async -> Void)?

    // MARK: Fill lock (the seam, ofs-5uz.7; engaged and released since ofs-57v.7)

    /// Whether a secret filled on this page waits for its submit, and how many times a lock has engaged here, so a call
    /// that ran while one engaged and released can still tell (`WebKitSession.fillLock(blocking:engagedSince:)`).
    struct FillLockState: Equatable {
        var isHeld = false
        var engagements = 0
        /// While held: reads go through it, scrubbed, after a one-time code that did not take (ofs-fwl,
        /// `allowReadsAfterRejectedCode`). Cleared whenever the lock engages or releases and at every action carrying a secret.
        var letsReadsThrough = false
    }

    private(set) var fillLockState = FillLockState()

    /// What went into the current main-frame document by actions carrying a secret (ofs-fwl): the one-time codes typed
    /// (`fillSecret` with a one-time code), and whether any other secret went in (a password, the fill tool's secret field,
    /// an action still running at the commit that brought this document, or a document a history navigation brought back,
    /// whose secrets are not known). Only a document with codes alone can have its lock eased for reads, and the codes are
    /// what those reads are scrubbed of. The codes are dropped when the lock releases and at the next main-frame commit.
    struct DocumentSecrets: Equatable {
        var codes: [String] = []
        var other = false
    }

    private(set) var documentSecrets = DocumentSecrets()

    /// Records an action carrying a secret in `documentSecrets` and takes back reads let through the lock: a new secret is
    /// going in, so the page waits for its submit again.
    private func noteSecretAction(_ action: PageAction, oneTimeCode: Bool) {
        fillLockState.letsReadsThrough = false
        if oneTimeCode, case .fill(_, let text, _, _) = action, !text.isEmpty {
            documentSecrets.codes.append(text)
        } else {
            documentSecrets.other = true
        }
    }

    /// Lets reads go through the held lock after a one-time code that did not take (ofs-fwl; see
    /// `BrowserEngine.allowReadsAfterRejectedCode`): only while the lock is held, no action carrying a secret runs, the
    /// document had one-time codes typed into it and no other secret, and every one of them went where the private world
    /// registered it (so reads leave the field's value out). Returns whether reads now go through.
    func allowReadsAfterRejectedCode() -> Bool {
        let record = reader.secretFillRecord
        guard fillLockState.isHeld, secretFills.inFlight == 0, !documentSecrets.codes.isEmpty, !documentSecrets.other,
              record.unregisteredGeneration != reader.commitGeneration else { return false }
        fillLockState.letsReadsThrough = true
        return true
    }

    /// The scrub for reads the held lock lets through (ofs-fwl): the codes of the current document, or nil when the lock does
    /// not let reads through.
    var rejectedCodeScrub: OneTimeCodeScrub? {
        guard fillLockState.isHeld, fillLockState.letsReadsThrough else { return nil }
        return OneTimeCodeScrub(codes: documentSecrets.codes)
    }

    /// Tests only (nil in the product): awaited in `perform` once an action carrying a secret has engaged the lock and before
    /// it sends anything, so a test can let a main-frame commit land while the action runs.
    var secretActionHook: (@MainActor () async -> Void)?

    /// Engages the tab's fill lock: every action carrying a secret does, before anything is sent (`perform`).
    func engageFillLock() {
        guard !fillLockState.isHeld else { return }
        fillLockState.isHeld = true
        fillLockState.engagements += 1
        fillLockState.letsReadsThrough = false
    }

    /// Releases it: when the main frame commits another document with no action carrying a secret running
    /// (`noteMainFrameCommit`), or once nothing it guards is left (`releaseFillLockIfSpent`). The codes kept for scrubbing
    /// go with it (the document's other secrets stay on record until the next commit).
    func releaseFillLock() {
        fillLockState.isHeld = false
        fillLockState.letsReadsThrough = false
        documentSecrets.codes = []
    }

    /// Releases the fill lock when no field this page holds a filled secret any more (`holdsFilledSecret`): every field a
    /// secret went into was cleared, or taken out of the document with nothing found to replace it, and no action carrying
    /// a secret is running. A submit event does not release it: it starts a submit, which completes when the main frame
    /// commits the answer's document (`noteMainFrameCommit`), so a submit the page handles by script and that leaves the
    /// fields filled, as a failed sign-in may, keeps the lock until they are cleared. The lock stays when a secret fill
    /// began while the page was asked, and when the page cannot tell (it does not answer, or the secret went where the
    /// registry could not follow), so a lock is only ever lifted on the page's own answer, within `timeout`. A lock engaged
    /// on a tab that has run no action carrying a secret (only tests engage one so) is left to `releaseFillLock` and the
    /// next main-frame commit.
    func releaseFillLockIfSpent(timeout: Duration) async {
        guard fillLockState.isHeld, secretFills.started > 0 else { return }
        let started = secretFills.started
        guard !(await holdsFilledSecret(timeout: timeout)), fillLockState.isHeld, secretFills.started == started else { return }
        releaseFillLock()
    }

    // MARK: Documents a history navigation brings back (ofs-fph)

    // A secret filled into a page and submitted leaves the page in the back-forward cache, its fields often still filled
    // and its private world's registry (`offstageSecretFields`) with it. Going back restores that same document, which
    // WebKit reports as an ordinary main-frame commit. The tab remembers such documents by their back-forward items and
    // engages the lock again when a history navigation commits one of them; the lock is then lifted by the usual check,
    // so a document loaded again from the network (its registry new and empty) holds nothing and reads go on.
    //
    // How a history navigation is told apart, measured on macOS 27.3 with the public API: at the commit, the back-forward
    // list's current item is the target's own item, the object the list already held; a new load's item is a new object,
    // added at its commit; a reload and `location.replace` keep the item the document had. Every item a document adds
    // while it is shown (`pushState`, frame navigations) is new since its commit, and moving to one of them is a
    // same-document navigation with no commit. So a main-frame commit is a history navigation when its item was in the
    // list right after the previous main-frame commit and is not that commit's item.

    /// Back-forward items of main-frame documents a secret went into: the item each document committed with and every item
    /// it added while it was shown, unless the commit that left it reused the item (a reload, a replace). Weak, as WebKit
    /// drops items it prunes.
    private var secretDocumentItems = NSHashTable<WKBackForwardListItem>.weakObjects()
    /// Of those, the items of documents where a secret went into a field the private world could not register
    /// (`ReaderBridge.SecretFillRecord.unregisteredGeneration`): brought back, such a document counts as holding a secret
    /// until the main frame commits another one, as it did when it was filled.
    private var unregisteredSecretItems = NSHashTable<WKBackForwardListItem>.weakObjects()
    /// Whether an action carrying a secret ran in the current main-frame document: one began since its commit, one was
    /// still running at that commit, or the document was brought back holding one.
    private var documentHadSecretFill = false
    /// The current item right after the last main-frame commit.
    private weak var itemAtCommit: WKBackForwardListItem?
    /// Every item of the list right after the last main-frame commit.
    private var itemsAtCommit = NSHashTable<WKBackForwardListItem>.weakObjects()

    /// At a main-frame commit: remembers the items of the document just left when a secret went into it, and returns
    /// whether this commit is a history navigation to an item of a document a secret went into (see the notes above).
    /// When it is, and a secret went into a field there the private world could not register, the document counts as
    /// holding a secret again until the next commit. Runs after the reader bridge counted the commit.
    private func noteDocumentChange() -> Bool {
        let items = historyItems
        let committed = webView.backForwardList.currentItem
        if documentHadSecretFill {
            // The reader counted this commit already, so the document left is one generation back.
            let unregistered = reader.secretFillRecord.unregisteredGeneration == reader.commitGeneration - 1
            var left = items.filter { !itemsAtCommit.contains($0) }
            if let itemAtCommit { left.append(itemAtCommit) }
            // The committed item is the new document's, even when a reload or a replace reused the left one's.
            for item in left where item !== committed {
                secretDocumentItems.add(item)
                if unregistered { unregisteredSecretItems.add(item) }
            }
        }
        var broughtBack = false
        if let committed, committed !== itemAtCommit, itemsAtCommit.contains(committed) {
            broughtBack = secretDocumentItems.contains(committed)
            if broughtBack, unregisteredSecretItems.contains(committed) {
                reader.secretFillRecord.unregisteredGeneration = reader.commitGeneration
            }
        }
        itemAtCommit = committed
        itemsAtCommit = Self.weakTable(items)
        documentHadSecretFill = secretFills.inFlight > 0 || broughtBack
        documentSecrets = DocumentSecrets(other: documentHadSecretFill)
        return broughtBack
    }

    /// Forgets every item: the hosting switch gave the tab a new view, whose history is new objects with no page cache.
    private func forgetDocumentHistory() {
        secretDocumentItems = NSHashTable<WKBackForwardListItem>.weakObjects()
        unregisteredSecretItems = NSHashTable<WKBackForwardListItem>.weakObjects()
        documentHadSecretFill = false
        documentSecrets = DocumentSecrets()
        itemAtCommit = nil
        itemsAtCommit = NSHashTable<WKBackForwardListItem>.weakObjects()
    }

    private static func weakTable(_ items: [WKBackForwardListItem]) -> NSHashTable<WKBackForwardListItem> {
        let table = NSHashTable<WKBackForwardListItem>.weakObjects()
        for item in items { table.add(item) }
        return table
    }

    // MARK: Filled secrets (ofs-57v.5)

    /// The actions carrying a secret this tab has run: how many began, and how many are running now.
    struct SecretFillCounts: Equatable {
        var started = 0
        var inFlight = 0
    }

    private(set) var secretFills = SecretFillCounts()

    /// Set when idle tier 2's restore opened the tab from a history state a secret may be in (ofs-3jg.11): the released tab
    /// had run an action carrying a secret. The restored back and forward list is rebuilt from that state, so the mark stays
    /// for the tab's life, through every later release and restore.
    var restoredFromSecretHistory = false

    /// Whether the tab's history state may hold a secret, so it is never written to disk: an action carrying a secret ran
    /// in the tab, in this view or before a restore (`restoredFromSecretHistory`).
    var historyMayHoldSecret: Bool { secretFills.started > 0 || restoredFromSecretHistory }

    /// Whether this page may still hold a secret an action filled (ofs-57v.5), for evaluate's refusal
    /// (`WebKitSession.filledFieldLock`): a secret fill is running; or one went into a field the private world could not
    /// register and the main frame has not committed another document since (or a history navigation brought that
    /// document back, `noteDocumentChange`); or a frame's secret field registry
    /// (`offstageSecretFields.heldCount`) counts a field that is still in its document and not empty. A tab that never ran
    /// one holds none and is not asked. Fails safe: when the main frame does not answer, or a frame does not answer (or
    /// the enumeration leaves frames out) after a secret went into a frame below the main one, the page counts as holding
    /// one. Everything runs within `timeout`.
    func holdsFilledSecret(timeout: Duration) async -> Bool {
        guard secretFills.started > 0 else { return false }
        if secretFills.inFlight > 0 { return true }
        let record = reader.secretFillRecord
        if let generation = record.unregisteredGeneration, generation == reader.commitGeneration { return true }
        let deadline = ContinuousClock.now + timeout
        let list: ReaderFrameList
        do {
            list = try await ReaderFrames(webView: webView).enumerate(timeout: timeout)
        } catch {
            return true
        }
        if !list.isComplete && record.inSubframe { return true }
        for frame in list.frames {
            let left = ContinuousClock.now.duration(to: deadline)
            do {
                guard left > .zero else { throw EngineError.timedOut(operation: "filled-field check") }
                let count = try await ReaderScript.call(Self.heldCountExpression, in: webView, frame: frame.info, documentId: frame.key,
                                                        timeout: left)
                if (count as? NSNumber)?.intValue != 0 { return true }
            } catch {
                if frame.isMainFrame || record.inSubframe { return true }
            }
        }
        return false
    }

    /// How many fields of a frame's document still hold a filled secret (the reader script's registry).
    static let heldCountExpression = "offstageSecretFields.heldCount()"

    /// What became of the fields secret fills went into in the main frame's current document (ofs-m0j,
    /// `BrowserEngine.filledFieldsState`): the registry's counts of fields holding a value, in the page and empty, and gone.
    /// `unknown` when no secret fill ran on the tab, the registry has none of these fields, or the page did not answer.
    func filledFieldsState(timeout: Duration) async -> FilledFieldsState {
        guard secretFills.started > 0, documentHadSecretFill else { return .unknown }
        guard let reply = try? await ReaderScript.call(Self.filledSummaryExpression, in: webView, timeout: timeout),
              let counts = reply as? [String: Any] else { return .unknown }
        func count(_ key: String) -> Int { (counts[key] as? NSNumber)?.intValue ?? 0 }
        if count("holding") > 0 { return .holding }
        if count("empty") > 0 { return .emptied }
        if count("gone") > 0 { return .gone }
        return .unknown
    }

    static let filledSummaryExpression = "typeof offstageSecretFields.summary === 'function' ? offstageSecretFields.summary() : null"

    // MARK: Events

    /// URL and title come from KVO; redirects from the private history delegate where it exists
    /// (the navigation delegate reports server redirects too).
    private func observeHistory(emit: @escaping EventSink) {
        let tab = id
        pageStateObserver?.invalidate()
        pageStateObserver = PageStateObserver(webView: webView, tab: tab, emit: emit)
        let observer = HistoryObserver { change in
            switch change {
            case .clientRedirect(let from, let to): emit(.redirected(tab, from: from, to: to))
            case .serverRedirect, .titleUpdated: break  // the navigation delegate and KVO already report these
            }
        }
        if (try? SPIWebView(webView).setHistoryObserver(observer)) != nil { historyObserver = observer }
    }
}

private extension NavigationTarget {
    /// The address a `.url` navigation was asked to load; nil for history moves and reloads.
    var requestedURL: URL? {
        guard case .url(let url) = self else { return nil }
        return url
    }
}
