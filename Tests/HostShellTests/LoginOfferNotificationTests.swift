import AppKit
import Foundation
import Testing
import UserNotifications

@testable import HostShell

// An offer of a moved folder's saved logins (ofs-bkw, ofs-507) has left the status menu: one system notification announces
// it, once (not again after a relaunch while it waits), with Carry Over, Not Now and Open Settings, and Settings' Profiles
// pane shows it on the new folder's row until it is answered. Notifications go to a stand-in center, panes and windows are
// built without being ordered in, and every state folder is a scratch one.

private let offer = SessionLoginOfferRow(
    storeKey: "folder:/private/tmp/offstage-fixture/new/site", candidateProfile: "site~3f9a2c1d5e6b", folderName: "site",
    location: "~/code/old/site", newLocation: "~/code/new/site")
private let second = SessionLoginOfferRow(
    storeKey: "folder:/private/tmp/offstage-fixture/new/site", candidateProfile: "site~aaaaaaaaaaaa", folderName: "site",
    location: "~/code/older/site", newLocation: "~/code/new/site")

private func scratchState(_ name: String) throws -> StateDirectory {
    let base = FileManager.default.temporaryDirectory.appending(path: "offstage-\(name)-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
    let state = StateDirectory(root: base.appending(path: "Offstage", directoryHint: .isDirectory))
    try state.prepare()
    return state
}

@MainActor
private func attached(_ announced: AnnouncedNotifications? = nil) -> (PersonWaitNotifier, StandInNotificationCenter) {
    let center = StandInNotificationCenter()
    center.reading = .authorized
    let notifier = PersonWaitNotifier()
    notifier.announced = announced
    notifier.attach(center)
    return (notifier, center)
}

/// Records what the notifier asks the shell for on an offer.
@MainActor
private final class OfferShellStandIn {
    var answers: [(offer: SessionLoginOfferRow, choice: SessionLoginOfferRow.Choice)] = []
    var settings: [SessionLoginOfferRow] = []
    var clicks = 0

    func wire(_ notifier: PersonWaitNotifier) {
        notifier.answerLoginOffer = { [unowned self] offer, choice in
            self.answers.append((offer, choice))
            return true
        }
        notifier.openSettingsForOffer = { [unowned self] offer in self.settings.append(offer) }
        notifier.acknowledgeOfferClick = { [unowned self] in self.clicks += 1 }
    }
}

@MainActor
@Suite("Moved-folder offers: the wording, no menu row, and the notification's content and category (ofs-507)")
struct LoginOfferContentTests {
    @Test("the wording: the prompt names where the folder was and the answers say what they do; a row's badge does not change")
    func wording() {
        #expect(offer.prompt == "Saved logins from ~/code/old/site")
        #expect(SessionLoginOfferRow.detail == "That folder is gone. Use its saved logins in this folder?")
        #expect(SessionLoginOfferRow.Choice.allCases.map(\.title) == ["Carry Over", "Not Now"])
        #expect(SessionLoginOfferRow.Choice.carryOver.toolTip(location: "~/a").contains("takes over the saved logins of ~/a"))
        #expect(SessionLoginOfferRow.Choice.notNow.toolTip(location: "~/a").contains("won't offer the saved logins of ~/a"))
        let row = SessionMenuRow(SessionMenuFacts(claudeSessionID: "9f3c1a7e-0000-4000-8000-000000000000", projectFolder: "site",
                                                  profile: "site~0a1b2c3d4e5f"))
        #expect(row.badge == .idle)
    }

    @Test("the status menu has no Saved Logins section and no offer anywhere, drawn or plain")
    func noMenuRow() {
        _ = NSApplication.shared
        for drawing in [nil, "plain"] {
            let menu = StatusMenu(voiceOver: ManualVoiceOverMonitor(isRunning: false),
                                  defaultsLookup: { $0 == MenuCardDrawing.defaultsKey ? drawing : nil })
            menu.showSessions([SessionMenuRow(SessionMenuFacts(claudeSessionID: "9f3c1a7e-0000-4000-8000-000000000000",
                                                               projectFolder: "site", profile: "site~0a1b2c3d4e5f"))])
            var items = menu.menu.items
            var index = 0
            while index < items.count {
                items += items[index].submenu?.items ?? []
                index += 1
            }
            #expect(!items.contains { $0.title == "Saved Logins" || $0.title.contains("Carry Over") || $0.title.contains("Not Now") },
                    "\(drawing ?? "cards")")
            #expect(!items.contains { $0.title.contains(offer.location) || $0.title.contains(SessionLoginOfferRow.detail) })
        }
    }

    @Test("the wait's identifier is a digest of the new folder and the old profile: stable, one per candidate, no path in it")
    func waitIdentifier() {
        let wait = PersonWait.loginOffer(offer)
        #expect(wait.id == PersonWait.loginOffer(offer).id, "the same offer found again after a relaunch has the same identifier")
        #expect(wait.id.hasPrefix("offstage.login-offer.") && wait.id.count == "offstage.login-offer.".count + 16)
        #expect(wait.id != PersonWait.loginOffer(second).id)
        #expect(!wait.id.contains("site") && !wait.id.contains("/"))
        #expect(wait.kind == .loginOffer && wait.claudeSessionID.isEmpty && wait.approvalID == nil && wait.loginOffer == offer)
        #expect(wait.answers.isEmpty, "its answers are the offer's, not a question's")
    }

    @Test("the title names the old folder; the body says where it was, shortened, and asks; its category is the offer's")
    func content() {
        let notification = PersonWait.loginOffer(offer).notification
        #expect(notification.title == "\u{201C}site\u{201D} moved")
        #expect(notification.body == "~/code/old/site is gone. Use its saved logins in this folder?")
        #expect(notification.categoryIdentifier == "offstage.wait.login_offer")
        #expect(notification.claudeSessionID.isEmpty)

        let deep = SessionLoginOfferRow(storeKey: offer.storeKey, candidateProfile: "p", folderName: "site",
                                        location: "~/Projects/clients/2025/archive/old-work/really-long-folder/site")
        let body = PersonWait.loginOffer(deep).notification.body
        #expect(body.hasSuffix(" is gone. \(PersonWait.loginOfferQuestion)") && body.contains("\u{2026}"), "\(body)")
        #expect(body.count <= PersonWait.loginOfferLocationLength + " is gone. ".count + PersonWait.loginOfferQuestion.count + 1)

        let messy = SessionLoginOfferRow(storeKey: offer.storeKey, candidateProfile: "p", folderName: "\u{200B}\n", location: "")
        let plain = PersonWait.loginOffer(messy).notification
        #expect(plain.title == PersonWait.loginOfferFallbackTitle && plain.body == PersonWait.loginOfferQuestion)
    }

    @Test("its category: Carry Over (Mac unlocked first), Not Now, then Open Settings (brings Offstage forward); registered once")
    func category() throws {
        let category = try #require(PersonNotificationCategory.of(.loginOffer))
        #expect(category.identifier == "offstage.wait.login_offer")
        #expect(category.actions.map(\.title) == ["Carry Over", "Not Now", "Open Settings"])
        #expect(category.actions.map(\.identifier) == ["offstage.offer.carry_over", "offstage.offer.not_now", "offstage.open-settings"])
        #expect(category.actions.map(\.needsUnlock) == [true, false, false])
        #expect(category.actions.map(\.opensApp) == [false, false, true])
        #expect(category.hiddenPreviewBody == PersonWait.Kind.loginOffer.reason)
        #expect(PersonNotificationCategory.of(.loginOffer, framed: true) == category, "an offer is never framed")
        #expect(PersonNotificationCategory.all.filter { $0.identifier.hasPrefix("offstage.wait.login_offer") }.count == 1)
        #expect(PersonWait.loginOffer(offer).category == category)

        let system = try #require(SystemNotificationCenter.categories([category]).first)
        #expect(system.actions.map(\.options) == [[.authenticationRequired], [], [.foreground]])
    }

    @Test("the actions' identifiers read back as the offer's responses; an approval's are unchanged")
    func responses() {
        #expect(PersonNotificationResponse(actionIdentifier: "offstage.offer.carry_over") == .loginOffer(.carryOver))
        #expect(PersonNotificationResponse(actionIdentifier: "offstage.offer.not_now") == .loginOffer(.notNow))
        #expect(PersonNotificationResponse(actionIdentifier: "offstage.open-settings") == .openSettings)
        #expect(PersonNotificationResponse(actionIdentifier: "offstage.answer.deny") == .answer(.deny))
        #expect(PersonNotificationResponse(actionIdentifier: "offstage.offer.maybe") == nil)
        #expect(PersonNotificationResponse.loginOffer(.carryOver).name == "carry_over")
        #expect(PersonNotificationResponse.openSettings.name == "open_settings")
    }
}

@MainActor
@Suite("Moved-folder offers: posted once, never again after a relaunch while waiting, and answered from the notification (ofs-507)")
struct LoginOfferNotifierTests {
    @Test("posted at once, the menu open or not; not posted again while it waits; withdrawn when answered; not again in this run")
    func postedOnce() throws {
        let state = try scratchState("offer-posted-once")
        let (notifier, center) = attached(AnnouncedNotifications(stateDirectory: state))
        let wait = PersonWait.loginOffer(offer)
        notifier.update([wait], isMenuShowing: true)
        #expect(center.posted.map(\.id) == [wait.id], "the menu does not show it, so an open menu does not hold it back")
        #expect(notifier.snapshot().waits.map(\.state) == [.posted])
        notifier.update([wait], isMenuShowing: false)
        #expect(center.posted.count == 1)

        notifier.update([], isMenuShowing: false)
        #expect(center.withdrawn == [wait.id], "answered (or gone): its notification goes")
        notifier.update([wait], isMenuShowing: false)
        #expect(center.posted.count == 1, "found again in the same run: not announced twice")
        #expect(notifier.snapshot().waits.map(\.state) == [.postedBefore])
    }

    @Test("after a relaunch (a new notifier on the same state folder) a waiting offer posted before is not posted again; a new one is")
    func notAfterRelaunch() throws {
        let state = try scratchState("offer-relaunch")
        let (first, firstCenter) = attached(AnnouncedNotifications(stateDirectory: state))
        first.update([PersonWait.loginOffer(offer)], isMenuShowing: false)
        #expect(firstCenter.posted.count == 1)

        let (relaunched, center) = attached(AnnouncedNotifications(stateDirectory: state))
        #expect(center.withdrawAlls == 1, "the earlier run's notification is withdrawn at launch")
        relaunched.update([PersonWait.loginOffer(offer), PersonWait.loginOffer(second)], isMenuShowing: false)
        #expect(center.posted.map(\.id) == [PersonWait.loginOffer(second).id], "only the candidate never announced")
        #expect(relaunched.snapshot().waits.map(\.state) == [.postedBefore, .posted])

        let url = state.root.appending(path: AnnouncedNotifications.fileName)
        let text = try String(contentsOf: url, encoding: .utf8)
        #expect(!text.contains("offstage-fixture") && !text.contains("/private/") && !text.contains("site"), "\(text)")
        let mode = try FileManager.default.attributesOfItem(atPath: url.path)[.posixPermissions] as? Int
        #expect(mode == 0o600)
    }

    @Test("a test run withholds it and remembers nothing; without a center it is not posted")
    func withheld() throws {
        let state = try scratchState("offer-withheld")
        let (notifier, center) = attached(AnnouncedNotifications(stateDirectory: state))
        notifier.setOptedOutForTests(true)
        notifier.update([PersonWait.loginOffer(offer)], isMenuShowing: false)
        #expect(center.posted.isEmpty && notifier.snapshot().waits.map(\.state) == [.withheldForTests])
        #expect(!AnnouncedNotifications(stateDirectory: state).contains(PersonWait.loginOffer(offer).id))

        let unattached = PersonWaitNotifier()
        unattached.update([PersonWait.loginOffer(offer)], isMenuShowing: false)
        #expect(unattached.snapshot().waits.map(\.state) == [.notPostedUnavailable])
    }

    @Test("Carry Over and Not Now answer the offer, Open Settings shows Settings at it, a click shows nothing")
    func routing() throws {
        let (notifier, center) = attached()
        let shell = OfferShellStandIn()
        shell.wire(notifier)
        let wait = PersonWait.loginOffer(offer)
        notifier.update([wait], isMenuShowing: false)

        center.onResponse?(wait.id, "", .loginOffer(.carryOver))
        #expect(shell.answers.map(\.offer) == [offer] && shell.answers.map(\.choice) == [.carryOver])
        #expect(notifier.lastOfferResponse?.response == "carry_over" && notifier.lastOfferResponse?.handled == true)
        center.onResponse?(wait.id, "", .loginOffer(.notNow))
        #expect(shell.answers.map(\.choice) == [.carryOver, .notNow])

        center.onResponse?(wait.id, "", .openSettings)
        #expect(shell.settings == [offer])
        center.onResponse?(wait.id, "", .click)
        #expect(shell.clicks == 1 && shell.settings.count == 1, "a click opens nothing: Settings opens only from Open Settings")
        #expect(notifier.snapshot().clicks == 0 && notifier.snapshot().lastClick == nil, "and it is no menu click")

        notifier.update([], isMenuShowing: false)
        center.onResponse?(wait.id, "", .loginOffer(.carryOver))
        center.onResponse?(wait.id, "", .openSettings)
        #expect(shell.answers.count == 2 && shell.settings.count == 1, "an offer no longer waiting is answered by nothing")
        #expect(notifier.lastOfferResponse?.handled == false)
    }

    @Test("a response to an offer that no longer waits never opens the menu: a click gives the activation back, Open Settings shows Profiles")
    func endedOffer() throws {
        let (notifier, center) = attached()
        let shell = OfferShellStandIn()
        shell.wire(notifier)
        var menuOpenings = 0
        notifier.openMenu = { _, _, _ in
            menuOpenings += 1
            return MenuAtSession(response: "menu", personSpan: true, firstRowSession: nil)
        }
        let wait = PersonWait.loginOffer(offer)
        notifier.update([wait], isMenuShowing: false)
        // Answered in Settings: the next update withdraws it, and a response the person made meanwhile still arrives.
        notifier.update([], isMenuShowing: false)
        center.onResponse?(wait.id, "", .click)
        center.onResponse?(wait.id, "", .showInMenu)
        #expect(menuOpenings == 0 && notifier.snapshot().clicks == 0 && notifier.snapshot().lastClick == nil, "the offer never lives in the menu")
        #expect(shell.clicks == 2, "the activation is attributed and given back")
        center.onResponse?(wait.id, "", .openSettings)
        #expect(shell.clicks == 3 && shell.settings.isEmpty, "without the shell's Profiles opener it is only given back")
        var profiles = 0
        notifier.openProfilesSettings = { profiles += 1 }
        center.onResponse?(wait.id, "", .openSettings)
        #expect(profiles == 1 && shell.clicks == 3 && shell.settings.isEmpty)
        #expect(notifier.lastOfferResponse?.response == "open_settings" && notifier.lastOfferResponse?.handled == true)
        center.onResponse?(wait.id, "", .loginOffer(.carryOver))
        #expect(shell.answers.isEmpty && notifier.lastOfferResponse?.handled == false && shell.clicks == 3, "a background answer answers nothing")
        #expect(PersonWait.loginOfferID(offer).hasPrefix(PersonWait.loginOfferIDPrefix))
    }

    @Test("the memory keeps the newest identifiers up to its limit; a file it cannot read counts as empty; none keeps them in memory")
    func memory() throws {
        let state = try scratchState("offer-memory")
        let memory = AnnouncedNotifications(stateDirectory: state)
        for number in 0...AnnouncedNotifications.limit { memory.insert("offstage.login-offer.\(number)") }
        let reread = AnnouncedNotifications(stateDirectory: state)
        #expect(!reread.contains("offstage.login-offer.0") && reread.contains("offstage.login-offer.\(AnnouncedNotifications.limit)"))
        #expect(reread.contains("offstage.login-offer.1"))

        try Data("not json".utf8).write(to: state.root.appending(path: AnnouncedNotifications.fileName))
        let unreadable = AnnouncedNotifications(stateDirectory: state)
        #expect(!unreadable.contains("offstage.login-offer.1"))
        unreadable.insert("offstage.login-offer.x")
        #expect(AnnouncedNotifications(stateDirectory: state).contains("offstage.login-offer.x"), "rewritten whole")

        let inMemory = AnnouncedNotifications(stateDirectory: nil)
        inMemory.insert("offstage.login-offer.y")
        #expect(inMemory.contains("offstage.login-offer.y"))
    }
}

@MainActor
@Suite("Moved-folder offers in Settings' Profiles pane: the new folder's row until answered, and Open Settings (ofs-507)")
struct LoginOfferSettingsTests {
    /// What the pane asks its source.
    @MainActor
    private final class Source {
        var offers: [SessionLoginOfferRow] = []
        var answers: [(SessionLoginOfferRow, SessionLoginOfferRow.Choice)] = []

        var profiles: SettingsProfilesSource {
            SettingsProfilesSource(
                map: { SettingsProfiles.Map(rows: [.init(folder: "~/code/new/site", profile: "site")], problems: []) },
                saveMap: { _ in },
                profiles: { [.init(storeKey: "name:site", name: "site", detail: "Named in the profile map")] },
                validateName: { $0 }, nameRule: "the rule", storeKey: { "name:" + $0 }, chooseFolder: { _, chosen in chosen(nil) },
                loginOffers: { [unowned self] in self.offers },
                answerLoginOffer: { [unowned self] offer, choice in self.answers.append((offer, choice)) })
        }
    }

    private func pane(_ source: Source) throws -> ProfilesSettingsPane {
        let pane = ProfilesSettingsPane(store: SettingsStore(stateDirectory: try scratchState("offer-pane")), source: source.profiles) { _ in }
        _ = pane.view
        pane.refresh()
        return pane
    }

    @Test("no offer, no group; an offer is a row titled with the new folder: its line, then Carry Over and Not Now with their tooltips")
    func rows() throws {
        let source = Source()
        let pane = try pane(source)
        #expect(pane.offersContainer.isHidden && pane.offersGroup == nil)

        source.offers = [offer, second]
        pane.refresh()
        let group = try #require(pane.offersGroup)
        #expect(!pane.offersContainer.isHidden && group.title == "Moved Folders")
        #expect(group.rows.map(\.title) == ["~/code/new/site", "~/code/new/site"])
        #expect(group.rows.first?.noteLabel?.stringValue
            == "Saved logins from ~/code/old/site. That folder is gone. Use its saved logins in this folder?")
        let buttons = try #require(pane.offerButtons.first)
        #expect(buttons.carryOver.title == "Carry Over" && buttons.notNow.title == "Not Now")
        #expect(buttons.carryOver.toolTip == SessionLoginOfferRow.Choice.carryOver.toolTip(location: "~/code/old/site"))
        #expect(buttons.notNow.toolTip == SessionLoginOfferRow.Choice.notNow.toolTip(location: "~/code/old/site"))
        #expect(SettingsAccessibility.read(buttons.carryOver) == "Carry Over: Saved logins from ~/code/old/site")
        #expect(pane.view.subviews.first === pane.offersContainer, "above the folders")

        let unknown = SessionLoginOfferRow(storeKey: "k", candidateProfile: "p", folderName: "site", location: "~/gone/site")
        source.offers = [unknown]
        pane.refresh()
        #expect(pane.offersGroup?.rows.map(\.title) == ["site"], "the folder's name when where it is now is unknown")
    }

    @Test("a choice answers through the source and its row goes, though the source lists it until the answer is done; the group goes with the last")
    func answering() throws {
        let source = Source()
        source.offers = [offer, second]
        let pane = try pane(source)
        let carry = try #require(pane.offerButtons.last?.carryOver)
        carry.performClick(nil)
        #expect(source.answers.map(\.0) == [second] && source.answers.map(\.1) == [.carryOver])
        #expect(pane.loginOffers == [offer], "the answered row goes at once")
        pane.refresh()
        #expect(pane.loginOffers == [offer], "and stays gone while the answer runs")

        source.offers = [offer]
        pane.refresh()
        try #require(pane.offerButtons.first?.notNow).performClick(nil)
        #expect(source.answers.map(\.1) == [.carryOver, .notNow])
        #expect(pane.offersGroup == nil && pane.offersContainer.isHidden)
        source.offers = []
        pane.refresh()
        #expect(pane.offersGroup == nil)
    }

    @Test("Open Settings opens Settings at the Profiles pane with the offer's row selected; an open window is brought forward")
    func openSettings() throws {
        let base = try scratchState("offer-open-settings")
        let store = SettingsStore(stateDirectory: base)
        let firstRun = FirstRunStore(stateDirectory: base)
        try firstRun.record(.skipped)
        let source = Source()
        source.offers = [offer, second]
        let presenter = StandInPresenter()
        let menu = StatusMenu()
        let coordinator = PersonWindowCoordinator(
            counters: HostCounters(), presenter: presenter,
            statusMenu: .init(presence: { StatusItemPresence(isVisible: true, isInMenubar: true, systemVisibility: nil) },
                              menu: { menu.menu }),
            firstRunStore: firstRun, iconRenderer: nil,
            settings: SettingsWindowSource(store: store, profiles: source.profiles, capabilityRows: { [] }))

        coordinator.showSettings(pane: .profiles, loginOffer: second)
        let controller = try #require(coordinator.settingsController)
        #expect(controller.pane == .profiles && presenter.presented == [controller.window])
        #expect(controller.profiles.selectedOffer == 1)
        #expect(controller.window.initialFirstResponder === controller.profiles.offerButtons[1].carryOver)

        controller.show(.general)
        coordinator.showSettings(pane: .profiles, loginOffer: offer)
        #expect(controller.pane == .profiles && presenter.broughtForward == [controller.window])
        #expect(controller.profiles.selectedOffer == 0)

        // An offer answered meanwhile leaves the open window at the next refresh.
        source.offers = [second]
        coordinator.refresh()
        #expect(controller.profiles.loginOffers == [second] && controller.profiles.selectedOffer == nil)
        let gone = SessionLoginOfferRow(storeKey: "k", candidateProfile: "p", folderName: "x", location: "~/x")
        coordinator.showSettings(pane: .profiles, loginOffer: gone)
        #expect(controller.profiles.selectedOffer == nil, "an offer the pane does not show selects nothing")
        for window in presenter.presented + presenter.broughtForward {
            #expect(!window.isVisible && window.windowNumber <= 0, "the window reached the window server")
        }
        controller.window.close()
        presenter.runScheduled()
    }
}
