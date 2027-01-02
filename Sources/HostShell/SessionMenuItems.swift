import AppKit

/// What the status menu's items do: each handler nil leaves its items without an action (dimmed answers, no session
/// items), and a later one reaches items built before it, since the menu passes closures that call through itself.
@MainActor
struct SessionMenuHandlers {
    /// Show Session, a Recent Sessions row and the handoff card's answer: the session's Claude session id.
    var choose: (@MainActor (String) -> Void)?
    /// An answer to a question: the question's id and the choice.
    var answer: (@MainActor (Int, SessionApprovalRow.Choice) -> Void)?
    var turnOffReadOnly: (@MainActor (String) -> Void)?
    var setProfileKeepsSavedLogins: (@MainActor (SessionProfileLogins, Bool) -> Void)?
    var endSession: (@MainActor (String) -> Void)?
    /// Unload Now (ofs-3jg.10): the session's Claude session id.
    var unloadNow: (@MainActor (String) -> Void)?
    /// The Keep submenu of a detached session's submenu (`SessionKeepItems`): the session's Claude session id and the choice.
    var keepSession: (@MainActor (String, SessionKeepChoice) -> Void)?
    /// Show Full Question… and the card's "?" (ofs-gft): the question's id.
    var showQuestion: (@MainActor (Int) -> Void)?
}

/// How the items look: the card drawn or plain, how times and paths read, the language of their words, and whether the
/// agents are paused (the empty menu says so).
@MainActor
struct SessionMenuStyle {
    var drawing: MenuCardDrawing = .plain
    var locale: Locale = .current
    var timeZone: TimeZone = .current
    /// The home folder, shown as `~` in paths.
    var home: String? = NSHomeDirectory()
    /// Whether the pointer has moved since the menu opened, for the card's answer views.
    var pointerGuard: MenuPointerGuard?
    /// The tables the items' words come from.
    var localizer: Localizer = .standard
    /// Whether every session is paused: the empty menu then says so, with the light off.
    var paused = false
    /// Whether the drawn card's answers (and its frame line) are standard rows under its drawn text (ofs-a69): the keys
    /// are at work, and AppKit sends a standard item's action on Return, not a view item's. The card's outline then closes
    /// under the text, and a separator sets Deny apart.
    var answersAsRows = false
    /// Whether the card's text keeps its least height (`StatusMenuCard.minimumTextHeight`) although it is drawn: its
    /// answers start low where a notification's click opened the menu, so the first answer must start 130
    /// points or more below the menu's top.
    var keepsAnswersLow = false

    var strings: MenuStrings { MenuStrings(localizer) }
}

/// Builds the status menu's items for the sessions (ofs-l9d), from a `StatusMenuLayout`:
///
/// 1. **Waiting for You** (a section header with the number of sessions waiting on a decision, "Waiting for You · 2") and
///    at most one card: the question's text as one disabled item (its title
///    "<session>: <question>", its subtitle "Answer by <time> · <detail>"), the frame line as its own disabled item for a
///    question from a frame of another site, then one real item per answer, Deny last. Each answer carries its image, an
///    identifier of its question and answer (`approvalChoiceIdentifier`, so a notification's click can highlight it), the
///    VoiceOver label "<answer>: <question>" (with the frame line), the accessibility help "<session> · answer by <time>"
///    before its tooltip, the answer alone as what Voice Control listens for, and its action. A handoff's card has one
///    answer, Show Session. The text item's view (`QuestionCardTextView`) draws the text in either drawing, at least as
///    tall as the card's, so the answers start well below the menu's top; with the card drawn it sits on the card and the
///    frame and answer items get views that only draw too (`QuestionCardFrameView`, `QuestionCardAnswerView`); plain, they
///    are standard rows. Either way the items, their titles and their accessibility are the same, and no view is an
///    accessibility element of its own. A question's answers, on the card and in a submenu, keep the menu open when chosen
///    by a click on their view (ofs-ly1): drawn, a submenu's answers get a view with a standard row's look.
/// 2. **Sessions** (a header) and one standard row per session: a state icon whose shape differs by state, the title, and
///    the line "State · tab title" or "Needs you · <question>", each cut in the middle to fit the menu's width, the full
///    text in the VoiceOver label; no tooltip, which would cover the submenu (ofs-d7w). The row opens a submenu: the
///    session's other questions first (when it gives up, the question, the frame line, the answers), then Show Session,
///    Turn Off Read-Only for a read-only session, the profile's Don't Save Logins for This Folder (or This Profile) with
///    the folder as its subtitle, the session's identity (`folder · id · profile`) and End Session. Past eight rows the
///    rest are in More Sessions; a waiting row never folds. With no attached session, the empty menu: "No sessions" and a
///    hint beside a small drawing (`EmptyMenuView`), or, paused, "Agents are paused"; plain, one disabled item with the
///    same words and no drawing.
/// 3. **Recent Sessions**: detached sessions in one submenu, each row showing its session, then End All Recent Sessions.
///
/// An offer of a moved folder's saved logins is not in the menu: it is announced by a notification and answered there or
/// in Settings' Profiles pane (ofs-507).
@MainActor
enum SessionMenuItems {
    // The words, in the person's language (`MenuStrings`); the items take theirs from the style's localizer.

    /// Shown instead of rows while no attached session exists.
    static var emptyTitle: String { MenuStrings().noSessions }
    /// The section headers and the submenus' titles.
    static var waitingHeader: String { MenuStrings().waitingHeader }
    static var sessionsHeader: String { MenuStrings().sessionsHeader }
    static var moreSessionsTitle: String { MenuStrings().moreSessions }
    static var recentSessionsTitle: String { MenuStrings().recentSessions }
    static var endAllRecentTitle: String { MenuStrings().endAllRecent }
    static var endAllRecentToolTip: String { MenuStrings().endAllRecentToolTip }

    /// The tag of a question's answers, on the card and in a submenu, so the menu tells them from the rows.
    static let approvalItemTag = 0x5E56
    /// The tag of a question's text items (the question and its frame line), on the card and in a submenu: the reopen
    /// fallback window keeps them, views or not.
    static let questionTextTag = 0x5E58
    /// The tag of a session's row, at the top level, in More Sessions and in Recent Sessions.
    static let sessionRowTag = 0x5E59
    /// The tag of the Waiting for You header, whose title carries the count (ofs-ly1).
    static let waitingHeaderTag = 0x5E5A
    /// The tag of More Sessions, which the menu finds by it in any language.
    static let moreSessionsTag = 0x5E5C
    /// The tag of the empty menu's item ("No sessions", drawn or plain; ofs-xjx).
    static let emptyItemTag = 0x5E5D
    /// The tag of a separator inside the card (before Deny as a standard row, before Show Full Question…), which does not
    /// end the card's items as the separator after them does.
    static let cardSeparatorTag = 0x5E5E
    /// The tag of the card's Show Full Question… item (ofs-gft).
    static let fullQuestionItemTag = 0x5E5F

    /// The Waiting for You header's title: the number of sessions waiting on a decision after it (ofs-ly1).
    static func waitingHeaderTitle(_ count: Int, strings: MenuStrings = MenuStrings()) -> String { strings.waitingHeader(count: count) }
    /// What VoiceOver reads for the header.
    static func waitingHeaderLabel(_ count: Int, strings: MenuStrings = MenuStrings()) -> String { strings.waitingHeaderLabel(count: count) }

    /// The Waiting for You header with `count`.
    static func waitingHeaderItem(_ count: Int, strings: MenuStrings = MenuStrings()) -> NSMenuItem {
        let header = NSMenuItem.sectionHeader(title: waitingHeaderTitle(count, strings: strings))
        header.tag = waitingHeaderTag
        header.setAccessibilityLabel(waitingHeaderLabel(count, strings: strings))
        return header
    }

    /// Shows `count` on the Waiting for You header.
    static func showWaitingCount(_ count: Int, on header: NSMenuItem, strings: MenuStrings = MenuStrings()) {
        header.title = waitingHeaderTitle(count, strings: strings)
        header.setAccessibilityLabel(waitingHeaderLabel(count, strings: strings))
    }

    /// The Waiting for You section: the header with `count`, the card's items and the separator after them.
    static func waitingSection(_ card: StatusMenuLayout.Card, count: Int, handlers: SessionMenuHandlers, style: SessionMenuStyle)
        -> [NSMenuItem] {
        [waitingHeaderItem(count, strings: style.strings)] + cardItems(card, handlers: handlers, style: style) + [.separator()]
    }

    /// The item in a session's submenu that shows its page (ofs-ml8.3).
    static var showSessionTitle: String { MenuStrings().showSession }
    static var showSessionToolTip: String { MenuStrings().showSessionToolTip }
    static var handoffShowToolTip: String { MenuStrings().handoffShowToolTip }

    /// The item in a read-only session's submenu that turns read-only off.
    static var turnOffReadOnlyTitle: String { MenuStrings().turnOffReadOnly }
    static var turnOffReadOnlyToolTip: String { MenuStrings().turnOffReadOnlyToolTip }

    /// The profile switch's title and tooltips (ofs-ml8.9, ofs-1cv). The check mark says the setting is on: no saved logins
    /// for the profile's future sessions. The tooltip names the project folder of a folder profile (`folder`, its name
    /// without the id suffix) and the name of a profile a person named, never the profile's internal id.
    /// A folder profile's item names the folder; a profile the person named reads "Profile", since its switch covers every
    /// folder on that profile.
    static var savedLoginsTitle: String { MenuStrings().savedLoginsFolder }
    static var namedProfileSavedLoginsTitle: String { MenuStrings().savedLoginsProfile }
    static func savedLoginsTitle(_ logins: SessionProfileLogins, strings: MenuStrings = MenuStrings()) -> String {
        logins.folder == nil ? strings.savedLoginsProfile : strings.savedLoginsFolder
    }
    static func savedLoginsToolTip(_ logins: SessionProfileLogins, isOn: Bool, strings: MenuStrings = MenuStrings()) -> String {
        if let folder = logins.folder { return strings.savedLoginsToolTip(folder: folder, isOn: isOn) }
        return strings.savedLoginsToolTip(profile: logins.name, isOn: isOn)
    }

    /// The item in a session's submenu that ends the session, as `/clear` does.
    static var endSessionTitle: String { MenuStrings().endSession }
    static var endSessionToolTip: String { MenuStrings().endSessionToolTip }

    /// The card's and a submenu's words for when a wait gives up.
    static func answerBy(_ time: String) -> String { MenuStrings().answerBy(time) }
    static func takeOverBy(_ time: String) -> String { MenuStrings().takeOverBy(time) }
    /// The card's text item: its title names the session before the question, and its subtitle when it gives up before the
    /// detail, so the plain drawing, VoiceOver and the fallback window carry both.
    static func cardQuestionTitle(session: String, prompt: String, strings: MenuStrings = MenuStrings()) -> String {
        strings.questionTitle(session: session, prompt: prompt)
    }
    /// `dueLine` is when it gives up as a line of its own ("Answer by 9:59 AM"), `detail` the question's detail.
    static func cardQuestionSubtitle(dueLine: String?, detail: String?, strings: MenuStrings = MenuStrings()) -> String? {
        strings.joined([dueLine, detail].compactMap { $0 }.filter { !$0.isEmpty })
    }
    /// "<session> · answer by <time>": the card's eyebrow, and the start of each answer's accessibility help.
    static func eyebrow(session: String, due: String?, strings: MenuStrings = MenuStrings()) -> String {
        strings.joined([session, due].compactMap { $0 }) ?? session
    }
    /// What the card says once its wait ended while the menu was open; its answers are dimmed.
    static var questionEndedNote: String { MenuStrings().questionEnded }
    static var handoffEndedNote: String { MenuStrings().handoffEnded }
    /// The handoff card's lines.
    static func handoffReasonLine(_ reason: String) -> String { MenuStrings().handoffReason(reason) }
    static var handoffHandBackLine: String { MenuStrings().handBack }
    /// The VoiceOver value of a waiting session's row.
    static var waitingValue: String { MenuStrings().waitingValue }

    /// More Sessions' and Recent Sessions' subtitles.
    static func moreSubtitle(_ count: Int, strings: MenuStrings = MenuStrings()) -> String { strings.moreSessionsCount(count) }
    static func recentSubtitle(_ count: Int, strings: MenuStrings = MenuStrings()) -> String { strings.recentSessionsCount(count) }

    // MARK: Building

    /// The items for `rows` at the top of the status menu, in order (see the type). `focus` names the clicked question or
    /// handoff, which becomes the card.
    static func items(
        for rows: [SessionMenuRow], focus: StatusMenuFocus? = nil, handlers: SessionMenuHandlers, style: SessionMenuStyle = SessionMenuStyle()
    ) -> [NSMenuItem] {
        items(for: StatusMenuLayout(rows: rows, focus: focus), handlers: handlers, style: style)
    }

    /// The same, with each handler given on its own (the tests' form).
    static func items(
        for rows: [SessionMenuRow], choose: (@MainActor (String) -> Void)? = nil,
        answer: (@MainActor (Int, SessionApprovalRow.Choice) -> Void)? = nil,
        turnOffReadOnly: (@MainActor (String) -> Void)? = nil,
        setProfileKeepsSavedLogins: (@MainActor (SessionProfileLogins, Bool) -> Void)? = nil,
        endSession: (@MainActor (String) -> Void)? = nil, focus: StatusMenuFocus? = nil, style: SessionMenuStyle = SessionMenuStyle()
    ) -> [NSMenuItem] {
        items(for: rows, focus: focus, handlers: SessionMenuHandlers(
            choose: choose, answer: answer, turnOffReadOnly: turnOffReadOnly, setProfileKeepsSavedLogins: setProfileKeepsSavedLogins,
            endSession: endSession), style: style)
    }

    static func items(for layout: StatusMenuLayout, handlers: SessionMenuHandlers, style: SessionMenuStyle) -> [NSMenuItem] {
        let strings = style.strings
        var items: [NSMenuItem] = []
        if let card = layout.card {
            items += waitingSection(card, count: layout.waitingSessions, handlers: handlers, style: style)
        }
        if layout.rows.isEmpty {
            items.append(emptyItem(style: style))
        } else {
            items.append(.sectionHeader(title: strings.sessionsHeader))
            items += layout.rows.map { rowItem(for: $0, cardApprovalID: layout.card?.approvalID, cardHasHandoff: isHandoffCard(layout.card, of: $0),
                                               handlers: handlers, style: style) }
            if !layout.foldedRows.isEmpty {
                let more = NSMenuItem(title: strings.moreSessions, action: nil, keyEquivalent: "")
                more.subtitle = moreSubtitle(layout.foldedRows.count, strings: strings)
                more.image = symbol("ellipsis.circle")
                more.tag = moreSessionsTag
                let submenu = submenuNamed(strings.moreSessions)
                for row in layout.foldedRows {
                    submenu.addItem(rowItem(for: row, cardApprovalID: nil, cardHasHandoff: false, handlers: handlers, style: style))
                }
                more.submenu = submenu
                items.append(more)
            }
        }
        if !layout.recentRows.isEmpty {
            items.append(.separator())
            items.append(recentItem(for: layout.recentRows, handlers: handlers, style: style))
        }
        return items
    }

    private static func isHandoffCard(_ card: StatusMenuLayout.Card?, of row: SessionMenuRow) -> Bool {
        if case .handoff(_, let cardRow)? = card, cardRow.claudeSessionID == row.claudeSessionID { return true }
        return false
    }

    /// The empty menu's item (ofs-xjx): "No sessions" and the hint, or "Agents are paused" and what that means, with one
    /// VoiceOver label. Drawn, its view (`EmptyMenuView`) shows them beside the sleeping cat in the spotlight's light (the
    /// moth at the lamp in Dark Mode; the light off while paused), the hint wrapped. Plain, it is a disabled item with the
    /// same words, the hint cut in the middle to a row's line budget as every standard row's line is, since a standard
    /// item would widen the menu rather than cut it; the whole hint is then its tooltip, and VoiceOver reads it whole.
    static func emptyItem(style: SessionMenuStyle) -> NSMenuItem {
        let content = EmptyMenuView.Content(strings: style.strings, paused: style.paused)
        let item = NSMenuItem(title: content.title, action: nil, keyEquivalent: "")
        item.subtitle = content.hint
        item.isEnabled = false
        item.tag = emptyItemTag
        item.setAccessibilityLabel(content.accessibilityLabel)
        if style.drawing == .cards {
            item.view = EmptyMenuView(content: content)
        } else {
            let cut = rowSubtitle(content.hint)
            item.subtitle = cut
            if cut != content.hint { item.toolTip = content.hint }
        }
        return item
    }

    /// A submenu (More Sessions, Recent Sessions, a session's): 400 points wide, as the main menu is (ofs-3e4), so every
    /// submenu has one width too and one refilled while open keeps it; its items are cut to fit it as the main menu's are.
    private static func submenuNamed(_ title: String) -> NSMenu {
        let menu = NSMenu(title: title)
        menu.minimumWidth = StatusMenuCard.menuWidth
        // Informational items have no action; with auto-enabling off they keep the state set here.
        menu.autoenablesItems = false
        return menu
    }

    /// An SF Symbol as a template image for a standard item; nil when the system has none by that name.
    static func symbol(_ name: String, description: String? = nil) -> NSImage? {
        let image = NSImage(systemSymbolName: name, accessibilityDescription: description)
        image?.isTemplate = true
        return image
    }

    /// Sets `item`'s action to run `body` (the item keeps its target alive; a menu item holds its target weakly).
    static func setAction(_ item: NSMenuItem, beginPersonAction: PersonActionBegin? = nil, _ body: @escaping @MainActor () -> Void) {
        let action = MenuClosureAction()
        action.beginPersonAction = beginPersonAction
        action.body = body
        item.action = #selector(MenuClosureAction.runClosureAction(_:))
        item.target = action
        item.representedObject = action
    }

    /// A disabled item that reads as text, in the label color, so it is not dimmed: a question, a line of an offer. Its
    /// title's lines are broken to fit the menu's width (ofs-3e4): never cut, never wider than the menu, even when a view
    /// draws the item (AppKit still widens the menu for a view item's long title).
    private static func textItem(_ text: String, subtitle: String? = nil, tag: Int) -> NSMenuItem {
        let title = wrappedTitle(text)
        let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
        if title != text { item.representedObject = FullText(text: text) }
        item.attributedTitle = NSAttributedString(string: title, attributes: [.foregroundColor: NSColor.labelColor,
                                                                               .font: NSFont.menuFont(ofSize: 0)])
        item.subtitle = subtitle
        item.isEnabled = false
        item.tag = tag
        return item
    }

    /// A text item's title as the menu shows it (ofs-3e4): its lines broken at word boundaries to fit the 400-point menu
    /// beside the submenu arrows of the session rows below it.
    static func wrappedTitle(_ text: String) -> String {
        MenuText.wrapped(text, font: MenuText.titleFont, width: MenuText.submenuTitleWidth)
    }

    /// The whole text of a text item, as it read before its lines were broken.
    static func fullText(of item: NSMenuItem) -> String {
        (item.representedObject as? FullText)?.text ?? item.title
    }

    /// A text item's words before `wrappedTitle` broke them, kept as the item's represented object.
    final class FullText: NSObject {
        let text: String
        init(text: String) { self.text = text }
    }

    // MARK: The card

    /// The card's items: the text, the frame line, then the answers, and Show Full Question… when the card cuts the
    /// question (see the type). With `style.answersAsRows` the drawn card's answers and frame line are standard rows.
    static func cardItems(_ card: StatusMenuLayout.Card, handlers: SessionMenuHandlers, style: SessionMenuStyle) -> [NSMenuItem] {
        let drawn = style.drawing == .cards
        let answerViews = drawn && !style.answersAsRows
        let least: CGFloat? = drawn && style.keepsAnswersLow ? StatusMenuCard.minimumTextHeight : nil
        let strings = style.strings
        switch card {
        case .approval(let approval, let row):
            let time = approval.deadline.map { MenuText.time($0, locale: style.locale, timeZone: style.timeZone) }
            let due = time.map(strings.answerBy)
            let eyebrow = Self.eyebrow(session: row.title, due: due, strings: strings)
            let text = textItem(cardQuestionTitle(session: row.title, prompt: approval.prompt, strings: strings),
                                subtitle: cardQuestionSubtitle(dueLine: time.map(strings.answerByLine), detail: approval.detail, strings: strings),
                                tag: questionTextTag)
            text.toolTip = eyebrow
            text.setAccessibilityLabel(strings.phrases([eyebrow, approval.prompt, approval.detail].compactMap { $0 }))
            let textView = QuestionCardTextView(content: .init(session: row.title, due: due, prompt: approval.prompt,
                                                               details: [approval.detail].compactMap { $0 },
                                                               site: approval.address?.host(percentEncoded: false)), drawing: style.drawing,
                                                strings: strings, minimumHeight: least)
            textView.pointerGuard = style.pointerGuard
            textView.closesCard = drawn && style.answersAsRows
            text.view = textView
            var items = [text]
            if let frameLine = approval.frameLine {
                let frame = frameItem(frameLine, strings: strings)
                if answerViews { frame.view = QuestionCardFrameView(text: frameLine) }
                items.append(frame)
            }
            let choices = approval.choices.filter { $0 != .deny } + approval.choices.filter { $0 == .deny }
            for (index, choice) in choices.enumerated() {
                let item = answerItem(approval, choice, answer: handlers.answer, context: eyebrow, strings: strings)
                if answerViews {
                    item.view = QuestionCardAnswerView(
                        symbolName: choice.symbolName,
                        layout: .init(isFirst: index == 0, gapBefore: choice == .deny && index > 0, isLast: index == choices.count - 1),
                        pointerGuard: style.pointerGuard, keepsMenuOpen: true)
                } else if drawn, choice == .deny, index > 0 {
                    // Standard rows under the drawn text: a separator sets Deny apart, as the card's hairline does.
                    items.append(cardSeparator())
                }
                items.append(item)
            }
            // A question the card cuts: Show Full Question…, set apart after Deny, for the keyboard and VoiceOver; the "?"
            // in the card's corner sends the same action (ofs-gft).
            if textView.isCut {
                let full = fullQuestionItem(approval, show: handlers.showQuestion, context: eyebrow, strings: strings)
                textView.fullQuestionItem = full
                items += [cardSeparator(), full]
            }
            return items
        case .handoff(let handoff, let row):
            let time = handoff.deadline.map { MenuText.time($0, locale: style.locale, timeZone: style.timeZone) }
            let due = time.map(strings.takeOverBy)
            let lines = handoffLines(handoff.reason, strings: strings)
            let eyebrow = Self.eyebrow(session: row.title, due: due, strings: strings)
            let text = textItem(cardQuestionTitle(session: row.title, prompt: strings.handoffPrompt, strings: strings),
                                subtitle: cardQuestionSubtitle(dueLine: time.map(strings.takeOverByLine), detail: strings.sentences(lines),
                                                               strings: strings),
                                tag: questionTextTag)
            text.toolTip = eyebrow
            text.setAccessibilityLabel(strings.phrases([eyebrow, strings.handoffPrompt] + lines))
            let textView = QuestionCardTextView(content: .init(session: row.title, due: due, prompt: strings.handoffPrompt,
                                                               details: lines), drawing: style.drawing, strings: strings,
                                                limitsLines: false, minimumHeight: least)
            textView.closesCard = drawn && style.answersAsRows
            text.view = textView
            let show = handoffShowItem(row, choose: handlers.choose, context: eyebrow, strings: strings)
            if answerViews {
                show.view = QuestionCardAnswerView(symbolName: "eye", layout: .init(isFirst: true, gapBefore: false, isLast: true),
                                                   pointerGuard: style.pointerGuard)
            }
            return [text, show]
        }
    }

    /// A separator inside the card, which does not end its items (`cardSeparatorTag`).
    static func cardSeparator() -> NSMenuItem {
        let separator = NSMenuItem.separator()
        separator.tag = cardSeparatorTag
        return separator
    }

    /// The card's Show Full Question… (ofs-gft): a standard item that opens the question window, with the question's own
    /// identifier (`fullQuestionIdentifier`). Without `show` it is dimmed.
    static func fullQuestionItem(_ approval: SessionApprovalRow, show: (@MainActor (Int) -> Void)?, context: String,
                                 strings: MenuStrings) -> NSMenuItem {
        let item = NSMenuItem(title: strings.fullQuestion, action: nil, keyEquivalent: "")
        item.image = symbol("questionmark.circle")
        item.toolTip = strings.fullQuestionToolTip
        item.tag = fullQuestionItemTag
        item.identifier = fullQuestionIdentifier(approvalID: approval.id)
        item.setAccessibilityLabel(strings.phrases(strings.fullQuestion, approval.prompt))
        item.setAccessibilityHelp(strings.phrases(context, strings.fullQuestionToolTip))
        item.setAccessibilityUserInputLabels([strings.fullQuestion])
        item.isEnabled = show != nil
        if let show {
            let id = approval.id
            setAction(item) { show(id) }
        }
        return item
    }

    /// The identifier of question `approvalID`'s Show Full Question… item.
    static func fullQuestionIdentifier(approvalID: Int) -> NSUserInterfaceItemIdentifier {
        NSUserInterfaceItemIdentifier("offstage.question.\(approvalID).full")
    }

    /// The handoff's lines beneath its question: the agent's words when it gave any, then how to hand the page back.
    static func handoffLines(_ reason: String?, strings: MenuStrings) -> [String] {
        [reason.map(strings.handoffReason), strings.handBack].compactMap { $0 }
    }

    /// Shows the card's text item as ended (its wait ended while the menu was open): the note as its title, the session and
    /// question beneath, in the text color of a dimmed item; its view dims its text in place, so nothing moves.
    static func showEnded(_ text: NSMenuItem, note: String, strings: MenuStrings = MenuStrings()) {
        let was = fullText(of: text)
        text.attributedTitle = NSAttributedString(string: note, attributes: [.foregroundColor: NSColor.secondaryLabelColor,
                                                                              .font: NSFont.menuFont(ofSize: 0)])
        text.representedObject = nil
        text.subtitle = was
        text.setAccessibilityLabel(strings.phrases(note, was))
        (text.view as? QuestionCardTextView)?.showEnded(note)
    }

    /// What an answer item answers: a question, by its id, or a handoff, by its Claude session.
    enum Wait: Equatable {
        case approval(Int)
        case handoff(String)
    }

    /// The wait an answer item's identifier names (`approvalChoiceIdentifier`, `handoffShowIdentifier`); nil for any other
    /// identifier.
    static func wait(of identifier: NSUserInterfaceItemIdentifier?) -> Wait? {
        guard let raw = identifier?.rawValue else { return nil }
        if raw.hasPrefix("offstage.approval.") {
            let parts = raw.dropFirst("offstage.approval.".count).split(separator: ".", maxSplits: 1)
            return parts.first.flatMap { Int($0) }.map(Wait.approval)
        }
        if raw.hasPrefix("offstage.handoff."), raw.hasSuffix(".show") {
            let session = raw.dropFirst("offstage.handoff.".count).dropLast(".show".count)
            return session.isEmpty ? nil : .handoff(String(session))
        }
        return nil
    }

    /// The frame line of a question from a frame of another site, as its own disabled item.
    private static func frameItem(_ line: String, strings: MenuStrings) -> NSMenuItem {
        let item = textItem(line, tag: questionTextTag)
        item.image = symbol("exclamationmark.triangle", description: strings.warning)
        return item
    }

    /// The handoff card's Show Session.
    private static func handoffShowItem(_ row: SessionMenuRow, choose: (@MainActor (String) -> Void)?, context: String,
                                        strings: MenuStrings) -> NSMenuItem {
        let item = NSMenuItem(title: strings.showSession, action: nil, keyEquivalent: "")
        item.image = symbol("eye")
        item.toolTip = strings.handoffShowToolTip
        item.tag = approvalItemTag
        item.setAccessibilityLabel(strings.handoffShowLabel(session: row.title))
        item.setAccessibilityHelp(strings.phrases(context, strings.handoffShowToolTip))
        item.setAccessibilityUserInputLabels([strings.showSession])
        item.isEnabled = false
        if let id = row.claudeSessionID {
            item.identifier = handoffShowIdentifier(claudeSessionID: id)
            if let choose {
                setAction(item) { choose(id) }
                item.isEnabled = row.canReveal
            }
        }
        return item
    }

    /// One answer to `approval`: on the card and in a submenu alike. Without `answer` it is dimmed and does nothing.
    /// `context` ("<session> · answer by <time>") starts its accessibility help.
    static func answerItem(
        _ approval: SessionApprovalRow, _ choice: SessionApprovalRow.Choice, answer: (@MainActor (Int, SessionApprovalRow.Choice) -> Void)?,
        context: String? = nil, strings: MenuStrings = MenuStrings()
    ) -> NSMenuItem {
        let title = strings.title(choice), toolTip = strings.toolTip(choice)
        let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
        item.image = symbol(choice.symbolName)
        item.tag = approvalItemTag
        item.identifier = approvalChoiceIdentifier(approvalID: approval.id, choice: choice)
        item.toolTip = toolTip
        // VoiceOver reads the answer first, then its question, which is an item of its own, and where the request comes
        // from; after a pause, whose question it is and when it gives up, then what the answer does.
        item.setAccessibilityLabel(strings.answerLabel(choice: title, prompt: approval.prompt, frameLine: approval.frameLine))
        item.setAccessibilityHelp(strings.phrases([context, toolTip].compactMap { $0 }) ?? toolTip)
        // Voice Control's "Click Allow Once" names the answer alone, not its whole label.
        item.setAccessibilityUserInputLabels([title])
        item.isEnabled = answer != nil
        if let answer {
            let id = approval.id
            setAction(item) { answer(id, choice) }
        }
        return item
    }

    /// The identifier of the item of question `approvalID`'s answer `choice`.
    static func approvalChoiceIdentifier(approvalID: Int, choice: SessionApprovalRow.Choice) -> NSUserInterfaceItemIdentifier {
        NSUserInterfaceItemIdentifier("offstage.approval.\(approvalID).\(choice.rawValue)")
    }

    /// The identifier of the handoff card's Show Session for a session.
    static func handoffShowIdentifier(claudeSessionID: String) -> NSUserInterfaceItemIdentifier {
        NSUserInterfaceItemIdentifier("offstage.handoff.\(claudeSessionID).show")
    }

    /// The answer whose item a click on question `approvalID`'s notification highlights (ofs-4hx): Allow for This Session,
    /// or Allow Once for a question without it (a passkey's creation); nil when no row holds the question or it offers
    /// neither.
    static func highlightChoice(in rows: [SessionMenuRow], approvalID: Int) -> SessionApprovalRow.Choice? {
        guard let approval = rows.lazy.flatMap(\.approvals).first(where: { $0.id == approvalID }) else { return nil }
        return [.allowForSession, .allowOnce].first { approval.choices.contains($0) }
    }

    /// A question's items in a session's submenu: when it gives up (a section header), the question, the frame line, a
    /// separator, then each answer, Deny last. Without `answer` the answers are dimmed. `session` (the row's title) and
    /// when it gives up start each answer's accessibility help.
    static func approvalItems(
        for approval: SessionApprovalRow, answer: (@MainActor (Int, SessionApprovalRow.Choice) -> Void)?,
        style: SessionMenuStyle = SessionMenuStyle(), session: String? = nil
    ) -> [NSMenuItem] {
        let strings = style.strings
        var items: [NSMenuItem] = []
        let due = approval.deadline.map { MenuText.time($0, locale: style.locale, timeZone: style.timeZone) }
        if let due { items.append(.sectionHeader(title: strings.answerByLine(due))) }
        items.append(textItem(approval.prompt, subtitle: approval.detail, tag: questionTextTag))
        if let frameLine = approval.frameLine { items.append(frameItem(frameLine, strings: strings)) }
        items.append(.separator())
        let choices = approval.choices.filter { $0 != .deny } + approval.choices.filter { $0 == .deny }
        let context = session.map { Self.eyebrow(session: $0, due: due.map(strings.answerBy), strings: strings) }
        for choice in choices {
            let item = answerItem(approval, choice, answer: answer, context: context, strings: strings)
            // Drawn, a click on the answer keeps the menu open, as the card's does (ofs-ly1).
            if style.drawing == .cards {
                item.view = QuestionCardAnswerView(symbolName: choice.symbolName, layout: .init(isFirst: false, gapBefore: false, isLast: false),
                                                   pointerGuard: style.pointerGuard, style: .row, keepsMenuOpen: true)
            }
            items.append(item)
        }
        return items
    }

    // MARK: Session rows

    /// The image of a row's state: a shape of its own for each, the waiting one in orange.
    static func stateSymbol(for row: SessionMenuRow) -> String? {
        switch row.badge {
        case .needsYou: "exclamationmark.circle"
        case .driving: "waveform"
        case .paused: "pause.circle"
        case .shown: "eye"
        case .detached: nil
        // Read-only is a pencil struck through: the padlock means only a secure connection, in the session window's address
        // field.
        default: row.isReadOnly ? "pencil.slash" : "moon"
        }
    }

    private static func stateImage(for row: SessionMenuRow, strings: MenuStrings) -> NSImage? {
        guard let name = stateSymbol(for: row) else { return nil }
        let words = row.stateWord(strings)
        guard row.badge == .needsYou else { return symbol(name, description: words) }
        let image = NSImage(systemSymbolName: name, accessibilityDescription: words)?
            .withSymbolConfiguration(.init(paletteColors: [.systemOrange]))
        image?.isTemplate = false
        return image
    }

    /// A row's title as the menu shows it (ofs-3e4): cut in the middle to fit beside the image and a submenu's arrow, in
    /// points in the menu's font, and to the title budget.
    static func rowTitle(_ title: String) -> String {
        MenuText.fitted(title, font: MenuText.titleFont, width: MenuText.submenuTitleWidth, limit: MenuText.titleBudget)
    }

    /// A row's line as the menu shows it: cut in the middle to one line of the subtitle's font, and to its budget.
    static func rowSubtitle(_ line: String) -> String {
        MenuText.fitted(line, font: MenuText.subtitleFont, width: MenuText.subtitleWidth, limit: MenuText.subtitleBudget)
    }

    /// A session's row: the title and the line beneath it, cut in the middle, the state's icon, the full text in the
    /// VoiceOver label, and the submenu of its questions and items. The row itself does nothing when chosen.
    static func rowItem(
        for row: SessionMenuRow, cardApprovalID: Int?, cardHasHandoff: Bool, handlers: SessionMenuHandlers, style: SessionMenuStyle
    ) -> NSMenuItem {
        let strings = style.strings
        let title = rowTitle(row.title)
        let line = row.menuSubtitle(strings)
        let subtitle = line.map(rowSubtitle)
        let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
        item.subtitle = subtitle
        item.image = stateImage(for: row, strings: strings)
        item.tag = sessionRowTag
        // No tooltip: it would cover the row's submenu (ofs-d7w). The session's identity is a line in the submenu, and
        // VoiceOver reads the title and line uncut, the identity as help.
        item.setAccessibilityLabel(row.accessibilityLabel(strings))
        if let identity = row.toolTip { item.setAccessibilityHelp(identity) }
        item.setAccessibilityUserInputLabels([row.title])
        if row.isWaiting { item.setAccessibilityValue(strings.waitingValue) }
        // The row does nothing when chosen, so it can name its session for the menu's swap (ofs-ly1).
        item.representedObject = row.claudeSessionID
        let submenu = sessionSubmenu(for: row, cardApprovalID: cardApprovalID, cardHasHandoff: cardHasHandoff, handlers: handlers, style: style)
        if !submenu.items.isEmpty { item.submenu = submenu }
        return item
    }

    /// A session's submenu: its questions not on the card (nor in `hiding`, the ones the person answered in the open menu),
    /// then Show Session, Turn Off Read-Only, the saved-logins switch, and after a separator End Session with the session's
    /// identity as a disabled line above it (folder · id · profile, with the row's whole title beneath when the row cuts it;
    /// ofs-d7w), each only with its handler and for a row with a Claude session id.
    static func sessionSubmenu(
        for row: SessionMenuRow, cardApprovalID: Int? = nil, cardHasHandoff: Bool = false, handlers: SessionMenuHandlers,
        style: SessionMenuStyle = SessionMenuStyle(), hiding: Set<Int> = []
    ) -> NSMenu {
        let menu = submenuNamed(row.title)
        fillSessionSubmenu(menu, for: row, cardApprovalID: cardApprovalID, cardHasHandoff: cardHasHandoff, handlers: handlers,
                           style: style, hiding: hiding)
        return menu
    }

    /// Puts a session's submenu items (see `sessionSubmenu`) in `menu`, which is empty: the menu's swap refills a submenu
    /// in place, so one open stays open (ofs-ly1).
    static func fillSessionSubmenu(
        _ menu: NSMenu, for row: SessionMenuRow, cardApprovalID: Int?, cardHasHandoff: Bool, handlers: SessionMenuHandlers,
        style: SessionMenuStyle, hiding: Set<Int>
    ) {
        for approval in row.approvals where approval.id != cardApprovalID && !hiding.contains(approval.id) {
            if !menu.items.isEmpty { menu.addItem(.separator()) }
            approvalItems(for: approval, answer: handlers.answer, style: style, session: row.title).forEach(menu.addItem)
        }
        let strings = style.strings
        if let handoff = row.handoff, !cardHasHandoff {
            if !menu.items.isEmpty { menu.addItem(.separator()) }
            let lines = handoffLines(handoff.reason, strings: strings)
            menu.addItem(textItem(strings.handoffPrompt, subtitle: strings.sentences(lines), tag: questionTextTag))
        }
        guard let id = row.claudeSessionID else { return }
        var sessionItems: [NSMenuItem] = []
        if let choose = handlers.choose {
            let show = NSMenuItem(title: strings.showSession, action: nil, keyEquivalent: "")
            show.image = symbol("eye")
            show.toolTip = row.handoff != nil ? strings.handoffShowToolTip : strings.showSessionToolTip
            setAction(show) { choose(id) }
            show.isEnabled = row.canReveal
            sessionItems.append(show)
        }
        if row.isReadOnly, let turnOff = handlers.turnOffReadOnly {
            let item = NSMenuItem(title: strings.turnOffReadOnly, action: nil, keyEquivalent: "")
            item.toolTip = strings.turnOffReadOnlyToolTip
            setAction(item) { turnOff(id) }
            sessionItems.append(item)
        }
        if let logins = row.profileLogins, let set = handlers.setProfileKeepsSavedLogins {
            sessionItems.append(savedLoginsItem(for: logins, set: set, home: style.home, strings: strings))
        }
        if let unload = handlers.unloadNow, let item = unloadNowItem(for: row, strings: strings, unload: { unload(id) }) {
            sessionItems.append(item)
        }
        if !sessionItems.isEmpty, !menu.items.isEmpty { menu.addItem(.separator()) }
        sessionItems.forEach(menu.addItem)
        if let end = handlers.endSession {
            if !menu.items.isEmpty { menu.addItem(.separator()) }
            if let identity = identityItem(for: row, strings: strings) { menu.addItem(identity) }
            let item = NSMenuItem(title: strings.endSession, action: nil, keyEquivalent: "")
            item.toolTip = strings.endSessionToolTip
            setAction(item) { end(id) }
            menu.addItem(item)
        }
    }

    /// The tag of the identity line in a session's submenu.
    static let identityItemTag = 0x5E5B

    /// A session's identity in its submenu, above End Session (ofs-d7w): a disabled line, `folder · id · profile`, with the
    /// row's whole title beneath when the row cuts it. What the row's tooltip said before it left the row, where it covered
    /// the submenu. Nil for a row made without one.
    static func identityItem(for row: SessionMenuRow, strings: MenuStrings = MenuStrings()) -> NSMenuItem? {
        guard let identity = row.toolTip else { return nil }
        let shown = MenuText.fitted(identity, font: MenuText.titleFont, width: MenuText.titleWidth)
        let item = NSMenuItem(title: shown, action: nil, keyEquivalent: "")
        item.isEnabled = false
        item.tag = identityItemTag
        if shown != identity { item.toolTip = identity }
        let title = rowTitle(row.title)
        if title != row.title { item.subtitle = row.title }
        item.setAccessibilityLabel(title != row.title ? strings.identityLabel(title: row.title, identity: identity) : identity)
        return item
    }

    /// The profile's saved-logins switch: checked while the profile's future sessions keep no saved logins; its subtitle the
    /// folder (home as `~`) or the profile's name; choosing it asks for the state its check does not show now.
    static func savedLoginsItem(
        for logins: SessionProfileLogins, set: @escaping @MainActor (SessionProfileLogins, Bool) -> Void, home: String? = NSHomeDirectory(),
        strings: MenuStrings = MenuStrings()
    ) -> NSMenuItem {
        let item = NSMenuItem(title: savedLoginsTitle(logins, strings: strings), action: nil, keyEquivalent: "")
        item.state = logins.keepsSavedLogins ? .off : .on
        item.toolTip = savedLoginsToolTip(logins, isOn: !logins.keepsSavedLogins, strings: strings)
        if logins.folder != nil {
            item.subtitle = (MenuText.folderPath(ofStoreKey: logins.storeKey).map { MenuText.shortPath($0, home: home, limit: MenuText.subtitleBudget) }
                ?? logins.folder).map(rowSubtitle)
        } else {
            item.subtitle = logins.name
        }
        setAction(item) { set(logins, !logins.keepsSavedLogins) }
        item.isEnabled = logins.isEditable
        return item
    }

    // MARK: Recent Sessions

    /// Recent Sessions: the detached sessions, each showing its session, then End All Recent Sessions.
    static func recentItem(for rows: [SessionMenuRow], handlers: SessionMenuHandlers, style: SessionMenuStyle = SessionMenuStyle()) -> NSMenuItem {
        let strings = style.strings
        let item = NSMenuItem(title: strings.recentSessions, action: nil, keyEquivalent: "")
        item.subtitle = recentSubtitle(rows.count, strings: strings)
        item.image = symbol("clock")
        let submenu = submenuNamed(strings.recentSessions)
        for row in rows {
            let recent = NSMenuItem(title: rowTitle(row.title), action: nil, keyEquivalent: "")
            recent.subtitle = row.menuSubtitle(strings).map(rowSubtitle)
            recent.tag = sessionRowTag
            // No tooltip, as on the sessions' rows (ofs-d7w): it would cover the rows beneath. VoiceOver reads the title
            // and line uncut, the identity as help.
            recent.setAccessibilityLabel(row.accessibilityLabel(strings))
            if let identity = row.toolTip { recent.setAccessibilityHelp(identity) }
            recent.isEnabled = false
            if let choose = handlers.choose, let id = row.claudeSessionID {
                if let keep = handlers.keepSession {
                    // With a Keep handler the row opens a submenu: Show Session, then Keep (`SessionKeepItems`).
                    recent.submenu = SessionKeepItems.recentSubmenu(for: row, id: id, choose: choose, keep: keep, strings: strings)
                    recent.isEnabled = true
                } else {
                    setAction(recent) { choose(id) }
                    recent.isEnabled = row.canReveal
                }
            }
            submenu.addItem(recent)
        }
        let ids = rows.compactMap(\.claudeSessionID)
        if let end = handlers.endSession, !ids.isEmpty {
            submenu.addItem(.separator())
            let endAll = NSMenuItem(title: strings.endAllRecent, action: nil, keyEquivalent: "")
            endAll.toolTip = strings.endAllRecentToolTip
            setAction(endAll) { ids.forEach(end) }
            submenu.addItem(endAll)
        }
        item.submenu = submenu
        return item
    }
}

extension SessionApprovalRow.Choice {
    /// The SF Symbol of the answer's item.
    var symbolName: String {
        switch self {
        case .allowOnce: "1.circle"
        case .allowForSession: "checkmark.shield"
        case .deny: "xmark"
        }
    }
}

extension String {
    /// Nil for an empty string.
    var nilIfEmpty: String? { isEmpty ? nil : self }
}
