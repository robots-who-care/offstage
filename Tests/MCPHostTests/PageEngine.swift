import Foundation
import OffstageEngine

/// A `BrowserEngine` that serves scripted pages: enough to run the navigate tool and the registry
/// without a browser. Addresses without a script fail the way an unreachable host does.
actor PageEngine: BrowserEngine {
    struct Page: Sendable, Equatable {
        var url: URL
        var title: String
        var text: String
        /// The URLs a load of this page passes through first.
        var redirectedFrom: [URL] = []
        /// What the text becomes when the page is reloaded; nil keeps it.
        var textAfterReload: String?
        /// What a snapshot read returns; nil means the engine returns none.
        var snapshot: PageSnapshot?
        /// A load of it commits but is still loading at the navigation's timeout (`NavigationOutcome.isStillLoading`).
        var stillLoadingAtTimeout = false
    }

    private(set) var pages: [URL: Page] = [:]
    /// New tabs open already showing this page, as a tab does when the engine restores one.
    private(set) var preloadedPage: Page?
    private(set) var tabsOpened = 0
    private var sessionTabs: [SessionID: [TabID]] = [:]
    private var history: [TabID: [Page]] = [:]
    private var position: [TabID: Int] = [:]
    private var counter = 0

    /// What `takePageNotices` reports next, once, for any session (ofs-vhe.17).
    private var queuedNotices = PageNotices()
    /// When set, every read and navigation fails with it, as calls on a page paused by a dialog do.
    private var pageError: EngineError?
    private(set) var noticeTakes = 0
    /// Every read's mode, in order.
    private(set) var reads: [ReadMode] = []

    func serve(_ page: Page, at address: URL? = nil) { pages[address ?? page.url] = page }
    func preload(_ page: Page) { preloadedPage = page }
    func queueNotices(_ notices: PageNotices) { queuedNotices = notices }
    func failPageCalls(with error: EngineError?) { pageError = error }

    // MARK: Dialogs (the dialog tool, ofs-vhe.27)

    /// What the page does after the next answer: nothing, load a served page, fail a load, or hold
    /// another dialog (which then stays open). Defaults to nothing. The load it starts is what the
    /// load watch around the answer reports (`watchingNextLoad`).
    enum AfterAnswer: Sendable {
        case nothing
        case load(URL)
        case failLoad(EngineError)
        case holdAnother(PageDialog)
        /// No load; the current page's title becomes this, as when WebKit publishes it late or the
        /// page's script sets it.
        case retitle(String)
        /// The tab closes during the wait, which fails the load that had begun.
        case closeTab
        /// A load begins and has not committed when the settle ends.
        case pendingLoad
    }

    private var heldDialogs: [TabID: [PageDialog]] = [:]
    private var afterAnswer: AfterAnswer = .nothing
    /// What the running load watch reports when its body returns; an answer's step sets it.
    private var watchedLoad: MainFrameLoad?
    /// Every answer given, in order.
    private(set) var answers: [DialogAnswer] = []
    /// Load watches run (`watchingNextLoad`).
    private(set) var loadWatches = 0

    func hold(_ dialog: PageDialog) { heldDialogs[dialog.tab, default: []].append(dialog) }
    func onNextAnswer(_ step: AfterAnswer) { afterAnswer = step }
    var answerCount: Int { answers.count }
    var lastAnswer: DialogAnswer? { answers.last }

    func openDialogs(in tab: TabID) async throws(EngineError) -> [PageDialog] { heldDialogs[tab] ?? [] }

    func answerDialog(_ answer: DialogAnswer, in tab: TabID) async throws(EngineError) -> PageDialog {
        guard var held = heldDialogs[tab], !held.isEmpty else { throw .invalidRequest("no confirm or prompt is open on tab \(tab)") }
        let dialog = held.removeFirst()
        heldDialogs[tab] = held
        answers.append(answer)
        let step = afterAnswer
        afterAnswer = .nothing
        switch step {
        case .nothing:
            watchedLoad = MainFrameLoad.none
        case .load(let address):
            guard let page = pages[address] else {
                watchedLoad = .failed(.navigationFailed("unknown"))
                break
            }
            history[tab] = Array((history[tab] ?? []).prefix(position[tab, default: -1] + 1)) + [page]
            position[tab] = history[tab, default: []].count - 1
            watchedLoad = .loaded(NavigationOutcome(url: page.url, title: page.title, statusCode: 200, redirectedFrom: page.redirectedFrom))
        case .failLoad(let error):
            watchedLoad = .failed(error)
        case .holdAnother(let next):
            heldDialogs[next.tab, default: []].append(next)
            watchedLoad = MainFrameLoad.none
        case .retitle(let title):
            if let index = position[tab], history[tab]?.indices.contains(index) == true { history[tab]?[index].title = title }
            watchedLoad = MainFrameLoad.none
        case .closeTab:
            try await closeTab(tab)
            watchedLoad = .failed(.navigationFailed("the tab closed before the page finished loading"))
        case .pendingLoad:
            watchedLoad = .pending
        }
        return dialog
    }

    func watchingNextLoad<Value: Sendable>(
        in tab: TabID, during body: @Sendable () async throws(EngineError) -> Value
    ) async throws(EngineError) -> (value: Value, load: MainFrameLoad) {
        loadWatches += 1
        watchedLoad = nil
        let value = try await body()
        let load = watchedLoad ?? MainFrameLoad.none
        watchedLoad = nil
        return (value, load)
    }

    // MARK: Settle (ofs-vhe.15)

    /// What the next settle waits answer, in order. With none queued a wait settles in 600 ms with every requested signal
    /// met; a tab that is not open throws `unknownTab`, and a held dialog on the tab answers `.heldDialog` at once, as
    /// the engine does.
    private var queuedSettles: [Result<SettleOutcome, EngineError>] = []
    /// Every settle request, in order, with its tab.
    private(set) var settles: [(tab: TabID, request: SettleRequest)] = []

    /// A title the current page takes during the next settle wait, as a script that retitles the page after its data
    /// arrives would; nil changes nothing.
    private var titleDuringNextSettle: String?

    func queueSettles(_ results: [Result<SettleOutcome, EngineError>]) { queuedSettles += results }
    func retitleDuringNextSettle(_ title: String) { titleDuringNextSettle = title }
    var settleRequests: [SettleRequest] { settles.map(\.request) }

    func waitForSettle(in tab: TabID, _ request: SettleRequest) async throws(EngineError) -> SettleOutcome {
        settles.append((tab, request))
        if let title = titleDuringNextSettle, let index = position[tab], history[tab]?.indices.contains(index) == true {
            history[tab]?[index].title = title
            titleDuringNextSettle = nil
        }
        if !queuedSettles.isEmpty { return try queuedSettles.removeFirst().get() }
        guard sessionTabs.values.contains(where: { $0.contains(tab) }) else { throw .unknownTab(tab) }
        if let held = heldDialogs[tab]?.first { return SettleOutcome(reason: .heldDialog(held), request: request) }
        return SettleOutcome(reason: nil, request: request, met: request.signals, elapsed: .milliseconds(600))
    }

    /// The queued notices, with every held dialog of the session listed as open, as the engine does.
    func takePageNotices(in session: SessionID) async throws(EngineError) -> PageNotices {
        guard let tabs = sessionTabs[session] else { throw .unknownSession(session) }
        noticeTakes += 1
        defer { queuedNotices = PageNotices() }
        var notices = queuedNotices
        let held = tabs.flatMap { heldDialogs[$0] ?? [] }.filter { !notices.openDialogs.contains($0) }
        notices.openDialogs = (notices.openDialogs + held).sorted { $0.id < $1.id }
        return notices
    }

    func createSession(_ options: SessionOptions) async throws(EngineError) -> SessionID {
        counter += 1
        let session = SessionID("session-\(counter)")
        sessionTabs[session] = []
        return session
    }

    func openTab(in session: SessionID) async throws(EngineError) -> TabID {
        guard sessionTabs[session] != nil else { throw .unknownSession(session) }
        counter += 1
        tabsOpened += 1
        let tab = TabID("tab-\(counter)")
        sessionTabs[session]?.append(tab)
        history[tab] = preloadedPage.map { [$0] } ?? []
        position[tab] = preloadedPage == nil ? -1 : 0
        return tab
    }

    func closeTab(_ tab: TabID) async throws(EngineError) {
        for session in sessionTabs.keys { sessionTabs[session]?.removeAll { $0 == tab } }
    }

    func tabs(in session: SessionID) async throws(EngineError) -> [TabSummary] {
        guard let tabs = sessionTabs[session] else { throw .unknownSession(session) }
        return tabs.map { TabSummary(tab: $0, url: current(of: $0)?.url, title: current(of: $0)?.title) }
    }

    func navigate(_ tab: TabID, to target: NavigationTarget, timeout: Duration) async throws(EngineError) -> NavigationOutcome {
        if let pageError { throw pageError }
        switch target {
        case .url(let address):
            guard let page = pages[address] else { throw .navigationFailed("the host name could not be resolved (NSURLErrorDomain -1003) for \(address)") }
            history[tab] = Array((history[tab] ?? []).prefix(position[tab, default: -1] + 1)) + [page]
            position[tab] = history[tab, default: []].count - 1
            return NavigationOutcome(url: page.url, title: page.title, statusCode: 200, redirectedFrom: page.redirectedFrom,
                                     isStillLoading: page.stillLoadingAtTimeout)
        case .back, .forward:
            let next = position[tab, default: -1] + (target == .back ? -1 : 1)
            guard history[tab, default: []].indices.contains(next) else { throw .invalidRequest("cannot go \(target) from here") }
            position[tab] = next
        case .reload:
            guard var page = current(of: tab) else { throw .invalidRequest("cannot go reload from a blank tab") }
            page.text = page.textAfterReload ?? page.text
            history[tab]?[position[tab, default: 0]] = page
        }
        let page = current(of: tab)
        return NavigationOutcome(url: page?.url, title: page?.title, statusCode: 200)
    }

    func read(_ tab: TabID, as mode: ReadMode, timeout: Duration) async throws(EngineError) -> PageContent {
        if let pageError { throw pageError }
        guard let page = current(of: tab) else { throw .invalidRequest("blank tab") }
        reads.append(mode)
        guard mode == .snapshot else { return PageContent(url: page.url, title: page.title, body: page.text) }
        return PageContent(url: page.url, title: page.title, body: page.text, snapshot: page.snapshot)
    }

    func perform(_ action: PageAction, in tab: TabID, timeout: Duration) async throws(EngineError) -> ActionOutcome {
        throw .capabilityUnavailable("no input")
    }

    // MARK: Scripts (the evaluate tool, ofs-5uz.7)

    /// One evaluate call as the engine received it.
    struct Evaluation: Sendable, Equatable {
        var script: String
        var arguments: [String: ScriptValue]
        var world: ScriptWorld
        var tab: TabID
        var timeout: Duration
    }

    /// What the next evaluate calls return, or throw; null when unset.
    private var evaluateResult: Result<ScriptValue, EngineError> = .success(.null)
    /// Every evaluate call, in order.
    private(set) var evaluations: [Evaluation] = []

    func answerEvaluate(with result: Result<ScriptValue, EngineError>) { evaluateResult = result }

    func evaluate(_ script: String, arguments: [String: ScriptValue], world: ScriptWorld, in tab: TabID,
                  timeout: Duration) async throws(EngineError) -> ScriptValue {
        evaluations.append(Evaluation(script: script, arguments: arguments, world: world, tab: tab, timeout: timeout))
        return try evaluateResult.get()
    }

    // MARK: Screenshots (the screenshot tool, ofs-5uz.11)

    /// One screenshot call as the engine received it.
    struct ScreenshotCall: Sendable, Equatable {
        var target: ScreenshotTarget
        var tab: TabID
        var timeout: Duration
    }

    /// What the next screenshot calls return, or throw; unset, a call fails.
    private var screenshotResult: Result<Screenshot, EngineError> = .failure(.capabilityUnavailable("no screenshot was set"))
    /// Every screenshot call, in order.
    private(set) var screenshots: [ScreenshotCall] = []

    func answerScreenshot(with result: Result<Screenshot, EngineError>) { screenshotResult = result }

    func screenshot(_ target: ScreenshotTarget, in tab: TabID, timeout: Duration) async throws(EngineError) -> Screenshot {
        screenshots.append(ScreenshotCall(target: target, tab: tab, timeout: timeout))
        return try screenshotResult.get()
    }

    func exportState(of session: SessionID) async throws(EngineError) -> SessionState { SessionState(cookies: [], tabURLs: []) }

    func importState(_ state: SessionState, into session: SessionID, timeout: Duration) async throws(EngineError) {}

    func unload(_ session: SessionID, depth: UnloadDepth) async throws(EngineError) {}

    func flushPersistentState(timeout: Duration) async -> PersistentStateFlush {
        PersistentStateFlush(method: .nothingToWrite, stores: 0, elapsed: .zero)
    }

    func events(for session: SessionID) async throws(EngineError) -> AsyncStream<EngineEvent> {
        AsyncStream { _ in }
    }

    private func current(of tab: TabID) -> Page? {
        let index = position[tab, default: -1]
        guard let pages = history[tab], pages.indices.contains(index) else { return nil }
        return pages[index]
    }
}
