import AppKit
import Foundation
import Testing

@testable import HostShell

// Return on a card (ofs-a69), one width with no empty gap (ofs-3e4), the question pop-out (ofs-gft) and the held page's
// row line (ofs-ml8.4). Every menu is built in memory and never opened; no window is ordered in; the pointer, the clock,
// the animation's steps and the scheduler are stand-ins.

/// 2026-12-17 12:00 UTC.
private let noon = Date(timeIntervalSince1970: 1_797_508_800)
private let utc = TimeZone(identifier: "UTC")!
private let english = Locale(identifier: "en_US")

private let loginPrompt = "Use the login \u{201C}Router\u{201D} on https://site.example?"
private let loginDetail = "An agent wants to sign in with it. It never sees the password."
private let longPrompt = "Use the login \u{201C}Shared operations account for the vendor portal and its billing pages\u{201D} on "
    + "https://accounts.billing.vendor-portal.example.com:8443 for the reconciliation of the quarterly invoices?"
private let frameLine = "It comes from a frame of https://login.example.net inside https://vendor.example."

private func session(_ id: String, name: String, approvals: [SessionApprovalRow] = [], tab: String = "Tab",
                     folder: String = "/private/tmp/placeholder-home/Projects/project", heldPage: SessionHeldPage? = nil,
                     isDetached: Bool = false, paused: Bool = false, profileLogins: SessionProfileLogins? = nil) -> SessionMenuRow {
    var facts = SessionMenuFacts(
        claudeSessionID: id, sessionName: name, projectFolder: folder, profile: "project~3f9a2c1d5e6b", tabTitle: tab,
        isDetached: isDetached, keepUntil: nil, callsWorking: 0, callsWaitingForHuman: 0, isPaused: paused, canReveal: true,
        isReadOnly: false, approvals: approvals, profileLogins: profileLogins)
    facts.heldPage = heldPage
    return SessionMenuRow(facts, now: noon, locale: english, timeZone: utc)
}

/// Two sessions wait: the checkout flow's login is due first, then the vendor portal's passkey with a frame line.
private func twoQuestions(prompt: String = loginPrompt) -> [SessionMenuRow] {
    [
        session("docs-0001", name: "Docs research"),
        session("checkout-0003", name: "Checkout flow", approvals: [
            SessionApprovalRow(id: 11, prompt: prompt, detail: loginDetail, deadline: noon.addingTimeInterval(60)),
        ]),
        session("vendor-0004", name: "Vendor portal", approvals: [
            SessionApprovalRow(id: 12, prompt: "Sign in to login.example.net with the agent's passkey?", choices: [.allowOnce, .allowForSession, .deny],
                               frameLine: frameLine, deadline: noon.addingTimeInterval(120)),
        ]),
    ]
}

private let wideOrigin = "https://accounts.billing.vendor-portal-production.example.com:8443"
private let wideTitlePrompt = "Use the login \u{201C}Shared Operations Account - Vendor Portal and Billing (ADMIN)\u{201D} on \(wideOrigin)?"

/// Twelve live sessions and a recent one: three wait (a long login title on a long origin with a port, a loopback login
/// over http with a long session name, a framed passkey), nine are idle with long names, tabs and folders, so four fold
/// into More Sessions; the ended one is under Recent Sessions.
private func twelveSessions() -> [SessionMenuRow] {
    let longName = "An unusually long session name that the agent chose for this particular piece of work"
    let longTab = "A page title that goes on and on well past what the menu can show in one line of text"
    let longFolder = "/private/tmp/placeholder-home/Projects/a-folder-with-a-remarkably-long-name-for-a-project"
    var rows = [
        session("checkout-0003", name: "Checkout flow", approvals: [
            SessionApprovalRow(id: 11, prompt: wideTitlePrompt, detail: loginDetail, deadline: noon.addingTimeInterval(60),
                               address: URL(string: wideOrigin)),
        ]),
        session("router-0005", name: longName, approvals: [
            SessionApprovalRow(id: 13, prompt: "Use the login \u{201C}Router admin\u{201D} on http://127.0.0.1:18461?", detail: loginDetail,
                               deadline: noon.addingTimeInterval(90), address: URL(string: "http://127.0.0.1:18461")),
        ], tab: longTab, folder: longFolder),
        session("vendor-0004", name: "Vendor portal", approvals: [
            SessionApprovalRow(id: 12, prompt: "Sign in to login.example.net with the agent's passkey?", choices: [.allowOnce, .allowForSession, .deny],
                               frameLine: frameLine, deadline: noon.addingTimeInterval(120), address: URL(string: "https://login.example.net")),
        ]),
    ]
    for index in 1...9 {
        let folder = longFolder + "-\(index)"
        rows.append(session("idle-000\(index)", name: "\(longName) \(index)", tab: longTab, folder: folder,
                            profileLogins: SessionProfileLogins(storeKey: "folder:" + folder, name: "project", folder: folder)))
    }
    rows.append(session("recent-0001", name: longName + " that ended", tab: longTab, folder: longFolder, isDetached: true))
    return rows
}

/// The width of `menu` and of every submenu under it, each with the way to it.
@MainActor
private func menuWidths(_ menu: NSMenu, path: String = "the main menu") -> [(path: String, width: CGFloat)] {
    var widths = [(path, menu.size.width)]
    for item in menu.items {
        if let submenu = item.submenu { widths += menuWidths(submenu, path: path + " > " + item.title) }
    }
    return widths
}

/// A status menu with stand-in pointer, mouse button, clock and animator, whose answers reach `answered` and refresh the
/// rows as the shell does.
@MainActor
private final class KeysRig {
    var pointer = CGPoint(x: 500, y: 800)
    var mouseDown = false
    var now = noon
    var rows: [SessionMenuRow]
    var answered: [(Int, SessionApprovalRow.Choice)] = []
    var reopened = 0
    var questions: [QuestionWindowContent] = []
    var openedByKey = false
    /// Whether the private menu highlighting can run, as the status item's guard says.
    var highlightIsUsable = true
    let animator = ManualCardAnimator()
    let menu: StatusMenu

    init(drawing: String? = nil, rows: [SessionMenuRow] = twoQuestions(), localizer: Localizer = .standard) {
        self.rows = rows
        _ = NSApplication.shared
        var rig: KeysRig?
        menu = StatusMenu(
            voiceOver: ManualVoiceOverMonitor(isRunning: false), assistiveTechnology: ManualAssistiveTechnologyMonitor(running: []),
            defaultsLookup: { $0 == MenuCardDrawing.defaultsKey ? drawing : nil }, pointer: { rig?.pointer ?? .zero },
            announce: { _ in }, reducesMotion: { false }, animator: animator, now: { rig?.now ?? noon }, localizer: localizer)
        rig = self
        menu.mouseButtonDown = { rig?.mouseDown ?? false }
        menu.openedByKey = { rig?.openedByKey ?? false }
        menu.highlightIsUsable = { rig?.highlightIsUsable ?? false }
        menu.locale = english
        menu.timeZone = utc
        menu.home = "/private/tmp/placeholder-home"
        menu.onAnswerApproval = { [unowned self] id, choice in
            answered.append((id, choice))
            showRows()
        }
        menu.onReopenAfterAnswer = { [unowned self] opened in
            reopened += 1
            opened(true)
        }
        menu.onShowQuestion = { [unowned self] in questions.append($0) }
        menu.showSessions(rows)
    }

    func showRows() {
        let gone = Set(answered.map(\.0))
        menu.showSessions(rows.map { row in
            var row = row
            row.approvals.removeAll { gone.contains($0.id) }
            return row
        })
    }

    var items: [NSMenuItem] { menu.menu.items }

    func item(_ id: Int, _ choice: SessionApprovalRow.Choice) -> NSMenuItem? {
        let identifier = SessionMenuItems.approvalChoiceIdentifier(approvalID: id, choice: choice)
        return items.first { $0.identifier == identifier }
    }

    var textItem: NSMenuItem? { items.first { $0.tag == SessionMenuItems.questionTextTag && $0.view is QuestionCardTextView } }
    var textView: QuestionCardTextView? { textItem?.view as? QuestionCardTextView }
    var fullQuestionItem: NSMenuItem? { items.first { $0.tag == SessionMenuItems.fullQuestionItemTag } }
    var cardSeparators: Int { items.filter { $0.tag == SessionMenuItems.cardSeparatorTag }.count }

    /// The card's answer items, in order.
    var answerItems: [NSMenuItem] { items.filter { $0.tag == SessionMenuItems.approvalItemTag } }

    /// The keys move the highlight onto `item` with the pointer still, past the settling, and the change runs.
    func keysHighlight(_ item: NSMenuItem) {
        now = now.addingTimeInterval(MenuKeyboardNavigation.settling + 0.1)
        menu.itemWillHighlight(item)
        flush()
    }

    /// AppKit sends the item's action itself, as for Return on a standard item.
    func send(_ item: NSMenuItem) throws {
        #expect(NSApplication.shared.sendAction(try #require(item.action), to: item.target, from: item))
    }

    /// Return on the highlighted standard item: AppKit closes the menu, then sends the item's action.
    func pressReturn(on item: NSMenuItem) throws {
        menu.menuDidClose()
        try send(item)
    }

    func flush() {
        for _ in 0..<3 { _ = CFRunLoopRunInMode(.defaultMode, 0.001, true) }
    }

    var width: CGFloat { menu.menu.size.width }
}

// MARK: - Return on a card (ofs-a69)

@MainActor
@Suite("Return on a card: the keys turn the card's answers into standard rows (ofs-a69)")
struct StatusMenuReturnTests {
    @Test("the keys' first move turns the drawn answers and frame line into standard rows, the same items; the next opening draws them again")
    func keysSwitch() throws {
        let rig = KeysRig(rows: [session("vendor-0004", name: "Vendor portal", approvals: [
            SessionApprovalRow(id: 12, prompt: "Sign in to login.example.net with the agent's passkey?", choices: [.allowOnce, .allowForSession, .deny],
                               frameLine: frameLine, deadline: noon.addingTimeInterval(120)),
        ])])
        rig.menu.menuWillOpen()
        let before = rig.answerItems
        #expect(before.count == 3 && before.allSatisfy { $0.view is QuestionCardAnswerView })
        let text = try #require(rig.textView)
        let height = text.frame.height
        let actions = before.map(\.action), targets = before.map { $0.target as AnyObject? }
        #expect(!text.closesCard && rig.width == StatusMenuCard.menuWidth)
        let row = try #require(rig.items.first { $0.tag == SessionMenuItems.sessionRowTag })
        rig.keysHighlight(row)
        let after = rig.answerItems
        #expect(after.map(ObjectIdentifier.init) == before.map(ObjectIdentifier.init), "the same items")
        #expect(after.allSatisfy { $0.view == nil }, "standard rows: AppKit sends their action on Return")
        #expect(after.map(\.title) == ["Allow Once", "Allow for This Session", "Deny"])
        #expect(after.map(\.action) == actions && zip(after.map { $0.target as AnyObject? }, targets).allSatisfy { $0 === $1 })
        #expect(after.map(\.identifier?.rawValue) == ["offstage.approval.12.allow_once", "offstage.approval.12.allow_for_session",
                                                      "offstage.approval.12.deny"])
        let frame = try #require(rig.items.first { $0.tag == SessionMenuItems.questionTextTag && $0.image != nil })
        #expect(frame.view == nil, "the frame line is a standard row too")
        #expect(rig.textView === text && text.closesCard && text.frame.height == height, "the text keeps its place")
        let deny = try #require(rig.item(12, .deny))
        let denyIndex = try #require(rig.items.firstIndex(of: deny))
        #expect(rig.items[denyIndex - 1].tag == SessionMenuItems.cardSeparatorTag, "Deny is set apart")
        #expect(rig.width == StatusMenuCard.menuWidth, "the menu keeps its width")
        #expect(rig.menu.showsPauseItemForKeys, "the keys' plain pause item shows as before")
        rig.menu.menuDidClose()
        rig.flush()
        rig.menu.menuWillOpen()
        #expect(rig.answerItems.allSatisfy { $0.view is QuestionCardAnswerView } && rig.cardSeparators == 0, "the pointer's next opening draws them")
        #expect(rig.textView?.closesCard == false)
    }

    @Test("Return on a standard answer answers through AppKit's action, and the menu opens again with the next card's answers as rows")
    func returnAnswers() throws {
        let rig = KeysRig()
        rig.menu.menuWillOpen()
        let row = try #require(rig.items.first { $0.tag == SessionMenuItems.sessionRowTag })
        rig.keysHighlight(row)
        let allow = try #require(rig.item(11, .allowForSession))
        #expect(allow.view == nil)
        // The Up arrow reaches the answer past the settling time after the switch: a highlight with the pointer still.
        rig.now = rig.now.addingTimeInterval(MenuAnswerGate.settling + 0.1)
        rig.menu.itemWillHighlight(allow)
        try rig.pressReturn(on: allow)
        #expect(rig.answered.map(\.0) == [11] && rig.answered.first?.1 == .allowForSession, "the approval path got the answer")
        rig.flush()
        #expect(rig.reopened == 1, "the menu opens again by the existing reopen path")
        rig.menu.menuWillOpen()
        #expect(rig.answerItems.map(\.identifier?.rawValue).first == "offstage.approval.12.allow_once", "the next card")
        #expect(rig.answerItems.allSatisfy { $0.view == nil }, "its answers start as standard rows: the keys are at work")
        #expect(rig.width == StatusMenuCard.menuWidth)
    }

    @Test("after the switch, a click under the resting pointer on what the switch brought there is held back, and the menu opens again")
    func restingClickHeld() throws {
        let rig = KeysRig()
        rig.menu.menuWillOpen()
        let row = try #require(rig.items.first { $0.tag == SessionMenuItems.sessionRowTag })
        rig.keysHighlight(row)
        let deny = try #require(rig.item(11, .deny))
        rig.mouseDown = true
        rig.menu.itemWillHighlight(deny)
        try rig.pressReturn(on: deny)
        #expect(rig.answered.isEmpty, "the gate held the click back")
        rig.flush()
        #expect(rig.reopened == 1)
    }

    @Test("after the switch, the answer AppKit highlights under the resting pointer with the button up takes no Return or click in the settling time; the keys' own highlight answers at once")
    func restingHighlightHeld() throws {
        // The keys' first move lands on Allow for This Session: Return there answers at once.
        let keys = KeysRig()
        keys.menu.menuWillOpen()
        let chosen = try #require(keys.item(11, .allowForSession))
        keys.keysHighlight(chosen)
        #expect(chosen.view == nil && keys.menu.answerGate.isArmed, "the switch armed the gate as a swap does")
        #expect(keys.menu.keyboardNavigation.settlingSince == keys.now, "and told the keys' detection the items moved")
        try keys.pressReturn(on: chosen)
        #expect(keys.answered.map(\.0) == [11] && keys.answered.first?.1 == .allowForSession)
        // The rows moved up under the resting pointer, and AppKit highlighted the answer now there, the button up and the
        // pointer still, inside the settling time: that highlight is AppKit's, not the person's.
        let rig = KeysRig()
        rig.menu.menuWillOpen()
        rig.keysHighlight(try #require(rig.item(11, .allowForSession)))
        let deny = try #require(rig.item(11, .deny))
        rig.now = rig.now.addingTimeInterval(MenuAnswerGate.settling / 2)
        rig.menu.itemWillHighlight(deny)
        // Return, or a click that does not move the pointer: AppKit closes the menu and sends the item's action either way.
        try rig.pressReturn(on: deny)
        #expect(rig.answered.isEmpty, "the gate held it back")
        rig.flush()
        #expect(rig.reopened == 1, "the menu opens again, so it is not a dead end")
    }

    @Test("a menu opened with a key starts with standard rows; the next opening with the pointer draws the card")
    func keyOpening() throws {
        let rig = KeysRig()
        rig.openedByKey = true
        rig.menu.menuWillOpen()
        #expect(rig.answerItems.count == 2 && rig.answerItems.allSatisfy { $0.view == nil })
        #expect(rig.textView?.closesCard == true && rig.cardSeparators == 1, "Deny set apart")
        #expect(rig.width == StatusMenuCard.menuWidth)
        rig.menu.menuDidClose()
        rig.flush()
        rig.openedByKey = false
        rig.menu.menuWillOpen()
        #expect(rig.answerItems.allSatisfy { $0.view is QuestionCardAnswerView })
    }

    @Test("a notification's click with a highlight draws the card with its text at its least height; the keys still switch to rows; a menu that did not open takes it back")
    func notificationStart() throws {
        let rig = KeysRig()
        rig.menu.startFromNotification()
        rig.menu.menuWillOpen()
        #expect(rig.answerItems.allSatisfy { $0.view is QuestionCardAnswerView }, "a notification's click draws the card")
        let text = try #require(rig.textView)
        #expect(text.frame.height == StatusMenuCard.minimumTextHeight, "the first answer stays out of reach of a second click")
        #expect(StatusMenuCard.menuTopPadding + StatusMenuCard.sectionHeaderHeight + text.frame.height >= 130)
        #expect(rig.width == StatusMenuCard.menuWidth)
        let identifier = SessionMenuItems.approvalChoiceIdentifier(approvalID: 11, choice: .allowForSession)
        #expect(rig.menu.highlightItem(identifier) { _, _ in true }, "the highlight finds the drawn answer")
        let answer = try #require(rig.answerItems.first)
        rig.keysHighlight(answer)
        #expect(rig.answerItems.allSatisfy { $0.view == nil }, "the keys switch the answers to rows, so Return answers")
        rig.menu.menuDidClose()
        rig.flush()
        rig.menu.startFromNotification()
        rig.menu.cancelNotificationStart()
        rig.menu.menuWillOpen()
        #expect(rig.answerItems.allSatisfy { $0.view is QuestionCardAnswerView }, "the person's own opening draws the card")
        #expect((rig.textView?.frame.height ?? 0) < StatusMenuCard.minimumTextHeight)
        // Without the private highlighting nothing is highlighted, so the menu opens as any other opening does.
        rig.menu.menuDidClose()
        rig.flush()
        rig.highlightIsUsable = false
        rig.menu.startFromNotification()
        rig.menu.menuWillOpen()
        #expect(rig.answerItems.allSatisfy { $0.view is QuestionCardAnswerView } && rig.cardSeparators == 0, "the card draws as before")
        #expect((rig.textView?.frame.height ?? 0) < StatusMenuCard.minimumTextHeight)
    }

    @Test("the plain drawing is unchanged by the keys: its answers are standard rows already")
    func plainUnchanged() throws {
        let rig = KeysRig(drawing: "plain")
        rig.menu.menuWillOpen()
        let before = rig.items.map(ObjectIdentifier.init)
        let row = try #require(rig.items.first { $0.tag == SessionMenuItems.sessionRowTag })
        rig.keysHighlight(row)
        #expect(rig.items.filter { !$0.isHidden }.map(ObjectIdentifier.init).filter(before.contains) == before.filter { id in
            rig.items.contains { ObjectIdentifier($0) == id && !$0.isHidden }
        })
        #expect(rig.cardSeparators == 0 && rig.width == StatusMenuCard.menuWidth)
    }
}

// MARK: - One width (ofs-3e4)

@MainActor
@Suite("One width and no empty gap: the menu is 400 points wide in every state, and the card hugs its text (ofs-3e4)")
struct StatusMenuWidthTests {
    @Test("exactly 400 points: the empty menu, idle rows, one card, a long question, long names, the paused row, the keys' rows, the plain drawing, and across a swap")
    func everyState() throws {
        let wide = StatusMenuCard.menuWidth
        let empty = KeysRig(rows: [])
        #expect(empty.width == wide)
        empty.menu.showPaused(true)
        #expect(empty.width == wide)
        let longName = "An unusually long session name that the agent chose for this particular piece of work"
        let longTab = "A page title that goes on and on well past what the menu can show in one line of text"
        let idle = KeysRig(rows: [session("docs-0001", name: "Docs research"), session("long-0002", name: longName, tab: longTab,
                                  folder: "/private/tmp/placeholder-home/Projects/a-folder-with-a-remarkably-long-name-for-a-project")])
        #expect(idle.width == wide)
        idle.menu.showPaused(true)
        #expect(idle.width == wide, "the paused row")
        let card = KeysRig()
        #expect(card.width == wide)
        let long = KeysRig(rows: twoQuestions(prompt: longPrompt))
        #expect(long.width == wide && long.textView?.isCut == true)
        let longSession = KeysRig(rows: [session(String(repeating: "c", count: 40), name: longName, approvals: [
            SessionApprovalRow(id: 21, prompt: longPrompt, detail: longPrompt, frameLine: longPrompt + " " + longPrompt, deadline: noon),
        ])])
        #expect(longSession.width == wide, "a long session name, question, detail and frame line")
        longSession.openedByKey = true
        longSession.menu.menuWillOpen()
        #expect(longSession.width == wide, "the frame line as a standard row")
        let plain = KeysRig(drawing: "plain", rows: twoQuestions(prompt: longPrompt))
        #expect(plain.width == wide)
        // Across a swap: the long card is answered, the next one flows in.
        long.menu.menuWillOpen()
        long.pointer.x += 20
        let allow = try #require(long.item(11, .allowForSession))
        let view = try #require(allow.view as? QuestionCardAnswerView)
        let event = try #require(NSEvent.mouseEvent(with: .leftMouseUp, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: 0,
                                                    context: nil, eventNumber: 0, clickCount: 1, pressure: 0))
        view.mouseUp(with: event)
        #expect(long.answered.map(\.0) == [11])
        long.animator.advance(to: 0.5)
        #expect(long.width == wide, "while the card leaves")
        long.animator.finish()
        #expect(long.width == wide && long.item(12, .allowOnce) != nil, "with the next card in")
        long.animator.finish()
        #expect(long.width == wide)
    }

    @Test("the main menu and every submenu are exactly 400 points wide: 12 sessions, long names, an http origin, pseudo-localized words at 1.4 times, both drawings, before and after every swap through the last answer")
    func everySubmenu() throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "offstage-menu-width-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let pseudo = try PseudoLocalization.localizer(table: MenuStrings.table, from: .standard, root: root, growth: 1.4)
        for (language, localizer) in [("English", Localizer.standard), ("pseudo", pseudo)] {
            for drawing in [nil, "plain"] {
                let rig = KeysRig(drawing: drawing, rows: twelveSessions(), localizer: localizer)
                // Every session's submenu with all it can hold: Show Session, the saved-logins switch and its path, End Session.
                rig.menu.onRevealSession = { _ in }
                rig.menu.onSetProfileKeepsSavedLogins = { _, _ in }
                rig.menu.onEndSession = { _ in }
                let setting = "\(language), \(drawing ?? "cards")"
                func check(_ moment: String) {
                    let widths = menuWidths(rig.menu.menu)
                    #expect(widths.count >= 15, "\(setting), \(moment): the main menu, 12 session submenus, More and Recent Sessions: \(widths.map(\.path))")
                    for (path, width) in widths {
                        #expect(width == StatusMenuCard.menuWidth, "\(setting), \(moment): \(path) is \(width) points")
                    }
                }
                #expect(rig.items.contains { $0.tag == SessionMenuItems.moreSessionsTag }, "\(setting): More Sessions")
                #expect(language == "English" || rig.items.contains { $0.title.hasPrefix("[") }, "\(setting): the pseudo words show")
                check("built")
                rig.menu.menuWillOpen()
                check("opened")
                var answered = 0
                while let answer = rig.answerItems.first, answered < 5 {
                    rig.pointer.x += 20
                    try rig.send(answer)
                    answered += 1
                    if rig.animator.isRunning {
                        rig.animator.advance(to: 0.5)
                        check("while card \(answered) leaves")
                        rig.animator.finish()
                    }
                    rig.flush()
                    rig.animator.finish()
                    check("after answer \(answered)")
                }
                #expect(answered == 3 && rig.answered.count == 3, "\(setting): every question answered in the open menu")
                #expect(!rig.items.contains { $0.tag == SessionMenuItems.waitingHeaderTag }, "\(setting): the last answer took the section away")
                check("after the last answer")
            }
        }
    }

    @Test("a cut question keeps the site it names: the words before it lose their middle, so the registrable domain and the port stay on the card")
    func siteStays() throws {
        let host = "accounts.billing.vendor-portal-production.example.com"
        let long = QuestionCardTextView(content: .init(session: "Checkout flow", due: nil, prompt: wideTitlePrompt, details: [], site: host))
        #expect(long.isCut && long.fullQuestionButton != nil, "four lines of question are held to three")
        #expect(long.shownPrompt.hasSuffix(wideOrigin + "?"), "the whole origin with its port: \(long.shownPrompt)")
        #expect(long.shownPrompt.hasPrefix("Use the login \u{201C}") && long.shownPrompt.contains("\u{2026}"), "the title lost its middle")
        #expect(abs(long.promptHeight - StatusMenuCard.height(of: NSAttributedString(string: long.shownPrompt, attributes: [
            .font: StatusMenuCard.promptFont, .paragraphStyle: StatusMenuCard.paragraph(),
        ]), width: StatusMenuCard.menuWidth - 2 * (StatusMenuCard.sideInset + StatusMenuCard.textInset))) <= 0.5, "the cut text fits its lines whole")
        // A title of wide letters on a short host.
        let wide = "Use the login \u{201C}" + String(repeating: "W", count: 60) + "\u{201D} on https://example.com:8443?"
        let wideCard = QuestionCardTextView(content: .init(session: "S", due: nil, prompt: wide, details: [], site: "example.com"))
        #expect(wideCard.isCut && wideCard.shownPrompt.hasSuffix(" on https://example.com:8443?"), "\(wideCard.shownPrompt)")
        // A passkey for a site whose name alone is too long for the lines: its end stays, with the words after it.
        let labels = (1...12).map { "label-number-\($0)" }.joined(separator: ".")
        let passkey = "Sign in to \(labels).example.com with the agent's passkey?"
        let passkeyCard = QuestionCardTextView(content: .init(session: "S", due: nil, prompt: passkey, details: [], site: "\(labels).example.com"))
        #expect(passkeyCard.isCut && passkeyCard.shownPrompt.hasSuffix(".example.com with the agent's passkey?"), "\(passkeyCard.shownPrompt)")
        // No site known: cut in the middle, which keeps the end too.
        let unknown = QuestionCardTextView(content: .init(session: "S", due: nil, prompt: wideTitlePrompt, details: []))
        #expect(unknown.isCut && unknown.shownPrompt.hasSuffix("8443?") && unknown.shownPrompt.contains("\u{2026}"))
        // A question that fits is shown whole.
        let short = QuestionCardTextView(content: .init(session: "S", due: nil, prompt: loginPrompt, details: [], site: "site.example"))
        #expect(!short.isCut && short.shownPrompt == loginPrompt)
        // From the question's row: the card takes the site from its address.
        let rig = KeysRig(rows: twelveSessions())
        let card = try #require(rig.textView)
        #expect(card.content.site == host && card.shownPrompt.hasSuffix(wideOrigin + "?"))
        #expect(rig.textItem.map(SessionMenuItems.fullText(of:))?.hasSuffix(wideTitlePrompt) == true, "the item keeps every word")
    }

    @Test("the card's height is its text's height plus fixed insets, for one-, two- and three-line questions; past three lines the question is cut")
    func hugsText() throws {
        let probe = NSAttributedString(string: "X", attributes: [.font: StatusMenuCard.promptFont, .paragraphStyle: StatusMenuCard.paragraph()])
        let line = StatusMenuCard.height(of: probe, width: 1000)
        /// The text block of a question of `words` words, no detail.
        func card(_ words: Int) -> QuestionCardTextView {
            QuestionCardTextView(content: .init(session: "Checkout flow", due: "answer by 12:01 PM",
                                                prompt: Array(repeating: "word", count: words).joined(separator: " "), details: []))
        }
        var heights: [Int: CGFloat] = [:]
        var words = 1
        while heights.count < 3, words < 400 {
            let view = card(words)
            let lines = Int((view.promptHeight / line).rounded())
            if heights[lines] == nil, lines <= 3 {
                heights[lines] = view.frame.height
                #expect(!view.isCut && view.fullQuestionButton == nil)
                let expected = ceil(QuestionCardTextView.fixedHeight(drawing: .cards, details: 0) + view.eyebrowHeight + view.promptHeight)
                #expect(view.frame.height == expected, "\(lines) lines: the text and the insets, nothing more")
            }
            words += 1
        }
        let one = try #require(heights[1]), two = try #require(heights[2]), three = try #require(heights[3])
        #expect(one < StatusMenuCard.minimumTextHeight, "no empty gap under a one-line question")
        #expect(abs((two - one) - line) <= 1 && abs((three - two) - line) <= 1, "each line adds one line's height")
        let cut = card(200)
        #expect(cut.isCut && abs(cut.frame.height - three) <= 1, "held to three lines")
        #expect(cut.fullQuestionButton != nil)
        // A detail adds its lines and 2 points.
        let detailed = QuestionCardTextView(content: .init(session: "S", due: nil, prompt: "Use?", details: [loginDetail]))
        #expect(detailed.frame.height == ceil(QuestionCardTextView.fixedHeight(drawing: .cards, details: 1) + detailed.eyebrowHeight
                                                  + detailed.promptHeight + detailed.detailHeights.reduce(0, +)))
        // The eyebrow keeps one line however long the session's name; the name is cut in the middle.
        let named = QuestionCardTextView(content: .init(session: String(repeating: "Long session name ", count: 8), due: "answer by 12:01 PM",
                                                        prompt: "Use?", details: []))
        #expect(named.shownSession.contains("\u{2026}") && named.eyebrowHeight == card(1).eyebrowHeight)
    }

    @Test("measured cuts: a row's title and line fit their room in points, cut in the middle; the whole in VoiceOver's label")
    func measuredCuts() throws {
        let wideLetters = String(repeating: "W", count: 40)
        #expect(wideLetters.count < MenuText.titleBudget + 10)
        let title = SessionMenuItems.rowTitle(wideLetters)
        #expect(title.contains("\u{2026}") && MenuText.width(title, font: MenuText.titleFont) <= MenuText.submenuTitleWidth,
                "forty wide letters are cut though they are under the character budget")
        let narrow = String(repeating: "i", count: 40)
        #expect(SessionMenuItems.rowTitle(narrow) == narrow, "forty narrow letters fit")
        let line = SessionMenuItems.rowSubtitle(String(repeating: "Wide ", count: 20))
        #expect(MenuText.width(line, font: MenuText.subtitleFont) <= MenuText.subtitleWidth)
        let rig = KeysRig(rows: [session("w-0001", name: wideLetters)])
        let row = try #require(rig.items.first { $0.tag == SessionMenuItems.sessionRowTag })
        #expect(row.title == title && row.accessibilityLabel()?.hasPrefix(wideLetters) == true)
        #expect(MenuText.fitted("Short", font: MenuText.titleFont, width: 300) == "Short")
        #expect(MenuText.fitted(wideLetters, font: MenuText.titleFont, width: 300, cut: .end).hasSuffix("\u{2026}"))
    }
}

// MARK: - The question pop-out (ofs-gft)

@MainActor
@Suite("The question pop-out: a cut question has a \"?\" and Show Full Question…, which open its window (ofs-gft)")
struct StatusMenuFullQuestionTests {
    @Test("a question that fits has neither; a cut one has the \"?\" in the card's corner and Show Full Question… after Deny, set apart")
    func onlyWhenCut() throws {
        let short = KeysRig()
        #expect(short.textView?.isCut == false && short.textView?.fullQuestionButton == nil && short.fullQuestionItem == nil)
        let rig = KeysRig(rows: twoQuestions(prompt: longPrompt))
        let text = try #require(rig.textView)
        let button = try #require(text.fullQuestionButton)
        #expect(button.toolTip == "Show the full question in a window" && !button.isAccessibilityElement())
        #expect(button.frame.maxX > StatusMenuCard.menuWidth - 40 && button.frame.minY < 20, "the top trailing corner")
        let item = try #require(rig.fullQuestionItem)
        #expect(item.title == "Show Full Question\u{2026}" && item.isEnabled && item.view == nil)
        #expect(item.identifier == SessionMenuItems.fullQuestionIdentifier(approvalID: 11))
        let index = try #require(rig.items.firstIndex(of: item))
        #expect(rig.items[index - 1].tag == SessionMenuItems.cardSeparatorTag)
        #expect(rig.items[index - 2].identifier == SessionMenuItems.approvalChoiceIdentifier(approvalID: 11, choice: .deny), "after Deny")
        #expect(item.accessibilityLabel() == "Show Full Question\u{2026}. \(longPrompt)")
        #expect(text.fullQuestionItem === item && rig.width == StatusMenuCard.menuWidth)
        #expect(!rig.menu.approvalTitles.contains(item.title), "not one of the answers")
    }

    @Test("Show Full Question… asks for the window with the whole question, its session, folder, deadline and answers")
    func itemOpensWindow() throws {
        let rig = KeysRig(rows: twoQuestions(prompt: longPrompt))
        try rig.send(try #require(rig.fullQuestionItem))
        let content = try #require(rig.questions.first)
        #expect(rig.questions.count == 1)
        #expect(content.approvalID == 11 && content.claudeSessionID == "checkout-0003" && content.session == "Checkout flow")
        #expect(content.isNamedByAgent && content.prompt == longPrompt && content.detail == loginDetail)
        #expect(content.folder == "~/Projects/project" && content.due?.replacingOccurrences(of: "\u{202F}", with: " ") == "Answer by 12:01 PM")
        #expect(content.choices == [.allowForSession, .deny] && content.canReveal)
        #expect(rig.answered.isEmpty, "opening the window answers nothing")
    }

    @Test("the \"?\" takes no click until the pointer has moved since the menu opened; then it chooses Show Full Question… once the menu's turn ends")
    func questionMarkGuarded() throws {
        let rig = KeysRig(rows: twoQuestions(prompt: longPrompt))
        rig.menu.menuWillOpen()
        let text = try #require(rig.textView)
        let button = try #require(text.fullQuestionButton)
        text.chooseFullQuestion(button)
        rig.flush()
        #expect(rig.questions.isEmpty && text.ignoredClicks == 1)
        rig.pointer.x += 20
        text.chooseFullQuestion(button)
        #expect(rig.questions.isEmpty, "not inside the click's handling")
        rig.flush()
        #expect(rig.questions.map(\.approvalID) == [11])
    }

    @Test("an answer in the question window reaches the app's approvals as the window's, and an open menu follows it: the header's count drops, the card flows to the next")
    func windowAnswerWiring() throws {
        let base = FileManager.default.temporaryDirectory.appending(path: "offstage-question-wiring-test-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: base) }
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        let state = StateDirectory(root: base.appending(path: "Offstage", directoryHint: .isDirectory))
        try state.prepare()
        // The shell is never started: no status item, no window, no notification.
        let shell = HostShell(stateDirectory: state, version: "test")
        var approvals: [(Int, SessionApprovalRow.Choice, SessionApprovalRow.AnswerSource)] = []
        shell.setApprovalHandler { approvals.append(($0, $1, $2)) }
        let rig = KeysRig()
        shell.menuFollowsWindowAnswer = { rig.menu.answeredInWindow($0, choice: $1) }
        rig.menu.menuWillOpen()
        #expect(rig.items.first?.title == "Waiting for You \u{00B7} 2" && rig.menu.layout.card?.approvalID == 11)
        shell.questionWindowActions().answer(11, .allowForSession)
        #expect(approvals.count == 1 && approvals.first?.0 == 11 && approvals.first?.1 == .allowForSession)
        #expect(approvals.first?.2 == .questionWindow, "recorded as the question window's answer")
        #expect(rig.items.first?.title == "Waiting for You \u{00B7} 1", "the header's count drops at once")
        rig.animator.finish()
        rig.flush()
        rig.animator.finish()
        #expect(rig.menu.layout.card?.approvalID == 12 && rig.item(12, .allowOnce) != nil, "the next card flowed in")
        #expect(rig.menu.lastSwap?.origin == .card && rig.answered.isEmpty, "the menu followed; it sent no answer of its own")
        // A closed menu has nothing to follow; the answer still reaches the app.
        rig.menu.menuDidClose()
        rig.flush()
        shell.questionWindowActions().answer(12, .deny)
        #expect(approvals.count == 2 && approvals.last?.2 == .questionWindow && rig.menu.phase == .closed)
    }

    @Test("the question's address: a login's origin from its question, a passkey's site over https")
    func addressOnRow() {
        let row = SessionApprovalRow(id: 1, prompt: "Use?", address: URL(string: "https://example.com"))
        #expect(row.address?.host() == "example.com")
        #expect(SessionApprovalRow.AnswerSource.questionWindow.phrase == "the question window")
    }
}

// MARK: - The question window (ofs-gft)

@MainActor
@Suite("The question window: the whole question, its site and session, the answers behind a guard, and its end (ofs-gft)")
struct QuestionWindowTests {
    init() { _ = NSApplication.shared }

    final class Recorder {
        var answers: [(Int, SessionApprovalRow.Choice)] = []
        var shown: [String] = []
        var closes = 0
        var scheduled: [(Duration, @MainActor () -> Void)] = []

        @MainActor func runScheduled() {
            let due = scheduled
            scheduled = []
            due.forEach { $0.1() }
        }
    }

    private func content(address: String? = "https://login.example.com:8443/path", named: Bool = true) -> QuestionWindowContent {
        QuestionWindowContent(approvalID: 7, claudeSessionID: "vendor-0004", session: "Vendor portal", isNamedByAgent: named,
                              folder: "~/Projects/vendor", profile: "work", prompt: longPrompt, detail: loginDetail, frameLine: frameLine,
                              address: address.flatMap(URL.init(string:)), due: "Answer by 12:01 PM",
                              choices: [.deny, .allowOnce, .allowForSession], canReveal: true)
    }

    private func window(_ content: QuestionWindowContent, _ recorder: Recorder) -> QuestionWindowController {
        QuestionWindowController(
            content: content,
            actions: QuestionWindowActions(answer: { recorder.answers.append(($0, $1)) }, showSession: { recorder.shown.append($0) }),
            schedule: { delay, body in recorder.scheduled.append((delay, body)) }, onClose: { recorder.closes += 1 })
    }

    @Test("it shows the whole question wrapping, the site in the origin field's style, the session as the agent's words, its folder and profile, the frame line and when it gives up")
    func shows() throws {
        let recorder = Recorder()
        let controller = window(content(), recorder)
        #expect(controller.window.title == "Question from \u{201C}Vendor portal\u{201D}", "a name the agent chose, in quotes")
        #expect(controller.window.styleMask.contains(.titled) && controller.window.styleMask.contains(.closable))
        #expect(!controller.window.isVisible && controller.window.windowNumber <= 0, "building it shows nothing")
        #expect(controller.promptLabel.stringValue == longPrompt && controller.promptLabel.maximumNumberOfLines == 0)
        #expect(controller.detailLabel?.stringValue == loginDetail && controller.frameLabel?.stringValue == frameLine)
        let site = try #require(controller.siteLabel)
        let text = site.attributedStringValue
        #expect(text.string.hasSuffix("login.example.com:8443") && !text.string.contains("Not Secure"))
        let siteRange = (text.string as NSString).range(of: "example.com")
        let font = text.attribute(.font, at: siteRange.location, effectiveRange: nil) as? NSFont
        #expect(font?.fontDescriptor.symbolicTraits.contains(.bold) == true, "the registrable domain semibold")
        let labelRange = (text.string as NSString).range(of: "login.")
        #expect(text.attribute(.foregroundColor, at: labelRange.location, effectiveRange: nil) as? NSColor == .secondaryLabelColor)
        #expect(text.containsAttachments(in: NSRange(location: 0, length: text.length)), "the lock")
        #expect(site.toolTip == "https://login.example.com:8443/path")
        #expect(site.accessibilityLabel() == "Site: login.example.com:8443, secure connection")
        #expect(controller.sessionLabel.stringValue == "\u{201C}Vendor portal\u{201D} named by the agent")
        #expect(controller.sessionLabel.accessibilityLabel() == "Session: Vendor portal, named by the agent")
        #expect(controller.folderLabel?.stringValue == "~/Projects/vendor" && controller.profileLabel?.stringValue == "work")
        #expect(controller.dueLabel.stringValue == "Answer by 12:01 PM" && !controller.dueLabel.isHidden)
        #expect(controller.answers.buttons.map(\.title) == ["Allow Once", "Allow for This Session", "Deny"], "the card's order, Deny last")
        #expect(controller.answers.buttons.allSatisfy { $0.keyEquivalent.isEmpty }, "no default button")
        #expect(controller.answers.buttons.map { $0.accessibilityLabel() } == ["Allow Once", "Allow for This Session", "Deny"].map {
            "\($0): \(longPrompt) \(frameLine)"
        })
        #expect(controller.answers.lines(at: PersonWindowLayout.contentWidth).flatMap { $0 } == [0, 1, 2])
        #expect(controller.showSessionButton?.title == "Show Session" && controller.showSessionButton?.keyEquivalent.isEmpty == true)

        let plain = window(content(address: "http://intranet.example.org", named: false), recorder)
        let plainSite = try #require(plain.siteLabel)
        #expect(plainSite.attributedStringValue.string.contains("Not Secure"))
        #expect(plainSite.accessibilityLabel() == "Site: intranet.example.org, not secure")
        #expect(plain.sessionLabel.stringValue == "Vendor portal" && plain.sessionLabel.accessibilityLabel() == "Session. Vendor portal")
        #expect(plain.window.title == "Question from Vendor portal")
        // A long host drops subdomain labels from the left behind an ellipsis; the glyph, "Not Secure", the registrable
        // domain and the port always show.
        let labels = (1...10).map { "subdomain-\($0)" }.joined(separator: ".")
        let long = window(content(address: "http://\(labels).example.org:8080", named: false), recorder)
        let longText = try #require(long.siteLabel).attributedStringValue
        #expect(longText.containsAttachments(in: NSRange(location: 0, length: 1)), "the warning glyph first")
        #expect(longText.string.contains("Not Secure \u{2026}") && longText.string.hasSuffix(".example.org:8080"), "\(longText.string)")
        #expect(!longText.string.contains("subdomain-1.") && longText.string.contains("subdomain-10."), "the leftmost labels went")
        #expect(ceil(longText.size().width) <= QuestionWindowController.siteWidth)
        #expect(long.siteLabel?.toolTip == "http://\(labels).example.org:8080", "the whole address in the tooltip")
        #expect(window(content(address: nil), recorder).siteLabel == nil, "no address, no site line")
    }

    @Test("the answers sleep for half a second after it shows; an answer is sent once and closes the window; Show Session shows the session")
    func answers() throws {
        let recorder = Recorder()
        let controller = window(content(), recorder)
        #expect(!controller.answersAreAwake && recorder.scheduled.first?.0 == QuestionWindowController.clickGuard)
        #expect(QuestionWindowController.clickGuard == .milliseconds(500))
        let allow = controller.answers.buttons[0]
        _ = NSApplication.shared.sendAction(try #require(allow.action), to: allow.target, from: allow)
        #expect(recorder.answers.isEmpty, "a click during the guard does nothing")
        recorder.runScheduled()
        #expect(controller.answersAreAwake)
        let show = try #require(controller.showSessionButton)
        #expect(NSApplication.shared.sendAction(try #require(show.action), to: show.target, from: show))
        #expect(recorder.shown == ["vendor-0004"] && recorder.answers.isEmpty)
        #expect(NSApplication.shared.sendAction(try #require(allow.action), to: allow.target, from: allow))
        #expect(recorder.answers.count == 1 && recorder.answers.first?.0 == 7 && recorder.answers.first?.1 == .allowOnce)
        #expect(recorder.closes == 1, "the window closed")
        _ = NSApplication.shared.sendAction(try #require(allow.action), to: allow.target, from: allow)
        #expect(recorder.answers.count == 1, "once")
        // Coming forward again puts the answers back to sleep.
        let again = window(content(), recorder)
        recorder.runScheduled()
        again.armGuard()
        #expect(!again.answersAreAwake)
    }

    @Test("a question that ends by itself turns the answers off for good and says so, in words VoiceOver reads")
    func ended() throws {
        let recorder = Recorder()
        let controller = window(content(), recorder)
        controller.showEnded()
        recorder.runScheduled()
        #expect(controller.isEnded && !controller.answersAreAwake, "the guard's end does not wake them")
        #expect(controller.dueLabel.stringValue.hasPrefix("This question ended"))
        #expect(controller.dueLabel.accessibilityLabel()?.hasPrefix("This question ended. ") == true)
        controller.choose(.allowOnce)
        #expect(recorder.answers.isEmpty && recorder.closes == 0, "it stays open, answering nothing")
    }

    @Test("the coordinator opens one window per question, brings it forward again, marks it ended when its question goes, and lets the span go when it closes")
    func coordinator() throws {
        let presenter = StandInPresenter()
        let base = FileManager.default.temporaryDirectory.appending(path: "offstage-question-window-test-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        let state = StateDirectory(root: base.appending(path: "Offstage", directoryHint: .isDirectory))
        try state.prepare()
        let coordinator = PersonWindowCoordinator(
            counters: HostCounters(), presenter: presenter, statusMenu: .init(presence: { nil }, menu: { nil }),
            firstRunStore: FirstRunStore(stateDirectory: state), iconRenderer: nil)
        var answered: [(Int, SessionApprovalRow.Choice)] = []
        coordinator.questionActions = QuestionWindowActions(answer: { answered.append(($0, $1)) })
        let rows = [session("vendor-0004", name: "Vendor portal", approvals: [SessionApprovalRow(id: 7, prompt: longPrompt)])]
        coordinator.refresh(sessionRows: rows)
        coordinator.showQuestion(content())
        coordinator.showQuestion(content())
        #expect(presenter.presented.count == 1 && presenter.broughtForward.count == 1, "one window per question")
        let controller = try #require(coordinator.questionController(for: 7))
        #expect(!coordinator.isIdle)
        coordinator.refresh(sessionRows: rows)
        #expect(!controller.isEnded)
        coordinator.refresh(sessionRows: [session("vendor-0004", name: "Vendor portal")])
        #expect(controller.isEnded, "its question ended by itself")
        controller.close()
        #expect(coordinator.questionController(for: 7) == nil)
        presenter.runScheduled()
        #expect(coordinator.isIdle && presenter.yields == 1, "the span let go")
        #expect(answered.isEmpty)
        // A fresh window's answer goes to the actions and closes it.
        coordinator.refresh(sessionRows: rows)
        coordinator.showQuestion(content())
        let second = try #require(coordinator.questionController(for: 7))
        presenter.runScheduled(upTo: .seconds(0))
        presenter.runScheduled(upTo: .milliseconds(500))
        second.choose(.deny)
        #expect(answered.count == 1 && answered.first?.1 == .deny && coordinator.questionController(for: 7) == nil)
        for window in presenter.presented + presenter.broughtForward {
            #expect(!window.isVisible && window.windowNumber <= 0, "never ordered in")
        }
    }
}

// MARK: - The held page (ofs-ml8.4)

@MainActor
@Suite("The held page: a session's row says the person holds its page, and how often the agent tried (ofs-ml8.4)")
struct HeldPageRowTests {
    @Test("the row's line: you hold this page, with the agent's tries counted through the plural; a question still comes first")
    func line() throws {
        let strings = MenuStrings()
        func line(_ tries: Int?) -> String? {
            session("s-0001", name: "Checkout", heldPage: tries.map { SessionHeldPage(since: noon, agentTries: $0) }).menuSubtitle(strings)
        }
        #expect(line(nil) == "Idle · Tab")
        #expect(line(0) == "You hold this page")
        #expect(line(1) == "You hold this page · the agent tried once")
        #expect(line(3) == "You hold this page · the agent tried 3 times")
        let waiting = session("s-0002", name: "Checkout", approvals: [SessionApprovalRow(id: 1, prompt: "Use?")],
                              heldPage: SessionHeldPage(since: noon, agentTries: 2))
        #expect(waiting.menuSubtitle(strings) == "Needs you · Use?", "a question outranks the held page")
        let detached = session("s-0003", name: "Checkout", heldPage: SessionHeldPage(since: noon, agentTries: 2), isDetached: true)
        #expect(detached.heldPage == nil, "a detached session holds no page")
        let rig = KeysRig(rows: [session("s-0001", name: "Checkout", heldPage: SessionHeldPage(since: noon, agentTries: 3))])
        let row = try #require(rig.items.first { $0.tag == SessionMenuItems.sessionRowTag })
        #expect(row.subtitle == "You hold this page · the agent tried 3 times")
        #expect(row.accessibilityLabel() == "Checkout, You hold this page · the agent tried 3 times", "VoiceOver reads it")
    }
}
