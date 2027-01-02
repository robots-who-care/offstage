import Credentials
import Foundation
import OffstageEngine

/// A `BrowserEngine` that serves scripted pages: enough to run the navigate tool and the registry
/// without a browser. Addresses without a script fail the way an unreachable host does.
actor PageEngine: BrowserEngine, SessionHostingControl, SessionInputRouteControl, SessionReadOnlyControl {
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
        /// Every read of it comes back as one the engine took a second time, after the page loaded another document
        /// during the first (`PageContent.readAgainAfterNavigation`, ofs-5uz.4).
        var readAgainAfterNavigation = false
        /// Every read of it reports the page waiting on rendering a hidden tab never does (ofs-od0).
        var renderingWait: RenderingWait?
    }

    private(set) var pages: [URL: Page] = [:]
    /// New tabs open already showing this page, as a tab does when the engine restores one.
    private(set) var preloadedPage: Page?
    private(set) var tabsOpened = 0
    /// Every new session's storage, in order (ofs-5mq.3).
    private(set) var createdOptions: [SessionOptions] = []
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

    // MARK: File choosers (the upload tool, ofs-xqd.6)

    private var heldChoosers: [TabID: [HeldFileChooser]] = [:]
    /// Every file chooser answer given, in order.
    private(set) var chooserAnswers: [FileChooserAnswer] = []

    /// A load the page starts after the next chooser answer that fails (the load watch reports it); nil starts none.
    private var failedLoadAfterChooser: EngineError?

    func hold(_ chooser: HeldFileChooser) { heldChoosers[chooser.tab, default: []].append(chooser) }

    /// What the page does after the next chooser answer: only `.failLoad` is scripted; anything else starts no load.
    func onNextChooserAnswer(_ step: AfterAnswer) {
        if case .failLoad(let error) = step { failedLoadAfterChooser = error } else { failedLoadAfterChooser = nil }
    }

    func openFileChoosers(in tab: TabID) async throws(EngineError) -> [HeldFileChooser] { heldChoosers[tab] ?? [] }

    func answerFileChooser(_ answer: FileChooserAnswer, in tab: TabID) async throws(EngineError) -> HeldFileChooser {
        guard var held = heldChoosers[tab], !held.isEmpty else { throw .invalidRequest("no file chooser is open on tab \(tab)") }
        let chooser = held.removeFirst()
        heldChoosers[tab] = held
        chooserAnswers.append(answer)
        if let error = failedLoadAfterChooser {
            failedLoadAfterChooser = nil
            watchedLoad = .failed(error)
        }
        return chooser
    }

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
        settleScopes.append(preAnswers[tab]?.last)
        if let dialog = dialogDuringNextSettle {
            dialogDuringNextSettle = nil
            _ = raise(dialog)
        }
        if let title = titleDuringNextSettle, let index = position[tab], history[tab]?.indices.contains(index) == true {
            history[tab]?[index].title = title
            titleDuringNextSettle = nil
        }
        if !queuedSettles.isEmpty { return try queuedSettles.removeFirst().get() }
        guard sessionTabs.values.contains(where: { $0.contains(tab) }) else { throw .unknownTab(tab) }
        if let held = heldDialogs[tab]?.first { return SettleOutcome(reason: .heldDialog(held), request: request) }
        return SettleOutcome(reason: nil, request: request, met: request.signals, elapsed: .milliseconds(600))
    }

    // MARK: Network quiet (ofs-78w)

    /// What the next network-quiet waits answer, in order. With none queued a wait is quiet at once, having waited for
    /// nothing, with no count observed (the protocol's default); a tab that is not open throws `unknownTab`, and a held dialog
    /// answers `.heldDialog`, as the engine does.
    private var queuedNetworkQuiets: [Result<NetworkQuietOutcome, EngineError>] = []
    /// Every network-quiet request, in order, with its tab.
    private(set) var networkQuiets: [(tab: TabID, request: NetworkQuietRequest)] = []
    /// A text the current page takes during the next network-quiet wait, as a page whose list arrives by fetch would.
    private var textDuringNextNetworkQuiet: String?

    func queueNetworkQuiets(_ results: [Result<NetworkQuietOutcome, EngineError>]) { queuedNetworkQuiets += results }
    func retextDuringNextNetworkQuiet(_ text: String) { textDuringNextNetworkQuiet = text }

    func waitForNetworkQuiet(in tab: TabID, _ request: NetworkQuietRequest) async throws(EngineError) -> NetworkQuietOutcome {
        networkQuiets.append((tab, request))
        if let text = textDuringNextNetworkQuiet, let index = position[tab], history[tab]?.indices.contains(index) == true {
            history[tab]?[index].text = text
            textDuringNextNetworkQuiet = nil
        }
        if !queuedNetworkQuiets.isEmpty { return try queuedNetworkQuiets.removeFirst().get() }
        guard sessionTabs.values.contains(where: { $0.contains(tab) }) else { throw .unknownTab(tab) }
        if let held = heldDialogs[tab]?.first { return NetworkQuietOutcome(end: .heldDialog(held), request: request) }
        return NetworkQuietOutcome(end: .quiet, request: request)
    }

    /// The queued notices, with every held dialog of the session listed as open, as the engine does.
    func takePageNotices(in session: SessionID) async throws(EngineError) -> PageNotices {
        guard let tabs = sessionTabs[session] else { throw .unknownSession(session) }
        noticeTakes += 1
        defer { queuedNotices = PageNotices() }
        var notices = queuedNotices
        notices.openFileChoosers = tabs.flatMap { heldChoosers[$0] ?? [] }.sorted { $0.id < $1.id }
        let held = tabs.flatMap { heldDialogs[$0] ?? [] }.filter { !notices.openDialogs.contains($0) }
        notices.openDialogs = (notices.openDialogs + held).sorted { $0.id < $1.id }
        return notices
    }

    func createSession(_ options: SessionOptions) async throws(EngineError) -> SessionID {
        createdOptions.append(options)
        counter += 1
        let session = SessionID("session-\(counter)")
        sessionTabs[session] = []
        return session
    }

    func openTab(in session: SessionID) async throws(EngineError) -> TabID {
        guard sessionTabs[session] != nil else { throw .unknownSession(session) }
        counter += 1
        tabsOpened += 1
        readOnlyLog.append("open tab \(readOnlySessions.contains(session) ? "read-only" : "writable")")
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
        guard mode == .snapshot else {
            return PageContent(url: page.url, title: page.title, body: page.text, readAgainAfterNavigation: page.readAgainAfterNavigation,
                               renderingWait: page.renderingWait)
        }
        return PageContent(url: page.url, title: page.title, body: page.text, snapshot: page.snapshot,
                           readAgainAfterNavigation: page.readAgainAfterNavigation, renderingWait: page.renderingWait)
    }

    // MARK: Actions (the click tool, ofs-vhe.18)

    /// What one scripted action does. With none queued, `perform` fails as an engine with no input route would.
    struct ScriptedAction: Sendable {
        var result: Result<ActionOutcome, EngineError>
        /// The current page's text afterward; nil keeps it.
        var text: String? = nil
        /// A served page the action loads, as a link would; the load watch around it reports the load.
        var load: URL? = nil
        /// A load the action starts that fails (the load watch reports it).
        var failedLoad: EngineError? = nil
        /// A confirm or prompt the page raises during the action: answered in advance under a pre-answer that covers its
        /// kind, else held, and the outcome then names it (`openedDialog`), as the engine does.
        var raises: PageDialog? = nil
        /// A file chooser the page opens during the action (held, as the engine does).
        var opensChooser: HeldFileChooser? = nil
        /// A tab the page opens during the action (a popup).
        var opensTab = false
    }

    /// One perform call as the engine received it, with the pre-answer in force on its tab then.
    struct PerformCall: Sendable, Equatable {
        var action: PageAction
        var tab: TabID
        var timeout: Duration
        var preAnswer: DialogPreAnswer?
        /// Whether the action carried a secret (the fill tool's secret fields, ofs-vhe.19).
        var sensitivity: ActionSensitivity = .ordinary
    }

    private var scriptedActions: [ScriptedAction] = []
    /// Every perform call, in order.
    private(set) var performs: [PerformCall] = []
    /// The pre-answer scopes open on each tab, innermost last (`answeringDialogs`).
    private var preAnswers: [TabID: [DialogPreAnswer]] = [:]
    /// The pre-answer in force on the tab at each settle wait, in order (nil: none).
    private(set) var settleScopes: [DialogPreAnswer?] = []
    /// A dialog the page raises at the start of the next settle wait, as a page timer after the click would.
    private var dialogDuringNextSettle: PageDialog?

    func script(_ actions: [ScriptedAction]) { scriptedActions += actions }
    func raiseDuringNextSettle(_ dialog: PageDialog) { dialogDuringNextSettle = dialog }

    func answeringDialogs<Value: Sendable>(
        _ preAnswer: DialogPreAnswer, in tab: TabID,
        during body: @Sendable () async throws(EngineError) -> Value
    ) async throws(EngineError) -> Value {
        preAnswers[tab, default: []].append(preAnswer)
        defer { preAnswers[tab]?.removeLast() }
        return try await body()
    }

    /// A dialog the page raises: answered in advance when a pre-answer on its tab covers its kind (a notice says so),
    /// else held. Returns whether it is held.
    private func raise(_ dialog: PageDialog) -> Bool {
        if let answer = preAnswers[dialog.tab]?.last?.answer(for: dialog.kind) {
            queuedNotices.events.append(.dialogClosed(dialog, .answeredInAdvance(answer)))
            return false
        }
        heldDialogs[dialog.tab, default: []].append(dialog)
        return true
    }

    func perform(_ action: PageAction, in tab: TabID, timeout: Duration) async throws(EngineError) -> ActionOutcome {
        try await perform(action, sensitivity: .ordinary, in: tab, timeout: timeout)
    }

    /// As the engine does for a secret: the scripted outcome as it is (a script for a secret gives the engine's fixed
    /// summary), and a failure reduced to its category (`SecretActionFailure.reduced`).
    func perform(_ action: PageAction, sensitivity: ActionSensitivity, in tab: TabID,
                 timeout: Duration) async throws(EngineError) -> ActionOutcome {
        do {
            return try performScripted(action, sensitivity: sensitivity, in: tab, timeout: timeout)
        } catch {
            guard sensitivity == .carriesSecret else { throw error }
            throw SecretActionFailure.reduced(error)
        }
    }

    private func performScripted(_ action: PageAction, sensitivity: ActionSensitivity, in tab: TabID,
                                 timeout: Duration) throws(EngineError) -> ActionOutcome {
        performs.append(PerformCall(action: action, tab: tab, timeout: timeout, preAnswer: preAnswers[tab]?.last, sensitivity: sensitivity))
        if let held = heldDialogs[tab]?.first { throw .blockedByDialog(held) }
        guard !scriptedActions.isEmpty else { throw .capabilityUnavailable("no input") }
        let step = scriptedActions.removeFirst()
        let outcome = try step.result.get()
        if let text = step.text, let index = position[tab], history[tab]?.indices.contains(index) == true { history[tab]?[index].text = text }
        if let address = step.load, let page = pages[address] {
            history[tab] = Array((history[tab] ?? []).prefix(position[tab, default: -1] + 1)) + [page]
            position[tab] = history[tab, default: []].count - 1
            watchedLoad = .loaded(NavigationOutcome(url: page.url, title: page.title, statusCode: 200, redirectedFrom: page.redirectedFrom))
        }
        if let error = step.failedLoad { watchedLoad = .failed(error) }
        if step.opensTab, let session = sessionTabs.first(where: { $0.value.contains(tab) })?.key {
            counter += 1
            sessionTabs[session]?.append(TabID("tab-\(counter)"))
        }
        if let chooser = step.opensChooser { heldChoosers[chooser.tab, default: []] = [chooser] }
        if let dialog = step.raises, raise(dialog) {
            return ActionOutcome(summary: nil, openedDialog: dialog, route: outcome.route, failedRoutes: outcome.failedRoutes,
                                 resolvedTarget: outcome.resolvedTarget)
        }
        return outcome
    }

    // MARK: Hosting, route pins, condition waits and the focus (the press and wait tools, ofs-vhe.20)

    /// Each tab's hosting; a tab not listed is hidden, as the engine's are by default.
    private var tabHosting: [TabID: HostingMode] = [:]
    private var pins: [SessionID: InputRoutePin] = [:]
    /// What the next condition waits answer, in order. With none queued a condition wait is met at once (after 0 s) and a
    /// fixed-time wait (an empty condition) times out after its whole timeout.
    private var queuedConditions: [Result<ConditionOutcome, EngineError>] = []
    /// Every condition wait, in order.
    private(set) var conditionWaits: [(condition: PageCondition, tab: TabID, timeout: Duration)] = []
    /// What `focusedElement` answers: nil is the page itself; a thrown error when `focusError` is set.
    private var focus: FocusedElement?
    private var focusError: EngineError?
    private(set) var focusReads = 0

    func host(_ tab: TabID, _ mode: HostingMode) { tabHosting[tab] = mode }

    /// What `goLive(forKey:in:)` answers for a hidden tab (ofs-cmq): nil makes it live, with the went-live notice, as the
    /// engine does; a reason keeps it hidden; an error is thrown.
    private var liveKeyAnswer: Result<String?, EngineError> = .success(nil)
    /// Every `goLive(forKey:in:)` call, in order.
    private(set) var liveKeyCalls: [KeyPress] = []
    func answerLiveKeys(_ answer: Result<String?, EngineError>) { liveKeyAnswer = answer }

    func queueConditions(_ results: [Result<ConditionOutcome, EngineError>]) { queuedConditions += results }
    func focus(on element: FocusedElement?, failing error: EngineError? = nil) {
        focus = element
        focusError = error
    }

    func setHostingMode(_ mode: HostingMode, for session: SessionID) async throws(EngineError) {
        guard let tabs = sessionTabs[session] else { throw .unknownSession(session) }
        for tab in tabs { tabHosting[tab] = mode }
    }

    func hostingMode(of session: SessionID) async throws(EngineError) -> HostingMode {
        guard let tabs = sessionTabs[session] else { throw .unknownSession(session) }
        return tabs.contains { tabHosting[$0] == .live } ? .live : .hidden
    }

    func hostingMode(ofTab tab: TabID) async throws(EngineError) -> HostingMode {
        guard sessionTabs.values.contains(where: { $0.contains(tab) }) else { throw .unknownTab(tab) }
        return tabHosting[tab] ?? .hidden
    }

    func pinInputRoute(_ route: ActionRoute?, treatingAsMissing missing: [String], faults: [InputFault],
                       for session: SessionID) async throws(EngineError) -> InputRoutePin {
        let pin = InputRoutePin(route: route, missing: missing, faults: faults)
        pins[session] = pin
        return pin
    }

    func inputRoutePin(of session: SessionID) async throws(EngineError) -> InputRoutePin {
        pins[session] ?? InputRoutePin(route: nil, missing: [])
    }

    func waitForCondition(_ condition: PageCondition, in tab: TabID, timeout: Duration) async throws(EngineError) -> ConditionOutcome {
        conditionWaits.append((condition, tab, timeout))
        if !queuedConditions.isEmpty { return try queuedConditions.removeFirst().get() }
        guard sessionTabs.values.contains(where: { $0.contains(tab) }) else { throw .unknownTab(tab) }
        let page = current(of: tab)
        if let held = heldDialogs[tab]?.first {
            return ConditionOutcome(end: .heldDialog(held), elapsed: .zero, url: page?.url.absoluteString, title: page?.title)
        }
        guard !condition.isEmpty else {
            return ConditionOutcome(end: .timedOut, elapsed: timeout, url: page?.url.absoluteString, title: page?.title)
        }
        return ConditionOutcome(end: .met, elapsed: .zero, textFound: condition.text.map { _ in true },
                                textGoneAbsent: condition.textGone.map { _ in true }, urlMatched: condition.url.map { _ in true },
                                url: page?.url.absoluteString, title: page?.title, framesRead: condition.readsText ? 1 : 0)
    }

    func focusedElement(in tab: TabID) async throws(EngineError) -> FocusedElement? {
        focusReads += 1
        if let focusError { throw focusError }
        return focus
    }

    // MARK: Scripts (the evaluate tool, ofs-5uz.7)

    /// One evaluate call as the engine received it.
    struct Evaluation: Sendable, Equatable {
        var script: String
        var arguments: [String: ScriptValue]
        var world: ScriptWorld
        var tab: TabID
        var timeout: Duration
        /// The call said its script is safe to run twice (ofs-5uz.4).
        var repeatable = false
    }

    /// What the next evaluate calls return, or throw; null when unset.
    private var evaluateResult: Result<ScriptValue, EngineError> = .success(.null)
    /// The next repeatable evaluate calls come back as run a second time after a navigation (ofs-5uz.4).
    private var evaluateRanAgain = false
    /// Every evaluate call, in order.
    private(set) var evaluations: [Evaluation] = []

    func answerEvaluate(with result: Result<ScriptValue, EngineError>, ranAgain: Bool = false) {
        evaluateResult = result
        evaluateRanAgain = ranAgain
    }

    func evaluate(_ script: String, arguments: [String: ScriptValue], world: ScriptWorld, in tab: TabID,
                  timeout: Duration) async throws(EngineError) -> ScriptValue {
        try await evaluate(script, arguments: arguments, world: world, repeatable: false, in: tab, timeout: timeout).value
    }

    func evaluate(_ script: String, arguments: [String: ScriptValue], world: ScriptWorld, repeatable: Bool, in tab: TabID,
                  timeout: Duration) async throws(EngineError) -> ScriptResult {
        evaluations.append(Evaluation(script: script, arguments: arguments, world: world, tab: tab, timeout: timeout, repeatable: repeatable))
        return ScriptResult(value: try evaluateResult.get(), ranAgainAfterNavigation: repeatable && evaluateRanAgain)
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

    // MARK: Sign-in (the sign_in tool, ofs-57v.8)

    /// What `signInForm` answers; unset, it refuses as an engine without sign-in does.
    private var signInFormAnswer: Result<SignInFormSearch, EngineError>?
    /// Every form search, in order.
    private(set) var signInFormRequests: [SignInFormRequest] = []
    /// One provider-resolved secret fill as the engine received it, and the length of the value it resolved (0 when the
    /// provider refused); never the value.
    struct SecretFillCall: Sendable, Equatable {
        var request: SecretFillRequest
        var tab: TabID
        var timeout: Duration
        var resolvedLength = 0
    }

    private(set) var secretFills: [SecretFillCall] = []
    /// Failures the next secret fills meet after the provider answered (a field that does not take the value), in order;
    /// nil lets a fill through.
    private var secretFillFailures: [EngineError?] = []
    /// What the next `fillLock` calls answer, in order; with none queued, no lock.
    private var queuedFillLocks: [FillLock?] = []
    private(set) var fillLockQueries = 0
    /// What `allowReadsAfterRejectedCode` answers (ofs-fwl), and the tabs it was asked for, in order.
    private(set) var letsReadsAfterRejectedCode = false
    private(set) var readsAfterRejectedCodeAsks: [TabID] = []

    /// A page the next secret fill that goes in loads, as a code entry that submits itself at its last digit does (ofs-m0j).
    private var loadDuringSecretFill: URL?
    /// The human lease (ofs-ml8.4): the person holds the page for this long. The next secret fill waits for the hand-back as
    /// the engine does when the call bound `PersonHandBack.limit` and the hold fits in it, reporting the wait through
    /// `PersonHandBack.waited` (no real sleep); otherwise it is refused as `humanActive`.
    private var personHolds: Duration?
    /// `PersonHandBack.limit` as each secret fill saw it, in order.
    private(set) var handBackLimits: [Duration?] = []

    func answerSignInForm(_ answer: Result<SignInFormSearch, EngineError>) { signInFormAnswer = answer }
    func loadDuringNextSecretFill(_ address: URL) { loadDuringSecretFill = address }
    func personHoldsPage(for duration: Duration?) { personHolds = duration }
    func failSecretFills(_ failures: [EngineError?]) { secretFillFailures += failures }
    func queueFillLocks(_ locks: [FillLock?]) { queuedFillLocks += locks }

    func signInForm(_ request: SignInFormRequest, in tab: TabID, timeout: Duration) async throws(EngineError) -> SignInFormSearch {
        signInFormRequests.append(request)
        if let held = heldDialogs[tab]?.first { throw .blockedByDialog(held) }
        guard let signInFormAnswer else { throw .capabilityUnavailable("this engine cannot sign in") }
        return try signInFormAnswer.get()
    }

    /// As the engine does (ofs-57v.5): the provider resolves the field for the form's frame origin, its refusal becomes a
    /// category, and a value that went in answers the fixed summary. The value is dropped at once.
    func fillSecret(_ request: SecretFillRequest, from provider: any CredentialProvider, in tab: TabID,
                    timeout: Duration) async throws(EngineError) -> ActionOutcome {
        var call = SecretFillCall(request: request, tab: tab, timeout: timeout)
        handBackLimits.append(PersonHandBack.limit)
        if let held = personHolds {
            guard let limit = PersonHandBack.limit, held <= limit else { throw .humanActive }
            personHolds = nil
            PersonHandBack.waited?(held)
        }
        guard case .success(.found(let form))? = signInFormAnswer else {
            secretFills.append(call)
            throw .actionFailed(SecretActionFailure.targetNotFound.message)
        }
        let value: SecretValue
        do {
            if request.oneTimeCode {
                // fill_totp (ofs-57v.9): the code for the frame's origin, typed per key, never pasted.
                value = try await provider.oneTimeCode(for: request.item, boundTo: form.origin).code
            } else {
                value = try await provider.resolve(SecretRequest(item: request.item, field: request.field, origin: form.origin))
            }
        } catch {
            secretFills.append(call)
            throw .actionFailed(Self.category(of: error).message)
        }
        call.resolvedLength = value.revealedString().count
        secretFills.append(call)
        guard call.resolvedLength > 0 else { throw .actionFailed(SecretActionFailure.itemNotFound.message) }
        if !secretFillFailures.isEmpty, let failure = secretFillFailures.removeFirst() { throw SecretActionFailure.reduced(failure) }
        if let address = loadDuringSecretFill, let page = pages[address] {
            loadDuringSecretFill = nil
            history[tab] = Array((history[tab] ?? []).prefix(position[tab, default: -1] + 1)) + [page]
            position[tab] = history[tab, default: []].count - 1
            watchedLoad = .loaded(NavigationOutcome(url: page.url, title: page.title, statusCode: 200, redirectedFrom: page.redirectedFrom))
        }
        if request.oneTimeCode {
            return ActionOutcome(summary: ActionOutcome.filledSummary, route: .spi,
                                 textEntry: TextEntryReport(entry: .perKey, target: .oneTimeCodeField, verified: true, fieldKind: .input))
        }
        return ActionOutcome(summary: ActionOutcome.filledSummary, route: .spi,
                             textEntry: TextEntryReport(entry: .pasteStyle, verified: true, fieldKind: .input))
    }

    func fillLock(blocking tab: TabID) async throws(EngineError) -> FillLock? {
        fillLockQueries += 1
        return queuedFillLocks.isEmpty ? nil : queuedFillLocks.removeFirst()
    }

    func allowReadsAfterRejectedCode(in tab: TabID) async throws(EngineError) -> Bool {
        readsAfterRejectedCodeAsks.append(tab)
        return letsReadsAfterRejectedCode
    }

    func setLetsReadsAfterRejectedCode(_ lets: Bool) { letsReadsAfterRejectedCode = lets }

    /// What `filledFieldsState` answers (ofs-m0j), `unknown` unless set, and how many times it was asked.
    private var filledFields: FilledFieldsState = .unknown
    private(set) var filledFieldsAsks = 0

    func setFilledFieldsState(_ state: FilledFieldsState) { filledFields = state }

    func filledFieldsState(in tab: TabID) async throws(EngineError) -> FilledFieldsState {
        filledFieldsAsks += 1
        return filledFields
    }

    /// The engine's categories of a provider's refusal (`SecretActionFailure.category(of:)` in WebKitEngine).
    private static func category(of error: CredentialError) -> SecretActionFailure {
        switch error {
        case .originMismatch: .originMismatch
        case .notFound: .itemNotFound
        case .invalidRequest: .invalidRequest
        case .timedOut: .timedOut
        case .notConfigured, .locked, .approvalRequired, .unavailable, .rateLimited, .canceled, .failed: .credentialUnavailable
        }
    }

    // MARK: PDF (the pdf tool, ofs-xqd.12)

    struct PDFCall: Sendable, Equatable {
        var area: PDFArea
        var tab: TabID
        var timeout: Duration
    }

    private var pdfResult: Result<PDFCapture, EngineError> = .failure(.capabilityUnavailable("no PDF was set"))
    private(set) var pdfCalls: [PDFCall] = []

    func answerPDF(with result: Result<PDFCapture, EngineError>) { pdfResult = result }

    func pdf(_ area: PDFArea, in tab: TabID, timeout: Duration) async throws(EngineError) -> PDFCapture {
        pdfCalls.append(PDFCall(area: area, tab: tab, timeout: timeout))
        return try pdfResult.get()
    }

    // MARK: Fetch (the fetch tool, ofs-5uz.9)

    /// One fetch as the engine received it.
    struct FetchCall: Sendable, Equatable {
        var request: FetchRequest
        var tab: TabID
        var timeout: Duration
    }

    private var fetchResult: Result<FetchResponse, EngineError> = .failure(.capabilityUnavailable("no fetch answer was set"))
    private(set) var fetchCalls: [FetchCall] = []

    func answerFetch(with result: Result<FetchResponse, EngineError>) { fetchResult = result }

    func fetch(_ request: FetchRequest, in tab: TabID, timeout: Duration) async throws(EngineError) -> FetchResponse {
        fetchCalls.append(FetchCall(request: request, tab: tab, timeout: timeout))
        return try fetchResult.get()
    }

    // MARK: Console (the console tool, ofs-5uz.30)

    /// One console call as the engine received it.
    struct ConsoleCall: Sendable, Equatable {
        var range: ConsoleRange
        var tab: TabID
        var timeout: Duration
    }

    private var consoleResult: Result<ConsoleRead, EngineError> = .failure(.capabilityUnavailable("no console was set"))
    private(set) var consoleCalls: [ConsoleCall] = []

    func answerConsole(with result: Result<ConsoleRead, EngineError>) { consoleResult = result }

    func console(_ range: ConsoleRange, in tab: TabID, timeout: Duration) async throws(EngineError) -> ConsoleRead {
        consoleCalls.append(ConsoleCall(range: range, tab: tab, timeout: timeout))
        return try consoleResult.get()
    }

    // MARK: Requests (the requests tool, ofs-xqd.3)

    private var requestLogResult: Result<RequestLog, EngineError> = .failure(.capabilityUnavailable("no request log was set"))
    private(set) var requestLogCalls: [(tab: TabID, timeout: Duration)] = []
    private(set) var markCalls: [TabID] = []

    func answerRequestLog(with result: Result<RequestLog, EngineError>) { requestLogResult = result }

    func requestLog(in tab: TabID, timeout: Duration) async throws(EngineError) -> RequestLog {
        requestLogCalls.append((tab, timeout))
        return try requestLogResult.get()
    }

    /// Sets the scripted log's mark after its newest request, as the engine does.
    func markRequests(in tab: TabID) async throws(EngineError) -> Int {
        markCalls.append(tab)
        var log = try requestLogResult.get()
        log.mark = log.latestID
        requestLogResult = .success(log)
        return log.latestID
    }

    func exportState(of session: SessionID) async throws(EngineError) -> SessionState { SessionState(cookies: [], tabURLs: []) }

    func importState(_ state: SessionState, into session: SessionID, timeout: Duration) async throws(EngineError) {}

    /// The sessions `unload` (and so `endSession`) was called for, in order (the close tool's tests).
    private(set) var unloaded: [SessionID] = []

    func unload(_ session: SessionID, depth: UnloadDepth) async throws(EngineError) { unloaded.append(session) }

    // MARK: Read-only (ofs-5uz.32)

    /// The sessions that are read-only now.
    private(set) var readOnlySessions: Set<SessionID> = []
    /// What the switch and tab opening did, in order: `on <session>`, `off <session>`, `open tab read-only|writable`.
    private(set) var readOnlyLog: [String] = []
    /// The layers a turn-on reports; every one by default.
    var readOnlyLayers = ReadOnlyLayers(active: ReadOnlyLayer.allCases)
    func setReadOnlyLayers(_ layers: ReadOnlyLayers) { readOnlyLayers = layers }

    func turnOnReadOnly(in session: SessionID) async throws(EngineError) -> ReadOnlyChange {
        guard let tabs = sessionTabs[session] else { throw .unknownSession(session) }
        guard readOnlySessions.insert(session).inserted else { return ReadOnlyChange(wasAlreadyOn: true, layers: readOnlyLayers) }
        readOnlyLog.append("on \(session)")
        return ReadOnlyChange(wasAlreadyOn: false, layers: readOnlyLayers,
                              tabs: tabs.map { current(of: $0) == nil ? .blank($0) : .reloaded($0) })
    }

    func turnOffReadOnly(in session: SessionID) async throws(EngineError) {
        guard sessionTabs[session] != nil else { throw .unknownSession(session) }
        if readOnlySessions.remove(session) != nil { readOnlyLog.append("off \(session)") }
    }

    func readOnlyState(of session: SessionID) async throws(EngineError) -> ReadOnlyState? {
        readOnlySessions.contains(session) ? ReadOnlyState(since: Date(timeIntervalSince1970: 0), layers: readOnlyLayers) : nil
    }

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

extension PageEngine: LiveKeyHostingControl {
    /// As the engine does (ofs-cmq): a live tab takes the key as it is; a hidden one answers `liveKeyAnswer`, going live
    /// with the notice on nil.
    func goLive(forKey key: KeyPress, in tab: TabID) async throws(EngineError) -> String? {
        liveKeyCalls.append(key)
        guard sessionTabs.values.contains(where: { $0.contains(tab) }) else { throw .unknownTab(tab) }
        guard tabHosting[tab] != .live else { return nil }
        if let stayed = try liveKeyAnswer.get() { return stayed }
        tabHosting[tab] = .live
        queuedNotices.events.append(.wentLive(LiveOnDemand(tab: tab, cause: .key(key.keys), trigger: .press, elapsedMilliseconds: 610)))
        return nil
    }
}
