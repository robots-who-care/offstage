import AppKit
import SPIGuard

/// What the session window asks of the world: the clock, a timer, the clipboard, VoiceOver and the mouse. The product's
/// are the defaults (the coordinator passes its presenter's timer); tests stand them in, so no test writes the clipboard.
struct RevealEnvironment {
    var localizer: Localizer = .standard
    var now: @MainActor () -> Date = { Date() }
    var timeZone: TimeZone = .current
    var schedule: @MainActor (Duration, @escaping @MainActor () -> Void) -> Void = RevealEnvironment.sleepThen
    /// Puts the full address on the person's clipboard (Copy).
    var copy: @MainActor (String) -> Void = RevealEnvironment.copyToPasteboard
    /// Asks VoiceOver to read `text` (a new card).
    var announce: @MainActor (String, NSWindow) -> Void = RevealEnvironment.postAnnouncement
    var pressedMouseButtons: @MainActor () -> Int = { NSEvent.pressedMouseButtons }
    /// Where the sidebar's width and shown state are kept; nil keeps them for this window only.
    var sidebarMemory: RevealFrameMemory?

    @MainActor
    static func sleepThen(_ delay: Duration, _ body: @escaping @MainActor () -> Void) {
        Task { @MainActor in
            try? await Task.sleep(for: delay)
            body()
        }
    }

    @MainActor
    static func copyToPasteboard(_ text: String) {
        PasteboardGate.forPersonEditing {
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(text, forType: .string)
        }
    }

    @MainActor
    static func postAnnouncement(_ text: String, _ window: NSWindow) {
        NSAccessibility.post(element: window, notification: .announcementRequested, userInfo: [
            .announcement: text, .priority: NSAccessibilityPriorityLevel.high.rawValue,
        ])
    }
}

/// The view that holds the lent stage in the window: the stage fills it.
final class RevealPageContainer: NSView {
    override var isFlipped: Bool { true }
}

/// The split view controller of the page and its sidebar, which reports the sidebar's resizes.
@MainActor
final class RevealSplitViewController: NSSplitViewController {
    var onResize: @MainActor () -> Void = {}

    override func splitViewDidResizeSubviews(_ notification: Notification) {
        super.splitViewDidResizeSubviews(notification)
        onResize()
    }
}

/// One revealed session's window (ofs-ml8.3, ofs-0rs): builds the panel with the page and its sidebar, places it, keeps
/// the toolbar, the sidebar and the bar in step with the page in front and the session's row, and takes it down. The
/// coordinator holds it while the window is open.
///
/// - **One model, two presenters.** `RevealModel` says what waits on the person; the sidebar shows it as cards when the
///   content is at least 840 points wide (a page of 560 beside a sidebar of 280) and the person has not hidden it, and
///   otherwise the bar under the toolbar does, with Tabs and Session in the toolbar.
/// - **The sidebar opens by itself** when a question or a handoff arrives and it fits, unless the person hid it in this
///   window; never while a mouse button is down or within half a second of a click in the page, and never by resizing the
///   window. Its width and whether the person keeps it shown are remembered for the app.
/// - **The page keeps the focus.** It is the first responder when the window opens and stays so as the sidebar and the
///   bar change; answers never take it. Escape in the sidebar gives it back.
/// - **Answers** ignore clicks for half a second after their card appears (dimmed meanwhile), and again after anything
///   before them in the cards changed (an answer, a card that came or went, the other presenter), since another card's
///   answers may then lie under the pointer that just clicked. None is the default button. Each card is announced to
///   VoiceOver when it appears, and again when what it announces changes (a handoff that ended).
@MainActor
final class RevealWindowController: NSObject, NSWindowDelegate {
    /// How the person closed the window, for the result the app gets after the pages go back.
    enum CloseIntent: Equatable {
        case handBack
        case couldNotDoIt
    }

    enum PopoverKind: Equatable {
        case address
        case session
    }

    /// How long a new card's answers ignore clicks.
    static let answerGuard: Duration = .milliseconds(500)

    let panel: RevealPanel
    let request: RevealRequest
    let model: RevealModel
    let text: RevealText
    let toolbar: RevealToolbar
    let sidebar: RevealSidebarController
    let bar = RevealBarController()
    let split = RevealSplitViewController()
    let pageContainer = RevealPageContainer()
    let pageItem: NSSplitViewItem
    let sidebarItem: NSSplitViewItem
    private let environment: RevealEnvironment
    /// The person asked to close the window: the coordinator hides the session, then calls `close()`, all before AppKit
    /// closes it.
    private let onCloseRequest: @MainActor () -> Void
    private(set) var isClosed = false
    private(set) var closeIntent: CloseIntent = .handBack

    private(set) var mode: RevealLayoutMode = .toolbar
    /// Whether the sidebar is wanted now: the person's remembered choice, or opened by itself for a question.
    private(set) var sidebarOn: Bool
    /// The person hid the sidebar in this window: it does not open by itself again here.
    private(set) var hiddenThisReveal = false
    private(set) var sidebarWidth: CGFloat
    private var rememberedShown: Bool

    private(set) var origin: RevealOrigin
    private(set) var frontView: NSView?
    private var frontPage: (any RevealPage)?
    private var pageObservation: AnyObject?
    private var stageObservation: NSKeyValueObservation?
    private var updateObserver: NSObjectProtocol?

    /// The stage's views in the order they were first seen, so the Tabs list keeps its order as pages come to the front.
    private var stageOrder: [ObjectIdentifier] = []
    private(set) var items: [RevealItem] = []
    private(set) var tabRows: [RevealModel.TabRow] = []
    private var sidebarCards: [String: (signature: String, view: RevealCardView)] = [:]
    private var barCards: [String: (signature: String, view: RevealCardView)] = [:]
    /// The cards whose answers take clicks: their guard ran out since they were last put to sleep.
    private var awake: Set<String> = []
    /// Each card's current guard, so a guard that was started over does not wake it early; numbers are never reused.
    private var guardTokens: [String: Int] = [:]
    private var lastGuardToken = 0
    /// The cards whose guard is running.
    private var guarding: Set<String> = []
    /// The cards as last shown, by key and signature, in their presenter's order, with the presenter first.
    private var shownLayout: [String] = []
    /// What VoiceOver was last told for each card on show.
    private var announced: [String: String] = [:]
    private var asked: Set<String> = []
    private var questionIndex = 0
    private var pendingAutoOpen = false
    private var autoOpenScheduled = false
    private var lastPageClick: Date?
    private(set) var lastPopover: PopoverKind?
    private var popover: NSPopover?
    /// Each page's zoom before the person first changed it here (⌘+ ⌘− ⌘0), put back as the window closes: the zoom is the
    /// person's way of looking, and the agent gets its page back as it left it (its CSS viewport and screenshots unchanged).
    private var zoomsBefore: [ObjectIdentifier: (page: any RevealPage, zoom: CGFloat)] = [:]

    init(request: RevealRequest, frame: NSRect?, screens: [NSRect], environment: RevealEnvironment = RevealEnvironment(),
         onCloseRequest: @escaping @MainActor () -> Void) {
        self.request = request
        self.environment = environment
        self.onCloseRequest = onCloseRequest
        text = RevealText(environment.localizer)
        model = RevealModel(request: request, now: environment.now)
        origin = RevealOrigin(url: request.address())
        toolbar = RevealToolbar(text: text, origin: origin)
        sidebar = RevealSidebarController(text: text)
        let preference = environment.sidebarMemory?.sidebarPreference ?? RevealSidebarPreference()
        sidebarOn = preference.isShown
        rememberedShown = preference.isShown
        sidebarWidth = RevealLayoutPolicy.sidebarWidth(CGFloat(preference.width))
        panel = RevealPanel(title: request.title, contentSize: request.contentSize)

        let pageController = NSViewController()
        pageController.view = pageContainer
        pageItem = NSSplitViewItem(viewController: pageController)
        pageItem.minimumThickness = RevealPanel.minimumContentSize.width
        pageItem.canCollapse = false
        sidebarItem = NSSplitViewItem(inspectorWithViewController: sidebar)
        sidebarItem.minimumThickness = RevealLayoutPolicy.sidebarMinimum
        sidebarItem.maximumThickness = RevealLayoutPolicy.sidebarMaximum
        sidebarItem.canCollapse = true
        sidebarItem.isCollapsed = true
        super.init()

        request.content.frame = NSRect(origin: .zero, size: request.contentSize)
        request.content.autoresizingMask = [.width, .height]
        pageContainer.frame = request.content.frame
        pageContainer.addSubview(request.content)
        split.splitViewItems = [pageItem, sidebarItem]
        split.onResize = { [weak self] in self?.sidebarResized() }

        panel.delegate = self
        panel.onEditCommand = { [weak self] command in self?.edit(command) }
        panel.onKey = { [weak self] key in self?.answer(key) ?? false }
        panel.onEscape = { [weak self] in self?.escape() ?? false }
        panel.onMouseDown = { [weak self] event in self?.mouseDown(event) }
        panel.toolbar = toolbar.toolbar
        panel.contentViewController = split
        panel.addTitlebarAccessoryViewController(bar)
        bar.isHidden = true
        panel.standardWindowButton(.closeButton)?.setAccessibilityHelp(text.closeHelp)
        wireActions()
        place(saved: frame, screens: screens)

        stageObservation = request.content.observe(\.subviews) { [weak self] _, _ in
            DispatchQueue.main.async { MainActor.assumeIsolated { self?.trackFront() } }
        }
        // The engine's stage reports a view added or removed as a change of `subviews` too (AppKit reports only the
        // setter); the window's update after each event is the backstop for a stage that does not.
        updateObserver = NotificationCenter.default.addObserver(forName: NSWindow.didUpdateNotification, object: panel, queue: nil) { [weak self] _ in
            MainActor.assumeIsolated { self?.trackFront() }
        }
        trackFront(force: true)
        refreshAll()
        focusPage()
    }

    /// The saved frame when it is still on a display, else the first reveal's: the page's size, fitted to the main display
    /// and centered on it.
    private func place(saved: NSRect?, screens: [NSRect]) {
        let main = screens.first ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
        panel.setContentSize(RevealPlacement.contentSize(for: request.contentSize, in: main))
        let frame = RevealPlacement.frame(saved: saved, defaultSize: panel.frame.size, screens: screens)
        panel.setFrame(frame, display: false)
    }

    private func wireActions() {
        toolbar.actions = RevealToolbar.Actions(
            back: { [weak self] in _ = self?.answer(.back) },
            forward: { [weak self] in _ = self?.answer(.forward) },
            reload: { [weak self] in _ = self?.answer(.reload) },
            handBack: { [weak self] in self?.handBack() },
            toggleSidebar: { [weak self] in self?.toggleSidebar() },
            showSession: { [weak self] in self?.showPopover(.session) },
            chooseTab: { [weak self] row in self?.choose(row) })
        toolbar.originField.onClick = { [weak self] in _ = self?.answer(.address) }
        toolbar.originField.onResetZoom = { [weak self] in _ = self?.answer(.actualSize) }
        sidebar.onChooseTab = { [weak self] row in self?.choose(row) }
        sidebar.onCopy = { [weak self] in self?.copyAddress() }
        sidebar.onShowOpener = { [weak self] in self?.showOpener() }
    }

    // MARK: Refresh

    /// The shell's refresh (once a second, and when a session's row changes): the session's row as the menu has it now.
    func refresh(row: SessionMenuRow?) {
        guard !isClosed else { return }
        model.update(row: row)
        trackFront()
        refreshAll()
    }

    /// The width of the window's content.
    var contentWidth: CGFloat { panel.contentRect(forFrameRect: panel.frame).width }

    /// Shows everything again from the model, the page in front and the window's width.
    func refreshAll() {
        guard !isClosed else { return }
        updateOrigin()
        items = model.items()
        noteArrivals()
        updateLayout()
        tabRows = model.tabRows(stagePages: orderedStagePages().map { (ObjectIdentifier($0.view), $0.page.title, $0.page.url) },
                                frontViewID: frontView.map(ObjectIdentifier.init), untitled: text.untitled)
        let session = model.sessionTitle
        sidebar.show(tabs: tabRows, canShowOthers: request.showTab != nil, session: session)
        sidebar.show(origin: origin)
        sidebar.show(session: session, logins: logins())
        toolbar.show(tabs: tabRows)
        let needsYou = items.contains(where: \.asksThePerson)
        toolbar.show(session: session, needsYou: needsYou, stateWord: needsYou ? text.stateNeedsYou : text.stateShown)
        toolbar.show(canGoBack: frontPage?.canGoBack ?? false, canGoForward: frontPage?.canGoForward ?? false)
        updateTitles()
        showCards()
    }

    /// The pages on the stage in the order they were first seen (a new page, such as a popup, last).
    private func orderedStagePages() -> [(view: NSView, page: any RevealPage)] {
        let pages = RevealStagePages.pages(in: request.content)
        let present = Set(pages.map { ObjectIdentifier($0.view) })
        stageOrder.removeAll { !present.contains($0) }
        for page in pages where !stageOrder.contains(ObjectIdentifier(page.view)) { stageOrder.append(ObjectIdentifier(page.view)) }
        return pages.sorted { (stageOrder.firstIndex(of: ObjectIdentifier($0.view)) ?? 0) < (stageOrder.firstIndex(of: ObjectIdentifier($1.view)) ?? 0) }
    }

    /// Where the session's saved logins come from, as the Session section and popover say it.
    func logins() -> (value: String, line: String?) {
        guard let profile = model.row?.profileLogins else { return (text.noProfile, nil) }
        let value = profile.folder ?? profile.name
        guard profile.keepsSavedLogins else { return (value, text.noProfile) }
        return (value, profile.folder != nil ? text.folderLogins : text.profileLogins)
    }

    private func updateTitles() {
        let host: String = switch origin.words {
        case .emptyPage?: text.emptyPage
        case .dataPage?: text.dataPage
        case nil: origin.host + (origin.port ?? "")
        }
        let title = text.accessibilityTitle(host: host, session: model.sessionTitle)
        if panel.title != title {
            panel.title = title
            panel.setAccessibilityTitle(title)
        }
    }

    // MARK: Layout

    /// The layout for the window's width now: the sidebar when it is wanted and fits beside a page of 560 points, else the
    /// bar and the toolbar's Tabs and Session. Never resizes the window.
    func updateLayout() {
        let width = contentWidth
        let fits = RevealLayoutPolicy.fits(contentWidth: width, sidebarWidth: sidebarWidth)
        let newMode = RevealLayoutPolicy.mode(contentWidth: width, sidebarWidth: sidebarWidth, wanted: sidebarOn)
        sidebarItem.maximumThickness = max(RevealLayoutPolicy.sidebarMinimum,
                                           min(RevealLayoutPolicy.sidebarMaximum, width - RevealLayoutPolicy.pageMinimum))
        if newMode != mode || sidebarItem.isCollapsed != (newMode != .sidebar) {
            let pageHadFocus = pageHasFocus
            mode = newMode
            sidebarItem.isCollapsed = newMode != .sidebar
            if newMode == .sidebar { split.splitView.setPosition(width - sidebarWidth, ofDividerAt: 0) }
            if pageHadFocus { focusPage() }
        }
        toolbar.show(mode: mode, sidebarFits: fits, sidebarShown: mode == .sidebar, handBackInCard: model.handBackIsInACard(items))
    }

    private func sidebarResized() {
        guard mode == .sidebar, !sidebarItem.isCollapsed else { return }
        let width = sidebar.view.frame.width
        guard width > 0 else { return }
        sidebarWidth = RevealLayoutPolicy.sidebarWidth(width)
    }

    /// The Sidebar button and ⌥⌘I: hides the sidebar (remembered, and it stays hidden in this window), or shows it when
    /// it fits.
    func toggleSidebar() {
        if mode == .sidebar {
            sidebarOn = false
            hiddenThisReveal = true
            rememberedShown = false
        } else {
            guard RevealLayoutPolicy.fits(contentWidth: contentWidth, sidebarWidth: sidebarWidth) else { return }
            sidebarOn = true
            hiddenThisReveal = false
            rememberedShown = true
        }
        rememberSidebar()
        refreshAll()
    }

    private func rememberSidebar() {
        environment.sidebarMemory?.rememberSidebar(RevealSidebarPreference(width: Double(sidebarWidth), isShown: rememberedShown))
    }

    // MARK: Opening by itself

    /// A question or handoff seen for the first time asks for the sidebar.
    private func noteArrivals() {
        let asking = Set(items.filter(\.asksThePerson).map(\.key))
        if !asking.subtracting(asked).isEmpty { pendingAutoOpen = true }
        asked.formUnion(asking)
        if pendingAutoOpen { autoOpen() }
    }

    /// Opens the sidebar for what arrived, unless the person hid it here or it does not fit; waits while a mouse button
    /// is down or a click in the page was less than half a second ago.
    private func autoOpen() {
        guard pendingAutoOpen else { return }
        guard !sidebarOn, !hiddenThisReveal, RevealLayoutPolicy.fits(contentWidth: contentWidth, sidebarWidth: sidebarWidth) else {
            pendingAutoOpen = false
            return
        }
        var wait: TimeInterval = 0
        if environment.pressedMouseButtons() != 0 { wait = RevealLayoutPolicy.clickQuiet }
        if let lastPageClick {
            let since = environment.now().timeIntervalSince(lastPageClick)
            if since < RevealLayoutPolicy.clickQuiet { wait = max(wait, RevealLayoutPolicy.clickQuiet - since) }
        }
        guard wait == 0 else {
            guard !autoOpenScheduled else { return }
            autoOpenScheduled = true
            environment.schedule(.milliseconds(Int((wait * 1000).rounded(.up)))) { [weak self] in
                guard let self, !self.isClosed else { return }
                self.autoOpenScheduled = false
                self.autoOpen()
                if self.sidebarOn { self.refreshAll() }
            }
            return
        }
        pendingAutoOpen = false
        sidebarOn = true
    }

    private func mouseDown(_ event: NSEvent) {
        let point = pageContainer.convert(event.locationInWindow, from: nil)
        if pageContainer.bounds.contains(point) { lastPageClick = environment.now() }
    }

    // MARK: Cards

    private func cardActions() -> RevealCardActions {
        var actions = RevealCardActions()
        actions.answer = { [weak self] question, choice in
            self?.model.answer(question, with: choice)
            self?.refreshAll()
        }
        actions.handBack = { [weak self] in self?.handBack() }
        if request.couldNotDoIt != nil {
            actions.couldNotDoIt = { [weak self] in self?.couldNotDoIt() }
        }
        if let turnOff = request.turnOffReadOnly {
            actions.turnOffReadOnly = { [weak self] in
                turnOff()
                self?.refreshAll()
            }
        }
        actions.hide = { [weak self] item in
            self?.model.hide(item)
            self?.refreshAll()
        }
        return actions
    }

    private func showCards() {
        let session = model.sessionTitle
        let actions = cardActions()
        let contents = items.map { RevealCards.content(for: $0, session: session, text: text, timeZone: environment.timeZone, actions: actions) }
        announced = announced.filter { key, _ in contents.contains { $0.key == key } }
        for content in contents {
            guard let announcement = content.announcement, announced[content.key] != announcement else { continue }
            announced[content.key] = announcement
            environment.announce(announcement, panel)
        }
        var shown: [RevealCardView] = []
        if mode == .sidebar {
            shown = zip(items, contents).map { card(for: $0, $1, style: .sidebar, cache: &sidebarCards) }
            sidebar.show(cards: shown)
            bar.show(cards: [], label: text.waitingSection)
        } else {
            sidebar.show(cards: [])
            let selection = RevealBarController.selection(items, questionIndex: questionIndex)
            var cards: [RevealCardView] = []
            for item in [selection.question, selection.other].compactMap({ $0 }) {
                guard let index = items.firstIndex(of: item) else { continue }
                let more = item.isQuestion && selection.moreQuestions > 0 ? selection.moreQuestions : 0
                // The answers go under the text in a narrow window, or when they would leave the text less than half.
                let stacked = contentWidth < RevealLayoutPolicy.barStackedBelow
                    || RevealAnswerFlow.naturalWidth(of: contents[index].answers) > contentWidth * 0.45
                cards.append(card(for: item, contents[index], style: .bar(stacked: stacked), more: more, cache: &barCards))
            }
            shown = cards
            bar.show(cards: cards, label: text.waitingSection)
        }
        let live = Set(items.map(\.key))
        sidebarCards = sidebarCards.filter { live.contains($0.key) }
        barCards = barCards.filter { live.contains($0.key) }
        // A card that leaves and comes back is guarded again.
        awake.formIntersection(live)
        guarding.formIntersection(live)
        guardTokens = guardTokens.filter { live.contains($0.key) }
        guardMovedAnswers(shown)
    }

    /// Puts the answers of every shown card at or after the first change in the cards to sleep again for `answerGuard`: a
    /// card that came, went or changed, or the other presenter, can bring another card's answers under the pointer that
    /// just clicked (the next question moving up after an answer). The cards before the change have not moved.
    private func guardMovedAnswers(_ shown: [RevealCardView]) {
        let cache = mode == .sidebar ? sidebarCards : barCards
        let layout = ["\(mode)"] + shown.map { view in view.content.key + "\u{1F}" + (cache[view.content.key]?.signature ?? "") }
        let common = min(layout.count, shownLayout.count)
        let firstChange = (0..<common).first { layout[$0] != shownLayout[$0] } ?? (layout.count != shownLayout.count ? common : layout.count)
        shownLayout = layout
        // `layout` leads with the presenter, so its index is one past the card's.
        for (index, view) in shown.enumerated() where !view.content.answers.isEmpty {
            let key = view.content.key
            if index + 1 >= firstChange || (!awake.contains(key) && !guarding.contains(key)) { armGuard(key) }
        }
    }

    /// Dims the answers of the card `key` and ignores their clicks for `answerGuard`; a later call starts the wait over.
    private func armGuard(_ key: String) {
        awake.remove(key)
        guarding.insert(key)
        lastGuardToken += 1
        let token = lastGuardToken
        guardTokens[key] = token
        setAnswersAwake(false, for: key)
        environment.schedule(Self.answerGuard) { [weak self] in
            guard let self, !self.isClosed, self.guardTokens[key] == token else { return }
            self.guarding.remove(key)
            self.awake.insert(key)
            self.setAnswersAwake(true, for: key)
        }
    }

    private func setAnswersAwake(_ isAwake: Bool, for key: String) {
        sidebarCards[key]?.view.answers.setAwake(isAwake)
        barCards[key]?.view.answers.setAwake(isAwake)
    }

    /// The card view for `item`, kept while what it shows is the same.
    private func card(for item: RevealItem, _ content: RevealCardContent, style: RevealCardView.Style, more: Int = 0,
                      cache: inout [String: (signature: String, view: RevealCardView)]) -> RevealCardView {
        let signature = content.signature + "\u{1F}\(style)\u{1F}\(more)"
        if let cached = cache[content.key], cached.signature == signature { return cached.view }
        let session = model.sessionTitle
        var hide: (label: String, action: @MainActor () -> Void)?
        if content.hideTip != nil {
            hide = (text.hide, { [weak self] in
                self?.model.hide(item)
                self?.refreshAll()
            })
        }
        var link: (title: String, label: String, tip: String, action: @MainActor () -> Void)?
        if more > 0 {
            link = (text.moreQuestions(more), text.moreQuestionsAccessibility(more, session: session), text.moreQuestionsTip, { [weak self] in
                self?.questionIndex += 1
                self?.refreshAll()
            })
        }
        let view = RevealCardView(content, style: style, hide: hide, more: link)
        let key = content.key
        cache[key] = (signature, view)
        // Asleep until its guard runs out (`guardMovedAnswers` starts it); a card whose guard ran out keeps taking clicks in
        // a new view, unless the change moved it.
        if !content.answers.isEmpty, !awake.contains(key) { view.answers.setAwake(false) }
        return view
    }

    // MARK: The page in front

    /// Follows the page in front of the stage: its address, title and history are observed, and everything that shows
    /// them is brought up to date when it changes or another page comes to the front.
    func trackFront(force: Bool = false) {
        guard !isClosed else { return }
        let front = RevealStagePages.pages(in: request.content).last
        guard force || front?.view !== frontView else { return }
        let pageHadFocus = pageHasFocus
        frontView = front?.view
        frontPage = front?.page
        pageObservation = frontPage?.observe { [weak self] in self?.pageChanged() }
        pageChanged(refreshing: !force)
        if pageHadFocus { focusPage() }
    }

    /// The page in front committed a navigation or changed its title or history.
    func pageChanged(refreshing: Bool = true) {
        guard !isClosed else { return }
        if refreshing {
            refreshAll()
        } else {
            updateOrigin()
        }
    }

    /// The origin of the page in front: the address of its document, as the app lists the tab (the committed address), else
    /// as the page says it (the request's when no page is on the stage), and for a popup the page that opened it.
    private func updateOrigin() {
        let tabs = request.tabs?() ?? []
        let frontTab = frontView.flatMap { view in tabs.first { $0.viewID == ObjectIdentifier(view) } }
        let url: URL? = if let frontTab { frontTab.url } else { frontPage?.url ?? (frontView == nil ? request.address() : nil) }
        let opener = frontTab?.openedBy.flatMap { id in tabs.first { $0.id == id } }
        let newOrigin = RevealOrigin(url: url, isPopup: frontTab?.openedBy != nil, openerURL: opener?.url)
        let zoom = frontPage?.pageZoom ?? 1
        guard newOrigin != origin || zoom != toolbar.originField.zoom else { return }
        origin = newOrigin
        toolbar.originField.show(origin, zoom: zoom)
    }

    var pageHasFocus: Bool {
        guard let responder = panel.firstResponder else { return true }
        if responder === panel { return true }
        guard let view = responder as? NSView else { return false }
        return view === pageContainer || view.isDescendant(of: pageContainer)
    }

    /// Makes the page in front the first responder.
    func focusPage() {
        if let frontView {
            panel.initialFirstResponder = frontView
            panel.makeFirstResponder(frontView)
        }
    }

    // MARK: Keys

    /// A browser key. Always answered, so none ends in the alert sound; one that does not apply does nothing.
    func answer(_ key: RevealKey) -> Bool {
        switch key {
        case .back: frontPage?.goBack()
        case .forward: frontPage?.goForward()
        case .reload: frontPage?.reload()
        case .address:
            if mode == .sidebar {
                sidebar.focusAddress(in: panel)
            } else {
                showPopover(.address)
            }
        case .zoomIn, .zoomOut, .actualSize:
            guard let frontPage, let frontView else { return true }
            if zoomsBefore[ObjectIdentifier(frontView)] == nil { zoomsBefore[ObjectIdentifier(frontView)] = (frontPage, frontPage.pageZoom) }
            frontPage.pageZoom = switch key {
            case .zoomIn: RevealZoom.larger(than: frontPage.pageZoom)
            case .zoomOut: RevealZoom.smaller(than: frontPage.pageZoom)
            default: 1
            }
            toolbar.originField.show(origin, zoom: frontPage.pageZoom)
        case .sidebar: toggleSidebar()
        case .nextTab: stepTab(by: 1)
        case .previousTab: stepTab(by: -1)
        }
        return true
    }

    /// An Edit menu key nothing in the window took: the page's when the focus is in the page (the app edits it,
    /// `RevealRequest.performEdit`), else the window's own text's (the address ⌘L selected), so ⌘C then copies the address
    /// and never the page's selection.
    private func edit(_ command: PersonEditingCommand) {
        if pageHasFocus {
            request.performEdit?(command)
        } else {
            RevealTextEditing.perform(command, in: panel.firstResponder, copy: environment.copy)
        }
    }

    /// Escape with the focus in the sidebar gives it back to the page.
    private func escape() -> Bool {
        guard let view = panel.firstResponder as? NSView, view.isDescendant(of: sidebar.view) else { return false }
        focusPage()
        return true
    }

    // MARK: Tabs

    /// Shows the tab of `row`: a page in this window comes to the front of the stage (a reorder, as the engine shows a
    /// tab); another tab is the app's to show, when it can.
    func choose(_ row: RevealModel.TabRow) {
        guard row.isChoosable, !row.isShown else { return }
        if let viewID = row.viewID, let view = request.content.subviews.first(where: { ObjectIdentifier($0) == viewID }) {
            RevealStagePages.bringToFront(view, in: request.content)
        } else {
            request.showTab?(row.id)
        }
        trackFront()
        refreshAll()
    }

    /// ⌃Tab and ⌃⇧Tab: the next or previous tab that can be shown, around the list.
    private func stepTab(by step: Int) {
        let rows = tabRows
        guard rows.count > 1, let shown = rows.firstIndex(where: \.isShown) else { return }
        for offset in 1..<rows.count {
            let row = rows[((shown + step * offset) % rows.count + rows.count) % rows.count]
            if row.isChoosable {
                choose(row)
                return
            }
        }
    }

    /// Show Opener: the page that opened the popup in front comes to the front.
    func showOpener() {
        let tabs = request.tabs?() ?? []
        guard let frontView, let front = tabs.first(where: { $0.viewID == ObjectIdentifier(frontView) }),
              let openerID = front.openedBy, let row = tabRows.first(where: { $0.id == openerID }) else { return }
        choose(row)
    }

    func copyAddress() {
        environment.copy(origin.fullAddress)
    }

    // MARK: Popovers

    /// The origin field's popover (the full address) or the Session item's, in the toolbar layout. Shown only on a window
    /// that is on screen; `lastPopover` says which was asked for.
    func showPopover(_ kind: PopoverKind) {
        lastPopover = kind
        let content: NSViewController = switch kind {
        case .address:
            RevealPopovers.address(origin, text: text, copy: { [weak self] in self?.copyAddress() }, copyText: environment.copy,
                                   showOpener: { [weak self] in
                                       self?.popover?.close()
                                       self?.showOpener()
                                   })
        case .session:
            RevealPopovers.session(name: model.sessionTitle, logins: logins(), text: text)
        }
        guard panel.isVisible else { return }
        popover?.close()
        let popover = NSPopover()
        popover.behavior = .transient
        popover.contentViewController = content
        switch kind {
        case .address: popover.show(relativeTo: toolbar.originField.bounds, of: toolbar.originField, preferredEdge: .minY)
        case .session: popover.show(relativeTo: toolbar.session)
        }
        self.popover = popover
    }

    // MARK: Closing

    /// Hand Back (the toolbar's or the handoff card's): the same as the close button and ⌘W.
    func handBack() {
        closeIntent = .handBack
        panel.performClose(nil)
    }

    /// Couldn't Do It: closes the window as Hand Back does; the app is told after the pages went back.
    func couldNotDoIt() {
        closeIntent = .couldNotDoIt
        panel.performClose(nil)
    }

    /// The person closed the window and the pages went back: tells the app how (`handedBack` or `couldNotDoIt`).
    func reportCloseResult() {
        switch closeIntent {
        case .couldNotDoIt: (request.couldNotDoIt ?? request.handedBack)?()
        case .handBack: request.handedBack?()
        }
    }

    /// Ends a sheet on the window (the open panel of a page's file chooser) as canceled, so the page gets its answer before
    /// it leaves the window.
    func endSheet() {
        if let sheet = panel.attachedSheet { panel.endSheet(sheet, returnCode: .cancel) }
    }

    /// Takes the window down: a sheet on it is ended, the stage is given back (taken out of the window if the app did not
    /// take it), and the panel closes, unless AppKit is closing it already (the close button or ⌘W). Calling it again does
    /// nothing.
    func close() {
        guard !isClosed else { return }
        isClosed = true
        restoreZooms()
        endSheet()
        popover?.close()
        popover = nil
        rememberSidebar()
        stageObservation?.invalidate()
        stageObservation = nil
        pageObservation = nil
        if let updateObserver { NotificationCenter.default.removeObserver(updateObserver) }
        updateObserver = nil
        if request.content.superview === pageContainer { request.content.removeFromSuperview() }
        if !isClosingByPerson { panel.close() }
    }

    /// True while AppKit closes the window for the person's close button or ⌘W.
    private var isClosingByPerson = false

    /// Puts back each page's zoom from before the person changed it in this window.
    private func restoreZooms() {
        for (page, zoom) in zoomsBefore.values where page.pageZoom != zoom { page.pageZoom = zoom }
        zoomsBefore = [:]
    }

    // MARK: NSWindowDelegate

    /// The close button, ⌘W, Hand Back and Couldn't Do It: the coordinator hides the session first, while the pages are
    /// still in the window, then AppKit closes the window. Always true: a refused close would end in the alert sound
    /// (NSWindow.performClose).
    func windowShouldClose(_ sender: NSWindow) -> Bool {
        guard !isClosed else { return true }
        isClosingByPerson = true
        // While the pages are still in the window, before the agent can have them back.
        restoreZooms()
        onCloseRequest()
        return true
    }

    func windowDidResize(_ notification: Notification) {
        guard !isClosed else { return }
        refreshAll()
    }

    /// The window's focus, for the app (`RevealRequest.focusChanged`); nothing once it is closed, so the resign that
    /// AppKit sends as a closed window goes out is not reported.
    func windowDidBecomeKey(_ notification: Notification) {
        guard !isClosed else { return }
        request.focusChanged?(true)
    }

    /// Whether a sheet is on the window; tests replace it, because an offscreen window cannot take a sheet.
    lazy var sheetIsUp: () -> Bool = { [unowned self] in self.panel.attachedSheet != nil }

    /// A sheet on the window (the page's file chooser) takes key status from it, but the person is still in the window,
    /// so that is not focus lost; the window becomes key again when the sheet ends.
    func windowDidResignKey(_ notification: Notification) {
        guard !isClosed, !sheetIsUp() else { return }
        request.focusChanged?(false)
    }
}
