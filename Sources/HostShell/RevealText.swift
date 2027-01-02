import Foundation

/// The session window's words (ofs-0rs), read through a `Localizer` from the `Reveal` table (docs/architecture.md,
/// "Localization"). Each string has a translator comment; sentences are whole strings with placeholders, and counts go
/// through plural rules. The answers' titles and tooltips are the status menu's words for the same answers.
struct RevealText {
    static let table = "Reveal" // l10n-ok: the table name

    let localizer: Localizer

    init(_ localizer: Localizer = .standard) {
        self.localizer = localizer
    }

    // MARK: Window

    /// The window's accessibility title: the page's host first, then the session.
    func accessibilityTitle(host: String, session: String) -> String {
        localizer.format("reveal.window.accessibilityTitle", table: Self.table,
                         comment: "VoiceOver title of the session window. %1$@ is the page's host (or Empty Page), %2$@ the session's name.",
                         host, session)
    }
    var closeHelp: String {
        localizer.string("reveal.window.closeHelp", table: Self.table,
                         comment: "VoiceOver help of the window's close button: closing gives the page back to the agent.")
    }

    // MARK: Toolbar

    var backForward: String { localizer.string("reveal.toolbar.backForward", table: Self.table, comment: "Label of the Back and Forward toolbar group.") }
    var back: String { localizer.string("reveal.toolbar.back", table: Self.table, comment: "Toolbar button: go back to the previous page.") }
    var backTip: String { localizer.string("reveal.toolbar.back.tip", table: Self.table, comment: "Tooltip of Back, with its shortcut.") }
    var forward: String { localizer.string("reveal.toolbar.forward", table: Self.table, comment: "Toolbar button: go forward.") }
    var forwardTip: String { localizer.string("reveal.toolbar.forward.tip", table: Self.table, comment: "Tooltip of Forward, with its shortcut.") }
    var reload: String { localizer.string("reveal.toolbar.reload", table: Self.table, comment: "Toolbar button: reload the page.") }
    var reloadTip: String { localizer.string("reveal.toolbar.reload.tip", table: Self.table, comment: "Tooltip of Reload, with its shortcut.") }
    var address: String { localizer.string("reveal.toolbar.address", table: Self.table, comment: "Label of the toolbar's page address field.") }
    var sidebar: String { localizer.string("reveal.toolbar.sidebar", table: Self.table, comment: "Toolbar button that shows or hides the window's sidebar.") }
    var sidebarHideTip: String { localizer.string("reveal.toolbar.sidebar.hideTip", table: Self.table, comment: "Tooltip of the sidebar button while the sidebar shows.") }
    var sidebarShowTip: String { localizer.string("reveal.toolbar.sidebar.showTip", table: Self.table, comment: "Tooltip of the sidebar button while the sidebar is hidden.") }
    var handBack: String {
        localizer.string("reveal.toolbar.handBack", table: Self.table,
                         comment: "Button that gives the page back to the agent and closes the window (the same as closing it).")
    }
    var handBackTip: String { localizer.string("reveal.toolbar.handBack.tip", table: Self.table, comment: "Tooltip of Hand Back.") }
    var tabs: String { localizer.string("reveal.toolbar.tabs", table: Self.table, comment: "Label of the toolbar pull-down that lists the session's tabs.") }
    var tabsTip: String { localizer.string("reveal.toolbar.tabs.tip", table: Self.table, comment: "Tooltip of the Tabs pull-down, with the shortcut that steps to the next tab.") }
    var session: String { localizer.string("reveal.toolbar.session", table: Self.table, comment: "Label of the toolbar item that shows the session's name, folder and saved logins.") }
    func sessionTip(_ name: String) -> String {
        localizer.format("reveal.toolbar.session.tip", table: Self.table, comment: "Tooltip of the Session item. %@ is the session's name.", name)
    }
    func sessionAccessibility(name: String, state: String) -> String {
        localizer.format("reveal.toolbar.session.accessibility", table: Self.table,
                         comment: "VoiceOver label of the Session item. %1$@ is the session's name, %2$@ its state word from the menu (Needs you, Shown).",
                         name, state)
    }

    var stateNeedsYou: String {
        localizer.string("reveal.state.needsYou", table: Self.table,
                         comment: "State word in the Session item's VoiceOver label while something waits on the person (the menu's).")
    }
    var stateShown: String {
        localizer.string("reveal.state.shown", table: Self.table,
                         comment: "State word in the Session item's VoiceOver label: the session is shown in this window (the menu's).")
    }

    // MARK: Origin field

    var notSecure: String {
        localizer.string("reveal.origin.notSecure", table: Self.table,
                         comment: "Words beside the warning glyph in the address field for a page that is not encrypted (not https).")
    }
    var emptyPage: String { localizer.string("reveal.origin.emptyPage", table: Self.table, comment: "Address field words for an empty page (about:blank).") }
    var dataPage: String { localizer.string("reveal.origin.dataPage", table: Self.table, comment: "Address field words for a page made from a data: address.") }
    var popup: String { localizer.string("reveal.origin.popup", table: Self.table, comment: "Capsule in the address field for a page that another page opened (a popup window).") }
    var originTip: String { localizer.string("reveal.origin.tip", table: Self.table, comment: "Tooltip of the address field, with its shortcut.") }
    var originTipSidebar: String {
        localizer.string("reveal.origin.tip.sidebar", table: Self.table,
                         comment: "Tooltip of the address field while the sidebar shows; This Page is the sidebar section's title.")
    }
    var originTipNotSecure: String {
        localizer.string("reveal.origin.tip.notSecure", table: Self.table, comment: "Tooltip of the address field for a page that is not encrypted.")
    }
    func originAccessibility(_ host: String, encoded: Bool) -> String {
        encoded
            ? localizer.format("reveal.origin.accessibility.encoded", table: Self.table,
                               comment: "VoiceOver label of the address field for a host shown in its encoded (punycode) form. %@ is the host.", host)
            : localizer.format("reveal.origin.accessibility", table: Self.table, comment: "VoiceOver label of the address field. %@ is the host.", host)
    }
    func originAccessibilityHostless(words: String, address: String) -> String {
        localizer.format("reveal.origin.accessibility.hostless", table: Self.table,
                         comment: "VoiceOver label of the address field for a page with no host. %1$@ is Empty Page or Data Page, %2$@ the address.",
                         words, address)
    }
    func originValue(site: String?, secure: Bool, opener: String?) -> String {
        guard let site else { return localizer.string("reveal.origin.value.noSite", table: Self.table, comment: "VoiceOver value of the address field for a page with no site.") }
        switch (secure, opener) {
        case (true, nil):
            return localizer.format("reveal.origin.value.secure", table: Self.table,
                                    comment: "VoiceOver value of the address field. %@ is the site (the registrable domain).", site)
        case (false, nil):
            return localizer.format("reveal.origin.value.notSecure", table: Self.table,
                                    comment: "VoiceOver value of the address field for a page that is not encrypted. %@ is the site.", site)
        case (true, let opener?):
            return localizer.format("reveal.origin.value.securePopup", table: Self.table,
                                    comment: "VoiceOver value of the address field for a popup. %1$@ is its site, %2$@ the host of the page that opened it.",
                                    site, opener)
        case (false, let opener?):
            return localizer.format("reveal.origin.value.notSecurePopup", table: Self.table,
                                    comment: "VoiceOver value of the address field for a popup that is not encrypted. %1$@ is its site, %2$@ the opener's host.",
                                    site, opener)
        }
    }
    var zoomTip: String { localizer.string("reveal.zoom.tip", table: Self.table, comment: "Tooltip of the page zoom capsule, which resets the zoom.") }
    func zoomAccessibility(_ percent: String) -> String {
        localizer.format("reveal.zoom.accessibility", table: Self.table,
                         comment: "VoiceOver label of the page zoom capsule. %@ is the zoom, such as 150%.", percent)
    }

    // MARK: Sidebar

    func sidebarAccessibility(_ session: String) -> String {
        localizer.format("reveal.sidebar.accessibility", table: Self.table, comment: "VoiceOver label of the sidebar. %@ is the session's name.", session)
    }
    var waitingSection: String {
        localizer.string("reveal.section.waiting", table: Self.table,
                         comment: "Sidebar section title: the questions and notes that wait on the person (the menu's section of the same name).")
    }
    var tabsSection: String { localizer.string("reveal.section.tabs", table: Self.table, comment: "Sidebar section title: the session's tabs.") }
    var thisPageSection: String { localizer.string("reveal.section.thisPage", table: Self.table, comment: "Sidebar section title: the full address of the page shown.") }
    var sessionSection: String { localizer.string("reveal.section.session", table: Self.table, comment: "Sidebar section title: the session's name and saved logins.") }
    func tabCount(_ count: Int) -> String {
        localizer.plural("reveal.tabs.count", count: count, table: Self.table, comment: "VoiceOver label of the tab count beside Tabs.")
    }
    var shown: String { localizer.string("reveal.tabs.shown", table: Self.table, comment: "Marks the tab shown in the window, in the Tabs list.") }
    var untitled: String { localizer.string("reveal.tabs.untitled", table: Self.table, comment: "Title of a tab whose page has none.") }
    var noAddress: String { localizer.string("reveal.tabs.noAddress", table: Self.table, comment: "Second line of a tab that has no address yet.") }
    var tabRowTip: String { localizer.string("reveal.tabs.row.tip", table: Self.table, comment: "Tooltip of a row in the Tabs list.") }
    func tabRowAccessibility(title: String, host: String, shown: Bool) -> String {
        shown
            ? localizer.format("reveal.tabs.row.accessibilityShown", table: Self.table,
                               comment: "VoiceOver label of the tab shown now. %1$@ is its title, %2$@ its host.", title, host)
            : localizer.format("reveal.tabs.row.accessibility", table: Self.table,
                               comment: "VoiceOver label of another tab. %1$@ is its title, %2$@ its host.", title, host)
    }
    func tabListAccessibility(_ session: String) -> String {
        localizer.format("reveal.tabs.list.accessibility", table: Self.table, comment: "VoiceOver label of the Tabs list. %@ is the session's name.", session)
    }
    var tabsFootnote: String {
        localizer.string("reveal.tabs.footnote", table: Self.table,
                         comment: "Note under the Tabs list when the session's other tabs cannot be shown in this window.")
    }
    var copy: String { localizer.string("reveal.page.copy", table: Self.table, comment: "Button that copies the page's full address.") }
    var copyTip: String { localizer.string("reveal.page.copy.tip", table: Self.table, comment: "Tooltip of Copy.") }
    var copyAccessibility: String { localizer.string("reveal.page.copy.accessibility", table: Self.table, comment: "VoiceOver label of Copy.") }
    func addressAccessibility(_ address: String) -> String {
        localizer.format("reveal.page.address.accessibility", table: Self.table,
                         comment: "VoiceOver label of the selectable full address. %@ is the address.", address)
    }
    func openedBy(_ host: String) -> String {
        localizer.format("reveal.page.openedBy", table: Self.table, comment: "Line for a popup. %@ is the host of the page that opened it.", host)
    }
    var showOpener: String { localizer.string("reveal.page.showOpener", table: Self.table, comment: "Button that brings the page that opened this popup to the front.") }
    var showOpenerTip: String { localizer.string("reveal.page.showOpener.tip", table: Self.table, comment: "Tooltip of Show Opener.") }
    func showOpenerAccessibility(_ host: String) -> String {
        localizer.format("reveal.page.showOpener.accessibility", table: Self.table, comment: "VoiceOver label of Show Opener. %@ is the opener's host.", host)
    }
    var pageNotSecure: String {
        localizer.string("reveal.page.notSecure", table: Self.table, comment: "Line under the full address of a page that is not encrypted.")
    }
    var pagePopover: String { localizer.string("reveal.page.popover.accessibility", table: Self.table, comment: "VoiceOver label of the address popover.") }
    var name: String { localizer.string("reveal.session.name", table: Self.table, comment: "Label of the session's name in the Session section.") }
    var logins: String {
        localizer.string("reveal.session.logins", table: Self.table,
                         comment: "Label of where the session's saved logins come from (a project folder or a named profile).")
    }
    var folderLogins: String { localizer.string("reveal.session.folderLogins", table: Self.table, comment: "Line under the project folder: the session uses its saved logins.") }
    var profileLogins: String { localizer.string("reveal.session.profileLogins", table: Self.table, comment: "Line under a profile the person named: the session uses its saved logins.") }
    var noProfile: String { localizer.string("reveal.session.noProfile", table: Self.table, comment: "Logins value for a session with no profile.") }

    // MARK: Cards

    var needsYou: String { localizer.string("reveal.card.needsYou", table: Self.table, comment: "VoiceOver description of the orange glyph on a card that needs the person.") }
    func answerBy(session: String, time: String) -> String {
        localizer.format("reveal.card.answerBy", table: Self.table,
                         comment: "Card eyebrow of a question. %1$@ is the session's name (shown bold), %2$@ the time the question gives up.", session, time)
    }
    func takeOverBy(session: String, time: String) -> String {
        localizer.format("reveal.card.takeOverBy", table: Self.table,
                         comment: "Card eyebrow of a handoff. %1$@ is the session's name (bold), %2$@ the time the agent stops waiting.", session, time)
    }
    func allowedAt(session: String, time: String) -> String {
        localizer.format("reveal.card.allowedAt", table: Self.table,
                         comment: "Eyebrow of the note left after the person allowed a request. %1$@ is the session's name (bold), %2$@ the time.", session, time)
    }
    func endedAt(session: String, time: String) -> String {
        localizer.format("reveal.card.endedAt", table: Self.table,
                         comment: "Eyebrow of a handoff whose wait ended. %1$@ is the session's name (bold), %2$@ the time.", session, time)
    }
    func answerHelp(session: String, time: String) -> String {
        localizer.format("reveal.card.answerHelp", table: Self.table,
                         comment: "VoiceOver help of an answer. %1$@ is the session's name, %2$@ the time the question gives up.", session, time)
    }
    func questionGroup(_ session: String) -> String {
        localizer.format("reveal.card.question.group", table: Self.table, comment: "VoiceOver label of a question's card. %@ is the session's name.", session)
    }
    func handoffGroup(_ session: String) -> String {
        localizer.format("reveal.card.handoff.group", table: Self.table, comment: "VoiceOver label of a handoff's card. %@ is the session's name.", session)
    }
    var handoffHeadline: String {
        localizer.string("reveal.card.handoff.headline", table: Self.table,
                         comment: "Headline of a handoff: the agent waits for the person to do something in the page (the menu's words).")
    }
    func handoffSays(_ reason: String) -> String {
        localizer.format("reveal.card.handoff.says", table: Self.table,
                         comment: "The agent's own words for what it needs, quoted. %@ is the agent's text, shown as it wrote it.", reason)
    }
    var handoffEnded: String { localizer.string("reveal.card.handoff.ended", table: Self.table, comment: "Headline once a handoff's wait ended while the window was open.") }
    var handoffEndedDetail: String { localizer.string("reveal.card.handoff.endedDetail", table: Self.table, comment: "Line under This handoff ended.") }
    func handoffEndedGroup(_ session: String) -> String {
        localizer.format("reveal.card.handoff.endedGroup", table: Self.table, comment: "VoiceOver label of an ended handoff's card. %@ is the session's name.", session)
    }
    var allowedSignIn: String {
        localizer.string("reveal.card.allowed.signIn", table: Self.table,
                         comment: "Note after the person allowed a login's use: the agent signs in once the window is closed.")
    }
    var allowed: String { localizer.string("reveal.card.allowed", table: Self.table, comment: "Note after the person allowed a request.") }
    func allowedGroup(_ session: String) -> String {
        localizer.format("reveal.card.allowed.group", table: Self.table, comment: "VoiceOver label of the note after an Allow. %@ is the session's name.", session)
    }
    var pausedTitle: String { localizer.string("reveal.card.paused.title", table: Self.table, comment: "Card title: a dialog of the page waits for the agent, so the page is paused.") }
    func pausedText(_ dialog: String) -> String {
        localizer.format("reveal.card.paused.text", table: Self.table,
                         comment: "Card text for a paused page. %@ is the dialog's own text, quoted as the page wrote it.", dialog)
    }
    func heldEyebrow(time: String) -> String {
        localizer.format("reveal.card.held.eyebrow", table: Self.table,
                         comment: "Eyebrow of the held note: the agent was acting and is held. %@ is the time the hold began. Acting is the menu's state word.", time)
    }
    var heldWord: String {
        localizer.string("reveal.card.held.word", table: Self.table,
                         comment: "The state word shown bold at the start of the held note's eyebrow; must match its start.")
    }
    var heldText: String { localizer.string("reveal.card.held.text", table: Self.table, comment: "Held note: the agent's actions wait while the window is open.") }
    func heldTextTried(attempts: Int, time: String) -> String {
        localizer.format("reveal.card.held.textTried", table: Self.table,
                         comment: "Held note with how often the agent tried to act. %1$lld is the count (a plural rule), %2$@ the time of the last try.",
                         attempts, time)
    }
    var heldGroup: String { localizer.string("reveal.card.held.group", table: Self.table, comment: "VoiceOver label of the held note.") }
    var readOnly: String { localizer.string("reveal.card.readOnly", table: Self.table, comment: "Eyebrow of the read-only card (the menu's word).") }
    var readOnlyByAgent: String { localizer.string("reveal.card.readOnly.byAgent", table: Self.table, comment: "Eyebrow of the read-only card when the agent turned it on.") }
    var readOnlyByPerson: String { localizer.string("reveal.card.readOnly.byPerson", table: Self.table, comment: "Eyebrow of the read-only card when the person turned it on.") }
    var readOnlyStopped: String {
        localizer.string("reveal.card.readOnly.stopped", table: Self.table, comment: "Headline when read-only stopped a form the page tried to send.")
    }
    var readOnlyDetail: String { localizer.string("reveal.card.readOnly.detail", table: Self.table, comment: "What read-only means, on its card.") }
    var turnOffReadOnly: String { localizer.string("reveal.card.readOnly.turnOff", table: Self.table, comment: "Button that turns read-only off (the menu's item).") }
    var turnOffReadOnlyTip: String { localizer.string("reveal.card.readOnly.turnOff.tip", table: Self.table, comment: "Tooltip of Turn Off Read-Only (the menu's).") }
    var couldNotDoIt: String {
        localizer.string("reveal.card.couldNotDoIt", table: Self.table,
                         comment: "Handoff button: give the page back and tell the agent the person could not do what it asked.")
    }
    var couldNotDoItTip: String { localizer.string("reveal.card.couldNotDoIt.tip", table: Self.table, comment: "Tooltip of Couldn't Do It.") }
    var hide: String { localizer.string("reveal.card.hide", table: Self.table, comment: "VoiceOver label of a note's close (×) button.") }
    var hideNote: String { localizer.string("reveal.card.hide.note", table: Self.table, comment: "Tooltip of a note's close button.") }
    var hideHeld: String { localizer.string("reveal.card.hide.held", table: Self.table, comment: "Tooltip of the held note's close button.") }
    var hideEnded: String { localizer.string("reveal.card.hide.ended", table: Self.table, comment: "Tooltip of the ended handoff's close button.") }
    func announceQuestion(session: String, question: String) -> String {
        localizer.format("reveal.card.announce.question", table: Self.table,
                         comment: "VoiceOver announcement of a new question. %1$@ is the session's name, %2$@ the question with its frame line.",
                         session, question)
    }
    func announceHandoff(_ session: String) -> String {
        localizer.format("reveal.card.announce.handoff", table: Self.table, comment: "VoiceOver announcement of a handoff. %@ is the session's name.", session)
    }
    func answerTitle(_ choice: SessionApprovalRow.Choice) -> String {
        switch choice {
        case .allowOnce: localizer.string("reveal.answer.allowOnce", table: Self.table, comment: "Answer: allow this request once (the menu's words).")
        case .allowForSession: localizer.string("reveal.answer.allowForSession", table: Self.table, comment: "Answer: allow for this Claude session (the menu's words).")
        case .deny: localizer.string("reveal.answer.deny", table: Self.table, comment: "Answer: refuse the request (the menu's words).")
        }
    }
    func answerTip(_ choice: SessionApprovalRow.Choice) -> String {
        switch choice {
        case .allowOnce: localizer.string("reveal.answer.allowOnce.tip", table: Self.table, comment: "Tooltip of Allow Once (the menu's).")
        case .allowForSession: localizer.string("reveal.answer.allowForSession.tip", table: Self.table, comment: "Tooltip of Allow for This Session (the menu's).")
        case .deny: localizer.string("reveal.answer.deny.tip", table: Self.table, comment: "Tooltip of Deny (the menu's).")
        }
    }
    func answerAccessibility(answer: String, question: String) -> String {
        localizer.format("reveal.answer.accessibility", table: Self.table,
                         comment: "VoiceOver label of an answer. %1$@ is the answer's title, %2$@ the question with its frame line.", answer, question)
    }
    func moreQuestions(_ count: Int) -> String {
        localizer.plural("reveal.bar.more", count: count, table: Self.table, comment: "Link in the bar to the next of the session's other questions.")
    }
    func moreQuestionsAccessibility(_ count: Int, session: String) -> String {
        localizer.format("reveal.bar.more.accessibility", table: Self.table,
                         comment: "VoiceOver label of the more questions link. %1$lld is the count (a plural rule), %2$@ the session's name.", count, session)
    }
    var moreQuestionsTip: String { localizer.string("reveal.bar.more.tip", table: Self.table, comment: "Tooltip of the more questions link.") }

    /// Two whole sentences one after the other (a question and its frame line; a tooltip and its deadline).
    func twoSentences(_ first: String, _ second: String) -> String {
        localizer.format("reveal.sentences.two", table: Self.table,
                         comment: "Two whole sentences one after the other, as the language sets them (a space in English).", first, second)
    }

    // MARK: Times

    /// A time of day as the person's locale writes it ("10:05 AM").
    func time(_ date: Date, timeZone: TimeZone = .current) -> String {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        return date.formatted(Date.FormatStyle(date: .omitted, time: .shortened, locale: localizer.locale, calendar: calendar, timeZone: timeZone))
    }

    /// A page zoom as a percent ("150%").
    func percent(_ zoom: CGFloat) -> String {
        Double(zoom).formatted(.percent.precision(.fractionLength(0)).locale(localizer.locale))
    }
}
