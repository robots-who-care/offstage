import Foundation

/// Every person-facing string of the status menu (docs/architecture.md, "Localization"): the items, their tooltips, what
/// VoiceOver reads and announces, the rows' state words and lines. Keys are stable names in the `Menu` table
/// (`Resources/<language>.lproj/Menu.strings`, counted phrases in `Menu.stringsdict`), each call with a comment for the
/// translator. The menu takes a `Localizer` (the person's language by default), so a test can lay it out in another.
///
/// Dates and times are formatted before they reach these strings (`MenuText.time`, in the menu's locale). No line is
/// assembled from pieces: a string with a placeholder holds the whole line, and the few places that put two parts side
/// by side (a row's state and its tab title, two sentences VoiceOver reads in a row) do it through a string of their own,
/// so a language can change the order and the punctuation.
struct MenuStrings {
    static let table = "Menu" // l10n-ok: the table name
    let localizer: Localizer

    init(_ localizer: Localizer = .standard) {
        self.localizer = localizer
    }

    private func string(_ key: String, _ comment: StaticString) -> String {
        localizer.string(key, table: Self.table, comment: comment)
    }

    private func format(_ key: String, _ comment: StaticString, _ arguments: any CVarArg...) -> String {
        String(format: localizer.string(key, table: Self.table, comment: comment), locale: localizer.locale, arguments: arguments)
    }

    private func plural(_ key: String, count: Int, _ comment: StaticString) -> String {
        localizer.plural(key, count: count, table: Self.table, comment: comment)
    }

    // MARK: Joining parts

    /// Two parts of one line side by side, with a middle dot: a row's state and its tab title, a session and when its
    /// question gives up.
    func join(_ first: String, _ second: String) -> String {
        format("menu.join", "Two parts of one menu line side by side, separated by a middle dot (for example a session's state and its tab title). %1$@ is the first part, %2$@ the second.", first, second)
    }

    /// `parts` side by side (`join`), in order; nil when there are none.
    func joined(_ parts: [String]) -> String? {
        guard var line = parts.first else { return nil }
        for part in parts.dropFirst() { line = join(line, part) }
        return line
    }

    /// Two phrases VoiceOver reads as one label, as separate phrases (a question's session, the question, its detail).
    func phrases(_ first: String, _ second: String) -> String {
        format("menu.accessibility.phrases", "Two phrases of one VoiceOver label, read one after the other with a short pause. %1$@ is the first phrase, %2$@ the second.", first, second)
    }

    /// `parts` as one VoiceOver label (`phrases`); nil when there are none.
    func phrases(_ parts: [String]) -> String? {
        guard var label = parts.first else { return nil }
        for part in parts.dropFirst() { label = phrases(label, part) }
        return label
    }

    /// Two whole sentences VoiceOver announces one after the other.
    func sentences(_ first: String, _ second: String) -> String {
        format("menu.accessibility.sentences", "Two whole sentences VoiceOver announces one after the other. %1$@ is the first sentence, %2$@ the second.", first, second)
    }

    /// `parts` announced in order (`sentences`); nil when there are none.
    func sentences(_ parts: [String]) -> String? {
        guard var text = parts.first else { return nil }
        for part in parts.dropFirst() { text = sentences(text, part) }
        return text
    }

    // MARK: The bottom row

    var settings: String { string("menu.settings", "Menu item and icon button that opens the Settings window. The ellipsis says a window opens.") }
    var settingsToolTip: String { string("menu.settings.toolTip", "Tooltip of the gear button in the menu's bottom row; names the keyboard shortcut Command-Comma.") }
    var quit: String { string("menu.quit", "Menu item and icon button that quits the app. \"Offstage\" is the app's name.") }
    var quitToolTip: String { string("menu.quit.toolTip", "Tooltip of the quit button in the menu's bottom row; names the keyboard shortcut Command-Q. \"Offstage\" is the app's name.") }
    var pause: String { string("menu.pause", "Menu item and icon button that stops every AI agent from acting on web pages until the person resumes.") }
    var pauseToolTip: String { string("menu.pause.toolTip", "Tooltip of the pause button in the menu's bottom row: what pausing does. Agents can still read pages while paused.") }
    var resume: String { string("menu.resume", "Menu item and icon button shown while agents are paused; lets them act on web pages again.") }
    var resumeToolTip: String { string("menu.resume.toolTip", "Tooltip of the resume button in the menu's bottom row.") }
    var iconRow: String { string("menu.iconRow", "What VoiceOver calls the menu's bottom row of three icon buttons: pause, settings and quit.") }
    var iconRowPaused: String { string("menu.iconRow.paused", "What VoiceOver calls the menu's bottom row of three icon buttons while agents are paused: resume, settings and quit.") }
    var agentsPaused: String { string("menu.iconRow.agentsPaused", "Short gray note at the start of the menu's bottom row, beside the resume button, while AI agents are paused.") }

    // MARK: The empty menu

    var noSessions: String { string("menu.empty.title", "Shown in the menu when no browser session exists.") }
    var noSessionsHint: String { string("menu.empty.hint", "Second line under \"No sessions\": when sessions show up. \"Claude Code\" is a product name; \"Offstage\" is the app's name.") }
    var noSessionsLabel: String { string("menu.empty.accessibility", "What VoiceOver reads for the empty menu: the title and the hint as one label.") }
    var pausedTitle: String { string("menu.empty.paused.title", "Shown in the menu when no session exists and AI agents are paused.") }
    var pausedHint: String { string("menu.empty.paused.hint", "Second line under \"Agents are paused\": agents can still read web pages; anything else they try is refused until the person resumes.") }
    var pausedLabel: String { string("menu.empty.paused.accessibility", "What VoiceOver reads for the empty menu while agents are paused: every line as one label.") }

    // MARK: Section headers and submenus

    var waitingHeader: String { string("menu.header.waiting", "Section header above what waits on the person's decision.") }
    func waitingHeader(count: Int) -> String {
        plural("menu.header.waitingCount", count: count, "Section header above what waits on the person's decision, with the number of sessions waiting after a middle dot.")
    }
    func waitingHeaderLabel(count: Int) -> String {
        plural("menu.header.waitingCount.accessibility", count: count, "What VoiceOver reads for the Waiting for You header: the header and how many sessions wait on a decision.")
    }
    var sessionsHeader: String { string("menu.header.sessions", "Section header above the list of browser sessions.") }
    var moreSessions: String { string("menu.moreSessions", "Menu item that opens a submenu holding the sessions that did not fit in the menu.") }
    func moreSessionsCount(_ count: Int) -> String {
        plural("menu.moreSessions.count", count: count, "Second line of the More Sessions item: how many sessions its submenu holds.")
    }
    var recentSessions: String { string("menu.recentSessions", "Menu item that opens a submenu of sessions whose Claude session ended.") }
    func recentSessionsCount(_ count: Int) -> String {
        plural("menu.recentSessions.count", count: count, "Second line of the Recent Sessions item: how many sessions ended.")
    }
    var endAllRecent: String { string("menu.endAllRecent", "Last item of the Recent Sessions submenu: ends every session listed there.") }
    var endAllRecentToolTip: String { string("menu.endAllRecent.toolTip", "Tooltip of End All Recent Sessions.") }

    // MARK: A session's submenu

    var showSession: String { string("menu.showSession", "Item that shows the session's web page in a window.") }
    var showSessionToolTip: String { string("menu.showSession.toolTip", "Tooltip of Show Session.") }
    var handoffShowToolTip: String { string("menu.showSession.handoffToolTip", "Tooltip of Show Session while the AI agent waits for the person to take the page over; closing the window gives the page back.") }
    var turnOffReadOnly: String { string("menu.turnOffReadOnly", "Item in a read-only session's submenu that lets its pages send data again.") }
    var turnOffReadOnlyToolTip: String { string("menu.turnOffReadOnly.toolTip", "Tooltip of Turn Off Read-Only. POST, PUT, PATCH and DELETE are web request methods; keep them as they are.") }
    var keepSession: String { string("menu.keep", "Item that opens a submenu of how long to keep a session whose Claude session ended.") }
    var keepSessionHelp: String { string("menu.keep.help", "VoiceOver help of the Keep item: the session stays open longer than the usual keep time; the row shows when it ends.") }
    var keepForDay: String { string("menu.keep.day", "Keep submenu item: keep the session open one more day.") }
    var keepForWeek: String { string("menu.keep.week", "Keep submenu item: keep the session open one more week.") }
    var keepForMonth: String { string("menu.keep.month", "Keep submenu item: keep the session open one more month (30 days).") }
    var savedLoginsFolder: String { string("menu.savedLogins.folder", "Check-mark item: new sessions in this project folder keep no saved logins.") }
    var savedLoginsProfile: String { string("menu.savedLogins.profile", "Check-mark item: new sessions on this named profile keep no saved logins.") }
    func savedLoginsToolTip(folder: String, isOn: Bool) -> String {
        isOn
            ? format("menu.savedLogins.toolTip.folder.on", "Tooltip of the checked Don't Save Logins for This Folder. %@ is the project folder's name.", folder)
            : format("menu.savedLogins.toolTip.folder.off", "Tooltip of the unchecked Don't Save Logins for This Folder. %@ is the project folder's name.", folder)
    }
    func savedLoginsToolTip(profile: String, isOn: Bool) -> String {
        isOn
            ? format("menu.savedLogins.toolTip.profile.on", "Tooltip of the checked Don't Save Logins for This Profile. %@ is the profile's name.", profile)
            : format("menu.savedLogins.toolTip.profile.off", "Tooltip of the unchecked Don't Save Logins for This Profile. %@ is the profile's name.", profile)
    }
    var endSession: String { string("menu.endSession", "Item that ends the session and closes its browser.") }
    var endSessionToolTip: String { string("menu.endSession.toolTip", "Tooltip of End Session.") }
    var unloadNow: String { string("menu.unloadNow", "Item that unloads the session's pages and closes its browser to free memory, keeping its tabs and logins for the agent's next call.") }
    var unloadNowToolTip: String { string("menu.unloadNow.toolTip", "Tooltip of Unload Now while it can be chosen.") }
    var unloadNowBusyToolTip: String { string("menu.unloadNow.busyToolTip", "Tooltip of Unload Now while it is dimmed because the session is busy or shown.") }
    /// The identity line's VoiceOver label when the row cuts the session's title: the whole title, then the identity.
    func identityLabel(title: String, identity: String) -> String {
        format("menu.identity.accessibility", "VoiceOver label of a session's identity line. %1$@ is the session's whole title, %2$@ its folder, short id and profile.", title, identity)
    }

    // MARK: Questions and the card

    /// "answer by 9:59 AM", in the card's eyebrow after the session's name.
    func answerBy(_ time: String) -> String {
        format("menu.card.answerBy", "After the session's name at the top of a question: when the question gives up. Starts in lowercase in English because it follows a middle dot. %@ is a time of day.", time)
    }
    /// "take over by 10:12 AM".
    func takeOverBy(_ time: String) -> String {
        format("menu.card.takeOverBy", "After the session's name at the top of a request to take over a web page: when the request gives up. Starts in lowercase in English because it follows a middle dot. %@ is a time of day.", time)
    }
    /// "Answer by 9:59 AM", a line of its own.
    func answerByLine(_ time: String) -> String {
        format("menu.card.answerByLine", "A line of its own: when a question gives up. %@ is a time of day.", time)
    }
    /// "Take over by 10:12 AM", a line of its own.
    func takeOverByLine(_ time: String) -> String {
        format("menu.card.takeOverByLine", "A line of its own: when a request to take over a web page gives up. %@ is a time of day.", time)
    }
    /// The card's text item's title: "<session>: <question>".
    func questionTitle(session: String, prompt: String) -> String {
        format("menu.card.questionTitle", "A question's text item: %1$@ is the session's name, %2$@ the question (for example: Use the login \"GitHub\" on github.com?).", session, prompt)
    }
    var questionEnded: String { string("menu.card.questionEnded", "Replaces a question's top line when it ended while the menu was open (answered elsewhere or timed out).") }
    var handoffEnded: String { string("menu.card.handoffEnded", "Replaces the top line of a request to take over a web page when it ended while the menu was open.") }
    func handoffReason(_ reason: String) -> String {
        format("menu.card.handoffReason", "The AI agent's own words for why it needs the person. %@ is what the agent wrote, in its language.", reason)
    }
    var handBack: String { string("menu.card.handBack", "Under a request to take over a web page: closing the window gives the page back to the AI agent.") }
    var handoffPrompt: String { string("menu.handoff.prompt", "The AI agent waits for the person to take over its web page; a question's title and a session's state line.") }
    var waitingValue: String { string("menu.row.waitingValue", "VoiceOver value of a session's row while it waits on the person.") }
    var warning: String { string("menu.warning", "VoiceOver description of the warning triangle beside a question asked by a frame of another website.") }
    /// An answer's VoiceOver label: the answer, then its question, then where the request comes from.
    func answerLabel(choice: String, prompt: String, frameLine: String?) -> String {
        guard let frameLine else {
            return format("menu.answer.accessibility", "VoiceOver label of an answer: %1$@ is the answer (for example Allow Once), %2$@ the question it answers.", choice, prompt)
        }
        return format("menu.answer.accessibilityFramed", "VoiceOver label of an answer to a question asked by a frame of another website: %1$@ is the answer, %2$@ the question, %3$@ the sentence saying where the frame is.", choice, prompt, frameLine)
    }
    /// The handoff card's Show Session's VoiceOver label.
    func handoffShowLabel(session: String) -> String {
        format("menu.handoff.show.accessibility", "VoiceOver label of Show Session on a request to take over a web page. %@ is the session's name.", session)
    }

    // MARK: A page's refused navigation to a local address (ofs-e3o)

    /// The question: "Let example.com open 192.168.1.1 on your local network?"
    func localNavigationPrompt(site: String, host: String) -> String {
        format("menu.localNavigation.prompt", "A question: a website in the AI agent's browser tried to open an address on the person's own network (a router, a printer), and Offstage stopped it. %1$@ is the website (for example example.com), %2$@ the local address's host name or IP address (for example 192.168.1.1).", site, host)
    }
    /// The question when the page has no site to name (an empty page opened by another).
    func localNavigationPromptUnnamed(host: String) -> String {
        format("menu.localNavigation.promptUnnamed", "A question, when the website cannot be named: a page in the AI agent's browser tried to open an address on the person's own network. %@ is the local address's host name or IP address.", host)
    }
    /// The line beneath the question.
    var localNavigationDetail: String { string("menu.localNavigation.detail", "The line beneath the question about a website opening an address on the person's own network: what Offstage did and when to allow it.") }

    // MARK: The answers

    func title(_ choice: SessionApprovalRow.Choice) -> String {
        switch choice {
        case .allowOnce: string("menu.answer.allowOnce", "Answer to a question: allow this one request only.")
        case .allowForSession: string("menu.answer.allowForSession", "Answer to a question: allow this request and the same one again until the Claude session ends.")
        case .deny: string("menu.answer.deny", "Answer to a question: refuse the request.")
        }
    }

    func toolTip(_ choice: SessionApprovalRow.Choice) -> String {
        switch choice {
        case .allowOnce: string("menu.answer.allowOnce.toolTip", "Tooltip of Allow Once.")
        case .allowForSession: string("menu.answer.allowForSession.toolTip", "Tooltip of Allow for This Session. \"Claude session\" is a conversation in Claude Code.")
        case .deny: string("menu.answer.deny.toolTip", "Tooltip of Deny: the AI agent's call fails.")
        }
    }

    // MARK: A session's row

    var needsYou: String { string("menu.state.needsYou", "State word of a session's row: it waits on the person.") }
    var acting: String { string("menu.state.acting", "State word of a session's row: an AI agent is acting on its pages.") }
    var idle: String { string("menu.state.idle", "State word of a session's row: nothing is happening.") }
    var paused: String { string("menu.state.paused", "State word of a session's row: the person paused every AI agent.") }
    var shown: String { string("menu.state.shown", "State word of a session's row: its page is shown in a window.") }
    var readOnly: String { string("menu.state.readOnly", "State word of a session's row: its pages cannot send data.") }
    var ended: String { string("menu.state.ended", "Line of a row in Recent Sessions: the Claude session that used it ended. \"Claude session\" is a conversation in Claude Code.") }
    func endedKeptUntil(_ time: String) -> String {
        format("menu.state.endedKeptUntil", "Line of a row in Recent Sessions: the Claude session ended, and the browser is kept until a time. %@ is a time of day, or a date and time.", time)
    }
    /// A row's VoiceOver label: its title and its line.
    func rowLabel(title: String, line: String) -> String {
        format("menu.row.accessibility", "VoiceOver label of a session's row: %1$@ is the session's name, %2$@ the line beneath it (its state and tab title).", title, line)
    }
    var revealWaiting: String { string("menu.reveal.waiting", "A session's row line while showing its page waits for the AI agent's running step to finish.") }
    func revealFailed(_ reason: String) -> String {
        format("menu.reveal.couldNotShow", "A session's row line when its page could not be shown. %@ is the reason, in lowercase (for example: the agent's step is still running).", reason)
    }
    var stepStillRunning: String { string("menu.reveal.stepStillRunning", "The reason a page could not be shown: the AI agent's step is still running. Follows \"Could not show:\", in lowercase.") }

    // MARK: The held page (ofs-ml8.4)

    /// A session's row line while the person holds its page in a window: "You hold this page", or with how many times the
    /// agent tried to act on it since ("You hold this page · the agent tried 3 times").
    func heldPage(agentTries: Int) -> String {
        guard agentTries > 0 else {
            return string("menu.row.held", "A session's row line while the person holds its web page in a window and the AI agent has not tried to act on it since.")
        }
        return plural("menu.row.heldTried", count: agentTries, "A session's row line while the person holds its web page in a window: how many times the AI agent tried to act on it since. The middle dot separates the two parts.")
    }

    // MARK: The question pop-out (ofs-gft)

    var fullQuestion: String { string("menu.card.fullQuestion", "Item after a question's answers when the question is too long for the menu: opens a window with the whole question. The ellipsis says a window opens.") }
    var fullQuestionToolTip: String { string("menu.card.fullQuestion.toolTip", "Tooltip of the question mark button in the corner of a question that is too long for the menu, and of Show Full Question….") }
    /// The question window's title: "Question from <session>".
    func questionWindowTitle(session: String) -> String {
        format("menu.questionWindow.title", "Title of the window that shows a whole question an AI agent asks. %@ is the session's name.", session)
    }
    var questionWindowSite: String { string("menu.questionWindow.site", "Label in the question window before the address of the website the question is about.") }
    var questionWindowNotSecure: String { string("menu.questionWindow.notSecure", "Shown before a website's address in the question window when its connection is not secure (not HTTPS).") }
    var questionWindowSession: String { string("menu.questionWindow.session", "Label in the question window before the name of the session that asks.") }
    /// The session's name as the agent gave it, in quotes.
    func questionWindowSessionName(_ name: String) -> String {
        format("menu.questionWindow.sessionName", "The session's name in the question window, in quotes because the AI agent chose it. %@ is the name.", name)
    }
    /// The session's name and the gray note after it: "“Checkout” named by the agent".
    func questionWindowSessionAndNote(_ name: String, note: String) -> String {
        format("menu.questionWindow.sessionAndNote", "The session's name in the question window, then a gray note saying the AI agent chose it. %1$@ is the quoted name, %2$@ the note.", name, note)
    }
    var questionWindowNamedByAgent: String { string("menu.questionWindow.namedByAgent", "Gray note after a session's name in the question window: the AI agent chose the name, so it may not be accurate.") }
    var questionWindowFolder: String { string("menu.questionWindow.folder", "Label in the question window before the project folder of the session that asks.") }
    var questionWindowProfile: String { string("menu.questionWindow.profile", "Label in the question window before the name of the profile (a set of saved logins) the session uses.") }
    /// What VoiceOver reads for the site: the host, and whether the connection is secure.
    func questionWindowSiteLabel(_ host: String, secure: Bool) -> String {
        secure
            ? format("menu.questionWindow.site.secure", "VoiceOver label of the website's address in the question window, over a secure connection. %@ is the host name.", host)
            : format("menu.questionWindow.site.notSecure", "VoiceOver label of the website's address in the question window, over a connection that is not secure. %@ is the host name.", host)
    }
    /// What VoiceOver reads for the session: its name, said to be the agent's words.
    func questionWindowSessionLabel(_ name: String) -> String {
        format("menu.questionWindow.session.accessibility", "VoiceOver label of the session's name in the question window: the AI agent chose it. %@ is the name.", name)
    }
    var questionWindowEndedDetail: String { string("menu.questionWindow.endedDetail", "Under \"This question ended\" in the question window: its answers no longer do anything.") }

    // MARK: VoiceOver announcements

    func asks(session: String, prompt: String) -> String {
        format("menu.voiceOver.asks", "Announced by VoiceOver when the menu opens with a question: %1$@ is the session's name, %2$@ the question.", session, prompt)
    }
    func answerBySentence(_ time: String) -> String {
        format("menu.voiceOver.answerBy", "Announced by VoiceOver after a question: when it gives up. %@ is a time of day.", time)
    }
    func waitingForTakeOver(session: String) -> String {
        format("menu.voiceOver.handoff", "Announced by VoiceOver when the menu opens with a request to take over a web page. %@ is the session's name.", session)
    }
    func takeOverBySentence(_ time: String) -> String {
        format("menu.voiceOver.takeOverBy", "Announced by VoiceOver after a request to take over a web page: when it gives up. %@ is a time of day.", time)
    }
    func highlighted(_ answer: String) -> String {
        format("menu.voiceOver.highlighted", "Announced by VoiceOver when the menu opens with an answer highlighted. %@ is the answer (for example Allow for This Session).", answer)
    }
    func ended(note: String, session: String, prompt: String) -> String {
        format("menu.voiceOver.ended", "Announced by VoiceOver when a question ends while the menu is open. %1$@ is \"This question ended\" or \"This handoff ended\", %2$@ the session's name, %3$@ the question.", note, session, prompt)
    }
    func chose(_ answer: String) -> String {
        format("menu.voiceOver.chose", "Announced by VoiceOver after the person answers in the menu. %@ is the answer they chose.", answer)
    }
    var nothingWaiting: String { string("menu.voiceOver.nothingWaiting", "Announced by VoiceOver after the last answer: nothing else waits on the person.") }
    var ignored: String { string("menu.voiceOver.ignored", "Announced by VoiceOver when a press came just as the menu changed under it, so it was ignored.") }
}
