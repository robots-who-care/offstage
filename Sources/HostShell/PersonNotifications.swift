import Foundation

/// One state in which a session waits on the person (ofs-ml8.5): a question under its row in the status menu (a login's
/// first fill, a passkey), or a handoff. Each gets one system notification for as long as it lasts. An offer of a moved
/// folder's saved logins (ofs-507) is one too, though no session waits on it: it is announced once, and answered on its
/// notification or in Settings.
public struct PersonWait: Sendable, Equatable {
    /// What waits, which the notification's body says in plain words.
    public enum Kind: String, Sendable, Equatable, CaseIterable {
        /// A saved login's first fill in the Claude session (sign_in, fill_totp; ofs-ml8.8).
        case loginApproval = "login_approval"
        /// A page asks for a new agent-owned passkey (ofs-0y0.19).
        case passkeyCreation = "passkey_creation"
        /// A page asks to sign in with the agent's passkey (ofs-0y0.19).
        case passkeySignIn = "passkey_sign_in"
        /// Any other question a call waits on the person for.
        case approval
        /// A page in an agent session tried to open an address on the person's local network, and the fence refused it until
        /// the person answers (ofs-e3o).
        case localNavigation = "local_navigation"
        /// A call waits for the person to take the page over and hand it back (request_human).
        case handoff
        /// A call waits for the person to approve Offstage in the password manager (1Password's approval panel: sign_in,
        /// fill_totp). The person answers there, not in Offstage, so the notification offers no answer: its Options hold
        /// Show in Menu only, as any other kind of question's do.
        case passwordManagerApproval = "password_manager_approval"
        /// An offer to carry a moved folder's saved logins over to the new folder's profile (ofs-507). Nothing waits on the
        /// answer; the notification is posted once per offer (`PersonWait.loginOffer(_:)`), never again after a relaunch,
        /// and offers Carry Over, Not Now and Open Settings.
        case loginOffer = "login_offer"

        /// What waits, in plain words: the body of a wait that names nothing (a handoff, another kind of question, or a
        /// question that came without its login or site), and the body shown in place of any when previews are hidden.
        /// Never page text, an address, a value or a secret.
        public var reason: String { reason(NotificationStrings()) }

        /// `reason` in the tables `strings` reads.
        func reason(_ strings: NotificationStrings) -> String {
            strings.reason(self)
        }

        /// The notification's body (ofs-ab4): what the person would approve, as the menu's question names it. A login's
        /// first fill names the login's title and the site's host ("Use “GitHub” on github.com?"), a passkey the site; each
        /// made one line and capped (`PersonNotification.oneLine`). A question asked by a frame embedded in another site
        /// (`topSite`, a passkey's from a cross-origin frame) names that top-level site too, as the menu's second line does
        /// ("Sign in to bank.example inside news.example with the agent's passkey?"). Never a username, password, code,
        /// page text, path or query: the wait carries none. Without what it names, the body is `reason`.
        public func body(itemTitle: String?, site: String?, topSite: String? = nil, destinationHost: String? = nil) -> String {
            body(itemTitle: itemTitle, site: site, topSite: topSite, destinationHost: destinationHost, strings: NotificationStrings())
        }

        /// `body` in the tables `strings` reads. Each sentence, framed or not, is one string of its own. A page's refused
        /// navigation to a local address (ofs-e3o) names the page's site and the local host (`destinationHost`).
        func body(itemTitle: String?, site: String?, topSite: String?, destinationHost: String? = nil, strings: NotificationStrings) -> String {
            let title = itemTitle.flatMap { PersonNotification.oneLine($0, limit: PersonNotification.maximumItemTitleLength) }
            let site = site.flatMap { PersonNotification.oneLine($0, limit: PersonNotification.maximumSiteLength) }
            if self == .localNavigation {
                guard let host = destinationHost.flatMap({ PersonNotification.oneLine($0, limit: PersonNotification.maximumSiteLength) }) else {
                    return reason(strings)
                }
                return strings.openLocalAddress(site: site, host: host)
            }
            var top: String?
            if let topSite {
                // A framed question never reads as if the site asked on its own page: nothing visible left names nothing.
                guard let visible = PersonNotification.oneLine(topSite, limit: PersonNotification.maximumSiteLength) else { return reason(strings) }
                top = visible
            }
            switch (self, title, site) {
            case (.loginApproval, let title?, let site?): return strings.useLogin(title: title, site: site, inside: top)
            case (.passkeyCreation, _, let site?): return strings.createPasskey(site: site, inside: top)
            case (.passkeySignIn, _, let site?): return strings.signInWithPasskey(site: site, inside: top)
            default: return reason(strings)
            }
        }

        /// The answers the notification offers in its Options (ofs-ab4), as the menu offers them under the session's row
        /// and in its order: a login's first fill Allow for This Session and Deny, a passkey's creation Allow Once and
        /// Deny, a passkey's sign-in all three. Another kind of question offers none (its body cannot say what it
        /// approves), nor does a handoff or a wait on the password manager's own approval.
        public var answers: [SessionApprovalRow.Choice] {
            switch self {
            case .loginApproval: [.allowForSession, .deny]
            case .passkeyCreation: [.allowOnce, .deny]
            case .passkeySignIn, .localNavigation: [.allowOnce, .allowForSession, .deny]
            case .approval, .handoff, .passwordManagerApproval, .loginOffer: []
            }
        }

        /// The notification category of a question's notification (its Options: the answers, then Show in Menu); nil for a
        /// handoff, which has no Options.
        public var categoryIdentifier: String? { categoryIdentifier(framed: false) }

        /// The category of a question's notification; `framed` for a question asked by a frame embedded in another site,
        /// whose category (`offstage.wait.<kind>.framed`) offers Show in Menu only. A kind that offers no answer (another
        /// kind of question, a wait on the password manager's approval) has one category either way, so a person who hides
        /// previews still sees its reason; a handoff has none.
        public func categoryIdentifier(framed: Bool) -> String? {
            guard self != .handoff else { return nil }
            return framed && !answers.isEmpty ? "offstage.wait.\(rawValue).framed" : "offstage.wait.\(rawValue)"
        }
    }

    /// Stable for the wait's life and unique in the process: the notification's identifier.
    public var id: String
    /// The Claude session that waits, where a click opens the menu.
    public var claudeSessionID: String
    /// The session's name as its menu row shows it: the notification's title.
    public var sessionTitle: String
    public var kind: Kind
    /// Whether the person is looking at the session in a reveal window now.
    public var isSessionRevealed: Bool
    /// The question's login title (a first fill), for the body; nil otherwise.
    public var itemTitle: String?
    /// The question's site (a first fill's host, a passkey's relying party ID), for the body; nil when it names none.
    public var site: String?
    /// For a question asked by a frame embedded in another site (a passkey's from a cross-origin frame), the top-level
    /// page's host; nil otherwise. The body names it, and the notification offers no answer (`answers`): the menu's
    /// question says where the request comes from in its second line, which a notification has no room for, so the
    /// person answers there.
    public var topSite: String?
    /// For a page's refused navigation to a local address (ofs-e3o), the local host it asked to open, which the body names
    /// with `site`, the page's site; nil otherwise.
    public var destinationHost: String?
    /// The question's id in the menu (`SessionApprovalRow.id`), which an answer chosen on the notification answers and
    /// whose Allow item a click highlights; nil for a handoff.
    public var approvalID: Int?
    /// The offer a `loginOffer` wait announces, which its Carry Over and Not Now answer and its Open Settings shows; nil for
    /// every other kind. Its locations are the person's only: the notification shows them, `status --json` never does.
    public var loginOffer: SessionLoginOfferRow?

    public init(id: String, claudeSessionID: String, sessionTitle: String, kind: Kind, isSessionRevealed: Bool = false,
                itemTitle: String? = nil, site: String? = nil, topSite: String? = nil, approvalID: Int? = nil,
                loginOffer: SessionLoginOfferRow? = nil, destinationHost: String? = nil) {
        self.destinationHost = destinationHost
        self.loginOffer = loginOffer
        self.id = id
        self.claudeSessionID = claudeSessionID
        self.sessionTitle = sessionTitle
        self.kind = kind
        self.isSessionRevealed = isSessionRevealed
        self.itemTitle = itemTitle
        self.site = site
        self.topSite = topSite
        self.approvalID = approvalID
    }

    /// Whether a frame embedded in another site asked (`topSite`).
    public var isFramed: Bool { topSite != nil }

    /// The answers the notification's Options offer: the kind's (`Kind.answers`), none for a framed question.
    public var answers: [SessionApprovalRow.Choice] { isFramed ? [] : kind.answers }

    /// The category the notification carries (its Options), nil for a handoff.
    public var category: PersonNotificationCategory? { PersonNotificationCategory.of(kind, framed: isFramed) }

    /// What the notification center shows for the wait: the session's title as one line (`PersonNotification.title(_:)`),
    /// the body naming what it approves (`Kind.body`), and the category, which gives a question its Options. An offer's
    /// names the old folder and where it was (`PersonWait.loginOfferNotification`).
    public var notification: PersonNotification {
        if kind == .loginOffer, let loginOffer { return Self.loginOfferNotification(id: id, offer: loginOffer) }
        return PersonNotification(id: id, title: PersonNotification.title(sessionTitle),
                           body: kind.body(itemTitle: itemTitle, site: site, topSite: topSite, destinationHost: destinationHost),
                           claudeSessionID: claudeSessionID, categoryIdentifier: kind.categoryIdentifier(framed: isFramed))
    }
}

/// One notification as it is posted: the session's name, what waits, the session a click opens the menu at, and the
/// category that gives it its Options.
public struct PersonNotification: Sendable, Equatable {
    public var id: String
    public var title: String
    public var body: String
    public var claudeSessionID: String
    /// `PersonNotificationCategory.identifier`, nil for a notification with no Options (a handoff).
    public var categoryIdentifier: String?

    public init(id: String, title: String, body: String, claudeSessionID: String, categoryIdentifier: String? = nil) {
        self.id = id
        self.title = title
        self.body = body
        self.claudeSessionID = claudeSessionID
        self.categoryIdentifier = categoryIdentifier
    }

    /// The longest title posted, in characters. A session's name has at most 40; an unnamed session's folder, short id and
    /// profile fit unless the folder's name is very long.
    public static let maximumTitleLength = 120
    /// The longest login title and site a body names, in characters: the menu's own limits for its question.
    public static let maximumItemTitleLength = 60
    public static let maximumSiteLength = 80
    /// The title when nothing visible is left of the session's.
    public static var fallbackTitle: String { NotificationStrings().fallbackTitle }

    /// A session's title as the notification shows it, one line a person can read (`oneLine`). A session's name is already
    /// made safe (`SessionName` in the tool layer), but an unnamed session's title carries its project folder's name as the
    /// folder has it. `fallbackTitle` when nothing visible is left.
    public static func title(_ raw: String) -> String {
        oneLine(raw, limit: maximumTitleLength) ?? fallbackTitle
    }

    /// Text from elsewhere (a folder's name, a login's title, a site) as one line a person can read: white space, line
    /// breaks and control characters become single spaces, and the invisible format characters that reorder or hide text
    /// (bidirectional controls, zero-width spaces, the byte-order mark) are removed, keeping the joiners and tag characters
    /// that emoji and flags are made of. Text longer than `limit` characters is cut, with an ellipsis. Nil when nothing
    /// visible is left.
    public static func oneLine(_ raw: String, limit: Int) -> String? {
        var scalars = String.UnicodeScalarView()
        var needsSpace = false
        for scalar in raw.unicodeScalars {
            let category = scalar.properties.generalCategory
            if scalar.properties.isWhitespace || category == .control || category == .lineSeparator || category == .paragraphSeparator {
                needsSpace = !scalars.isEmpty
                continue
            }
            if category == .format, !isKeptFormat(scalar) { continue }
            if needsSpace {
                scalars.append(" ") // l10n-ok: a space between words from elsewhere
                needsSpace = false
            }
            scalars.append(scalar)
        }
        var line = String(scalars)
        if line.count > limit {
            line = String(line.prefix(max(1, limit - 1))).trimmingCharacters(in: .whitespaces) + "\u{2026}"
        }
        return line.contains(where: { !$0.isWhitespace }) ? line : nil
    }

    /// The format characters a title keeps: the zero-width non-joiner and joiner, and the tag characters of a flag.
    private static func isKeptFormat(_ scalar: Unicode.Scalar) -> Bool {
        scalar.value == 0x200C || scalar.value == 0x200D || (0xE0020...0xE007F).contains(scalar.value)
    }
}

/// What the person chose on a notification (ofs-ab4): its body (a click), Show in Menu, or one of the question's answers
/// in its Options.
public enum PersonNotificationResponse: Sendable, Equatable {
    /// The notification itself: the menu opens at the session.
    case click
    /// Show in Menu in the Options: the same as a click.
    case showInMenu
    /// An answer in the Options, which answers the question as the menu's item of that answer does.
    case answer(SessionApprovalRow.Choice)
    /// Carry Over or Not Now on an offer of a moved folder's saved logins (ofs-507), which answers it as Settings' does.
    case loginOffer(SessionLoginOfferRow.Choice)
    /// Open Settings on an offer's notification: Settings opens at the Profiles pane with the offer's row selected.
    case openSettings

    /// The action identifier of Show in Menu.
    public static let showInMenuIdentifier = "offstage.show-in-menu"

    /// The action identifier of an answer.
    public static func answerIdentifier(_ choice: SessionApprovalRow.Choice) -> String { "offstage.answer.\(choice.rawValue)" }

    /// The action identifier of an offer's answer.
    public static func loginOfferIdentifier(_ choice: SessionLoginOfferRow.Choice) -> String { "offstage.offer.\(choice.rawValue)" }

    /// The action identifier of Open Settings.
    public static let openSettingsIdentifier = "offstage.open-settings"

    /// The response an action identifier of Offstage's names; nil for any other (the system's default and dismiss
    /// actions are the center's to read).
    public init?(actionIdentifier: String) {
        if actionIdentifier == Self.showInMenuIdentifier {
            self = .showInMenu
            return
        }
        if actionIdentifier == Self.openSettingsIdentifier {
            self = .openSettings
            return
        }
        if let choice = SessionLoginOfferRow.Choice.allCases.first(where: { Self.loginOfferIdentifier($0) == actionIdentifier }) {
            self = .loginOffer(choice)
            return
        }
        guard let choice = SessionApprovalRow.Choice.allCases.first(where: { Self.answerIdentifier($0) == actionIdentifier }) else { return nil }
        self = .answer(choice)
    }

    /// How `status --json` names it: `click`, `show_in_menu`, or the answer's raw value.
    public var name: String {
        switch self {
        case .click: "click"
        case .showInMenu: "show_in_menu"
        case .answer(let choice): choice.rawValue
        case .loginOffer(let choice): choice.rawValue
        case .openSettings: "open_settings"
        }
    }
}

/// A notification category (ofs-ab4): the Options a question's notification carries, registered once with the system's
/// center. One per kind of question (`PersonWait.Kind.categoryIdentifier`): the kind's answers in the menu's order
/// (`PersonWait.Kind.answers`), then Show in Menu. A kind with answers has a framed category too, for a question asked by
/// a frame embedded in another site: Show in Menu only.
public struct PersonNotificationCategory: Sendable, Equatable {
    /// One action in the Options.
    public struct Action: Sendable, Equatable {
        public var identifier: String
        public var title: String
        public var response: PersonNotificationResponse
        /// Whether choosing it brings Offstage forward, as a click does: Show in Menu only. An answer never does.
        public var opensApp: Bool
        /// Whether the Mac must be unlocked first: the answers that allow, so nobody at a locked Mac can allow a fill.
        public var needsUnlock: Bool
    }

    public var identifier: String
    public var actions: [Action]
    /// The body shown instead of the real one when the person hides previews (the kind's `reason`).
    public var hiddenPreviewBody: String

    /// Every category: one per kind of question, and a framed one per kind with answers; none for a handoff.
    public static var all: [PersonNotificationCategory] {
        PersonWait.Kind.allCases.compactMap { of($0) }
            + PersonWait.Kind.allCases.filter { !$0.answers.isEmpty }.compactMap { of($0, framed: true) }
    }

    /// The category of `kind`'s notifications: its answers, in the menu's order, then Show in Menu; with `framed` (a
    /// question asked by a frame embedded in another site), Show in Menu only. Nil for a handoff. An offer of a moved
    /// folder's saved logins has Carry Over (the Mac unlocked first, as for an allow), Not Now, and Open Settings, which
    /// brings Offstage forward with Settings at the offer.
    public static func of(_ kind: PersonWait.Kind, framed: Bool = false) -> PersonNotificationCategory? {
        guard let identifier = kind.categoryIdentifier(framed: framed) else { return nil }
        if kind == .loginOffer {
            let answers = SessionLoginOfferRow.Choice.allCases.map { choice in
                Action(identifier: PersonNotificationResponse.loginOfferIdentifier(choice), title: choice.title,
                       response: .loginOffer(choice), opensApp: false, needsUnlock: choice == .carryOver)
            }
            let settings = Action(identifier: PersonNotificationResponse.openSettingsIdentifier, title: openSettingsTitle,
                                  response: .openSettings, opensApp: true, needsUnlock: false)
            return PersonNotificationCategory(identifier: identifier, actions: answers + [settings], hiddenPreviewBody: kind.reason)
        }
        let answers = (framed ? [] : kind.answers).map { choice in
            Action(identifier: PersonNotificationResponse.answerIdentifier(choice), title: choice.title, response: .answer(choice),
                   opensApp: false, needsUnlock: choice != .deny)
        }
        let show = Action(identifier: PersonNotificationResponse.showInMenuIdentifier, title: showInMenuTitle, response: .showInMenu,
                          opensApp: true, needsUnlock: false)
        return PersonNotificationCategory(identifier: identifier, actions: answers + [show], hiddenPreviewBody: kind.reason)
    }

    /// The title of the action that opens the menu at the session.
    public static var showInMenuTitle: String { NotificationStrings().showInMenu }
    /// The title of the action that opens Settings at an offer of a moved folder's saved logins.
    public static var openSettingsTitle: String { NotificationStrings().openSettings }
}

/// The system's answer to the notification permission.
public enum NotificationAuthorization: String, Sendable, Equatable {
    /// Not read yet.
    case unknown
    /// The person has not been asked, or has not answered.
    case notDetermined = "not_determined"
    case denied
    case authorized
    /// Delivered quietly to Notification Center, as the system allows without asking.
    case provisional
    /// There is no notification center for this process (not a bundled app), or it failed.
    case unavailable

    /// Whether a notification can be posted.
    public var allowsPosting: Bool { self == .authorized || self == .provisional }
}

/// The system's notification center, as the notifier uses it. The app's is `SystemNotificationCenter`
/// (`UNUserNotificationCenter`); unit tests use a stand-in and never touch the real center, which needs a bundled app.
@MainActor
public protocol NotificationPosting: AnyObject {
    /// Reads the system's answer to the permission without asking the person.
    func currentAuthorization(_ done: @escaping @MainActor (NotificationAuthorization) -> Void)
    /// Asks the person for the permission (the system's prompt, shown once per install) and reports the answer.
    func requestAuthorization(_ done: @escaping @MainActor (NotificationAuthorization) -> Void)
    /// Posts `notification`, or replaces the one with its identifier.
    func post(_ notification: PersonNotification)
    /// Takes the notifications with these identifiers away, delivered or on their way.
    func withdraw(_ ids: [String])
    /// Takes every notification of the app away.
    func withdrawAll()
    /// Set by the notifier: the person clicked notification `id`, whose user info names `claudeSessionID`, or chose one of
    /// its actions.
    var onResponse: (@MainActor (_ id: String, _ claudeSessionID: String?, _ response: PersonNotificationResponse) -> Void)? { get set }
}

/// Where a click on a notification opened the menu (`HostShell.openMenu(atSession:highlightingApproval:rehearsal:)`).
public struct MenuAtSession: Sendable, Equatable {
    /// How the menu shows the question's Allow item (ofs-4hx).
    public enum HighlightRoute: String, Sendable, Equatable {
        /// The item is highlighted in the open menu (the private NSMenu highlighting), so Return answers it.
        case menuHighlight = "menu_highlight"
        /// Nothing is highlighted: the private highlighting is unavailable, or the menu did not open for this click (the
        /// fallback window, a menu already open). The session's rows still come first.
        case rowsFirst = "rows_first"
    }

    /// Whether the highlight held, as the status menu reports once the hold is over (ofs-4hx, ofs-g0q): at the pointer's
    /// first real move, the keys moving the highlight, or the menu's close.
    public enum HighlightResult: String, Sendable, Equatable {
        /// Not known yet: the menu has not begun tracking, or the highlight took and is held until the pointer moves.
        case pending
        /// The highlighted item (`NSMenu.highlightedItem`) was the Allow item after the call and stayed so, put back
        /// whenever AppKit moved it, until the pointer's first real move, the keys, or the menu's close.
        case applied
        /// The menu did not open in time, closed first or no longer had the item, the highlight did not take after one
        /// more try, or putting it back did not take.
        case notApplied = "not_applied"
    }

    /// `NotificationMenuResponse`'s raw value, or `none` without a shell to open it.
    public var response: String
    /// Whether the person's span was open when the menu opened (or would have opened).
    public var personSpan: Bool
    /// The session of the menu's first row then.
    public var firstRowSession: String?
    /// The answer whose item the click highlights (`allow_for_session`, or `allow_once` for a question without it), nil
    /// when the wait has no question in the menu.
    public var highlightChoice: SessionApprovalRow.Choice?
    /// How that item is to be shown; nil without one.
    public var highlightRoute: HighlightRoute?
    /// What became of the highlight for a real click routed `menuHighlight`; nil when none was tried (a rehearsal, the
    /// rows-first route).
    public var highlightResult: HighlightResult?
    /// Whether the click highlights the handoff card's Show Session (a handoff's notification, ofs-l9d).
    public var highlightShowSession: Bool

    /// The highlighted item as `status --json` names it: the answer's raw value, `show_session` for a handoff's Show
    /// Session, nil for none.
    public var highlightName: String? {
        highlightChoice?.rawValue ?? (highlightShowSession ? "show_session" : nil)
    }

    public init(response: String, personSpan: Bool, firstRowSession: String?, highlightChoice: SessionApprovalRow.Choice? = nil,
                highlightRoute: HighlightRoute? = nil, highlightResult: HighlightResult? = nil, highlightShowSession: Bool = false) {
        self.response = response
        self.personSpan = personSpan
        self.firstRowSession = firstRowSession
        self.highlightChoice = highlightChoice
        self.highlightRoute = highlightRoute
        self.highlightResult = highlightResult
        self.highlightShowSession = highlightShowSession
    }
}

/// What the shell did with an answer chosen on a notification (`HostShell.answerFromNotification`).
public struct NotificationAnswerOutcome: Sendable, Equatable {
    /// Whether the question was still waiting and offered the answer, so the menu's answer took it (or, rehearsed, would).
    public var isPending: Bool
    /// Whether the menu's answer ran: false in a rehearsal and when the question no longer waits.
    public var answered: Bool
    /// Whether the person's span was open while it ran (rehearsed: whether a real answer holds one).
    public var personSpan: Bool

    public init(isPending: Bool, answered: Bool, personSpan: Bool) {
        self.isPending = isPending
        self.answered = answered
        self.personSpan = personSpan
    }
}

/// Posts a system notification for every state that waits on the person (ofs-ml8.5, ofs-h85), so a person who is not
/// watching the menu bar learns that a session needs them.
///
/// - **One per wait.** `update` is given the waits now (the shell's refresh, once a second and at once on a change). A
///   new wait posts one notification, titled with the session's name, its body naming what waits; a wait whose session is
///   renamed replaces its notification under the same identifier; a wait that ended (answered, denied, timed out, paused,
///   the session closed or detached) has its notification withdrawn. No reminder is posted on a timer.
/// - **Skipped**, for the wait's whole life, when it begins while the menu (or the fallback window that mirrors it) is
///   showing, or while the session is shown in a reveal window: the person is looking at it already.
/// - **Permission.** Asked once, lazily: the first wait that would post, never at launch. The system's answer is read
///   without asking first; only `not_determined` asks. Denied or unavailable, nothing is posted and the icon's needs-you
///   state stays the cue; a later wait reads the answer again (never asks again), so a permission the person grants in
///   System Settings takes effect at the next wait.
/// - **Test runs' opt-out** (`setOptedOutForTests`): nothing is posted and the permission is never asked; each wait that
///   begins meanwhile is withheld for its whole life, so a test's wait left over when the opt-out ends stays silent.
/// - **Click.** `click` opens the menu at the wait's session through `openMenu` (the shell's, inside the person's span),
///   with the question's Allow item highlighted; Show in Menu in the Options does the same. The dev hook's simulated click
///   rehearses it: the same decision, nothing on the screen.
/// - **Answers** (ofs-ab4). A question's notification offers its answers in the Options (`PersonWait.answers`: none for
///   a question a frame embedded in another site asked);
///   `answer` answers the question through `answerApproval` (the shell's: the menu's own answer, inside the person's span,
///   nothing brought forward). An answer on a wait that ended, or that the notifier never held, does nothing. The dev hook
///   rehearses an answer: the same decision, nothing answered.
/// - **An offer of a moved folder's saved logins** (ofs-507, `PersonWait.Kind.loginOffer`) is posted whether or not the
///   menu is open (the menu does not show it), and once per offer: an offer posted before (`announced`, kept in the state
///   folder) is never posted again, after a relaunch included, while it waits. Carry Over and Not Now answer it through
///   `answerLoginOffer` (the shell's: Settings' own answer, inside the person's span); Open Settings shows Settings at the
///   offer through `openSettingsForOffer`. A click on the notification itself opens nothing (`acknowledgeOfferClick`):
///   Settings opens only from Open Settings. A response to an offer that no longer waits (known by its identifier's
///   prefix) answers nothing and never opens the menu: Open Settings shows the Profiles pane (`openProfilesSettings`),
///   anything else only gives the activation back.
@MainActor
public final class PersonWaitNotifier {
    /// What became of a wait's notification.
    public enum WaitState: String, Sendable, Equatable {
        case posted
        /// The permission is being read or asked for; it posts when the answer allows.
        case awaitingAuthorization = "awaiting_authorization"
        case withheldForTests = "withheld_for_tests"
        /// An offer of a moved folder's saved logins posted before, in this run or an earlier one (ofs-507).
        case postedBefore = "posted_before"
        case skippedMenuOpen = "skipped_menu_open"
        case skippedRevealed = "skipped_revealed"
        case notPostedDenied = "not_posted_denied"
        case notPostedUnavailable = "not_posted_unavailable"
    }

    /// Whether notifications are posted.
    public enum Posting: String, Sendable, Equatable {
        case on
        case offForTests = "off_for_tests"
        case unavailable
    }

    /// One wait and what became of its notification.
    public struct Entry: Sendable, Equatable {
        public var wait: PersonWait
        public var state: WaitState
        fileprivate var order: Int
    }

    /// A click, real or rehearsed: on the notification itself (`.click`) or its Show in Menu (`.showInMenu`).
    public struct Click: Sendable, Equatable {
        public var id: String
        public var claudeSessionID: String?
        public var opening: MenuAtSession
        public var rehearsal: Bool
        public var response: PersonNotificationResponse = .click
    }

    /// An answer chosen on a notification (ofs-ab4), real or rehearsed.
    public struct Answer: Sendable, Equatable {
        public var id: String
        public var claudeSessionID: String
        public var choice: SessionApprovalRow.Choice
        /// The question it answers (`PersonWait.approvalID`), nil for a wait with none.
        public var approvalID: Int?
        /// Whether the notification's Options offer this answer for the wait (`PersonWait.answers`).
        public var isOffered: Bool
        /// Whether the question still waited and offered the answer.
        public var isPending: Bool
        /// Whether the question was answered: by the menu's answer, or, after the dev hook's rehearsal, through its own
        /// approval path when asked (`recordDevAnswered`); false for a rehearsal alone.
        public var answered: Bool
        /// Whether the person's span was open while it ran (rehearsed: whether a real answer holds one).
        public var personSpan: Bool
        public var rehearsal: Bool
        /// Why nothing was answered, nil when it was (or, rehearsed, would be).
        public var reason: String?
    }

    /// Everything `status --json` reports.
    public struct Snapshot: Sendable, Equatable {
        public var authorization: NotificationAuthorization
        public var authorizationRequested: Bool
        public var posting: Posting
        public var waits: [Entry]
        public var began: Int
        public var posted: Int
        public var withdrawn: Int
        public var withheldForTests: Int
        public var clicks: Int
        public var lastClick: Click?
        /// Answers chosen on notifications since launch, rehearsed ones included, and the last.
        public var answers: Int
        public var lastAnswer: Answer?
    }

    /// Why an answer chosen on a notification answered nothing.
    public static let notOfferedReason = "the notification does not offer that answer" // l10n-ok: status --json, read by tools
    public static let noLongerWaitingReason = "the question is no longer waiting" // l10n-ok: status --json, read by tools

    /// Opens the menu at a session for a click, with question `approvalID`'s Allow item highlighted when there is one;
    /// `rehearsal` decides without showing anything. Set by the shell.
    public var openMenu: (@MainActor (_ claudeSessionID: String?, _ approvalID: Int?, _ rehearsal: Bool) -> MenuAtSession)?
    /// Answers question `approvalID` with `choice` as the person's answer on its notification; `rehearsal` decides without
    /// answering. Set by the shell.
    public var answerApproval: (@MainActor (_ approvalID: Int, _ choice: SessionApprovalRow.Choice, _ rehearsal: Bool)
        -> NotificationAnswerOutcome)?
    /// Answers an offer of a moved folder's saved logins as the person chose on its notification; returns whether it ran.
    /// Set by the shell.
    public var answerLoginOffer: (@MainActor (_ offer: SessionLoginOfferRow, _ choice: SessionLoginOfferRow.Choice) -> Bool)?
    /// Opens Settings at an offer, for the person's Open Settings on its notification. Set by the shell.
    public var openSettingsForOffer: (@MainActor (_ offer: SessionLoginOfferRow) -> Void)?
    /// The person clicked an offer's notification itself: the shell attributes the activation and gives it back, showing
    /// nothing. Set by the shell.
    public var acknowledgeOfferClick: (@MainActor () -> Void)?
    /// Opens Settings at its Profiles pane, for Open Settings on an offer's notification whose offer no longer waits (it was
    /// answered in Settings and the notification not yet withdrawn). Set by the shell.
    public var openProfilesSettings: (@MainActor () -> Void)?
    /// The offers' notifications posted before, in this run or an earlier one (ofs-507); nil keeps them in memory only.
    public var announced: AnnouncedNotifications?
    /// What became of the person's last choice on an offer's notification: its response's name and whether it ran.
    public private(set) var lastOfferResponse: (id: String, response: String, handled: Bool)?
    private var announcedHere: Set<String> = []

    private var poster: (any NotificationPosting)?
    private var authorization = NotificationAuthorization.unknown
    private var hasRequested = false
    private var isResolving = false
    private var isOptedOutForTests = false
    private var entries: [String: Entry] = [:]
    private var nextOrder = 0
    private var began = 0
    private var posted = 0
    private var withdrawn = 0
    private var withheldForTests = 0
    private var clicks = 0
    private var lastClick: Click?
    private var answers = 0
    private var lastAnswer: Answer?
    private let log: @MainActor (String) -> Void

    /// `log`: one line per event, naming the kind of wait, never a session, site or value.
    public init(log: @escaping @MainActor (String) -> Void = { _ in }) {
        self.log = log
    }

    /// Gives the notifier the system's center, once: leftovers of an earlier run of the app are withdrawn (their waits
    /// ended with it), clicks come here, and the permission is read, never asked.
    public func attach(_ poster: any NotificationPosting) {
        guard self.poster == nil else { return }
        self.poster = poster
        poster.onResponse = { [weak self] id, session, response in self?.respond(id: id, claudeSessionID: session, response: response) }
        poster.withdrawAll()
        poster.currentAuthorization { [weak self] reading in
            guard let self, !self.isResolving else { return }
            self.authorization = reading
        }
    }

    /// Whether a center is attached.
    public var isAttached: Bool { poster != nil }

    // MARK: Waits

    /// Follows the waits now. `isMenuShowing`: the status menu or the fallback window is open.
    public func update(_ waits: [PersonWait], isMenuShowing: Bool) {
        var current: [String: PersonWait] = [:]
        for wait in waits where current[wait.id] == nil { current[wait.id] = wait }
        for (id, entry) in entries where current[id] == nil {
            entries[id] = nil
            guard entry.state == .posted else { continue }
            poster?.withdraw([id])
            withdrawn += 1
            log("notification: withdrawn, the wait ended (\(entry.wait.kind.rawValue))") // l10n-ok: log line
        }
        var needsAuthorization = false
        for wait in waits where current[wait.id] == wait {
            let id = wait.id
            current[id] = nil
            if var entry = entries[id] {
                guard entry.wait != wait else { continue }
                let replaced = entry.wait.notification != wait.notification
                entry.wait = wait
                entries[id] = entry
                if replaced, entry.state == .posted { poster?.post(wait.notification) }
                continue
            }
            began += 1
            nextOrder += 1
            let state = firstState(of: wait, isMenuShowing: isMenuShowing)
            entries[id] = Entry(wait: wait, state: state, order: nextOrder)
            switch state {
            case .posted: post(wait)
            case .awaitingAuthorization: needsAuthorization = true
            case .withheldForTests:
                withheldForTests += 1
                log("notification: withheld, posting is off for a test run (\(wait.kind.rawValue))") // l10n-ok: log line
            case .postedBefore: log("notification: not posted again, it was posted before (\(wait.kind.rawValue))") // l10n-ok: log line
            case .skippedMenuOpen: log("notification: skipped, the menu is open (\(wait.kind.rawValue))") // l10n-ok: log line
            case .skippedRevealed: log("notification: skipped, the session is shown (\(wait.kind.rawValue))") // l10n-ok: log line
            case .notPostedDenied, .notPostedUnavailable:
                log("notification: not posted, notifications are \(authorization.rawValue) (\(wait.kind.rawValue))") // l10n-ok: log line
            }
        }
        if needsAuthorization { resolveAuthorization() }
    }

    private func firstState(of wait: PersonWait, isMenuShowing: Bool) -> WaitState {
        if isOptedOutForTests { return .withheldForTests }
        if wait.kind == .loginOffer {
            // The menu does not show it, and no session is looking at it: only an earlier post keeps it quiet.
            if announcedHere.contains(wait.id) || announced?.contains(wait.id) == true { return .postedBefore }
            return postingState()
        }
        if isMenuShowing { return .skippedMenuOpen }
        if wait.isSessionRevealed { return .skippedRevealed }
        return postingState()
    }

    /// What the permission allows now.
    private func postingState() -> WaitState {
        guard poster != nil else { return .notPostedUnavailable }
        switch authorization {
        case .authorized, .provisional: return .posted
        case .unavailable: return .notPostedUnavailable
        case .unknown, .notDetermined, .denied: return .awaitingAuthorization
        }
    }

    private func post(_ wait: PersonWait) {
        poster?.post(wait.notification)
        posted += 1
        log("notification: posted (\(wait.kind.rawValue))") // l10n-ok: log line
        if wait.kind == .loginOffer {
            announcedHere.insert(wait.id)
            announced?.insert(wait.id)
        }
    }

    /// Reads the permission and, the first time it is not determined, asks the person; then settles every wait awaiting it.
    private func resolveAuthorization() {
        guard let poster, !isResolving else { return }
        isResolving = true
        poster.currentAuthorization { [weak self] reading in
            guard let self else { return }
            guard reading == .notDetermined, !self.hasRequested, !self.isOptedOutForTests else {
                self.settle(reading)
                return
            }
            self.hasRequested = true
            self.log("notification: asking the person for permission, at the first wait on them") // l10n-ok: log line
            poster.requestAuthorization { [weak self] answer in self?.settle(answer) }
        }
    }

    private func settle(_ answer: NotificationAuthorization) {
        isResolving = false
        authorization = answer
        for (id, entry) in entries.sorted(by: { $0.value.order < $1.value.order }) where entry.state == .awaitingAuthorization {
            if isOptedOutForTests {
                entries[id]?.state = .withheldForTests
                withheldForTests += 1
            } else if answer.allowsPosting {
                entries[id]?.state = .posted
                post(entry.wait)
            } else {
                entries[id]?.state = answer == .unavailable ? .notPostedUnavailable : .notPostedDenied
                log("notification: not posted, notifications are \(answer.rawValue) (\(entry.wait.kind.rawValue))") // l10n-ok: log line
            }
        }
    }

    // MARK: The test runs' opt-out

    /// Turns posting off for a test run (true) or back on (false); returns whether that changed it. While off, nothing is
    /// posted and the permission is never asked. Notifications already posted stay until their waits end.
    @discardableResult
    public func setOptedOutForTests(_ off: Bool) -> Bool {
        guard off != isOptedOutForTests else { return false }
        isOptedOutForTests = off
        if off {
            for (id, entry) in entries where entry.state == .awaitingAuthorization {
                entries[id]?.state = .withheldForTests
                withheldForTests += 1
            }
        }
        log("notification: posting turned \(off ? "off for a test run" : "back on") through the dev hook") // l10n-ok: log line
        return true
    }

    // MARK: Clicks and answers

    /// The person clicked notification `id`, or chose one of its actions: a click and Show in Menu open the menu at its
    /// session, an answer answers its question.
    public func respond(id: String, claudeSessionID: String?, response: PersonNotificationResponse) {
        if let offer = entries[id]?.wait.loginOffer {
            respondToOffer(id: id, offer: offer, response: response)
            return
        }
        if id.hasPrefix(PersonWait.loginOfferIDPrefix) {
            respondToEndedOffer(id: id, response: response)
            return
        }
        switch response {
        case .click, .showInMenu: click(id: id, claudeSessionID: claudeSessionID, rehearsal: false, response: response)
        case .answer(let choice): answer(id: id, choice: choice, rehearsal: false)
        case .loginOffer, .openSettings:
            lastOfferResponse = (id, response.name, false)
            log("notification: \(response.name) came for an offer that is no longer waiting; nothing was done") // l10n-ok: log line
        }
    }

    /// The person chose on an offer's notification (ofs-507): Carry Over or Not Now answers the offer, Open Settings shows
    /// Settings at it, and a click on the notification itself, or any other action, shows nothing.
    private func respondToOffer(id: String, offer: SessionLoginOfferRow, response: PersonNotificationResponse) {
        var handled = false
        switch response {
        case .loginOffer(let choice):
            handled = answerLoginOffer?(offer, choice) ?? false
            log("notification: \(choice.rawValue) chosen by the person (login_offer); \(handled ? "answered" : "nothing answered")") // l10n-ok: log line
        case .openSettings:
            if let openSettingsForOffer {
                openSettingsForOffer(offer)
                handled = true
            }
            log("notification: Open Settings chosen by the person (login_offer)") // l10n-ok: log line
        case .click, .showInMenu, .answer:
            acknowledgeOfferClick?()
            log("notification: a click by the person (login_offer); Settings opens only from Open Settings") // l10n-ok: log line
        }
        lastOfferResponse = (id, response.name, handled)
    }

    /// The person chose on the notification of an offer that no longer waits (answered in Settings, the notification not
    /// yet withdrawn): nothing is answered and the menu does not open, since the offer never lives there. Open Settings
    /// still shows Settings, at its Profiles pane; a click on the notification itself shows nothing. Both came with the
    /// activation the system gives a foreground action, which the shell attributes and, when nothing shows, gives back.
    private func respondToEndedOffer(id: String, response: PersonNotificationResponse) {
        var handled = false
        switch response {
        case .openSettings:
            if let openProfilesSettings {
                openProfilesSettings()
                handled = true
            } else {
                acknowledgeOfferClick?()
            }
        case .click, .showInMenu, .answer:
            acknowledgeOfferClick?()
        case .loginOffer:
            break
        }
        lastOfferResponse = (id, response.name, handled)
        log("notification: \(response.name) came for an offer that is no longer waiting; nothing was answered") // l10n-ok: log line
    }

    /// The person clicked notification `id` or its Show in Menu (or the dev hook simulated it, `rehearsal`): opens the menu
    /// at its session, the wait's or, for a wait that ended as it was clicked, the one its user info names, with the wait's
    /// question's Allow item highlighted. A simulated click names a wait the notifier holds now, posted or not (test runs
    /// withhold them); nil when it names none.
    @discardableResult
    public func click(id: String, claudeSessionID: String? = nil, rehearsal: Bool, response: PersonNotificationResponse = .click) -> Click? {
        let known = entries[id]
        if rehearsal, known == nil { return nil }
        let session = known?.wait.claudeSessionID ?? claudeSessionID
        clicks += 1
        let opening = openMenu?(session, known?.wait.approvalID, rehearsal)
            ?? MenuAtSession(response: "none", personSpan: false, firstRowSession: nil)
        let click = Click(id: id, claudeSessionID: session, opening: opening, rehearsal: rehearsal, response: response)
        lastClick = click
        let kind = known.map { " (\($0.wait.kind.rawValue))" } ?? "" // l10n-ok: log line
        let what = response == .showInMenu ? "Show in Menu" : "a click" // l10n-ok: log line
        log("notification: \(rehearsal ? "\(what) simulated by the dev hook" : "\(what) by the person")\(kind); menu: \(opening.response)") // l10n-ok: log line
        return click
    }

    /// The status menu tried the highlight a real click asked for (ofs-4hx; `HostShell` hands its report here when it came
    /// after the click was recorded): the last click, while it still waits for it, says whether it took.
    public func highlightResolved(applied: Bool) {
        guard var click = lastClick, !click.rehearsal, click.opening.highlightResult == .pending else { return }
        click.opening.highlightResult = applied ? .applied : .notApplied
        lastClick = click
        log("notification: the click's highlight \(applied ? "took" : "did not take")") // l10n-ok: log line
    }

    /// The person chose `choice` in notification `id`'s Options (or the dev hook simulated it, `rehearsal`): answers the
    /// wait's question as the menu's item of that answer does, through `answerApproval`, when the notification offers the
    /// answer and the question still waits. Nil, doing nothing, for a wait the notifier does not hold now: one that ended
    /// (answered in the menu, timed out, paused, its session closed or detached) or was never held.
    @discardableResult
    public func answer(id: String, choice: SessionApprovalRow.Choice, rehearsal: Bool) -> Answer? {
        guard let wait = entries[id]?.wait else {
            if !rehearsal { log("notification: an answer came for a wait that already ended; nothing was answered") } // l10n-ok: log line
            return nil
        }
        let isOffered = wait.answers.contains(choice) && wait.approvalID != nil
        var outcome = NotificationAnswerOutcome(isPending: false, answered: false, personSpan: false)
        if isOffered, let approvalID = wait.approvalID, let answerApproval {
            outcome = answerApproval(approvalID, choice, rehearsal)
        }
        let reason: String? = !isOffered ? Self.notOfferedReason : (outcome.isPending ? nil : Self.noLongerWaitingReason)
        let answer = Answer(id: id, claudeSessionID: wait.claudeSessionID, choice: choice, approvalID: wait.approvalID, isOffered: isOffered,
                            isPending: outcome.isPending, answered: outcome.answered, personSpan: outcome.personSpan, rehearsal: rehearsal,
                            reason: reason)
        answers += 1
        lastAnswer = answer
        let who = rehearsal ? "simulated by the dev hook" : "chosen by the person" // l10n-ok: log line
        let result = outcome.answered ? "answered" : (rehearsal && reason == nil ? "would answer" : "nothing answered") // l10n-ok: log line
        log("notification: \(choice.rawValue) \(who) (\(wait.kind.rawValue)); \(result)") // l10n-ok: log line
        return answer
    }

    /// The dev hook answered the question of its rehearsed answer on notification `id` through its own approval path
    /// (`--answer`): the last answer then says it was answered, as the hook's reply does. Nothing changes unless the last
    /// answer is that rehearsal and it would have answered.
    public func recordDevAnswered(id: String) {
        guard var answer = lastAnswer, answer.id == id, answer.rehearsal, answer.reason == nil, !answer.answered else { return }
        answer.answered = true
        lastAnswer = answer
    }

    // MARK: Reading and stopping

    public func snapshot() -> Snapshot {
        let posting: Posting = isOptedOutForTests ? .offForTests : (poster == nil || authorization == .unavailable ? .unavailable : .on)
        return Snapshot(
            authorization: poster == nil ? .unavailable : authorization, authorizationRequested: hasRequested, posting: posting,
            waits: entries.values.sorted { $0.order < $1.order }, began: began, posted: posted, withdrawn: withdrawn,
            withheldForTests: withheldForTests, clicks: clicks, lastClick: lastClick, answers: answers, lastAnswer: lastAnswer)
    }

    /// The app quits: every posted notification is withdrawn, since its wait ends with the app.
    public func stop() {
        let ids = entries.values.filter { $0.state == .posted }.map(\.wait.id)
        if !ids.isEmpty {
            poster?.withdraw(ids)
            withdrawn += ids.count
        }
        entries = [:]
    }
}

/// Every person-facing string of the notifications Offstage posts (docs/architecture.md, "Localization"), in the
/// `Notifications` table (`Resources/<language>.lproj/Notifications.strings`), each with a comment for the translator.
/// The answers' titles come from the menu's table (`MenuStrings.title(_:)`), so a notification's action and the menu's
/// item read the same. Text an agent or a tool reads (the notifier's reasons in `status --json`, the log) stays English.
struct NotificationStrings {
    static let table = "Notifications" // l10n-ok: the table name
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

    func reason(_ kind: PersonWait.Kind) -> String {
        switch kind {
        case .loginApproval: string("notification.reason.loginApproval", "Notification body when it cannot name the login or the site, and the body shown when previews are hidden: a saved login's first use waits for the person.")
        case .passkeyCreation: string("notification.reason.passkeyCreation", "Notification body when it cannot name the site, and the body shown when previews are hidden: a web page asks to create a passkey.")
        case .passkeySignIn: string("notification.reason.passkeySignIn", "Notification body when it cannot name the site, and the body shown when previews are hidden: a web page asks to sign in with a passkey.")
        case .approval: string("notification.reason.approval", "Notification body of any other question an AI agent's call waits on, and the body shown when previews are hidden.")
        case .localNavigation: string("notification.reason.localNavigation", "Notification body when it cannot name the address, and the body shown when previews are hidden: a web page tried to open an address on the person's own network (a router, a printer).")
        case .handoff: string("notification.reason.handoff", "Notification body: the AI agent waits for the person to take over its web page.")
        case .passwordManagerApproval: string("notification.reason.passwordManagerApproval", "Notification body: the AI agent waits for the person to approve Offstage in the password manager (1Password).")
        case .loginOffer: string("notification.reason.loginOffer", "Body shown when previews are hidden for the offer of a moved project folder's saved logins.")
        }
    }

    func useLogin(title: String, site: String, inside top: String?) -> String {
        guard let top else {
            return format("notification.body.login", "Notification body: use a saved login on a website. %1$@ is the login's title (for example GitHub), %2$@ the website's host name.", title, site)
        }
        return format("notification.body.login.framed", "Notification body: use a saved login on a website shown in a frame inside another website. %1$@ is the login's title, %2$@ the framed website's host name, %3$@ the outer website's host name.", title, site, top)
    }

    func createPasskey(site: String, inside top: String?) -> String {
        guard let top else {
            return format("notification.body.passkeyCreation", "Notification body: create a passkey for a website. %@ is the website's host name.", site)
        }
        return format("notification.body.passkeyCreation.framed", "Notification body: create a passkey for a website shown in a frame inside another website. %1$@ is the framed website's host name, %2$@ the outer website's.", site, top)
    }

    func signInWithPasskey(site: String, inside top: String?) -> String {
        guard let top else {
            return format("notification.body.passkeySignIn", "Notification body: sign in to a website with the AI agent's passkey. %@ is the website's host name.", site)
        }
        return format("notification.body.passkeySignIn.framed", "Notification body: sign in with the AI agent's passkey to a website shown in a frame inside another website. %1$@ is the framed website's host name, %2$@ the outer website's.", site, top)
    }

    /// A page's refused navigation to a local address (ofs-e3o): the page's site and the local host; a page with no site to
    /// name has its own sentence.
    func openLocalAddress(site: String?, host: String) -> String {
        guard let site else {
            return format("notification.body.localNavigation.unnamed", "Notification body, when the website cannot be named: a page in the AI agent's browser tried to open an address on the person's own network. %@ is the local address's host name or IP address.", host)
        }
        return format("notification.body.localNavigation", "Notification body: a website in the AI agent's browser tried to open an address on the person's own network (a router, a printer). %1$@ is the website (for example example.com), %2$@ the local address's host name or IP address (for example 192.168.1.1).", site, host)
    }

    var fallbackTitle: String { string("notification.fallbackTitle", "Notification title when nothing readable is left of the session's name. \"Offstage\" is the app's name.") }
    var showInMenu: String { string("notification.showInMenu", "Notification action: opens the status menu at the session.") }
    var openSettings: String { string("notification.openSettings", "Notification action: opens Settings at the offer of a moved folder's saved logins.") }

    // MARK: The offer of a moved folder's saved logins

    func offerTitle(folder: String) -> String {
        format("notification.offer.title", "Title of the notification that a project folder moved. %@ is the folder's name.", folder)
    }
    var offerFallbackTitle: String { string("notification.offer.fallbackTitle", "Title of the notification that a project folder moved, when nothing readable is left of its name.") }
    func offerBody(location: String) -> String {
        format("notification.offer.body", "Body of the notification that a project folder moved. %@ is where the folder was, a shortened path (for example ~/…/archive/shop-site).", location)
    }
    var offerQuestion: String { string("notification.offer.question", "Body of the notification that a project folder moved, when its old place cannot be shown.") }
    func title(_ choice: SessionLoginOfferRow.Choice) -> String {
        switch choice {
        case .carryOver: string("notification.offer.carryOver", "Answer to the offer of a moved folder's saved logins: use them in the new folder. A notification action and a button in Settings.")
        case .notNow: string("notification.offer.notNow", "Answer to the offer of a moved folder's saved logins: keep things as they are and never offer it again.")
        }
    }
    func toolTip(_ choice: SessionLoginOfferRow.Choice, location: String) -> String {
        switch choice {
        case .carryOver: format("notification.offer.carryOver.toolTip", "Tooltip of Carry Over. %@ is where the old folder was, a shortened path.", location)
        case .notNow: format("notification.offer.notNow.toolTip", "Tooltip of Not Now. %@ is where the old folder was, a shortened path.", location)
        }
    }
    var offerDetail: String { string("notification.offer.detail", "The offer's question in Settings, under where the logins come from.") }
    func offerPrompt(location: String) -> String {
        format("notification.offer.prompt", "The offer's first line in Settings: where the saved logins come from. %@ is where the old folder was, a shortened path.", location)
    }
}
