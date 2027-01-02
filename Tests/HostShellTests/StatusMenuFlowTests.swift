import AppKit
import Foundation
import Testing

@testable import HostShell

// The open status menu follows the person's answer (ofs-ly1): the menu stays open, the answered card drops away and the
// next question flows into its place, the header counts the sessions waiting on a decision, a submenu's answer leaves
// its submenu, and the click guard and the answer gate arm again at each swap. Every menu is built in memory and never
// opened; no window is ordered in; the pointer, the clock and the animation's steps are stand-ins.

/// 2026-12-17 12:00 UTC.
private let noon = Date(timeIntervalSince1970: 1_797_508_800)
private let utc = TimeZone(identifier: "UTC")!
private let english = Locale(identifier: "en_US")

private let vendorPrompt = "Sign in to login.example.net with the agent's passkey?"
private let loginPrompt = "Use the login \u{201C}Router\u{201D} on site.example?"
private let reportPrompt = "Download the usage report?"

private func session(_ id: String, name: String, approvals: [SessionApprovalRow] = [], handoff: SessionHandoffRow? = nil) -> SessionMenuRow {
    SessionMenuRow(SessionMenuFacts(
        claudeSessionID: id, sessionName: name, projectFolder: "project", profile: "project~3f9a2c1d5e6b", tabTitle: "Tab",
        isDetached: false, keepUntil: nil, callsWorking: 0, callsWaitingForHuman: 0, canReveal: true, isReadOnly: false,
        approvals: approvals, profileLogins: nil, handoff: handoff), now: noon, locale: english, timeZone: utc)
}

/// Three sessions wait: the vendor portal's question is due first, then the checkout flow's, then the usage report's
/// two (the second only in its submenu); one session is idle.
private func flowRows(answered: Set<Int> = []) -> [SessionMenuRow] {
    func keep(_ approvals: [SessionApprovalRow]) -> [SessionApprovalRow] { approvals.filter { !answered.contains($0.id) } }
    return [
        session("docs-0001", name: "Docs research"),
        session("checkout-0003", name: "Checkout flow", approvals: keep([
            SessionApprovalRow(id: 11, prompt: loginPrompt, deadline: noon.addingTimeInterval(180)),
        ])),
        session("vendor-0004", name: "Vendor portal", approvals: keep([
            SessionApprovalRow(id: 12, prompt: vendorPrompt, choices: [.allowOnce, .allowForSession, .deny], deadline: noon.addingTimeInterval(60)),
        ])),
        session("usage-0005", name: "Usage report", approvals: keep([
            SessionApprovalRow(id: 13, prompt: reportPrompt, deadline: noon.addingTimeInterval(300)),
            SessionApprovalRow(id: 14, prompt: "Open the billing page?", deadline: noon.addingTimeInterval(400)),
        ])),
    ]
}

/// A question due first in one session, then a handoff in another.
private func handoffRows() -> [SessionMenuRow] {
    [
        session("checkout-0003", name: "Checkout flow", approvals: [
            SessionApprovalRow(id: 11, prompt: loginPrompt, deadline: noon.addingTimeInterval(60)),
        ]),
        session("review-0006", name: "Review page", handoff: SessionHandoffRow(reason: "The page asks for a code.", deadline: noon.addingTimeInterval(120))),
    ]
}

/// One session waiting on one question, and an idle one.
private func oneQuestionRows() -> [SessionMenuRow] {
    [session("docs-0001", name: "Docs research"), session("checkout-0003", name: "Checkout flow", approvals: [
        SessionApprovalRow(id: 11, prompt: loginPrompt, deadline: noon.addingTimeInterval(180)),
    ])]
}

/// Steps a swap by hand.
@MainActor
final class ManualCardAnimator: MenuCardAnimating {
    private(set) var durations: [TimeInterval] = []
    private var step: (@MainActor (Double) -> Void)?
    private var done: (@MainActor () -> Void)?

    var isRunning: Bool { step != nil }

    func run(duration: TimeInterval, step: @escaping @MainActor (Double) -> Void, done: @escaping @MainActor () -> Void) {
        stop()
        durations.append(duration)
        self.step = step
        self.done = done
        step(0)
    }

    func stop() {
        step = nil
        done = nil
    }

    func advance(to progress: Double) { step?(progress) }

    /// Ends the run in progress as the timer would: the last step, then `done` (which may start the next run).
    func finish() {
        let (step, done) = (self.step, self.done)
        self.step = nil
        self.done = nil
        step?(1)
        done?()
    }
}

/// A status menu whose answers reach `answered` and then refresh the rows as the shell would; stand-in pointer, mouse
/// button and clock. `rows` is what the shell holds: a test that changes it while the menu is open shows it too.
@MainActor
private final class FlowRig {
    var pointer = CGPoint(x: 500, y: 800)
    var mouseDown = false
    var now = Date(timeIntervalSince1970: 0)
    var reducesMotion = false
    var rows: [SessionMenuRow]
    let focus: StatusMenuFocus?
    var answered: [(Int, SessionApprovalRow.Choice)] = []
    var announced: [String] = []
    var revealed: [String] = []
    var ended: [String] = []
    var paused: [Bool] = []
    var settings = 0
    var reopened = 0
    /// Whether a reopen opens the menu, as the status item reports it.
    var reopenOpens = true
    let animator = ManualCardAnimator()
    let menu: StatusMenu

    init(drawing: String? = nil, voiceOver: Bool = false, assistiveTechnology: Set<AssistiveTechnology> = [], rows: [SessionMenuRow] = flowRows(),
         focus: StatusMenuFocus? = nil) {
        self.rows = rows
        self.focus = focus
        var rig: FlowRig?
        menu = StatusMenu(
            voiceOver: ManualVoiceOverMonitor(isRunning: voiceOver), assistiveTechnology: ManualAssistiveTechnologyMonitor(running: assistiveTechnology),
            defaultsLookup: { $0 == MenuCardDrawing.defaultsKey ? drawing : nil }, pointer: { rig?.pointer ?? .zero },
            announce: { rig?.announced.append($0) }, reducesMotion: { rig?.reducesMotion ?? false }, animator: animator,
            now: { rig?.now ?? Date(timeIntervalSince1970: 0) })
        rig = self
        menu.mouseButtonDown = { rig?.mouseDown ?? false }
        menu.locale = english
        menu.timeZone = utc
        menu.home = "/private/tmp/placeholder-home"
        menu.onRevealSession = { [unowned self] in revealed.append($0) }
        menu.onEndSession = { [unowned self] in ended.append($0) }
        menu.onSetPaused = { [unowned self] in paused.append($0) }
        menu.onSettings = { [unowned self] in settings += 1 }
        menu.onAnswerApproval = { [unowned self] id, choice in
            answered.append((id, choice))
            // The shell takes the answer and refreshes the rows at once, as AppController does.
            showRows()
        }
        menu.onReopenAfterAnswer = { [unowned self] opened in
            reopened += 1
            opened(reopenOpens)
        }
        menu.showSessions(rows, focus: focus)
    }

    /// The shell's rows less what was answered, shown to the menu.
    func showRows() {
        let gone = Set(answered.map(\.0))
        menu.showSessions(rows.map { row in
            var row = row
            row.approvals.removeAll { gone.contains($0.id) }
            return row
        }, focus: focus)
    }

    var items: [NSMenuItem] { menu.menu.items }

    func item(_ id: Int, _ choice: SessionApprovalRow.Choice, in menu: NSMenu? = nil) -> NSMenuItem? {
        let identifier = SessionMenuItems.approvalChoiceIdentifier(approvalID: id, choice: choice)
        return (menu ?? self.menu.menu).items.first { $0.identifier == identifier }
    }

    /// The person clicks the answer's view.
    func click(_ item: NSMenuItem) throws {
        let view = try #require(item.view as? QuestionCardAnswerView)
        let event = try #require(NSEvent.mouseEvent(with: .leftMouseUp, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: 0,
                                                    context: nil, eventNumber: 0, clickCount: 1, pressure: 0))
        view.mouseUp(with: event)
    }

    /// AppKit sends the item's action itself, as for a standard item, Return, or a press through an assistive technology.
    func send(_ item: NSMenuItem) throws {
        #expect(NSApplication.shared.sendAction(try #require(item.action), to: item.target, from: item))
    }

    func movePointer() { pointer.x += 20 }

    /// Lets the changes the menu put off to the run loop's next turn happen (a swap in the plain drawing, a submenu's
    /// refill), as the menu's tracking loop would right after the click's handling.
    func flush() {
        for _ in 0..<3 { _ = CFRunLoopRunInMode(.defaultMode, 0.001, true) }
    }

    /// The item with `identifier` in the menu or any of its submenus.
    func item(_ identifier: NSUserInterfaceItemIdentifier) -> NSMenuItem? {
        var pending = menu.menu.items
        while let item = pending.popLast() {
            if item.identifier == identifier { return item }
            pending += item.submenu?.items ?? []
        }
        return nil
    }

    /// The person closes the menu with a click on a standard item under the resting pointer: AppKit closes the menu, then
    /// sends the item's action.
    func clickStandardItem(_ item: NSMenuItem) throws {
        menu.menuDidClose()
        try send(item)
    }

    /// The card's question text.
    var cardTitle: String? { items.first { $0.tag == SessionMenuItems.questionTextTag }?.title }
}

/// Runs the main run loop in its default mode, a little at a time, until `done` or about a second has passed.
@MainActor
private func turnRunLoop(until done: () -> Bool) {
    for _ in 0..<100 where !done() {
        _ = CFRunLoopRunInMode(.defaultMode, 0.01, true)
    }
}

@MainActor
@Suite("Status menu flow: an answer keeps the menu open and the next card flows in (ofs-ly1)")
struct StatusMenuFlowTests {
    init() { _ = NSApplication.shared }

    @Test("the header counts the sessions waiting on a decision, and VoiceOver reads it as sessions")
    func headerCount() throws {
        let rig = FlowRig()
        let header = try #require(rig.items.first)
        #expect(header.isSectionHeader && header.tag == SessionMenuItems.waitingHeaderTag)
        #expect(header.title == "Waiting for You \u{00B7} 3" && header.accessibilityLabel() == "Waiting for You, 3 sessions")
        #expect(rig.menu.waitingSessions == 3 && rig.menu.layout.waitingSessions == 3)
        #expect(SessionMenuItems.waitingHeaderLabel(1) == "Waiting for You, 1 session")
        // A handoff counts as a decision too.
        let handoff = FlowRig(rows: [session("docs-0001", name: "Docs research", handoff: SessionHandoffRow(reason: nil, deadline: nil))])
        #expect(handoff.items.first?.title == "Waiting for You \u{00B7} 1")
    }

    @Test("a click on the card's answer runs it with the menu still open; the card drops away and the next question due takes its place")
    func cardAnswerSwapsInPlace() throws {
        let rig = FlowRig()
        #expect(rig.menu.layout.card?.approvalID == 12)
        let before = rig.items.map(\.title)
        rig.menu.menuWillOpen()
        rig.movePointer()
        let allow = try #require(rig.item(12, .allowOnce))
        try rig.click(allow)
        #expect(rig.answered.map(\.0) == [12] && rig.answered.first?.1 == .allowOnce, "the answer ran at once, inside the menu's tracking")
        #expect(rig.menu.phase == .open, "the menu was not closed")
        // The answered card drops and fades; nothing else moved yet, and the shell's refresh did not mark it ended.
        #expect(rig.animator.isRunning && rig.animator.durations == [StatusMenu.leaveDuration])
        #expect(!rig.menu.cardEnded && rig.cardTitle == SessionMenuItems.wrappedTitle("Vendor portal: \(vendorPrompt)"))
        #expect(rig.items.map(\.title).dropFirst() == before.dropFirst(), "only the header's count changed while the card leaves")
        #expect(rig.items.first?.title == "Waiting for You \u{00B7} 2")
        rig.animator.advance(to: 0.5)
        let text = try #require(rig.items[1].view as? QuestionCardTextView)
        #expect(text.transition == CardTransition.leaving(0.5, motion: .drop) && text.transition.offset > 0 && text.transition.alpha == 0.5)
        rig.animator.finish()
        // The next question due (the checkout flow's) is the card now, coming in.
        #expect(rig.menu.layout.card?.approvalID == 11 && rig.cardTitle == SessionMenuItems.wrappedTitle("Checkout flow: \(loginPrompt)"))
        #expect(rig.item(12, .allowOnce) == nil && rig.item(11, .allowForSession) != nil)
        #expect(Array(rig.menu.titles.prefix(6)) == ["Waiting for You \u{00B7} 2", SessionMenuItems.wrappedTitle("Checkout flow: \(loginPrompt)"), "Allow for This Session",
                                                     "Deny", "-", "Sessions"])
        #expect(rig.animator.isRunning && rig.animator.durations == [StatusMenu.leaveDuration, StatusMenu.enterDuration])
        let entering = try #require(rig.items[1].view as? QuestionCardTextView)
        #expect(entering.transition == CardTransition.entering(0, motion: .drop) && entering.transition.alpha == 0)
        rig.animator.finish()
        #expect(entering.transition == .identity)
        // The new card's question left its session's submenu; the answered one left the vendor's.
        let checkout = try #require(rig.menu.submenu(ofRow: "Checkout flow"))
        #expect(!checkout.items.contains { SessionMenuItems.wait(of: $0.identifier) == .approval(11) })
        let vendor = try #require(rig.menu.submenu(ofRow: "Vendor portal"))
        #expect(!vendor.items.contains { SessionMenuItems.wait(of: $0.identifier) == .approval(12) })
        #expect(rig.menu.lastSwap == StatusMenuSwap(route: .inPlace, origin: .card, next: .question, motion: .drop, waitingSessions: 2))
        rig.menu.menuDidClose()
    }

    @Test("the next card's answers ignore clicks until the pointer has moved since the swap, and Return until the person highlighted them")
    func guardsRearm() throws {
        let rig = FlowRig()
        rig.menu.menuWillOpen()
        rig.movePointer()
        #expect(rig.menu.pointerGuard.allowsClick())
        try rig.click(try #require(rig.item(12, .deny)))
        rig.animator.finish()
        #expect(!rig.menu.pointerGuard.allowsClick() && rig.menu.answerGate.isArmed, "the swap armed both again")
        let next = try #require(rig.item(11, .allowForSession))
        try rig.click(next)
        let view = try #require(next.view as? QuestionCardAnswerView)
        #expect(view.ignoredClicks == 1 && rig.answered.count == 1, "a click under the resting pointer answers nothing")
        // Return, or a press that reaches the item's action, acts only on a highlight the person made after the swap.
        try rig.send(next)
        #expect(rig.answered.count == 1)
        rig.menu.itemWillHighlight(next)
        try rig.send(next)
        #expect(rig.answered.count == 1, "AppKit highlighting what came under the still pointer is not the person's")
        rig.now = rig.now.addingTimeInterval(MenuAnswerGate.settling + 0.1)
        rig.menu.itemWillHighlight(next)
        try rig.send(next)
        #expect(rig.answered.map(\.0) == [12, 11], "a highlight later with the pointer still came from the keys")
        rig.menu.menuDidClose()
    }

    @Test("the pointer moving since the swap lets a click through")
    func pointerMovedAfterSwap() throws {
        let rig = FlowRig()
        rig.menu.menuWillOpen()
        rig.movePointer()
        try rig.click(try #require(rig.item(12, .allowOnce)))
        rig.animator.finish()
        rig.movePointer()
        rig.menu.samplePointer()
        #expect(rig.menu.pointerGuard.allowsClick() && rig.menu.isPointerSettled)
        try rig.click(try #require(rig.item(11, .allowForSession)))
        #expect(rig.answered.map(\.0) == [12, 11])
        rig.menu.menuDidClose()
    }

    @Test("after the last answer the Waiting for You section goes and the menu stays open")
    func lastAnswer() throws {
        let rig = FlowRig(rows: [session("docs-0001", name: "Docs research"), session("checkout-0003", name: "Checkout flow", approvals: [
            SessionApprovalRow(id: 11, prompt: loginPrompt, deadline: noon.addingTimeInterval(180)),
        ])])
        rig.menu.menuWillOpen()
        rig.movePointer()
        try rig.click(try #require(rig.item(11, .allowForSession)))
        rig.animator.finish()
        #expect(rig.menu.phase == .open && rig.menu.layout.card == nil && rig.menu.waitingSessions == 0)
        #expect(rig.menu.titles.first == "Sessions" && !rig.items.contains { $0.tag == SessionMenuItems.waitingHeaderTag })
        #expect(!rig.animator.isRunning, "nothing comes in")
        #expect(rig.menu.lastSwap == StatusMenuSwap(route: .inPlace, origin: .card, next: .none, motion: .none, waitingSessions: 0))
        rig.menu.menuDidClose()
        turnRunLoop { !rig.menu.holdsChanges }
        #expect(rig.menu.titles.first == "Sessions", "the build after closing agrees")
    }

    @Test("under Reduce Motion the swap is a cross-fade with no motion; in the plain drawing nothing animates")
    func motion() throws {
        let rig = FlowRig()
        rig.reducesMotion = true
        rig.menu.menuWillOpen()
        rig.movePointer()
        try rig.click(try #require(rig.item(12, .allowOnce)))
        rig.animator.advance(to: 0.5)
        let text = try #require(rig.items[1].view as? QuestionCardTextView)
        #expect(text.transition == CardTransition(offset: 0, alpha: 0.5))
        rig.animator.finish()
        let entering = try #require(rig.items[1].view as? QuestionCardTextView)
        rig.animator.advance(to: 0.5)
        #expect(entering.transition == CardTransition(offset: 0, alpha: 0.5))
        rig.animator.finish()
        #expect(rig.menu.lastSwap?.motion == .fade)
        rig.menu.menuDidClose()

        let plain = FlowRig(drawing: "plain")
        plain.menu.menuWillOpen()
        // A standard item's action AppKit sends with the menu still open (an assistive technology's press) swaps with no
        // animation, once the press's own handling is over: the pressed item is still in the menu until then.
        let pressed = try #require(plain.item(12, .allowOnce))
        try plain.send(pressed)
        #expect(plain.items.contains { $0 === pressed } && plain.menu.layout.card?.approvalID == 12)
        plain.flush()
        #expect(plain.animator.durations.isEmpty && plain.menu.layout.card?.approvalID == 11 && !plain.items.contains { $0 === pressed })
        #expect(plain.menu.lastSwap == StatusMenuSwap(route: .inPlace, origin: .card, next: .question, motion: .none, waitingSessions: 2))
        plain.menu.menuDidClose()
    }

    @Test("an answer in a session's submenu leaves that submenu at once, the same menu staying open; the card stays")
    func submenuAnswer() throws {
        let rig = FlowRig()
        rig.menu.menuWillOpen()
        rig.movePointer()
        let submenu = try #require(rig.menu.submenu(ofRow: "Usage report"))
        // Drawn, a submenu's answers are views with a standard row's look, so a click keeps the menu open.
        let deny14 = try #require(rig.item(14, .deny, in: submenu))
        let view = try #require(deny14.view as? QuestionCardAnswerView)
        #expect(view.style == .row && view.keepsMenuOpen && !view.isAccessibilityElement())
        try rig.click(deny14)
        #expect(rig.answered.map(\.0) == [14] && rig.menu.phase == .open)
        // The clicked item stays in its submenu until the click's handling is over: AppKit may still be dispatching the
        // event to it and its view.
        #expect(submenu.items.contains { $0 === deny14 } && deny14.view?.enclosingMenuItem === deny14)
        rig.flush()
        #expect(!submenu.items.contains { $0 === deny14 })
        #expect(rig.menu.submenu(ofRow: "Usage report") === submenu, "refilled in place")
        #expect(!submenu.items.contains { SessionMenuItems.wait(of: $0.identifier) == .approval(14) })
        #expect(submenu.items.contains { SessionMenuItems.wait(of: $0.identifier) == .approval(13) }, "its other question stays")
        #expect(submenu.items.contains { $0.title == "End Session" })
        #expect(rig.menu.layout.card?.approvalID == 12 && !rig.animator.isRunning)
        #expect(rig.items.first?.title == "Waiting for You \u{00B7} 3", "the session still waits on its other question")
        #expect(rig.menu.lastSwap == StatusMenuSwap(route: .inPlace, origin: .submenu, next: .unchanged, motion: .none, waitingSessions: 3))
        #expect(!rig.menu.pointerGuard.allowsClick(), "the guard arms again: what lies under the pointer changed")
        // Its last question answered too, the session no longer waits.
        rig.movePointer()
        try rig.click(try #require(rig.item(13, .allowForSession, in: submenu)))
        rig.flush()
        #expect(rig.items.first?.title == "Waiting for You \u{00B7} 2")
        rig.menu.menuDidClose()
    }

    @Test("the card's other answers, clicked while it leaves, answer nothing more")
    func noSecondAnswer() throws {
        let rig = FlowRig()
        rig.menu.menuWillOpen()
        rig.movePointer()
        try rig.click(try #require(rig.item(12, .allowOnce)))
        rig.movePointer()
        try rig.click(try #require(rig.item(12, .deny)))
        #expect(rig.answered.count == 1)
        rig.menu.menuDidClose()
    }

    @Test("a question that ends by itself while the menu is open still reads \u{201C}This question ended\u{201D} in place")
    func endedByItself() {
        let rig = FlowRig()
        rig.menu.menuWillOpen()
        rig.menu.showSessions(flowRows(answered: [12]))
        #expect(rig.menu.cardEnded && rig.cardTitle == SessionMenuItems.questionEndedNote)
        #expect(!rig.animator.isRunning && rig.menu.layout.card?.approvalID == 12, "nothing swaps for an ending the person did not make")
        #expect(rig.items.first?.title == "Waiting for You \u{00B7} 3" && rig.menu.waitingSessions == 3,
                "the count stays with the card it sits above: only the person's answer changes it")
        rig.menu.menuDidClose()
    }

    @Test("the menu closing while the card moves stops it, and the next turn builds the menu afresh")
    func closedMidSwap() throws {
        let rig = FlowRig()
        rig.menu.menuWillOpen()
        rig.movePointer()
        try rig.click(try #require(rig.item(12, .allowOnce)))
        #expect(rig.animator.isRunning)
        rig.menu.menuDidClose()
        #expect(!rig.animator.isRunning && rig.menu.holdsChanges)
        turnRunLoop { !rig.menu.holdsChanges }
        #expect(rig.menu.layout.card?.approvalID == 11 && rig.menu.titles.first == "Waiting for You \u{00B7} 2")
    }

    @Test("an answer AppKit sends after closing the menu runs, and the menu opens again with the next card, the gate armed")
    func reopenAfterClosingAnswer() throws {
        let rig = FlowRig(drawing: "plain")
        rig.menu.menuWillOpen()
        let allow = try #require(rig.item(12, .allowOnce))
        rig.menu.menuDidClose()
        try rig.send(allow)
        #expect(rig.answered.map(\.0) == [12] && !rig.menu.cardEnded, "the person's answer is not an ending by itself")
        turnRunLoop { rig.reopened > 0 }
        #expect(rig.reopened == 1 && !rig.menu.holdsChanges && rig.menu.layout.card?.approvalID == 11)
        rig.menu.menuWillOpen()
        #expect(rig.menu.answerGate.isArmed)
        #expect(rig.menu.lastSwap == StatusMenuSwap(route: .reopened, origin: .card, next: .question, motion: .none, waitingSessions: 2))
        let next = try #require(rig.item(11, .allowForSession))
        try rig.send(next)
        #expect(rig.answered.count == 1, "the gate holds a press before the person can have seen the next card")
        rig.movePointer()
        rig.menu.samplePointer()
        try rig.send(next)
        #expect(rig.answered.map(\.0) == [12, 11])
        rig.menu.menuDidClose()
    }

    @Test("an answer AppKit sends with the menu open and then closes it also opens it again")
    func reopenAfterSendingThenClosing() throws {
        let rig = FlowRig(drawing: "plain")
        rig.menu.menuWillOpen()
        try rig.send(try #require(rig.item(12, .allowOnce)))
        rig.menu.menuDidClose()
        turnRunLoop { rig.reopened > 0 }
        #expect(rig.reopened == 1)
        // A press that left the menu open does not reopen it at a later close.
        let other = FlowRig(drawing: "plain")
        other.menu.menuWillOpen()
        try other.send(try #require(other.item(12, .allowOnce)))
        turnRunLoop { false }
        other.menu.menuDidClose()
        turnRunLoop { false }
        #expect(other.reopened == 0)
    }

    @Test("with the menu closed (the reopen fallback window's button) an answer only runs")
    func closedMenuAnswer() throws {
        let rig = FlowRig()
        try rig.send(try #require(rig.item(12, .allowOnce)))
        turnRunLoop { false }
        #expect(rig.answered.map(\.0) == [12] && rig.reopened == 0 && rig.menu.lastSwap == nil)
    }

    @Test("VoiceOver hears the answer and the next question, or that nothing else waits")
    func announcements() throws {
        let rig = FlowRig(voiceOver: true)
        #expect(rig.menu.shownDrawing == .plain)
        rig.menu.menuWillOpen()
        turnRunLoop { !rig.announced.isEmpty }
        rig.announced = []
        try rig.send(try #require(rig.item(12, .allowOnce)))
        rig.flush()
        let text = try #require(rig.announced.last).replacingOccurrences(of: "\u{202F}", with: " ")
        #expect(text == "You chose Allow Once. Checkout flow asks: \(loginPrompt) Answer by 12:03 PM.")
        rig.menu.menuDidClose()
        // Reopened after AppKit closed the menu for the answer.
        let reopened = FlowRig(voiceOver: true, rows: [session("checkout-0003", name: "Checkout flow", approvals: [
            SessionApprovalRow(id: 11, prompt: loginPrompt, deadline: noon.addingTimeInterval(180)),
        ])])
        reopened.menu.menuWillOpen()
        let allow = try #require(reopened.item(11, .allowForSession))
        reopened.menu.menuDidClose()
        try reopened.send(allow)
        turnRunLoop { reopened.reopened > 0 }
        reopened.announced = []
        reopened.menu.menuWillOpen()
        turnRunLoop { !reopened.announced.isEmpty }
        #expect(reopened.announced == ["You chose Allow for This Session. Nothing else is waiting for you."])
        reopened.menu.menuDidClose()
    }

    @Test("a swap follows the clicked question first: the focus's next question when it has one")
    func focusFirst() throws {
        let rig = FlowRig(focus: StatusMenuFocus(claudeSessionID: "usage-0005", approvalID: 13))
        #expect(rig.menu.layout.card?.approvalID == 13)
        rig.menu.menuWillOpen()
        rig.movePointer()
        try rig.click(try #require(rig.item(13, .allowForSession)))
        rig.animator.finish()
        #expect(rig.menu.layout.card?.approvalID == 12, "then the one due soonest")
        rig.menu.menuDidClose()
    }
}

@MainActor
@Suite("Status menu flow: what a swap brings under the resting pointer, questions that began while open, and the reopen (ofs-ly1)")
struct StatusMenuFlowGuardTests {
    init() { _ = NSApplication.shared }

    @Test("after the last card answer, what slid under the resting pointer takes no click until it moves: the icon row, Pause Agents")
    func lastAnswerSlidUnderPointer() throws {
        let rig = FlowRig(rows: oneQuestionRows())
        rig.menu.menuWillOpen()
        rig.movePointer()
        try rig.click(try #require(rig.item(11, .allowForSession)))
        rig.animator.finish()
        #expect(rig.menu.layout.card == nil && rig.menu.answerGate.isArmed)
        // The icon row's pause button and gear (ofs-1q4): a click under the still pointer is ignored; an accessibility
        // press is not held back.
        let row = rig.menu.actionRow
        let gear = try #require(row.controls.first { $0.action == .settings }?.button)
        let pause = try #require(row.controls.first { $0.action == .pause }?.button)
        row.chooseControl(pause)
        row.chooseControl(gear)
        rig.flush()
        #expect(row.ignoredClicks == 2 && rig.settings == 0 && rig.paused.isEmpty)
        #expect(gear.accessibilityPerformPress())
        turnRunLoop { rig.settings > 0 }
        #expect(rig.settings == 1)
        // Pause Agents: a second click at the same point closes the menu and its action is held back; the menu opens again.
        try rig.clickStandardItem(rig.menu.pauseItem)
        #expect(rig.paused.isEmpty)
        turnRunLoop { rig.reopened > 0 }
        #expect(rig.reopened == 1)
        rig.menu.menuWillOpen()
        #expect(rig.menu.answerGate.isArmed, "the reopened menu holds the pointer's spot too")
        #expect(rig.menu.lastSwap?.route == .inPlace, "a held-back press is no answer")
        try rig.send(rig.menu.pauseItem)
        #expect(rig.paused.isEmpty && rig.reopened == 1, "with the menu open nothing closed, so nothing opens again")
        rig.movePointer()
        rig.menu.samplePointer()
        try rig.send(rig.menu.pauseItem)
        #expect(rig.paused == [true])
        row.chooseControl(gear)
        turnRunLoop { rig.settings > 1 }
        #expect(rig.settings == 2 && row.ignoredClicks == 2)
        // Once the pointer moved, the row's pause button asks for the pause (the shell has not shown it yet, so again).
        row.chooseControl(pause)
        turnRunLoop { rig.paused.count > 1 }
        #expect(rig.paused == [true, true] && row.ignoredClicks == 2)
        rig.menu.menuDidClose()
    }

    @Test("after the last card answer the keys still reach Pause Agents: their first move shows the plain item under the row, which passes the gate on the person's highlight")
    func keysReachPauseAfterSwap() throws {
        let rig = FlowRig(rows: oneQuestionRows())
        rig.menu.menuWillOpen()
        rig.movePointer()
        try rig.click(try #require(rig.item(11, .allowForSession)))
        rig.animator.finish()
        #expect(rig.menu.layout.card == nil && rig.menu.answerGate.isArmed)
        // AppKit highlighting the row that came under the still pointer right after the swap is not the keys.
        rig.menu.itemWillHighlight(rig.menu.rowItem)
        rig.flush()
        #expect(rig.menu.pauseItem.isHidden && !rig.menu.showsPauseItemForKeys)
        rig.now = rig.now.addingTimeInterval(MenuKeyboardNavigation.settling + 0.1)
        rig.menu.itemWillHighlight(rig.menu.rowItem)
        rig.flush()
        #expect(rig.menu.showsPauseItemForKeys && !rig.menu.pauseItem.isHidden)
        // Return before the person highlighted it is held back, as for any item after a swap; on their highlight it acts.
        try rig.send(rig.menu.pauseItem)
        #expect(rig.paused.isEmpty)
        rig.menu.itemWillHighlight(rig.menu.pauseItem)
        try rig.send(rig.menu.pauseItem)
        #expect(rig.paused == [true])
        rig.menu.menuDidClose()
        rig.flush()
        #expect(rig.menu.pauseItem.isHidden && !rig.menu.showsPauseItemForKeys)
    }

    @Test("after a submenu answer takes a session's last question, what slid up takes no click until the pointer moves, nor a highlight AppKit made")
    func submenuSlidUnderPointer() throws {
        let rig = FlowRig()
        rig.menu.menuWillOpen()
        rig.movePointer()
        let submenu = try #require(rig.menu.submenu(ofRow: "Usage report"))
        try rig.click(try #require(rig.item(13, .allowForSession, in: submenu)))
        rig.flush()
        rig.movePointer()
        try rig.click(try #require(rig.item(14, .deny, in: submenu)))
        rig.flush()
        #expect(rig.answered.map(\.0) == [13, 14] && !submenu.items.contains { $0.tag == SessionMenuItems.approvalItemTag })
        let end = try #require(submenu.items.first { $0.title == SessionMenuItems.endSessionTitle })
        let show = try #require(submenu.items.first { $0.title == SessionMenuItems.showSessionTitle })
        try rig.send(end)
        #expect(rig.ended.isEmpty, "End Session, which asks nothing first, slid under the pointer that answered")
        // AppKit highlighting what came under the still pointer, or the item under a click (a button down), is not the
        // person's highlight, however late.
        rig.menu.itemWillHighlight(end)
        rig.now = rig.now.addingTimeInterval(MenuAnswerGate.settling + 0.1)
        rig.mouseDown = true
        rig.menu.itemWillHighlight(end)
        try rig.send(end)
        #expect(rig.ended.isEmpty)
        // The keys moving the highlight count, for that item only.
        rig.mouseDown = false
        rig.menu.itemWillHighlight(show)
        try rig.send(end)
        #expect(rig.ended.isEmpty)
        try rig.send(show)
        #expect(rig.revealed == ["usage-0005"])
        // A click under the still pointer on End Session: AppKit closes the menu, the action is held back, the menu opens
        // again, and End Session acts once the pointer has moved.
        try rig.clickStandardItem(end)
        #expect(rig.ended.isEmpty)
        turnRunLoop { rig.reopened > 0 }
        rig.menu.menuWillOpen()
        let again = try #require(rig.menu.submenu(ofRow: "Usage report")?.items.first { $0.title == SessionMenuItems.endSessionTitle })
        rig.movePointer()
        rig.menu.samplePointer()
        try rig.clickStandardItem(again)
        #expect(rig.ended == ["usage-0005"] && rig.reopened == 1)
    }

    @Test("a handoff card that arrives in a plain reopen: its Show Session takes no press under the resting pointer")
    func handoffAfterPlainReopen() throws {
        let rig = FlowRig(drawing: "plain", rows: handoffRows())
        rig.menu.menuWillOpen()
        try rig.clickStandardItem(try #require(rig.item(11, .allowForSession)))
        turnRunLoop { rig.reopened > 0 }
        rig.menu.menuWillOpen()
        #expect(rig.menu.lastSwap == StatusMenuSwap(route: .reopened, origin: .card, next: .handoff, motion: .none, waitingSessions: 1))
        let identifier = SessionMenuItems.handoffShowIdentifier(claudeSessionID: "review-0006")
        let show = try #require(rig.item(identifier))
        #expect(show.view == nil, "a standard item in the plain drawing, which no pointer guard covers")
        try rig.clickStandardItem(show)
        #expect(rig.revealed.isEmpty)
        turnRunLoop { rig.reopened > 1 }
        #expect(rig.reopened == 2)
        rig.menu.menuWillOpen()
        rig.movePointer()
        rig.menu.samplePointer()
        try rig.clickStandardItem(try #require(rig.item(identifier)))
        #expect(rig.revealed == ["review-0006"])
        rig.flush()
        #expect(rig.reopened == 2)
    }

    @Test("a swap whose next card is a handoff: its Show Session view flows in guarded, and shows the page once the pointer moved")
    func handoffFlowsIn() throws {
        let rig = FlowRig(rows: handoffRows())
        rig.menu.menuWillOpen()
        rig.movePointer()
        try rig.click(try #require(rig.item(11, .allowForSession)))
        rig.animator.finish()
        #expect(rig.menu.lastSwap == StatusMenuSwap(route: .inPlace, origin: .card, next: .handoff, motion: .drop, waitingSessions: 1))
        #expect(rig.cardTitle == SessionMenuItems.wrappedTitle("Review page: \(SessionMenuRow.handoffPrompt)"))
        let show = try #require(rig.item(SessionMenuItems.handoffShowIdentifier(claudeSessionID: "review-0006")))
        let view = try #require(show.view as? QuestionCardAnswerView)
        #expect(view.pointerGuard === rig.menu.pointerGuard && !view.keepsMenuOpen && view.transition == .entering(0, motion: .drop))
        rig.animator.finish()
        try rig.click(show)
        rig.flush()
        #expect(view.ignoredClicks == 1 && rig.revealed.isEmpty)
        rig.movePointer()
        try rig.click(show)
        turnRunLoop { !rig.revealed.isEmpty }
        #expect(rig.revealed == ["review-0006"])
        rig.menu.menuDidClose()
    }

    @Test("a question that began while the menu was open takes the card's place after the last one the menu held, and counts")
    func arrivalTakesTheSlot() throws {
        let arrived = [session("docs-0001", name: "Docs research", approvals: [
            SessionApprovalRow(id: 20, prompt: reportPrompt, deadline: noon.addingTimeInterval(600)),
        ]), oneQuestionRows()[1]]
        let rig = FlowRig(rows: oneQuestionRows())
        rig.menu.menuWillOpen()
        rig.rows = arrived
        rig.showRows()
        #expect(rig.menu.holdsChanges && rig.items.first?.title == "Waiting for You \u{00B7} 1", "held, the header as it was")
        rig.movePointer()
        try rig.click(try #require(rig.item(11, .allowForSession)))
        #expect(rig.items.first?.title == "Waiting for You \u{00B7} 1", "the session that began waiting counts")
        rig.animator.finish()
        #expect(rig.menu.layout.card?.approvalID == 20 && rig.cardTitle == SessionMenuItems.wrappedTitle("Docs research: \(reportPrompt)"))
        #expect(rig.menu.lastSwap == StatusMenuSwap(route: .inPlace, origin: .card, next: .question, motion: .drop, waitingSessions: 1))
        let docs = try #require(rig.menu.submenu(ofRow: "Docs research"))
        #expect(!docs.items.contains { SessionMenuItems.wait(of: $0.identifier) != nil }, "its row, built before, is not changed")
        rig.menu.menuDidClose()

        // VoiceOver hears the new question, not that nothing else waits.
        let spoken = FlowRig(voiceOver: true, rows: oneQuestionRows())
        spoken.menu.menuWillOpen()
        spoken.rows = arrived
        spoken.showRows()
        turnRunLoop { !spoken.announced.isEmpty }
        spoken.announced = []
        try spoken.send(try #require(spoken.item(11, .allowForSession)))
        spoken.flush()
        let text = try #require(spoken.announced.last).replacingOccurrences(of: "\u{202F}", with: " ")
        #expect(text == "You chose Allow for This Session. Docs research asks: \(reportPrompt) Answer by 12:10 PM.")
        spoken.menu.menuDidClose()
    }

    @Test("with VoiceOver or another assistive technology on, a press right after a reopen acts: the gate, which cannot see it, does not arm")
    func assistiveTechnologyPresses() throws {
        let rigs = AssistiveTechnology.allCases.map { FlowRig(assistiveTechnology: [$0]) } + [FlowRig(voiceOver: true)]
        for rig in rigs {
            #expect(rig.menu.shownDrawing == .plain)
            rig.menu.menuWillOpen()
            try rig.clickStandardItem(try #require(rig.item(12, .allowOnce)))
            turnRunLoop { rig.reopened > 0 }
            rig.menu.menuWillOpen()
            #expect(!rig.menu.answerGate.isArmed)
            // Voice Control's "Click Allow for This Session", a Switch Control select: no pointer move, no highlight.
            try rig.clickStandardItem(try #require(rig.item(11, .allowForSession)))
            #expect(rig.answered.map(\.0) == [12, 11])
            turnRunLoop { rig.reopened > 1 }
            #expect(rig.reopened == 2)
        }
    }

    @Test("a reopen that did not open leaves the person's next opening their own: no gate, no answer said, no reopened swap")
    func failedReopen() throws {
        let rig = FlowRig(drawing: "plain")
        rig.reopenOpens = false
        rig.menu.menuWillOpen()
        try rig.clickStandardItem(try #require(rig.item(12, .allowOnce)))
        turnRunLoop { rig.reopened > 0 }
        #expect(rig.reopened == 1)
        // The person opens the menu later.
        rig.menu.menuWillOpen()
        #expect(!rig.menu.answerGate.isArmed && rig.menu.lastSwap == nil)
        try rig.send(try #require(rig.item(11, .allowForSession)))
        #expect(rig.answered.map(\.0) == [12, 11], "their first press acts")
        rig.menu.menuDidClose()

        let spoken = FlowRig(voiceOver: true)
        spoken.reopenOpens = false
        spoken.menu.menuWillOpen()
        try spoken.clickStandardItem(try #require(spoken.item(12, .allowOnce)))
        turnRunLoop { spoken.reopened > 0 }
        spoken.announced = []
        spoken.menu.menuWillOpen()
        turnRunLoop { !spoken.announced.isEmpty }
        #expect(spoken.announced.count == 1 && spoken.announced.allSatisfy { !$0.hasPrefix("You chose") }, "\(spoken.announced)")
        spoken.menu.menuDidClose()
    }

    @Test("past eight rows: a question that began in a folded session comes in as the card; its row's submenu in More Sessions is refilled in place and followed")
    func foldedSession() throws {
        let idle = (1...9).map { session("idle-000\($0)", name: "Idle \($0)") }
        let rig = FlowRig(rows: [oneQuestionRows()[1]] + idle)
        #expect(rig.menu.layout.foldedRows.map(\.title) == ["Idle 8", "Idle 9"])
        rig.menu.menuWillOpen()
        let folded = try #require(rig.menu.submenu(ofRow: "Idle 9"))
        #expect(folded.delegate is SubmenuHighlightFollower, "the submenus inside More Sessions are followed too")
        let before = folded.items
        rig.rows = [oneQuestionRows()[1]] + idle.dropLast() + [session("idle-0009", name: "Idle 9", approvals: [
            SessionApprovalRow(id: 30, prompt: reportPrompt, deadline: noon.addingTimeInterval(600)),
        ])]
        rig.showRows()
        rig.movePointer()
        try rig.click(try #require(rig.item(11, .allowForSession)))
        rig.animator.finish()
        #expect(rig.menu.layout.card?.approvalID == 30 && rig.cardTitle == SessionMenuItems.wrappedTitle("Idle 9: \(reportPrompt)"))
        #expect(rig.menu.submenu(ofRow: "Idle 9") === folded && folded.delegate is SubmenuHighlightFollower, "refilled in place")
        #expect(folded.items.allSatisfy { item in !before.contains { $0 === item } }, "its items were built again")
        // The gate hears a highlight made in that nested submenu: after the settling time, the keys' highlight of End Session.
        let end = try #require(folded.items.first { $0.title == SessionMenuItems.endSessionTitle })
        try rig.send(end)
        #expect(rig.ended.isEmpty)
        rig.now = rig.now.addingTimeInterval(MenuAnswerGate.settling + 0.1)
        folded.delegate?.menu?(folded, willHighlight: end)
        try rig.send(end)
        #expect(rig.ended == ["idle-0009"])
        rig.menu.menuDidClose()
    }

    @Test("the fallback window over a drawn menu: a session's pull-down copies its answers without their views, and one chosen there only runs")
    func fallbackPullDown() throws {
        let rig = FlowRig()
        let submenu = try #require(rig.menu.submenu(ofRow: "Usage report"))
        #expect(submenu.items.contains { $0.view is QuestionCardAnswerView })
        let controller = FallbackMenuWindowController(menu: rig.menu.menu) {}
        var pending = [try #require(controller.window.contentView)]
        var popUps: [NSPopUpButton] = []
        while let view = pending.popLast() {
            if let popUp = view as? NSPopUpButton { popUps.append(popUp) }
            pending += view.subviews
        }
        let usage = try #require(popUps.first { $0.menu?.items.first?.title == "Usage report" })
        let copies = Array(try #require(usage.menu).items.dropFirst())
        #expect(!copies.isEmpty && copies.allSatisfy { $0.view == nil })
        let deny = try #require(copies.first { $0.identifier == SessionMenuItems.approvalChoiceIdentifier(approvalID: 14, choice: .deny) })
        #expect(deny.title == "Deny" && deny.isEnabled && deny.accessibilityLabel() == "Deny: Open the billing page?")
        #expect(copies.contains { $0.title == SessionMenuItems.endSessionTitle })
        #expect(NSApplication.shared.sendAction(try #require(deny.action), to: deny.target, from: deny))
        rig.flush()
        #expect(rig.answered.map(\.0) == [14] && rig.menu.phase == .closed && rig.reopened == 0 && rig.menu.lastSwap == nil)
        #expect(!controller.window.isVisible && controller.window.windowNumber <= 0)
    }
}

@MainActor
@Suite("Status menu flow: the answer gate, the card's transition and the animation timer (ofs-ly1)")
struct StatusMenuFlowPartsTests {
    private let start = Date(timeIntervalSince1970: 0)
    private let allow = NSUserInterfaceItemIdentifier("offstage.approval.11.allow_for_session")
    private let deny = NSUserInterfaceItemIdentifier("offstage.approval.11.deny")

    @Test("the gate allows everything until armed; armed, a moved pointer or the person's own highlight of the item")
    func gate() {
        var gate = MenuAnswerGate()
        #expect(gate.allows(allow) && gate.allows(nil))
        gate.arm(pointer: .zero, now: start)
        #expect(!gate.allows(allow) && !gate.allows(nil))
        gate.highlighted(allow, pointer: CGPoint(x: 2, y: 2), now: start.addingTimeInterval(0.1))
        #expect(!gate.allows(allow), "a highlight under the still pointer in the settling time is AppKit's")
        gate.highlighted(allow, pointer: .zero, now: start.addingTimeInterval(MenuAnswerGate.settling))
        #expect(gate.allows(allow) && !gate.allows(deny), "a later highlight with the pointer still came from the keys")
        gate.highlighted(nil, pointer: .zero, now: start.addingTimeInterval(1))
        #expect(!gate.allows(allow))
        gate.sample(pointer: CGPoint(x: MenuAnswerGate.tolerance + 1, y: 0))
        #expect(gate.pointerMoved && gate.allows(deny) && gate.allows(nil))
        gate.arm(pointer: CGPoint(x: 50, y: 50), now: start)
        #expect(!gate.pointerMoved && !gate.allows(deny), "arming again starts over")
        gate.highlighted(deny, pointer: CGPoint(x: 70, y: 50), now: start)
        #expect(gate.allows(allow), "the pointer moved with the highlight")
        gate.disarm()
        #expect(!gate.isArmed && gate.allows(allow))
    }

    @Test("the pointer guard re-arms from where the pointer is now, and only while an opening is followed")
    func rearm() {
        var pointer = CGPoint(x: 10, y: 10)
        let pointerGuard = MenuPointerGuard(pointer: { pointer })
        pointerGuard.rearm()
        #expect(pointerGuard.origin == nil && pointerGuard.allowsClick())
        pointerGuard.menuOpened()
        pointer = CGPoint(x: 40, y: 10)
        #expect(pointerGuard.allowsClick())
        pointerGuard.rearm()
        #expect(!pointerGuard.allowsClick() && pointerGuard.origin == CGPoint(x: 40, y: 10))
        pointer = CGPoint(x: 60, y: 10)
        #expect(pointerGuard.allowsClick())
    }

    @Test("the leaving card drops faster as it fades; the next slides down into place as it fades in; Reduce Motion only fades")
    func transitions() {
        #expect(CardTransition.leaving(0, motion: .drop) == .identity)
        #expect(CardTransition.leaving(1, motion: .drop) == CardTransition(offset: CardTransition.dropDistance, alpha: 0))
        #expect(CardTransition.leaving(0.5, motion: .drop).offset < CardTransition.dropDistance / 2, "it eases in")
        #expect(CardTransition.entering(0, motion: .drop) == CardTransition(offset: -CardTransition.enterDistance, alpha: 0))
        #expect(CardTransition.entering(1, motion: .drop) == .identity)
        #expect(CardTransition.entering(0.5, motion: .drop).offset > -CardTransition.enterDistance / 2, "it eases out")
        #expect(CardTransition.leaving(0.3, motion: .fade).offset == 0 && CardTransition.entering(0.3, motion: .fade).offset == 0)
        #expect(CardTransition.leaving(0.3, motion: .none) == .identity && CardTransition.entering(0.3, motion: .none) == .identity)
        #expect(CardTransition.leaving(2, motion: .drop) == CardTransition.leaving(1, motion: .drop))
    }

    @Test("the card's views draw offscreen, moved and faded, without a window")
    func drawsTransitioned() throws {
        let text = QuestionCardTextView(content: .init(session: "S", due: nil, prompt: "Use?", details: []))
        let answer = QuestionCardAnswerView(symbolName: "xmark", layout: .init(isFirst: true, gapBefore: false, isLast: true), pointerGuard: nil)
        let row = QuestionCardAnswerView(symbolName: nil, layout: .init(isFirst: false, gapBefore: false, isLast: false), pointerGuard: nil,
                                         style: .row, keepsMenuOpen: true)
        #expect(row.frame.height == QuestionCardAnswerView.rowHeight && answer.style == .card && !answer.keepsMenuOpen)
        for view in [text, answer, row] as [NSView & CardTransitionDrawing] {
            view.transition = .leaving(0.5, motion: .drop)
            let rep = try #require(view.bitmapImageRepForCachingDisplay(in: view.bounds))
            view.cacheDisplay(in: view.bounds, to: rep)
            #expect(rep.pixelsWide > 0)
        }
    }

    @Test("the real animator steps in the common modes and ends with the last step and done")
    func timerAnimator() {
        let animator = TimerMenuCardAnimator()
        var steps: [Double] = []
        var done = 0
        animator.run(duration: 0.05, step: { steps.append($0) }, done: { done += 1 })
        #expect(animator.isRunning && steps == [0])
        turnRunLoop { done > 0 }
        #expect(done == 1 && steps.last == 1 && !animator.isRunning)
        // Stopping ends a run without its done.
        animator.run(duration: 5, step: { _ in }, done: { done += 1 })
        animator.stop()
        turnRunLoop { false }
        #expect(done == 1)
    }
}
