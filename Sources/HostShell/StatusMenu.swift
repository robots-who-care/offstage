import AppKit
import SPIGuard

/// The status item's menu (ofs-ml8.29, ofs-l9d): what waits on the person as one card under "Waiting for You", the
/// sessions under "Sessions" (each opening a submenu of its questions and items), ended sessions under Recent Sessions,
/// then one row of icon buttons for Pause Agents (ofs-ml8.13, ofs-1q4), Settings… and Quit Offstage. With no session the
/// session part is the empty menu (ofs-xjx): a small drawing in the spotlight's light beside "No sessions" and a hint. It
/// shows no app name or version; those live in Settings. Every word comes from the `Menu` table through `localizer`
/// (`MenuStrings`). `SessionMenuItems`
/// builds the session part from a `StatusMenuLayout`; the menu is 400 points wide (`minimumWidth`), and what would widen
/// it is cut in the middle in code.
///
/// The card draws as a card (`MenuCardDrawing.cards`, the default) or as plain rows: the app's `menuCardDrawing` default
/// (`plain` turns the drawing off) is read each time the session part is built and when the menu opens, and while
/// VoiceOver, Switch Control, Voice Control or Full Keyboard Access is on (`AssistiveTechnologyMonitoring`) the menu is
/// plain whatever it says. `shownDrawing` says which the items now in the menu use.
///
/// While the menu is open its items stay where they are: rows that change, a question that begins, or a new order wait
/// until it has closed (`holdsChanges`), so nothing moves under a resting pointer and no answer under it comes to mean a
/// question the person never read. What does change at once only dims: an answer whose question ended (answered from its
/// notification, timed out, its session gone) is dimmed in place, and the card's text says "This question ended". When
/// the menu opens with a card while VoiceOver runs, the card is announced: its session, question, frame line, deadline and
/// the answer the menu highlights.
///
/// The one exception is the person's own answer (ofs-ly1): an answer chosen in the menu no longer closes it. A click on
/// an answer's view sends its action with the menu open; the answer runs, the answered card drops away (a cross-fade
/// under Reduce Motion, nothing animated in the plain drawing; `CardTransition`), and the next waiting question takes its
/// place (the clicked one first, else the one due soonest, from the rows the shell gave last, so a question that began
/// while the menu was open can be next); after the last the Waiting for You section goes and the menu stays open. An
/// answer in a session's submenu leaves that submenu once the click's handling is over. The header counts the sessions
/// still waiting on a decision, as of the person's last answer. Each swap arms the pointer guard again (the card's answer
/// views and the icon row's buttons take no click until the pointer has moved) and `MenuAnswerGate`, so no other item
/// that came under the resting pointer (an answer reached by Return, Show Session, End Session, Pause Agents) acts until
/// the pointer has moved or the person highlighted it; the gate does not arm while an assistive technology is on, whose
/// presses it cannot see. An answer AppKit sends after closing the menu itself (a standard item in the plain drawing,
/// Return, a press through an assistive technology) runs too, and the menu opens again at once with the next card
/// (`onReopenAfterAnswer`); so does a press the gate held back after AppKit closed the menu for it. VoiceOver hears the
/// answer and the next question.
///
/// Pause Agents is the row's first button and a hidden item whose title changes: it reads Resume Agents while every
/// session is paused (the button a circled play symbol in the accent color, and "Agents paused" just before the buttons
/// while sessions are listed), and its VoiceOver label and tooltip follow the title. Choosing it asks for the state its
/// title names (`onSetPaused`), so a title that has not caught up yet never turns into the opposite of what the person read.
///
/// The row is the view of one item (`StatusMenuActionRow`). Three items follow it, Pause Agents, Settings… (⌘,) and Quit
/// Offstage (⌘Q), hidden while the row shows. Settings… and Quit Offstage allow their key equivalents while hidden, so ⌘,
/// and ⌘Q work while the menu is open; the three hold the actions the row's buttons send; and they are what the reopen
/// fallback window shows as its three buttons. Settings… and Quit Offstage stay the last two items, so `titles` ends with
/// them.
///
/// While VoiceOver, Switch Control, Voice Control or Full Keyboard Access is on (ofs-t1w, ofs-1q4) the row is hidden and
/// those three items show instead, as ordinary menu items: VoiceOver reads the row as one item and reaches its buttons
/// only by interacting with it, and the others move through and press standard items, while plain items are each one
/// stop. The card is plain too (under the other three unless the `cards-always` default keeps it), so each answer is a
/// standard item. The state comes from a `VoiceOverMonitoring` and an `AssistiveTechnologyMonitoring` (the system's by
/// default), followed as they announce a change and read again at each opening; `showsPlainItems` says which is showing.
///
/// With none of them on, the row's buttons take no keys, and Pause Agents has no shortcut. So once the keys move the
/// highlight in the open menu (`MenuKeyboardNavigation`: a highlight change with the pointer still), the plain Pause
/// Agents item (Resume Agents while paused) shows under the row until the menu closes, a standard item the arrow keys
/// reach and Return chooses (`showsPauseItemForKeys`). Nothing above it moves, and a person using the pointer sees the
/// row alone. Resuming is only ever the person's choice in the menu, so the keyboard needs this path to it.
///
/// **Return on a card (ofs-a69).** AppKit does not send a view item's action on Return, so on the same signal the drawn
/// card's answers (and its frame line) become standard rows under its drawn text, the same items with their actions,
/// titles and identifiers, Deny set apart by a separator (`cardAnswersAreRows`); the text keeps its place and the menu
/// its width. Return then chooses the highlighted answer through AppKit, which closes the menu, and the menu opens again
/// with the next card (`onReopenAfterAnswer`), its answers standard rows again since the keys are at work. The answer
/// gate arms at the switch, as after a swap, but counts the keys' highlights at once (the one they had just made too):
/// only a click that did not move the pointer, on what the switch brought under it, is held back. The next opening
/// draws the card again, unless it starts with standard rows: a menu opened with a key (Control-F8, or the status item
/// under Full Keyboard Access; `openedByKey`). A menu a notification's click opened with an answer highlighted
/// (`startFromNotification()`, ofs-4hx) draws the card, its text at its least height so the first answer stays 130
/// points below the top, out of reach of a second click on the notification.
///
/// **The full question (ofs-gft).** A card whose question is cut at its line limit shows a "?" in its corner and a Show
/// Full Question… item after Deny; either asks for the question window (`onShowQuestion`) with what it shows
/// (`QuestionWindowContent`). An answer chosen there reaches an open menu as its own answer would (`answeredInWindow`).
///
/// Built apart from the status item, so the reopen fallback window can show the same items (ofs-ml8.18) and the tests
/// can build the menu without putting anything in the menubar. Nothing here opens or draws the menu. What the
/// Capabilities submenu showed until ofs-ml8.19 is now Settings' Advanced pane.
@MainActor
public final class StatusMenu {
    /// The menu's own title, which a status item's menu never shows.
    static let title = "Offstage" // l10n-ok: never shown, the app's name
    static var settingsTitle: String { MenuStrings().settings }
    static var quitTitle: String { MenuStrings().quit }
    /// The pause item's title while the sessions run, and while they are paused (ofs-ml8.13).
    public static var pauseTitle: String { MenuStrings().pause }
    public static var resumeTitle: String { MenuStrings().resume }
    /// The pause item's tooltip in each state, the row's button's too: what choosing it does (ofs-1q4).
    static var pauseToolTip: String { MenuStrings().pauseToolTip }
    static var resumeToolTip: String { MenuStrings().resumeToolTip }

    /// The menu the status item shows.
    public let menu: NSMenu
    /// Where the menu's words come from: the person's language, or another in a test.
    let localizer: Localizer
    var strings: MenuStrings { MenuStrings(localizer) }
    /// The row of icon buttons at the bottom of the menu.
    let actionRow: StatusMenuActionRow
    /// Pause Agents, or Resume Agents while paused (ofs-ml8.13): hidden behind the row's pause button, whose action it
    /// holds, shown instead of it while an assistive technology is on, and under it once the keys move the highlight
    /// (ofs-1q4).
    let pauseItem: NSMenuItem
    /// The separator above the icon row: the session part is every item before it.
    private let pauseSeparator: NSMenuItem
    /// The item whose view is the icon row, hidden while an assistive technology is on (ofs-t1w).
    let rowItem: NSMenuItem
    /// The Settings… and Quit Offstage items: hidden behind the icon row, shown instead of it while an assistive
    /// technology is on.
    let settingsItem: NSMenuItem
    let quitItem: NSMenuItem
    private let voiceOver: any VoiceOverMonitoring
    private let assistiveTechnology: any AssistiveTechnologyMonitoring
    private let defaultsLookup: (String) -> Any?
    /// Posts an announcement for VoiceOver to read (`postAnnouncement`, from the status item); the tests record it.
    private let announce: @MainActor (String) -> Void
    /// Whether the pointer has moved since the menu opened, for the card's answer views (ofs-l9d).
    let pointerGuard: MenuPointerGuard
    /// Whether the plain Pause Agents, Settings… and Quit Offstage items show instead of the icon row (VoiceOver, Switch
    /// Control, Voice Control or Full Keyboard Access is on).
    public private(set) var showsPlainItems = false
    /// Whether the plain pause item shows under the icon row because the keys moved the highlight in the open menu.
    public private(set) var showsPauseItemForKeys = false
    /// Follows the open menu's highlight for the keys' first move.
    private(set) var keyboardNavigation = MenuKeyboardNavigation()
    /// How the card's answers start when the menu opens (ofs-a69).
    enum AnswerStart: Equatable {
        /// Drawn by the card's views, for the pointer.
        case drawn
        /// Standard rows: the menu was opened with a key, or opens again after an answer Return chose.
        case keys
        /// Drawn, the card's text at its least height: a notification's click opened the menu with an answer highlighted.
        /// The drawn card, not standard rows: it is the menu the person knows, and the keys still switch it to rows.
        case notification
    }
    /// How the items now in the menu started.
    private(set) var builtStart = AnswerStart.drawn
    /// Whether the drawn card's answers are standard rows now: it started so, or the keys switched them (ofs-a69).
    private(set) var cardAnswersAreRows = false
    /// A notification's click asked for the next opening to draw the card with its answers kept low (`startFromNotification`).
    private var notificationStart = false
    /// An answer chosen while the card's answers were standard rows closed the menu: it opens again with them.
    private var reopenWithRows = false
    /// Whether the event that opened the menu was a key (Control-F8 and the arrow keys, Full Keyboard Access's Space).
    var openedByKey: () -> Bool = { NSApp?.currentEvent?.type == .keyDown }
    /// Whether the private menu highlighting a notification's click uses can run (`MenuHighlight`, ofs-4hx); the tests set
    /// a stand-in. Without it nothing would be highlighted, so a notification's opening draws the card as any other does.
    var highlightIsUsable: @MainActor () -> Bool = { MenuHighlight.isUsable() }
    /// The item the menu last highlighted, as the answer gate knows it: the keys' highlight when they switched the card.
    private var lastHighlightKey: AnyHashable?
    /// Whether the menu is highlighting an item itself (a notification's, `highlightItem`): not the keys.
    private var isHighlightingItself = false
    private var sessionRows: [SessionMenuRow]?
    private var focus: StatusMenuFocus?
    /// Whether the menu is open, and so holds its items still; `closing` lasts until the run loop's next turn after it
    /// closed, so a chosen item's action, which AppKit sends once the menu has closed, still finds its item where it was.
    enum Phase { case closed, open, closing }
    private(set) var phase = Phase.closed
    /// Whether rows, a focus, a handler or the drawing changed while the menu was open and wait for it to close, or the
    /// person answered in it: the items in the menu are then older than what the shell last gave it.
    public private(set) var holdsChanges = false
    /// Whether the card's wait ended while the menu was open and the card says so.
    private(set) var cardEnded = false
    /// How long after the menu opens the card is announced under VoiceOver: after a notification's highlight has taken.
    static let announcementDelay: TimeInterval = 0.3
    /// Where the rows now in the menu went.
    public private(set) var layout = StatusMenuLayout(rows: [])
    /// How the card in the menu now is drawn.
    public private(set) var shownDrawing = MenuCardDrawing.plain
    /// Whether the pause item shows the paused state (Resume Agents).
    public private(set) var showsPaused = false
    /// The targets of Settings…, Quit Offstage and the pause item; menu items hold their targets weakly.
    private let settingsAction = MenuClosureAction()
    private let quitAction = MenuClosureAction()
    private let pauseAction = MenuClosureAction()
    private var setPaused: (@MainActor (Bool) -> Void)?
    private var revealSession: (@MainActor (String) -> Void)?
    private var turnOffReadOnly: (@MainActor (String) -> Void)?
    private var setProfileKeepsSavedLogins: (@MainActor (SessionProfileLogins, Bool) -> Void)?
    private var endSession: (@MainActor (String) -> Void)?
    private var unloadNow: (@MainActor (String) -> Void)?
    private var keepSession: (@MainActor (String, SessionKeepChoice) -> Void)?
    private var answerApproval: (@MainActor (Int, SessionApprovalRow.Choice) -> Void)?
    private var showQuestion: (@MainActor (QuestionWindowContent) -> Void)?
    /// The questions the person answered in the open menu (ofs-ly1): their items go at once, and a refresh that no longer
    /// holds them is not taken as their ending by themselves.
    private(set) var answeredWhileOpen: Set<Int> = []
    /// How many sessions wait on a decision, as the Waiting for You header says now (ofs-ly1).
    public private(set) var waitingSessions = 0
    /// What the person's last answer in the menu did to it (ofs-ly1); nil before the first.
    public private(set) var lastSwap: StatusMenuSwap?
    /// Holds Return and a standard item's click after a swap or a reopen until the person can have seen the next card.
    private(set) var answerGate = MenuAnswerGate()
    /// Whether the card is being swapped: AppKit's highlights while items go and come are not the person's.
    private var isSwapping = false
    private let animator: any MenuCardAnimating
    private let reducesMotion: () -> Bool
    private let pointer: () -> CGPoint
    private let now: () -> Date
    /// Whether a mouse button is down now, for the answer gate: AppKit highlighting the item under a click is not the
    /// person moving the highlight with the keys. The tests set a stand-in.
    var mouseButtonDown: () -> Bool = { NSEvent.pressedMouseButtons != 0 }
    /// An answer that closed the menu, whose next opening is the menu following it.
    private struct ClosedAnswer {
        var choice: SessionApprovalRow.Choice
        var origin: StatusMenuSwap.Origin
    }

    /// Why the menu opens again: an answer closed it, or AppKit closed it for a press the answer gate held back.
    private enum Reopen {
        case answer(ClosedAnswer)
        case ignored
    }

    private var reopening: Reopen?
    /// Counts the builds, so a change put off to the next turn is dropped when the menu was built afresh meanwhile.
    private var buildGeneration = 0
    /// Counts the openings, so an opening's announcement is not made in a later one (a reopen comes within its delay).
    private var openingGeneration = 0
    /// An answer AppKit sent with the menu still open by another route than a view's click: should the menu close this turn,
    /// it opens again.
    private var answerMayClose: ClosedAnswer?
    /// The handlers and style the items now in the menu were built with, for the items a swap adds.
    private var builtHandlers = SessionMenuHandlers()
    private var builtStyle = SessionMenuStyle()
    /// Follows the highlight in the sessions' submenus, for `answerGate`.
    private let submenuFollower = SubmenuHighlightFollower()
    /// Opens the menu again after an answer closed it (ofs-ly1): the status item's, which reports whether it opened (a
    /// hidden icon, or a missed deadline, leaves it closed, and the person's next opening is then their own). Unset, it
    /// stays closed.
    var onReopenAfterAnswer: (@MainActor (_ opened: @escaping @MainActor (Bool) -> Void) -> Void)?
    /// Told at each swap: the status item samples the pointer again for the re-armed guard and ends a notification's
    /// highlight hold, whose item may be gone.
    var onSwap: (@MainActor () -> Void)?
    /// How long the answered card takes to leave and the next to come in.
    static let leaveDuration: TimeInterval = 0.25
    static let enterDuration: TimeInterval = 0.2
    /// How times read in the card and the submenus, and the home folder paths are shown from; the tests set them.
    var locale = Locale.current
    var timeZone = TimeZone.current
    var home: String? = NSHomeDirectory()

    /// - Parameters:
    ///   - voiceOver: whether VoiceOver runs, followed as it changes.
    ///   - assistiveTechnology: whether Switch Control, Voice Control or Full Keyboard Access is on.
    ///   - defaultsLookup: reads the app's own defaults, for `menuCardDrawing`; the tests' default reads nothing.
    ///   - pointer: where the pointer is, in screen coordinates, for the card's click guard.
    ///   - announce: posts an announcement for VoiceOver; the tests' default posts nothing.
    ///   - reducesMotion: whether Reduce Motion is on, read at each swap (ofs-ly1).
    ///   - animator: steps the card's swap; the default runs a timer in the common modes.
    ///   - now: the clock of the answer gate.
    ///   - localizer: the tables of the menu's words (the person's language by default).
    public convenience init(voiceOver: any VoiceOverMonitoring = ManualVoiceOverMonitor(),
                            assistiveTechnology: any AssistiveTechnologyMonitoring = ManualAssistiveTechnologyMonitor(),
                            defaultsLookup: @escaping (String) -> Any? = { _ in nil },
                            pointer: @escaping () -> CGPoint = { NSEvent.mouseLocation },
                            announce: @escaping @MainActor (String) -> Void = { _ in },
                            reducesMotion: @escaping () -> Bool = { false }, now: @escaping () -> Date = Date.init,
                            localizer: Localizer = .standard) {
        self.init(voiceOver: voiceOver, assistiveTechnology: assistiveTechnology, defaultsLookup: defaultsLookup, pointer: pointer,
                  announce: announce, reducesMotion: reducesMotion, animator: TimerMenuCardAnimator(), now: now, localizer: localizer)
    }

    init(voiceOver: any VoiceOverMonitoring, assistiveTechnology: any AssistiveTechnologyMonitoring,
         defaultsLookup: @escaping (String) -> Any?, pointer: @escaping () -> CGPoint, announce: @escaping @MainActor (String) -> Void,
         reducesMotion: @escaping () -> Bool, animator: any MenuCardAnimating, now: @escaping () -> Date, localizer: Localizer = .standard) {
        self.localizer = localizer
        let strings = MenuStrings(localizer)
        self.voiceOver = voiceOver
        self.assistiveTechnology = assistiveTechnology
        self.defaultsLookup = defaultsLookup
        self.announce = announce
        self.reducesMotion = reducesMotion
        self.animator = animator
        self.pointer = pointer
        self.now = now
        pointerGuard = MenuPointerGuard(pointer: pointer)
        menu = NSMenu(title: Self.title)
        // Informational items have no action; with auto-enabling off they still draw as live text.
        menu.autoenablesItems = false
        // A set width: what would widen the menu is cut in the middle in code, with the full text in its tooltip.
        menu.minimumWidth = StatusMenuCard.menuWidth
        // No check marks at the top level; the state column would only indent every row.
        menu.showsStateColumn = false
        // The session part goes here, above the separator.
        pauseSeparator = .separator()
        menu.addItem(pauseSeparator)
        // Pause Agents is the row's first button (ofs-1q4); this item holds its action, with no shortcut. The item keeps its
        // target alive, as Settings… does, so the fallback window's button can send its action.
        pauseItem = NSMenuItem(title: strings.pause, action: #selector(MenuClosureAction.runClosureAction(_:)), keyEquivalent: "")
        pauseItem.target = pauseAction
        pauseItem.representedObject = pauseAction
        let settings = NSMenuItem(title: strings.settings, action: #selector(MenuClosureAction.runClosureAction(_:)), keyEquivalent: ",")
        settings.keyEquivalentModifierMask = .command
        settings.target = settingsAction
        // A menu item does not retain its target. The item keeps it, so the fallback window's button, which holds the
        // item, can send its action even if this object goes first.
        settings.representedObject = settingsAction
        // Quit runs `onQuit` (the person's Quit, which may warn first, ofs-aua) rather than sending `terminate(_:)` to
        // the application itself; the item keeps its target alive, as Settings… does.
        let quit = NSMenuItem(title: strings.quit, action: #selector(MenuClosureAction.runClosureAction(_:)), keyEquivalent: "q")
        quit.target = quitAction
        quit.representedObject = quitAction
        actionRow = StatusMenuActionRow([(.pause(strings), pauseItem), (.settings(strings), settings), (.quit(strings), quit)],
                                        pausedNote: strings.agentsPaused)
        rowItem = NSMenuItem(title: strings.iconRow, action: nil, keyEquivalent: "")
        rowItem.view = actionRow
        menu.addItem(rowItem)
        menu.addItem(pauseItem)
        settingsItem = settings
        quitItem = quit
        for item in [settings, quit] {
            item.allowsKeyEquivalentWhenHidden = true
            menu.addItem(item)
        }
        followAssistiveTechnology()
        voiceOver.onChange { [weak self] _ in self?.followAssistiveTechnology() }
        assistiveTechnology.onChange { [weak self] in self?.followAssistiveTechnology() }
        showSessions([])
        describePauseItem()
        pauseAction.body = { [weak self] in
            guard let self else { return }
            self.setPaused?(!self.showsPaused)
        }
        // The icon row can come under the resting pointer when the person's last answer takes the Waiting for You section
        // away; its buttons take no click until the pointer has moved, as the card's answers, and Pause Agents also passes
        // the answer gate (its plain item under VoiceOver, the fallback window). Settings… and Quit Offstage themselves
        // are not held: their key equivalents do not depend on the pointer.
        pauseAction.admits = { [weak self] item in self?.admits(item) ?? true }
        actionRow.pointerGuard = pointerGuard
        submenuFollower.onWillHighlight = { [weak self] item in self?.itemWillHighlight(item) }
    }

    /// Shows the plain items while VoiceOver, Switch Control, Voice Control or Full Keyboard Access is on, else the icon
    /// row, and draws the card as they call for (`chosenDrawing`). Called at a change VoiceOver or Switch Control announces
    /// and at each opening, since Voice Control and Full Keyboard Access announce none.
    private func followAssistiveTechnology() {
        showPlainItems(voiceOver.isRunning || !assistiveTechnology.running.isEmpty)
    }

    /// Shows the plain Pause Agents, Settings… and Quit Offstage items instead of the icon row, or the icon row and not the
    /// items (ofs-t1w, ofs-1q4; the pause item stays while the keys have shown it), and builds the card again when the
    /// drawing it calls for changed (once the menu has closed, if it is open). The same state leaves the menu alone.
    func showPlainItems(_ plain: Bool) {
        showsPlainItems = plain
        rowItem.isHidden = plain
        pauseItem.isHidden = !plain && !showsPauseItemForKeys
        settingsItem.isHidden = !plain
        quitItem.isHidden = !plain
        if sessionRows != nil, chosenDrawing != shownDrawing { rebuild() }
    }

    /// The drawing the session part should use now: plain while VoiceOver runs, and while Switch Control, Voice Control or
    /// Full Keyboard Access is on unless the default says `cards-always`; else what the default names.
    var chosenDrawing: MenuCardDrawing {
        if voiceOver.isRunning { return .plain }
        if !assistiveTechnology.running.isEmpty, !MenuCardDrawing.keepsCardsForAssistiveTechnology(by: defaultsLookup) { return .plain }
        return MenuCardDrawing.chosen(by: defaultsLookup)
    }

    /// The menu is about to open: the pointer's place is noted for the card's click guard; changes held back and a
    /// drawing changed since the last build take effect now, before it shows; from here until it closes its items stay
    /// where they are. With VoiceOver running and a card, the card is announced once a notification's highlight has had
    /// its turn.
    ///
    /// An opening that follows an answer which closed the menu (ofs-ly1), or a press the answer gate held back after AppKit
    /// closed the menu for it, arms the answer gate, since the next card may lie under the resting pointer, and under
    /// VoiceOver says the answer (or that nothing was chosen) before the next question.
    ///
    /// The assistive technologies are read again (Voice Control and Full Keyboard Access announce no change), and the pause
    /// item the keys showed in an earlier opening is hidden until they move the highlight in this one.
    func menuWillOpen() {
        pointerGuard.menuOpened()
        hidePauseItemForKeys()
        followAssistiveTechnology()
        keyboardNavigation.menuOpened(pointer: pointer(), now: now())
        lastHighlightKey = nil
        let start = openingStart()
        // The keys' switch in an earlier opening is undone, and an opening that starts otherwise than the last is built so.
        let switched = cardAnswersAreRows != (shownDrawing == .cards && builtStart != .drawn)
        if holdsChanges || chosenDrawing != shownDrawing || start != builtStart || switched {
            build(start: start)
        }
        phase = .open
        openingGeneration += 1
        answerGate.disarm()
        var lead: String?
        if let reopen = reopening {
            reopening = nil
            armGate()
            switch reopen {
            case .answer(let answer):
                lastSwap = StatusMenuSwap(route: .reopened, origin: answer.origin, next: Self.next(of: layout.card), motion: .none,
                                          waitingSessions: waitingSessions)
                lead = strings.chose(strings.title(answer.choice))
            case .ignored:
                lead = strings.ignored
            }
        }
        guard voiceOver.isRunning, layout.card != nil || lead != nil else { return }
        let opening = openingGeneration
        let timer = Timer(timeInterval: Self.announcementDelay, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, self.phase == .open, self.openingGeneration == opening else { return }
                let text = [lead, self.cardAnnouncement() ?? (lead != nil ? self.strings.nothingWaiting : nil)].compactMap { $0 }
                guard let announcement = self.strings.sentences(text) else { return }
                self.announce(announcement)
            }
        }
        // The common modes run while the menu tracks.
        RunLoop.main.add(timer, forMode: .common)
    }

    /// How the card's answers start in the opening now beginning: standard rows for a reopen after an answer Return chose
    /// and for a menu opened with a key or under Full Keyboard Access; drawn with the text at its least height for a
    /// notification's click that highlights an answer; else drawn.
    private func openingStart() -> AnswerStart {
        defer {
            notificationStart = false
            reopenWithRows = false
        }
        if notificationStart { return .notification }
        if reopening != nil, reopenWithRows { return .keys }
        if openedByKey() || assistiveTechnology.running.contains(.fullKeyboardAccess) { return .keys }
        return .drawn
    }

    /// A notification's click is about to open the menu with one of the card's answers highlighted (ofs-4hx): that opening
    /// draws the card with its text at its least height, so the first answer stays out of reach of a second click. The
    /// keys still switch the answers to standard rows (ofs-a69). Without the private highlighting (`highlightIsUsable`)
    /// nothing will be highlighted, and the card draws as any other opening. `cancelNotificationStart` takes it back when
    /// the menu did not open.
    func startFromNotification() {
        notificationStart = highlightIsUsable()
    }

    func cancelNotificationStart() {
        notificationStart = false
    }

    /// The menu closed. What changed while it was open is built on the run loop's next turn, once AppKit has sent the
    /// action of an item chosen in it; the pause item the keys showed is hidden then too (Return may have chosen it). A
    /// swap still moving stops, and the menu is built afresh then.
    func menuDidClose() {
        answerGate.sample(pointer: pointer())
        pointerGuard.menuClosed()
        keyboardNavigation.menuClosed()
        if animator.isRunning {
            animator.stop()
            holdsChanges = true
        }
        guard phase == .open else { return }
        phase = .closing
        RunLoop.main.perform(inModes: [.default, .modalPanel]) { [weak self] in
            MainActor.assumeIsolated {
                guard let self, self.phase == .closing else { return }
                self.phase = .closed
                self.hidePauseItemForKeys()
                if self.holdsChanges { self.build() }
            }
        }
        // An answer AppKit sent just before it closed the menu for it: the menu opens again, after the build above.
        if let answer = answerMayClose {
            answerMayClose = nil
            reopen(.answer(answer))
        }
    }

    /// Looks at the pointer for the click guard and the answer gate (the status item's timer, while the menu tracks).
    func samplePointer() {
        pointerGuard.sample()
        answerGate.sample(pointer: pointer())
    }

    /// Whether the pointer has moved far enough that neither the click guard nor the answer gate still needs it sampled.
    var isPointerSettled: Bool { pointerGuard.hasMoved && (!answerGate.isArmed || answerGate.pointerMoved) }

    /// The menu, or one of the sessions' submenus, is about to highlight `item`: for the keys' first move (not a highlight
    /// the menu makes itself), and for the answer gate, once it is armed.
    func itemWillHighlight(_ item: NSMenuItem?) {
        guard !isSwapping else { return }
        lastHighlightKey = Self.gateKey(item)
        if !isHighlightingItself,
           keyboardNavigation.highlighted(item: item != nil, pointer: pointer(), now: now(), mouseButtonDown: mouseButtonDown()) {
            keysMovedHighlight()
        }
        guard answerGate.isArmed else { return }
        answerGate.highlighted(Self.gateKey(item), pointer: pointer(), now: now(), mouseButtonDown: mouseButtonDown())
    }

    /// The keys moved the highlight in the open menu: the plain pause item shows under the icon row, so the arrow keys
    /// reach it and Return chooses it (not while the plain items show already), and a drawn card's answers become standard
    /// rows (`showCardAnswersAsRows`, ofs-a69). On the run loop's next turn in the common modes (which run while the menu
    /// tracks), not inside AppKit's highlighting.
    private func keysMovedHighlight() {
        RunLoop.main.perform(inModes: [.common]) { [weak self] in
            MainActor.assumeIsolated {
                guard let self, self.phase == .open, self.keyboardNavigation.isDetected else { return }
                if !self.showsPlainItems {
                    self.showsPauseItemForKeys = true
                    self.pauseItem.isHidden = false
                }
                self.showCardAnswersAsRows()
            }
        }
    }

    /// The keys are at work in the open menu (ofs-a69): the drawn card's answer items and frame line lose their views and
    /// show as standard rows, the same items, so their actions, titles, images, identifiers and accessibility stay; a
    /// separator sets Deny apart; the card's text stays where it is, its outline closed under it. The rows are shorter than
    /// the drawn answers, so everything below the text moves up under a resting pointer: the pointer guard, the answer gate
    /// and the keys' detection arm as after a swap, and what AppKit highlights under the pointer in the settling time
    /// (button up or down) takes no Return and no click. Only the highlight the keys just made counts at once, so Return
    /// on the item they chose acts. Nothing happens in the plain drawing, or when they are rows already.
    func showCardAnswersAsRows() {
        guard shownDrawing == .cards, !cardAnswersAreRows, let range = cardItemRange() else { return }
        cardAnswersAreRows = true
        isSwapping = true
        defer { isSwapping = false }
        let items = Array(menu.items[range])
        for item in items {
            if let text = item.view as? QuestionCardTextView {
                text.closesCard = true
            } else if item.view is QuestionCardAnswerView || item.view is QuestionCardFrameView {
                item.view = nil
            }
        }
        if let deny = items.firstIndex(where: Self.isDeny), deny > 0, items[deny - 1].tag == SessionMenuItems.approvalItemTag {
            menu.insertItem(SessionMenuItems.cardSeparator(), at: range.lowerBound + deny)
        }
        armAfterSwap(keysHighlight: lastHighlightKey)
    }

    /// Whether `item` is a question's Deny.
    private static func isDeny(_ item: NSMenuItem) -> Bool {
        item.tag == SessionMenuItems.approvalItemTag && item.identifier?.rawValue.hasSuffix("." + SessionApprovalRow.Choice.deny.rawValue) == true
    }

    /// Hides the pause item the keys showed, unless the plain items show anyway.
    private func hidePauseItemForKeys() {
        guard showsPauseItemForKeys else { return }
        showsPauseItemForKeys = false
        pauseItem.isHidden = !showsPlainItems
    }

    /// The key the answer gate knows `item` by: the item's object, so an item without an identifier (Show Session, End
    /// Session, Pause Agents) is told apart as well as an answer.
    static func gateKey(_ item: NSMenuItem?) -> AnyHashable? {
        item.map { AnyHashable(ObjectIdentifier($0)) }
    }

    /// Whether the action an item of the menu sends may run now (`MenuClosureAction.admits`, ofs-ly1): always while the
    /// menu is closed (the reopen fallback window's buttons), while the answer gate is not armed, and for a click on a view
    /// item (the pointer guard decided it). After a swap or a reopen, anything else only as the gate allows: what the
    /// change brought under the resting pointer takes no click and no Return meant for what was there. A press the gate
    /// holds back after AppKit closed the menu for it opens the menu again, so it is not a dead end.
    func admits(_ item: NSMenuItem?) -> Bool {
        guard phase != .closed, answerGate.isArmed, !QuestionCardAnswerView.isSendingClick else { return true }
        answerGate.sample(pointer: pointer())
        if answerGate.allows(Self.gateKey(item)) { return true }
        HostLog.host.notice("status menu: a choice came before the person could see what the menu changed to; it was ignored") // l10n-ok: log line
        if phase == .closing { reopen(.ignored) }
        return false
    }

    /// What VoiceOver is told about the card as the menu opens: "<session> asks: <question> <frame line> Answer by <time>.",
    /// then "<answer> is highlighted." when the menu highlights one of the card's answers; nil without a card.
    func cardAnnouncement() -> String? {
        guard let card = layout.card else { return nil }
        let strings = strings
        let time = { (date: Date) in MenuText.time(date, locale: self.locale, timeZone: self.timeZone) }
        var parts: [String]
        switch card {
        case .approval(let approval, let row):
            parts = [strings.asks(session: row.title, prompt: approval.prompt)]
            if let frameLine = approval.frameLine { parts.append(frameLine) }
            if let deadline = approval.deadline { parts.append(strings.answerBySentence(time(deadline))) }
        case .handoff(let handoff, let row):
            parts = [strings.waitingForTakeOver(session: row.title)]
            if let deadline = handoff.deadline { parts.append(strings.takeOverBySentence(time(deadline))) }
        }
        if let item = menu.highlightedItem, item.tag == SessionMenuItems.approvalItemTag, menu.index(of: item) >= 0 {
            parts.append(strings.highlighted(item.title))
        }
        return strings.sentences(parts)
    }

    /// Posts `text` for VoiceOver to read at once, interrupting what it is saying.
    static func postAnnouncement(_ text: String) {
        guard let app = NSApp else { return }
        NSAccessibility.post(element: app, notification: .announcementRequested, userInfo: [
            .announcement: text, .priority: NSAccessibilityPriorityLevel.high.rawValue,
        ])
    }

    /// What choosing the pause item does: `HostShell` points it at the app's pause, with the state the item's title
    /// named (true for Pause Agents, false for Resume Agents). Unset, the item does nothing.
    public var onSetPaused: (@MainActor (Bool) -> Void)? {
        get { setPaused }
        set { setPaused = newValue }
    }

    /// Shows whether every session is paused: the pause item and the row's button read Resume Agents while they are, else
    /// Pause Agents, and the empty menu says so (with the light off). The same state leaves the menu alone, so an open
    /// menu does not flicker at the once-a-second refresh.
    public func showPaused(_ paused: Bool) {
        guard paused != showsPaused else { return }
        showsPaused = paused
        describePauseItem()
        // The empty menu's words and drawing follow the pause; a menu with sessions changes only the row.
        if layout.rows.isEmpty, sessionRows != nil { rebuild() }
    }

    /// The pause item's title, image, VoiceOver label and tooltip for the state shown, the row's button and note, and the
    /// row's name for VoiceOver.
    private func describePauseItem() {
        let strings = strings
        let title = showsPaused ? strings.resume : strings.pause
        pauseItem.title = title
        pauseItem.image = SessionMenuItems.symbol(showsPaused ? "play.circle" : "pause.circle")
        pauseItem.setAccessibilityLabel(title)
        pauseItem.toolTip = showsPaused ? strings.resumeToolTip : strings.pauseToolTip
        rowItem.title = showsPaused ? strings.iconRowPaused : strings.iconRow
        actionRow.showPaused(showsPaused, pause: .pause(strings), resume: .resume(strings), showsNote: !layout.rows.isEmpty)
    }

    /// What Show Session does (ofs-ml8.3), and a Recent Sessions row and the handoff card's answer: `HostShell` points it at
    /// the app's reveal, with the row's Claude session id. Unset, the rows have no Show Session. Setting it rebuilds the
    /// session part, so the items carry it at once.
    public var onRevealSession: (@MainActor (String) -> Void)? {
        get { revealSession }
        set {
            revealSession = newValue
            rebuild()
        }
    }

    /// What choosing a read-only session's Turn Off Read-Only does (ofs-5uz.32): `HostShell` points it at the app's turn-off,
    /// with the row's Claude session id. Unset, read-only rows have no such item. Setting it rebuilds the session part.
    public var onTurnOffReadOnly: (@MainActor (String) -> Void)? {
        get { turnOffReadOnly }
        set {
            turnOffReadOnly = newValue
            rebuild()
        }
    }

    /// What choosing a session's saved-logins item does (ofs-ml8.9): `HostShell` points it at the app's write of the
    /// profile's `savedLogins` setting, with the profile and the new state (true: its future browsers keep saved logins).
    /// Unset, rows have no such item. Setting it rebuilds the session part.
    public var onSetProfileKeepsSavedLogins: (@MainActor (SessionProfileLogins, Bool) -> Void)? {
        get { setProfileKeepsSavedLogins }
        set {
            setProfileKeepsSavedLogins = newValue
            rebuild()
        }
    }

    /// What choosing an item of a detached session's Keep submenu does: `HostShell` points it at the app's keep of that
    /// session, with its Claude session id and the choice. Unset, rows have no Keep item. Setting it rebuilds the session part.
    public var onKeepSession: (@MainActor (String, SessionKeepChoice) -> Void)? {
        get { keepSession }
        set {
            keepSession = newValue
            rebuild()
        }
    }

    /// What choosing a session's End Session, or End All Recent Sessions, does (ofs-ml8.9): `HostShell` points it at the
    /// app's end of that session, with its Claude session id. Unset, rows have no End Session item. Setting it rebuilds
    /// the session part.
    public var onEndSession: (@MainActor (String) -> Void)? {
        get { endSession }
        set {
            endSession = newValue
            rebuild()
        }
    }

    /// What choosing a session's Unload Now does (ofs-3jg.10): `HostShell` points it at the app's unload of that session, with
    /// its Claude session id. Unset, rows have no Unload Now item. Setting it rebuilds the session part.
    public var onUnloadNow: (@MainActor (String) -> Void)? {
        get { unloadNow }
        set {
            unloadNow = newValue
            rebuild()
        }
    }

    /// What choosing an answer to a question does (ofs-ml8.8): `HostShell` points it at the app's approvals, with the
    /// question's id and the choice. Unset, the answers are dimmed. Setting it rebuilds the session part.
    public var onAnswerApproval: (@MainActor (Int, SessionApprovalRow.Choice) -> Void)? {
        get { answerApproval }
        set {
            answerApproval = newValue
            rebuild()
        }
    }

    /// What choosing Show Full Question…, or the card's "?", does (ofs-gft): `HostShell` points it at the person's question
    /// window, with what the window shows. Unset, a cut question has the item dimmed. Setting it rebuilds the session part.
    public var onShowQuestion: (@MainActor (QuestionWindowContent) -> Void)? {
        get { showQuestion }
        set {
            showQuestion = newValue
            rebuild()
        }
    }

    /// How a person's press on Settings… or Quit Offstage opens the person-initiated span (ofs-87b): `HostShell` points it
    /// at `PersonWindowCoordinator.beginPersonAction()`. It covers the icon row's buttons (a click and VoiceOver's
    /// press) and the plain items.
    var beginPersonAction: PersonActionBegin? {
        get { actionRow.beginPersonAction }
        set {
            actionRow.beginPersonAction = newValue
            settingsAction.beginPersonAction = newValue
            quitAction.beginPersonAction = newValue
        }
    }

    /// What choosing Settings… does: `HostShell` points it at `PersonWindowCoordinator.showSettings()`.
    public var onSettings: (@MainActor () -> Void)? {
        get { settingsAction.body }
        set { settingsAction.body = newValue }
    }

    /// What choosing Quit Offstage does (the icon row's ✕, ⌘Q while the menu is open, the fallback window's Quit):
    /// `HostShell` points it at `PersonWindowCoordinator.requestQuit()`, which warns first while sessions are connected
    /// and otherwise asks AppKit to terminate at once. Unset, Quit does nothing.
    public var onQuit: (@MainActor () -> Void)? {
        get { quitAction.body }
        set { quitAction.body = newValue }
    }

    /// The session rows the menu holds now, in the menu's order (the top level, More Sessions, Recent Sessions), their
    /// titles as the menu shows them (`SessionMenuRow.distinguished`); empty before the first `showSessions`.
    public var shownSessionRows: [SessionMenuRow] { sessionRows == nil ? [] : layout.allRows }

    /// Replaces the session part of the menu. Rows and a focus equal to the ones showing leave the menu alone, so a menu
    /// the person has open does not flicker once a second; while the menu is open, new ones wait for it to close, and only
    /// dim what ended. `focus` is what a notification's click brought to the front: its question is the card.
    public func showSessions(_ rows: [SessionMenuRow], focus: StatusMenuFocus? = nil) {
        guard rows != sessionRows || focus != self.focus else { return }
        sessionRows = rows
        self.focus = focus
        rebuild()
    }

    /// Builds the session part again, or, while the menu is open, holds the change for its closing and dims what ended.
    private func rebuild() {
        if phase == .closed { build() } else { holdWhileOpen() }
    }

    /// The menu is open and something changed: the items stay where they are until it closes. Answers whose question (or
    /// handoff) the rows no longer hold are dimmed, in the card and in the submenus, and the card's text says its wait
    /// ended; VoiceOver is told so. The header's count stays as it is, with the card it sits above: only the person's own
    /// answer changes it.
    private func holdWhileOpen() {
        holdsChanges = true
        let isLive = liveness()
        dimEndedAnswers(in: menu.items, isLive: isLive)
        guard !cardEnded, let card = layout.card else { return }
        let strings = strings
        let note: String, prompt: String
        switch card {
        case .approval(let approval, _):
            // The person's own answer is not its ending by itself: the swap takes the card away.
            guard !isLive(.approval(approval.id)), !answeredWhileOpen.contains(approval.id) else { return }
            (note, prompt) = (strings.questionEnded, approval.prompt)
        case .handoff(_, let row):
            // A handoff is followed by its Claude session; one without an id cannot be, and is left as it is.
            guard let session = row.claudeSessionID, !isLive(.handoff(session)) else { return }
            (note, prompt) = (strings.handoffEnded, strings.handoffPrompt)
        }
        guard let text = menu.items.first(where: { $0.tag == SessionMenuItems.questionTextTag }) else { return }
        cardEnded = true
        SessionMenuItems.showEnded(text, note: note, strings: strings)
        if voiceOver.isRunning { announce(strings.ended(note: note, session: card.row.title, prompt: prompt)) }
    }

    /// Whether a wait the menu shows is still live in the rows the shell gave last.
    private func liveness() -> (SessionMenuItems.Wait) -> Bool {
        let rows = sessionRows ?? []
        let questions = Set(rows.flatMap(\.approvals).map(\.id))
        let handoffs = Set(rows.filter { $0.handoff != nil }.compactMap(\.claudeSessionID))
        return { wait in
            switch wait {
            case .approval(let id): questions.contains(id)
            case .handoff(let session): handoffs.contains(session)
            }
        }
    }

    /// Dims, in `items` and their submenus, the answers whose wait ended by itself; the person's own answers are left to
    /// the swap.
    private func dimEndedAnswers(in items: [NSMenuItem], isLive: (SessionMenuItems.Wait) -> Bool) {
        var pending = items
        while let item = pending.popLast() {
            pending += item.submenu?.items ?? []
            guard item.tag == SessionMenuItems.approvalItemTag, item.isEnabled, let wait = SessionMenuItems.wait(of: item.identifier),
                  !isLive(wait) else { continue }
            if case .approval(let id) = wait, answeredWhileOpen.contains(id) { continue }
            item.isEnabled = false
            item.view?.needsDisplay = true
        }
    }

    /// Builds the session part again from the rows, the focus, the handlers and the drawing now, the card's answers
    /// starting as `start` says.
    private func build(start: AnswerStart = .drawn) {
        buildGeneration += 1
        holdsChanges = false
        cardEnded = false
        animator.stop()
        answeredWhileOpen = []
        answerMayClose = nil
        let rows = sessionRows ?? []
        let index = menu.index(of: pauseSeparator)
        for item in menu.items.prefix(max(index, 0)) { menu.removeItem(item) }
        // The items call through the menu, so a handler set later reaches items built before it.
        var handlers = SessionMenuHandlers()
        if revealSession != nil { handlers.choose = { [weak self] id in self?.revealSession?(id) } }
        if turnOffReadOnly != nil { handlers.turnOffReadOnly = { [weak self] id in self?.turnOffReadOnly?(id) } }
        if setProfileKeepsSavedLogins != nil {
            handlers.setProfileKeepsSavedLogins = { [weak self] logins, keeps in self?.setProfileKeepsSavedLogins?(logins, keeps) }
        }
        if endSession != nil { handlers.endSession = { [weak self] id in self?.endSession?(id) } }
        if unloadNow != nil { handlers.unloadNow = { [weak self] id in self?.unloadNow?(id) } }
        if keepSession != nil { handlers.keepSession = { [weak self] id, choice in self?.keepSession?(id, choice) } }
        if answerApproval != nil { handlers.answer = { [weak self] id, choice in self?.personAnswered(id, choice) } }
        if showQuestion != nil { handlers.showQuestion = { [weak self] id in self?.showFullQuestion(id) } }
        shownDrawing = chosenDrawing
        builtStart = start
        cardAnswersAreRows = shownDrawing == .cards && start == .keys
        layout = StatusMenuLayout(rows: rows, focus: focus)
        waitingSessions = layout.waitingSessions
        let style = SessionMenuStyle(drawing: shownDrawing, locale: locale, timeZone: timeZone, home: home, pointerGuard: pointerGuard,
                                     localizer: localizer, paused: showsPaused, answersAsRows: start == .keys,
                                     keepsAnswersLow: start == .notification)
        builtHandlers = handlers
        builtStyle = style
        for (offset, item) in SessionMenuItems.items(for: layout, handlers: handlers, style: style).enumerated() {
            menu.insertItem(item, at: offset)
            followHighlights(in: item)
            admitThroughGate(item)
        }
        // "Agents paused" shows in the row only while sessions are listed; the empty menu says it itself.
        actionRow.showPaused(showsPaused, pause: .pause(strings), resume: .resume(strings), showsNote: !layout.rows.isEmpty)
    }

    /// Sets the submenu follower as the delegate of `item`'s submenu and of the submenus inside it (More Sessions' rows).
    private func followHighlights(in item: NSMenuItem) {
        guard let submenu = item.submenu else { return }
        submenu.delegate = submenuFollower
        submenu.items.forEach(followHighlights(in:))
    }

    /// Puts the action of `item`, and of every item in its submenus, behind `admits` (ofs-ly1): an answer, Show Session,
    /// Turn Off Read-Only, the saved-logins switch, End Session, a Recent Sessions row, End All Recent Sessions.
    private func admitThroughGate(_ item: NSMenuItem) {
        var pending = [item]
        while let item = pending.popLast() {
            pending += item.submenu?.items ?? []
            (item.target as? MenuClosureAction)?.admits = { [weak self] sender in self?.admits(sender) ?? true }
        }
    }

    // MARK: The full question (ofs-gft)

    /// The person chose Show Full Question…, or the card's "?", for question `id`: the window is asked for with the
    /// question as the rows the shell gave last hold it (else as the menu was built with it), and its session's row.
    private func showFullQuestion(_ id: Int) {
        guard let showQuestion else { return }
        let rows = (sessionRows ?? []) + layout.allRows
        for row in rows {
            guard let approval = row.approvals.first(where: { $0.id == id }) else { continue }
            showQuestion(QuestionWindowContent(approval: approval, row: row, home: home, locale: locale, timeZone: timeZone))
            return
        }
        if case .approval(let approval, let row)? = layout.card, approval.id == id {
            showQuestion(QuestionWindowContent(approval: approval, row: row, home: home, locale: locale, timeZone: timeZone))
        }
    }

    /// The person answered question `id` in its question window (ofs-gft). An open menu follows it as it follows its own
    /// answer: its card gives way to the next, its submenu loses it, the header counts again. A closed menu is built
    /// afresh from the rows the shell gives next.
    public func answeredInWindow(_ id: Int, choice: SessionApprovalRow.Choice) {
        guard phase == .open, !answeredWhileOpen.contains(id) else { return }
        answeredWhileOpen.insert(id)
        follow(answered: id, choice: choice, origin: layout.card?.approvalID == id ? .card : .submenu)
    }

    // MARK: Following the person's answer (ofs-ly1)

    /// What VoiceOver hears for the person's answer, when nothing waits any more, and when a press the answer gate held
    /// back closed the menu (in the person's language).
    static func choseNote(_ choice: SessionApprovalRow.Choice) -> String { MenuStrings().chose(choice.title) }
    static var nothingWaitingNote: String { MenuStrings().nothingWaiting }
    static var ignoredNote: String { MenuStrings().ignored }

    /// The person chose answer `choice` to question `id` in the menu, as far as `admits` let it through. With the menu open
    /// (a click on an answer's view, or AppKit sending it without closing the menu) the answer runs and the menu follows it
    /// in place; after AppKit closed the menu to send it, it runs and the menu opens again; with the menu closed (the
    /// reopen fallback window's button) it only runs.
    private func personAnswered(_ id: Int, _ choice: SessionApprovalRow.Choice) {
        guard let answerApproval else { return }
        let byClick = QuestionCardAnswerView.isSendingClick
        let origin: StatusMenuSwap.Origin = layout.card?.approvalID == id ? .card : .submenu
        switch phase {
        case .open:
            guard !answeredWhileOpen.contains(id) else { return }
            answeredWhileOpen.insert(id)
            if !byClick {
                let answer = ClosedAnswer(choice: choice, origin: origin)
                answerMayClose = answer
                RunLoop.main.perform(inModes: [.common]) { [weak self] in
                    MainActor.assumeIsolated { self?.answerMayClose = nil }
                }
            }
            answerApproval(id, choice)
            follow(answered: id, choice: choice, origin: origin)
        case .closing:
            // The refresh the answer brings is not its question ending by itself (the closing build clears the mark).
            answeredWhileOpen.insert(id)
            answerApproval(id, choice)
            reopen(.answer(ClosedAnswer(choice: choice, origin: origin)))
        case .closed:
            answerApproval(id, choice)
        }
    }

    /// The menu closed for an answer, or for a press the answer gate held back: it opens again on the run loop's next
    /// turn, after what changed was built. An answer's reason is kept over a held-back press's.
    private func reopen(_ reason: Reopen) {
        guard let reopen = onReopenAfterAnswer else { return }
        // An answer Return chose on a standard row: the keys are at work, so the next card's answers are rows too.
        if case .answer = reason, cardAnswersAreRows { reopenWithRows = true }
        if case .answer? = reopening, case .ignored = reason {} else { reopening = reason }
        RunLoop.main.perform(inModes: [.default, .modalPanel]) { [weak self] in
            MainActor.assumeIsolated {
                guard let self, self.phase != .open, self.reopening != nil else { return }
                reopen { [weak self] opened in
                    // Not opened (the icon is not in the menu bar, or it missed the deadline): the person's next opening,
                    // maybe minutes later, is their own, with no gate and nothing said about an answer.
                    guard !opened, let self, self.phase != .open else { return }
                    self.reopening = nil
                }
            }
        }
    }

    /// The motion of a swap now: none in the plain drawing, a cross-fade under Reduce Motion, else the drop.
    var swapMotion: MenuCardMotion {
        shownDrawing == .plain ? .none : (reducesMotion() ? .fade : .drop)
    }

    /// The person answered question `id` in the open menu: its submenu loses it, and a card that showed it drops away for
    /// the next. Nothing the answer's own event is still being handled for is removed from the menu before that handling
    /// is over (`afterThisTurn`); with the drop or the fade, the card's items go once it has run.
    private func follow(answered id: Int, choice: SessionApprovalRow.Choice, origin: StatusMenuSwap.Origin) {
        // The answer changed the rows: the menu is built afresh once it closes, even if it closes before a change below.
        holdsChanges = true
        armAfterSwap()
        updateWaitingCount()
        if let session = session(holding: id) { afterThisTurn { $0.refillSubmenu(of: session) } }
        guard origin == .card else {
            lastSwap = StatusMenuSwap(route: .inPlace, origin: .submenu, next: .unchanged, motion: .none, waitingSessions: waitingSessions)
            if voiceOver.isRunning { announce(strings.chose(strings.title(choice))) }
            return
        }
        let motion = swapMotion
        let views = cardViews()
        guard motion != .none, !views.isEmpty else {
            afterThisTurn { $0.replaceCard(after: choice, motion: .none) }
            return
        }
        animator.run(duration: Self.leaveDuration, step: { progress in
            for view in views { view.transition = .leaving(progress, motion: motion) }
        }, done: { [weak self] in
            self?.replaceCard(after: choice, motion: motion)
        })
    }

    /// Runs `change` on the run loop's next turn in the common modes (which run while the menu tracks), while the menu is
    /// still open and was not built afresh meanwhile. The person's answer arrives inside the handling of its own event (a
    /// view's mouse-up, AppKit's press of a standard item); removing the clicked item from the menu there could free the
    /// item and its view while AppKit still dispatches that event to them.
    private func afterThisTurn(_ change: @escaping @MainActor (StatusMenu) -> Void) {
        let generation = buildGeneration
        RunLoop.main.perform(inModes: [.common]) { [weak self] in
            MainActor.assumeIsolated {
                guard let self, self.buildGeneration == generation, self.phase == .open else { return }
                change(self)
            }
        }
    }

    /// Arms the pointer guard and the answer gate again: what lies under the pointer changed, and what AppKit highlights
    /// there next is not the keys. `keysHighlight` is the item the keys highlighted just before, which the gate lets act.
    private func armAfterSwap(keysHighlight: AnyHashable? = nil) {
        pointerGuard.rearm()
        armGate(highlighted: keysHighlight)
        keyboardNavigation.itemsChanged(pointer: pointer(), now: now())
        onSwap?()
    }

    /// Arms the answer gate from where the pointer is now, with `highlighted` counting as the person's until the next
    /// highlight. Not while VoiceOver, Switch Control, Voice Control or Full Keyboard Access is on: their presses reach an
    /// item through its accessibility element, with no pointer move and maybe no highlight the gate could see, so it would
    /// hold back every one (the menu is plain then, and every answer opens it again).
    private func armGate(highlighted: AnyHashable? = nil) {
        if voiceOver.isRunning || showsPlainItems || !assistiveTechnology.running.isEmpty {
            answerGate.disarm()
        } else {
            answerGate.arm(pointer: pointer(), now: now(), highlighted: highlighted)
        }
    }

    /// The index range of the card's items in the menu: after the Waiting for You header, up to the separator after them.
    private func cardItemRange() -> Range<Int>? {
        guard let header = menu.items.firstIndex(where: { $0.tag == SessionMenuItems.waitingHeaderTag }) else { return nil }
        let end = menu.items[(header + 1)...].firstIndex { $0.isSeparatorItem && $0.tag != SessionMenuItems.cardSeparatorTag }
            ?? menu.items.count
        return (header + 1)..<end
    }

    /// The views of the card's items that draw through a swap.
    private func cardViews() -> [any CardTransitionDrawing] {
        guard let range = cardItemRange() else { return [] }
        return menu.items[range].compactMap { $0.view as? any CardTransitionDrawing }
    }

    /// The rows the shell gave last, less the questions the person answered in the open menu, laid out as a build would:
    /// where the next card comes from, and what the header counts. The card's slot changes anyway for the person's answer,
    /// so a question or a handoff that began while the menu was open can take it, and counts.
    private func remainingLayout() -> StatusMenuLayout {
        let rows = (sessionRows ?? []).map { row in
            var row = row
            row.approvals.removeAll { answeredWhileOpen.contains($0.id) }
            return row
        }
        return StatusMenuLayout(rows: rows, focus: focus)
    }

    /// Shows, on the Waiting for You header, how many sessions still wait on a decision after the person's answer.
    private func updateWaitingCount() {
        guard layout.card != nil else { return }
        waitingSessions = remainingLayout().waitingSessions
        if let header = menu.items.first(where: { $0.tag == SessionMenuItems.waitingHeaderTag }) {
            SessionMenuItems.showWaitingCount(waitingSessions, on: header, strings: strings)
        }
    }

    /// The answered card's items go; the next waiting question or handoff takes their place, coming in with `motion`, or,
    /// with none left, the Waiting for You section goes.
    private func replaceCard(after choice: SessionApprovalRow.Choice, motion: MenuCardMotion) {
        guard phase == .open, let range = cardItemRange() else { return }
        isSwapping = true
        defer { isSwapping = false }
        let remaining = remainingLayout()
        let next = remaining.card
        for item in menu.items[range].reversed() { menu.removeItem(item) }
        layout.card = next
        cardEnded = false
        var entering: [any CardTransitionDrawing] = []
        if let next {
            var style = builtStyle
            style.answersAsRows = cardAnswersAreRows
            style.keepsAnswersLow = false
            let items = SessionMenuItems.cardItems(next, handlers: builtHandlers, style: style)
            entering = items.compactMap { $0.view as? any CardTransitionDrawing }
            if motion != .none { for view in entering { view.transition = .entering(0, motion: motion) } }
            for (offset, item) in items.enumerated() {
                menu.insertItem(item, at: range.lowerBound + offset)
                admitThroughGate(item)
            }
            if let session = next.row.claudeSessionID { refillSubmenu(of: session) }
            updateWaitingCount()
        } else {
            waitingSessions = remaining.waitingSessions
            let header = range.lowerBound - 1
            // The header, and the separator that closed the section.
            if menu.items.indices.contains(header + 1), menu.items[header + 1].isSeparatorItem { menu.removeItem(at: header + 1) }
            if menu.items.indices.contains(header) { menu.removeItem(at: header) }
        }
        armAfterSwap()
        lastSwap = StatusMenuSwap(route: .inPlace, origin: .card, next: Self.next(of: next), motion: next == nil ? .none : motion,
                                  waitingSessions: waitingSessions)
        if voiceOver.isRunning {
            let strings = strings
            announce(strings.sentences(strings.chose(strings.title(choice)), cardAnnouncement() ?? strings.nothingWaiting))
        }
        guard motion != .none, !entering.isEmpty else { return }
        animator.run(duration: Self.enterDuration, step: { progress in
            for view in entering { view.transition = .entering(progress, motion: motion) }
        }, done: {
            for view in entering { view.transition = .identity }
        })
    }

    /// What took the card's place, for the swap's record.
    private static func next(of card: StatusMenuLayout.Card?) -> StatusMenuSwap.Next {
        switch card {
        case .approval?: .question
        case .handoff?: .handoff
        case nil: .none
        }
    }

    /// The Claude session whose row in the menu holds question `id`.
    private func session(holding id: Int) -> String? {
        (layout.rows + layout.foldedRows).first { $0.approvals.contains { $0.id == id } }?.claudeSessionID
    }

    /// Fills the submenu of `session`'s row again in place (an open one stays open), without the questions the person
    /// answered in the open menu or the card's; an answer whose wait ended by itself stays, dimmed. The row is the one the
    /// menu was built with: a question that began while the menu was open is not added (it can only be the card).
    private func refillSubmenu(of session: String) {
        guard let row = (layout.rows + layout.foldedRows).first(where: { $0.claudeSessionID == session }),
              let submenu = rowItem(of: session)?.submenu else { return }
        isSwapping = true
        defer { isSwapping = false }
        submenu.removeAllItems()
        var cardHasHandoff = false
        if case .handoff(_, let cardRow)? = layout.card, cardRow.claudeSessionID == session { cardHasHandoff = true }
        SessionMenuItems.fillSessionSubmenu(submenu, for: row, cardApprovalID: layout.card?.approvalID, cardHasHandoff: cardHasHandoff,
                                            handlers: builtHandlers, style: builtStyle, hiding: answeredWhileOpen)
        submenu.items.forEach(admitThroughGate)
        dimEndedAnswers(in: submenu.items, isLive: liveness())
    }

    /// The row item of `session`, at the top level or in More Sessions.
    private func rowItem(of session: String) -> NSMenuItem? {
        let more = menu.items.first { $0.tag == SessionMenuItems.moreSessionsTag }?.submenu?.items ?? []
        return (menu.items + more).first { $0.tag == SessionMenuItems.sessionRowTag && ($0.representedObject as? String) == session }
    }

    /// Highlights the item with `identifier` in the open menu through `highlighter` (ofs-4hx: a question's Allow item, or
    /// a handoff's Show Session, on the card, when a click on its notification opened the menu). False, highlighting
    /// nothing, when the menu has no such item or it is hidden or dimmed, or when `highlighter` could not (the private
    /// highlighting is missing): the card and the session's row, which come first, are then all the menu does for the
    /// click.
    @discardableResult
    func highlightItem(_ identifier: NSUserInterfaceItemIdentifier, using highlighter: (NSMenuItem, NSMenu) -> Bool) -> Bool {
        guard let item = menu.items.first(where: { $0.identifier == identifier }), !item.isHidden, item.isEnabled else { return false }
        // AppKit tells the delegate of this highlight as it would of the keys'; it is not the person's.
        isHighlightingItself = true
        defer { isHighlightingItself = false }
        return highlighter(item, menu)
    }

    /// The identifier of the item the open menu highlights now (`NSMenu.highlightedItem`), nil when none is: whether a
    /// highlight took (ofs-4hx), and whether it is still there (ofs-g0q). An item without an identifier (a session's row)
    /// reads as `unnamedHighlight`, so the keys moving the highlight onto it never look like no highlight at all.
    var highlightedIdentifier: NSUserInterfaceItemIdentifier? {
        guard let item = menu.highlightedItem else { return nil }
        return item.identifier ?? Self.unnamedHighlight
    }

    /// What `highlightedIdentifier` says for a highlighted item that has no identifier.
    static let unnamedHighlight = NSUserInterfaceItemIdentifier("offstage.menu.unnamed-item")

    /// Titles of the card's items, its question and its answers (ofs-ml8.8), in order.
    var approvalTitles: [String] {
        menu.items.filter { $0.tag == SessionMenuItems.approvalItemTag || $0.tag == SessionMenuItems.questionTextTag }.map(\.title)
    }

    /// Titles of the top-level items; separators appear as "-", the icon row by its item's title ("Pause, Settings and
    /// Quit", or "Resume, Settings and Quit" while paused; `StatusMenuActionRow.itemTitle` is the first), and the hidden
    /// items by their titles.
    var titles: [String] { menu.items.map { $0.isSeparatorItem ? "-" : $0.title } }

    /// Titles of the attached sessions' rows, in order, More Sessions' included; the empty menu's title ("No sessions", or
    /// "Agents are paused") when there are none.
    var sessionTitles: [String] {
        let rows = menu.items.flatMap { item -> [NSMenuItem] in
            if item.tag == SessionMenuItems.sessionRowTag { return [item] }
            if item.tag == SessionMenuItems.moreSessionsTag { return item.submenu?.items ?? [] }
            if item.tag == SessionMenuItems.emptyItemTag { return [item] }
            return []
        }
        return rows.map(\.title)
    }

    /// The empty menu's item, drawn or plain (ofs-xjx); nil while sessions are listed.
    var emptyItem: NSMenuItem? { menu.items.first { $0.tag == SessionMenuItems.emptyItemTag } }

    /// The submenu of the session row titled `title` (at the top level or in More Sessions), for the tests.
    func submenu(ofRow title: String) -> NSMenu? {
        let rows = menu.items + (menu.items.first { $0.tag == SessionMenuItems.moreSessionsTag }?.submenu?.items ?? [])
        return rows.first { $0.tag == SessionMenuItems.sessionRowTag && $0.title == title }?.submenu
    }
}

/// The delegate of the sessions' submenus (ofs-ly1): it only tells the status menu which item a submenu is about to
/// highlight, for the answer gate. The status menu's own opening and closing are followed elsewhere (`MenuOpenTracker`).
@MainActor
final class SubmenuHighlightFollower: NSObject, NSMenuDelegate {
    var onWillHighlight: (@MainActor (NSMenuItem?) -> Void)?

    func menu(_ menu: NSMenu, willHighlight item: NSMenuItem?) {
        onWillHighlight?(item)
    }
}

/// Runs a closure when a menu item or a control sends its action. The closure is set after the menu is built. (Not
/// `perform(_:)`, which is NSObject's `performSelector:`; see `MenuItemAction`.)
@MainActor
final class MenuClosureAction: NSObject {
    var body: (@MainActor () -> Void)?
    /// Opens the person-initiated span around the action (ofs-87b): choosing the item by any route, the plain items
    /// VoiceOver shows included, enters the span first.
    var beginPersonAction: PersonActionBegin?
    /// Whether the action may run now for the item that sends it (the status menu's answer gate, ofs-ly1); nil always
    /// runs it. A held-back action runs nothing and opens no span.
    var admits: (@MainActor (NSMenuItem?) -> Bool)?

    @objc(runClosureAction:) func runClosureAction(_ sender: Any?) {
        if let admits, !admits(sender as? NSMenuItem) { return }
        let end = beginPersonAction?()
        body?()
        end?()
    }
}

/// One item of a menu as a person sees it: what the reopen fallback window shows for it, and how a test compares the
/// window with the menu (ofs-ml8.18).
///
/// An item drawn by a view of its own has an entry when it has a title and an action (a card's answer, ofs-l9d) or is a
/// question's text (the card's question and frame line): the window shows its title, subtitle and action, not the view.
/// Any other view item (the icon row) has none: the window cannot copy a view, and the row's buttons send the actions of
/// the hidden items after it, which do have entries. A hidden item is kept, so the window shows Settings… and Quit
/// Offstage as labeled buttons (ofs-ml8.29).
public struct StatusMenuEntry: Sendable, Equatable {
    public enum Kind: String, Sendable, Equatable {
        case separator
        /// An item with no action and no submenu: a section header, a question's text, the empty menu's words.
        case text
        /// An item that does something when chosen (an answer; Pause Agents, Settings… and Quit Offstage, hidden in the
        /// menu behind the icon row).
        case action
        /// An item that opens a submenu: a session's row, More Sessions, an offer, Recent Sessions (ofs-l9d).
        case submenu
    }

    /// A check mark, a dash or nothing, as `NSMenuItem.state`.
    public enum Mark: String, Sendable, Equatable {
        case none, on, mixed
    }

    public var kind: Kind
    public var title: String
    public var subtitle: String?
    public var badge: String?
    public var toolTip: String?
    public var isEnabled: Bool
    public var mark: Mark
    /// The submenu's items, for `.submenu`.
    public var children: [StatusMenuEntry]

    public init(
        kind: Kind, title: String, subtitle: String? = nil, badge: String? = nil, toolTip: String? = nil,
        isEnabled: Bool = true, mark: Mark = .none, children: [StatusMenuEntry] = []
    ) {
        self.kind = kind
        self.title = title
        self.subtitle = subtitle
        self.badge = badge
        self.toolTip = toolTip
        self.isEnabled = isEnabled
        self.mark = mark
        self.children = children
    }

    /// The entries of the items of `menu` that `mirroredItems(of:)` keeps, in order, submenus included.
    @MainActor
    public static func entries(of menu: NSMenu) -> [StatusMenuEntry] {
        mirroredItems(of: menu).map(entry(for:))
    }

    /// The items of `menu` that have an entry: every item but those drawn by a view of their own that neither have a
    /// title and an action nor are a question's text or the empty menu's words.
    @MainActor
    static func mirroredItems(of menu: NSMenu) -> [NSMenuItem] {
        menu.items.filter { item in
            item.view == nil || (!item.title.isEmpty && item.action != nil) || item.tag == SessionMenuItems.questionTextTag
                || item.tag == SessionMenuItems.emptyItemTag
        }
    }

    /// A copy of `item` for the fallback window's pull-downs, its submenu's items copied too, with no view: a menu item's
    /// own copy archives its view, which the card's views do not support, and a pull-down draws its items as standard rows.
    @MainActor
    static func viewlessCopy(of item: NSMenuItem) -> NSMenuItem {
        if item.isSeparatorItem { return .separator() }
        let copy = NSMenuItem(title: item.title, action: item.action, keyEquivalent: item.keyEquivalent)
        copy.keyEquivalentModifierMask = item.keyEquivalentModifierMask
        copy.target = item.target
        copy.isEnabled = item.isEnabled
        copy.state = item.state
        copy.image = item.image
        copy.subtitle = item.subtitle
        copy.toolTip = item.toolTip
        copy.identifier = item.identifier
        copy.tag = item.tag
        // It keeps the closure an action runs alive, as the item's does.
        copy.representedObject = item.representedObject
        if let label = item.accessibilityLabel() { copy.setAccessibilityLabel(label) }
        if let help = item.accessibilityHelp() { copy.setAccessibilityHelp(help) }
        if let labels = item.accessibilityUserInputLabels() { copy.setAccessibilityUserInputLabels(labels) }
        if let submenu = item.submenu {
            let menu = NSMenu(title: submenu.title)
            menu.autoenablesItems = submenu.autoenablesItems
            for child in submenu.items { menu.addItem(viewlessCopy(of: child)) }
            copy.submenu = menu
        }
        return copy
    }

    @MainActor
    static func entry(for item: NSMenuItem) -> StatusMenuEntry {
        if item.isSeparatorItem { return StatusMenuEntry(kind: .separator, title: "") }
        let kind: Kind = item.submenu != nil ? .submenu : (item.action != nil ? .action : .text)
        let mark: Mark = switch item.state {
        case .on: .on
        case .mixed: .mixed
        default: .none
        }
        let subtitle = item.subtitle.flatMap { $0.isEmpty ? nil : $0 }
        return StatusMenuEntry(
            kind: kind, title: item.title, subtitle: subtitle, badge: item.badge?.stringValue, toolTip: item.toolTip,
            isEnabled: item.isEnabled, mark: mark, children: item.submenu.map(entries(of:)) ?? [])
    }
}
