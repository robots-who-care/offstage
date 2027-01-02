import AppKit
import Foundation
import Testing

@testable import HostShell

/// Stands in for the system's notification center: it records what the notifier posts, withdraws and asks, and answers
/// the permission as told. The real center (`SystemNotificationCenter`) needs a bundled app, so no test touches it.
@MainActor
final class StandInNotificationCenter: NotificationPosting {
    /// What a read of the permission answers.
    var reading = NotificationAuthorization.notDetermined
    /// What the person answers the permission prompt.
    var answer = NotificationAuthorization.authorized
    /// Whether the answers come at once (true) or wait for `deliver()`.
    var answersAtOnce = true
    var onResponse: (@MainActor (_ id: String, _ claudeSessionID: String?, _ response: PersonNotificationResponse) -> Void)?

    private(set) var posted: [PersonNotification] = []
    private(set) var withdrawn: [String] = []
    private(set) var withdrawAlls = 0
    private(set) var reads = 0
    private(set) var requests = 0
    private var pending: [@MainActor () -> Void] = []

    func currentAuthorization(_ done: @escaping @MainActor (NotificationAuthorization) -> Void) {
        reads += 1
        let reading = reading
        reply { done(reading) }
    }

    func requestAuthorization(_ done: @escaping @MainActor (NotificationAuthorization) -> Void) {
        requests += 1
        let answer = answer
        reply { done(answer) }
    }

    func post(_ notification: PersonNotification) { posted.append(notification) }
    func withdraw(_ ids: [String]) { withdrawn += ids }
    func withdrawAll() { withdrawAlls += 1 }

    /// Delivers the answers held back, in order, and any they lead to.
    func deliver() {
        while !pending.isEmpty { pending.removeFirst()() }
    }

    private func reply(_ body: @escaping @MainActor () -> Void) {
        if answersAtOnce { body() } else { pending.append(body) }
    }
}

private func wait(_ number: Int, session: String = "claude-a", title: String = "Wi-Fi check", kind: PersonWait.Kind = .loginApproval,
                  revealed: Bool = false, itemTitle: String? = nil, site: String? = nil) -> PersonWait {
    PersonWait(id: "offstage.approval.\(number)", claudeSessionID: session, sessionTitle: title, kind: kind, isSessionRevealed: revealed,
               itemTitle: itemTitle, site: site, approvalID: kind == .handoff || kind == .passwordManagerApproval ? nil : number)
}

@MainActor
private func notifier(reading: NotificationAuthorization = .authorized, answer: NotificationAuthorization = .authorized)
    -> (PersonWaitNotifier, StandInNotificationCenter) {
    let center = StandInNotificationCenter()
    center.reading = reading
    center.answer = answer
    let notifier = PersonWaitNotifier()
    notifier.attach(center)
    return (notifier, center)
}

@Suite("Notifications of the waits on the person (ofs-ml8.5)")
@MainActor
struct PersonNotificationTests {
    @Test("a wait posts one notification, the session's name and what waits; it is withdrawn when the wait ends")
    func postsAndWithdraws() {
        let (notifier, center) = notifier()
        notifier.update([wait(1)], isMenuShowing: false)
        notifier.update([wait(1)], isMenuShowing: false)
        #expect(center.posted == [PersonNotification(id: "offstage.approval.1", title: "Wi-Fi check",
                                                     body: "Waiting for your approval to use a saved login", claudeSessionID: "claude-a",
                                                     categoryIdentifier: "offstage.wait.login_approval")])
        #expect(notifier.snapshot().waits.map(\.state) == [.posted])
        notifier.update([], isMenuShowing: false)
        #expect(center.withdrawn == ["offstage.approval.1"])
        let snapshot = notifier.snapshot()
        #expect(snapshot.waits.isEmpty && snapshot.began == 1 && snapshot.posted == 1 && snapshot.withdrawn == 1)
        #expect(center.requests == 0, "an authorized app is not asked")
    }

    @Test("a wait on the password manager's approval posts once with no answer, Show in Menu only, and is withdrawn when it ends (ofs-ml8.30)")
    func passwordManagerApproval() throws {
        let (notifier, center) = notifier()
        let approval = PersonWait(id: "offstage.password-manager.claude-a", claudeSessionID: "claude-a", sessionTitle: "Wi-Fi check",
                                  kind: .passwordManagerApproval)
        notifier.update([approval], isMenuShowing: false)
        notifier.update([approval], isMenuShowing: false)
        #expect(center.posted == [PersonNotification(id: "offstage.password-manager.claude-a", title: "Wi-Fi check",
                                                     body: "Approve Offstage in 1Password to continue", claudeSessionID: "claude-a",
                                                     categoryIdentifier: "offstage.wait.password_manager_approval")])
        #expect(approval.answers.isEmpty)
        let category = try #require(approval.category)
        #expect(category.actions.map(\.response) == [.showInMenu], "the person answers in the password manager, not here")
        #expect(category.hiddenPreviewBody == "Approve Offstage in 1Password to continue", "a hidden preview still says what waits")
        #expect(PersonNotificationCategory.all.filter { $0.identifier.contains("password_manager") }.map(\.identifier)
                == ["offstage.wait.password_manager_approval"], "no framed category: the kind offers no answer")
        #expect(notifier.snapshot().waits.map(\.wait.kind.rawValue) == ["password_manager_approval"])
        notifier.update([], isMenuShowing: false)
        #expect(center.withdrawn == ["offstage.password-manager.claude-a"])
        #expect(notifier.snapshot().withdrawn == 1)
    }

    @Test("each kind's reason says what waits in plain words, and names no page, site or value")
    func bodies() {
        #expect(PersonWait.Kind.loginApproval.reason == "Waiting for your approval to use a saved login")
        #expect(PersonWait.Kind.passkeyCreation.reason == "Waiting for your approval to create a passkey")
        #expect(PersonWait.Kind.passkeySignIn.reason == "Waiting for your approval to sign in with a passkey")
        #expect(PersonWait.Kind.approval.reason == "Waiting for your approval")
        #expect(PersonWait.Kind.handoff.reason == "Waiting for you to take over")
        #expect(PersonWait.Kind.passwordManagerApproval.reason == "Approve Offstage in 1Password to continue")
        for kind in PersonWait.Kind.allCases {
            #expect(!kind.reason.contains("http") && !kind.reason.contains("\u{201C}") && !kind.reason.contains(":"), "\(kind)")
        }
    }

    @Test("the title is one line: line breaks, controls and text-reordering characters go, emoji stay, a long one is cut")
    func titleIsOneLine() {
        #expect(PersonNotification.title("router-site \u{00B7} abc123 \u{00B7} home") == "router-site \u{00B7} abc123 \u{00B7} home", "a row title is unchanged")
        #expect(PersonNotification.title("Wi-Fi check") == "Wi-Fi check")
        // A folder named with a line break, a tab, a bell, a right-to-left override and a zero-width space.
        let folder = "proj\nAllow\tit\u{0007}now\u{202E}gnp.exe\u{200B}x \u{00B7} abc123 \u{00B7} home"
        let title = PersonNotification.title(folder)
        #expect(title == "proj Allow it nowgnp.exex \u{00B7} abc123 \u{00B7} home", "\(title.unicodeScalars.map { String($0.value, radix: 16) })")
        #expect(!title.unicodeScalars.contains { $0.properties.generalCategory == .control || $0.properties.generalCategory == .format })
        #expect(PersonNotification.title("\u{2028}  lead\u{2029}and trail \r\n") == "lead and trail")
        // Emoji sequences keep their joiner and presentation selector; a flag keeps its tag characters.
        let emoji = "\u{1F469}\u{200D}\u{1F4BB} research \u{2764}\u{FE0F} \u{1F3F4}\u{E0067}\u{E0062}\u{E0065}\u{E006E}\u{E0067}\u{E007F}"
        #expect(PersonNotification.title(emoji) == emoji)
        let long = String(repeating: "folder-", count: 40) + " \u{00B7} abc123 \u{00B7} home"
        let cut = PersonNotification.title(long)
        #expect(cut.count == PersonNotification.maximumTitleLength && cut.hasSuffix("\u{2026}"), "\(cut.count)")
        #expect(PersonNotification.title("\n\u{200B}\t") == PersonNotification.fallbackTitle)
        // What is posted is the cleaned title, and a wait's notification carries nothing else of the raw one.
        let posted = wait(1, title: "a\nb").notification
        #expect(posted.title == "a b" && posted.body == "Waiting for your approval to use a saved login")
    }

    @Test("the permission is read at attach and asked once, at the first wait, never again; waits meanwhile post on the answer")
    func asksOnceLazily() {
        let center = StandInNotificationCenter()
        center.reading = .notDetermined
        center.answersAtOnce = false
        let notifier = PersonWaitNotifier()
        notifier.attach(center)
        center.deliver()
        #expect(center.reads == 1 && center.requests == 0, "attach only reads")
        #expect(notifier.snapshot().authorization == .notDetermined && !notifier.snapshot().authorizationRequested)

        notifier.update([wait(1)], isMenuShowing: false)
        notifier.update([wait(1), wait(2, session: "claude-b", title: "Other")], isMenuShowing: false)
        #expect(notifier.snapshot().waits.map(\.state) == [.awaitingAuthorization, .awaitingAuthorization])
        center.deliver()
        #expect(center.requests == 1)
        #expect(center.posted.map(\.id) == ["offstage.approval.1", "offstage.approval.2"])
        #expect(notifier.snapshot().authorization == .authorized && notifier.snapshot().authorizationRequested)

        center.reading = .notDetermined
        notifier.update([wait(1), wait(2, session: "claude-b", title: "Other"), wait(3)], isMenuShowing: false)
        center.deliver()
        #expect(center.requests == 1, "asked again")
        #expect(center.posted.count == 3)
    }

    @Test("a wait that ends while the permission is asked posts nothing")
    func endsWhileAsking() {
        let center = StandInNotificationCenter()
        center.answersAtOnce = false
        let notifier = PersonWaitNotifier()
        notifier.attach(center)
        center.deliver()
        notifier.update([wait(1)], isMenuShowing: false)
        notifier.update([], isMenuShowing: false)
        center.deliver()
        #expect(center.requests == 1 && center.posted.isEmpty && center.withdrawn.isEmpty)
    }

    @Test("denied: nothing is posted; a later wait reads the permission again but never asks, and posts once it is allowed")
    func denied() {
        let (notifier, center) = notifier(reading: .notDetermined, answer: .denied)
        notifier.update([wait(1)], isMenuShowing: false)
        #expect(center.requests == 1 && center.posted.isEmpty)
        #expect(notifier.snapshot().waits.map(\.state) == [.notPostedDenied] && notifier.snapshot().authorization == .denied)
        center.reading = .denied
        notifier.update([wait(1), wait(2)], isMenuShowing: false)
        #expect(center.requests == 1 && center.posted.isEmpty)
        center.reading = .authorized
        notifier.update([wait(1), wait(2), wait(3)], isMenuShowing: false)
        #expect(center.requests == 1)
        #expect(center.posted.map(\.id) == ["offstage.approval.3"], "a denied wait stays unposted for its life; a new one posts")
        notifier.update([], isMenuShowing: false)
        #expect(center.withdrawn == ["offstage.approval.3"], "only what was posted is withdrawn")
    }

    @Test("without a center nothing is posted and the status says unavailable")
    func unavailable() {
        let notifier = PersonWaitNotifier()
        notifier.update([wait(1)], isMenuShowing: false)
        let snapshot = notifier.snapshot()
        #expect(snapshot.posting == .unavailable && snapshot.authorization == .unavailable)
        #expect(snapshot.waits.map(\.state) == [.notPostedUnavailable])
    }

    @Test("the test runs' opt-out: nothing posted and the permission never asked; its waits stay silent after it ends")
    func testOptOut() {
        let (notifier, center) = notifier(reading: .notDetermined)
        #expect(notifier.setOptedOutForTests(true))
        #expect(!notifier.setOptedOutForTests(true), "already off")
        notifier.update([wait(1), wait(2, kind: .passkeyCreation)], isMenuShowing: false)
        #expect(center.posted.isEmpty && center.requests == 0)
        var snapshot = notifier.snapshot()
        #expect(snapshot.posting == .offForTests && snapshot.withheldForTests == 2)
        #expect(snapshot.waits.map(\.state) == [.withheldForTests, .withheldForTests])
        #expect(notifier.setOptedOutForTests(false))
        notifier.update([wait(1), wait(2, kind: .passkeyCreation)], isMenuShowing: false)
        #expect(center.posted.isEmpty && center.requests == 0, "a test's wait left over posted after the run")
        notifier.update([wait(3)], isMenuShowing: false)
        #expect(center.requests == 1 && center.posted.map(\.id) == ["offstage.approval.3"])
        snapshot = notifier.snapshot()
        #expect(snapshot.posting == .on)
    }

    @Test("the opt-out turned on while the permission is being read withholds the waits awaiting it")
    func optOutWhileAsking() {
        let center = StandInNotificationCenter()
        center.answersAtOnce = false
        let notifier = PersonWaitNotifier()
        notifier.attach(center)
        center.deliver()
        notifier.update([wait(1)], isMenuShowing: false)
        notifier.setOptedOutForTests(true)
        center.deliver()
        #expect(center.requests == 0, "the opt-out came before the read answered, so nobody is asked")
        #expect(center.posted.isEmpty && notifier.snapshot().waits.map(\.state) == [.withheldForTests])
    }

    @Test("a wait that begins while the menu is showing, or while its session is shown, is skipped for its life")
    func skips() {
        let (notifier, center) = notifier()
        notifier.update([wait(1)], isMenuShowing: true)
        notifier.update([wait(1), wait(2, revealed: true)], isMenuShowing: false)
        notifier.update([wait(1), wait(2, revealed: false)], isMenuShowing: false)
        #expect(center.posted.isEmpty)
        #expect(notifier.snapshot().waits.map(\.state) == [.skippedMenuOpen, .skippedRevealed])
        notifier.update([], isMenuShowing: false)
        #expect(center.withdrawn.isEmpty)
    }

    @Test("a renamed session replaces its notification under the same identifier; another change does not re-post")
    func replaces() {
        let (notifier, center) = notifier()
        notifier.update([wait(1, title: "folder \u{00B7} abc123 \u{00B7} work")], isMenuShowing: false)
        notifier.update([wait(1, title: "Wi-Fi check")], isMenuShowing: false)
        notifier.update([wait(1, title: "Wi-Fi check", revealed: true)], isMenuShowing: false)
        #expect(center.posted.map(\.title) == ["folder \u{00B7} abc123 \u{00B7} work", "Wi-Fi check"])
        #expect(Set(center.posted.map(\.id)) == ["offstage.approval.1"])
        #expect(notifier.snapshot().posted == 1, "a replacement is not a second notification")
    }

    @Test("attach withdraws what an earlier run of the app left, and attaches once")
    func attachWithdrawsLeftovers() {
        let (notifier, center) = notifier()
        #expect(center.withdrawAlls == 1)
        notifier.attach(StandInNotificationCenter())
        notifier.update([wait(1)], isMenuShowing: false)
        #expect(center.posted.count == 1, "a second center replaced the first")
    }

    @Test("a click opens the menu at the wait's session; a click on an ended wait uses the session its user info names")
    func clicks() {
        let (notifier, center) = notifier()
        var opened: [(String?, Bool)] = []
        notifier.openMenu = { session, _, rehearsal in
            opened.append((session, rehearsal))
            return MenuAtSession(response: "status_menu", personSpan: true, firstRowSession: session)
        }
        notifier.update([wait(1, session: "claude-b")], isMenuShowing: false)
        center.onResponse?("offstage.approval.1", "claude-b", .click)
        #expect(opened.count == 1 && opened[0].0 == "claude-b" && opened[0].1 == false)
        notifier.update([], isMenuShowing: false)
        center.onResponse?("offstage.approval.1", "claude-b", .click)
        #expect(opened.count == 2 && opened[1].0 == "claude-b")
        let last = notifier.snapshot().lastClick
        #expect(last?.rehearsal == false && last?.opening.firstRowSession == "claude-b" && notifier.snapshot().clicks == 2)
    }

    @Test("the dev hook's simulated click rehearses: only a wait the notifier holds, withheld ones included")
    func simulatedClick() {
        let (notifier, _) = notifier()
        var rehearsals: [Bool] = []
        notifier.openMenu = { session, _, rehearsal in
            rehearsals.append(rehearsal)
            return MenuAtSession(response: "status_menu", personSpan: true, firstRowSession: session)
        }
        notifier.setOptedOutForTests(true)
        notifier.update([wait(4, session: "claude-c")], isMenuShowing: false)
        #expect(notifier.click(id: "offstage.approval.9", rehearsal: true) == nil)
        let click = notifier.click(id: "offstage.approval.4", rehearsal: true)
        #expect(click?.claudeSessionID == "claude-c" && click?.rehearsal == true && click?.opening.personSpan == true)
        #expect(rehearsals == [true])
    }

    @Test("stop withdraws every posted notification: its wait ends with the app")
    func stopWithdraws() {
        let (notifier, center) = notifier()
        notifier.update([wait(1), wait(2, revealed: true)], isMenuShowing: false)
        notifier.stop()
        #expect(center.withdrawn == ["offstage.approval.1"])
        #expect(notifier.snapshot().waits.isEmpty)
    }

    @Test("only an app bundle with an identifier has a notification center; a test runner or tool has none")
    func usableBundles() {
        #expect(SystemNotificationCenter.isUsable(bundleIdentifier: "com.example.offstage", bundleURL: URL(fileURLWithPath: "/private/tmp/Offstage.app")))
        #expect(!SystemNotificationCenter.isUsable(bundleIdentifier: nil, bundleURL: URL(fileURLWithPath: "/private/tmp/Offstage.app")))
        #expect(!SystemNotificationCenter.isUsable(bundleIdentifier: "", bundleURL: URL(fileURLWithPath: "/private/tmp/Offstage.app")))
        #expect(!SystemNotificationCenter.isUsable(bundleIdentifier: "com.apple.dt.xctest.tool", bundleURL: URL(fileURLWithPath: "/private/tmp/bin")))
        #expect(!SystemNotificationCenter.isUsable(bundleIdentifier: Bundle.main.bundleIdentifier, bundleURL: Bundle.main.bundleURL),
                "this test process would get the real center")
    }
}

private let shownIcon = StatusItemPresence(isVisible: true, isInMenubar: true, systemVisibility: nil)
private let hiddenIcon = StatusItemPresence(isVisible: true, isInMenubar: true, systemVisibility: false)

@MainActor
private func clickRig(presence: StatusItemPresence?) throws -> (PersonWindowCoordinator, StandInPresenter, HostCounters) {
    let base = FileManager.default.temporaryDirectory.appending(path: "offstage-notification-click-test-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
    let state = StateDirectory(root: base.appending(path: "Offstage", directoryHint: .isDirectory))
    try state.prepare()
    let store = FirstRunStore(stateDirectory: state)
    try store.record(.skipped)
    let counters = HostCounters()
    let presenter = StandInPresenter()
    let menu = StatusMenu()
    let coordinator = PersonWindowCoordinator(counters: counters, presenter: presenter,
                                              statusMenu: .init(presence: { presence }, menu: { menu.menu }),
                                              firstRunStore: store, iconRenderer: nil)
    return (coordinator, presenter, counters)
}

@Suite("A notification's click opens the menu at the session (ofs-ml8.5)")
@MainActor
struct NotificationClickTests {
    @Test("the click opens the status menu inside the person's span, which ends after the menu closes")
    func opensMenu() throws {
        let (coordinator, presenter, counters) = try clickRig(presence: shownIcon)
        let (response, personSpan) = coordinator.openMenuForNotification()
        #expect(response == .statusMenu && personSpan)
        #expect(presenter.menuOpenings == 1 && presenter.isMenuOpen)
        #expect(counters.scopes.isOpen(.humanReveal))
        #expect(coordinator.openMenuForNotification().response == .menuAlreadyOpen)
        #expect(presenter.menuOpenings == 1)
        presenter.closeMenu()
        presenter.runScheduled()
        #expect(!counters.scopes.isOpen(.humanReveal) && coordinator.isIdle)
    }

    @Test("with the icon hidden the click shows the fallback window, as a reopen does; the menu not opening does too")
    func fallback() throws {
        let (coordinator, presenter, _) = try clickRig(presence: hiddenIcon)
        #expect(coordinator.openMenuForNotification().response == .fallbackWindow)
        #expect(presenter.menuOpenings == 0 && presenter.presented.count == 1)
        #expect(coordinator.openMenuForNotification().response == .bringForward)
        #expect(presenter.broughtForward.count == 1)
        for window in presenter.presented { #expect(window.windowNumber <= 0, "the window reached the window server") }

        let (late, latePresenter, _) = try clickRig(presence: shownIcon)
        latePresenter.menuBehavior = .neverOpens
        #expect(late.openMenuForNotification().response == .statusMenu)
        #expect(latePresenter.presented.count == 1, "a menu that does not open gives the fallback window")
    }

    @Test("a rehearsal decides as a click does, and opens, presents, brings forward, yields and holds nothing")
    func rehearsal() throws {
        let (coordinator, presenter, counters) = try clickRig(presence: shownIcon)
        let (response, personSpan) = coordinator.openMenuForNotification(rehearsal: true)
        #expect(response == .statusMenu && personSpan, "it reports the span a real click holds")
        #expect(presenter.menuOpenings == 0 && presenter.presented.isEmpty && presenter.broughtForward.isEmpty)
        #expect(!counters.scopes.isOpen(.humanReveal) && coordinator.isIdle, "a rehearsal held the person's span")
        #expect(presenter.yields == 0 && presenter.scheduledCount == 0, "a rehearsal gave activation away or scheduled a span's end")

        let (hidden, hiddenPresenter, hiddenCounters) = try clickRig(presence: hiddenIcon)
        #expect(hidden.openMenuForNotification(rehearsal: true).response == .fallbackWindow)
        #expect(hiddenPresenter.presented.isEmpty && !hiddenCounters.scopes.isOpen(.humanReveal) && hidden.isIdle)
    }

    @Test("an activation just before a rehearsal stays a steal; before a real click it is the person's")
    func rehearsalAttributesNothing() throws {
        let (coordinator, _, counters) = try clickRig(presence: shownIcon)
        counters.countActivation()
        counters.countFrontmostChange()
        _ = coordinator.openMenuForNotification(rehearsal: true)
        var snapshot = counters.snapshot()
        #expect(snapshot.activations == 1 && snapshot.attributedActivations == 0, "the rehearsal filed a steal as the person's")
        #expect(snapshot.frontmostChanges == 1 && snapshot.attributedFrontmostChanges == 0)

        _ = coordinator.openMenuForNotification()
        snapshot = counters.snapshot()
        #expect(snapshot.activations == 0 && snapshot.attributedActivations == 1, "a real click's span takes the activation it follows")
    }

    @Test("the clicked session's rows come first, the rest in their order")
    func focusOrder() {
        let rows = ["a", "b", "c"].map { SessionMenuRow(title: $0, subtitle: nil, badge: .idle, claudeSessionID: "claude-\($0)") }
        #expect(HostShell.ordered(rows, focus: "claude-c").map(\.title) == ["c", "a", "b"])
        #expect(HostShell.ordered(rows, focus: nil).map(\.title) == ["a", "b", "c"])
        #expect(HostShell.ordered(rows, focus: "claude-gone").map(\.title) == ["a", "b", "c"])
    }
}
