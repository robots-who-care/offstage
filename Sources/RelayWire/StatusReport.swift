import Foundation

/// What `offstage-mcp status --json` prints: the running app's facts, its sessions, and the
/// processes it answers for. The app builds it (`MCPHost` for the sessions, the app target for
/// `AppStatus`) and the helper decodes it for the human listing, so both sides share these types.
///
/// Keys are snake_case and spelled out in each type's `CodingKeys`: a key-conversion strategy
/// would also rewrite the keys of the counter and tool-call dictionaries.
public struct StatusReport: Codable, Equatable, Sendable {
    public var app: AppStatus
    public var connections: Int
    /// Peers the code-signing check turned away since the app started.
    public var refusals: Int
    public var sessions: [SessionStatus]
    /// The profile map (`profiles.json` in the state folder) as the app last read it; nil from an app that predates
    /// profile selection (ofs-5mq.1).
    public var profileMap: ProfileMapStatus?
    /// Idle tier 2 across the app (ofs-3jg.8): the loaded-session cap and the restore times; nil from an app without it.
    public var idleUnload: IdleUnloadStatus?

    public init(app: AppStatus, connections: Int, refusals: Int, sessions: [SessionStatus], profileMap: ProfileMapStatus? = nil,
                idleUnload: IdleUnloadStatus? = nil) {
        self.app = app
        self.connections = connections
        self.refusals = refusals
        self.sessions = sessions
        self.profileMap = profileMap
        self.idleUnload = idleUnload
    }

    private enum CodingKeys: String, CodingKey {
        case app, connections, refusals, sessions
        case profileMap = "profile_map"
        case idleUnload = "idle_unload"
    }

    /// Encodes with sorted keys, for stdout and for tests.
    public func jsonString() -> String {
        StatusJSON.string(from: self)
    }
}

/// JSON in the form the status commands print.
public enum StatusJSON {
    public static func string(from value: some Encodable) -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        encoder.dateEncodingStrategy = .iso8601
        return (try? encoder.encode(value)).map { String(decoding: $0, as: UTF8.self) } ?? "{}"
    }

    public static func decode<Value: Decodable>(_ type: Value.Type, from json: String) throws -> Value {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return try decoder.decode(type, from: Data(json.utf8))
    }
}

/// The facts only the app process knows: what the menubar shows, the invisibility counters, the
/// popup and beep suppression counts, and where the memory is.
public struct AppStatus: Codable, Equatable, Sendable {
    public var pid: Int
    public var version: String
    /// One of `StatusIconStateName`: what the menubar icon shows now.
    public var iconState: String
    /// Why the icon is in an error state; empty otherwise.
    public var iconReasons: [String]
    /// The accessibility description the status button carries now, which VoiceOver reads (ofs-ml8.17). Nil from an
    /// app that predates it.
    public var iconDescription: String?
    /// The description of every state, by `StatusIconStateName`, so a check can read all five without forcing them.
    public var iconDescriptions: [String: String]?
    /// `CounterSnapshot`, by its snake_case keys. Every one must stay 0 in a normal run.
    public var counters: [String: Int]
    /// Native UI stopped before it could appear: `menus`, `popovers`, `refused_child_windows`,
    /// `dom_paste_menus`, `print_operations` (the print backstop, ofs-5uz.15) and `alert_beeps`.
    public var suppression: [String: Int]
    public var footprint: FootprintStatus
    /// WebKit's networking and GPU processes, which serve every session and belong to none.
    public var sharedProcesses: [ProcessStatus]
    /// Every window the app owns; present only for `status --windows`.
    public var windows: [WindowStatus]?
    /// Milliseconds from process start to the XPC listener accepting; nil when this run never
    /// listened (a report run). Measured by `LaunchClock`.
    public var launchMs: Double?
    /// The session rows the status menu holds now, in order, read without opening the menu. The
    /// menu follows the sessions once a second, so a change shows here within about a second.
    /// Nil when the app has no status item (a report run).
    public var menuSessions: [MenuSessionStatus]?
    /// The credential provider's state, read without creating a client or asking the password manager anything
    /// (ofs-57v.2). Nil from an app that predates it.
    public var credentials: CredentialStatus?
    /// Whether the person has paused every session, and the calls refused since (ofs-ml8.13). Nil from an app that
    /// predates it.
    public var pause: PauseStatus?
    /// The sessions shown to the person in a reveal window and what their reveals refused or lent (ofs-ml8.3, ofs-ml8.14,
    /// ofs-925). Nil from an app that predates it.
    public var reveal: RevealStatus?
    /// Whether a reopen counts the menubar icon as shown, and the dev switch that can count it as hidden (ofs-wfs). Nil
    /// from an app that predates it.
    public var statusItem: StatusItemStatus?
    /// The agent's stored passkeys, counted per site (ofs-0y0.19). Nil from an app that predates it or has no store.
    public var passkeys: PasskeyStatus?
    /// The system notifications for the states that wait on the person (ofs-ml8.5): the permission, whether posting is on,
    /// and each wait's notification. Nil from an app that predates it or has no status item.
    public var notifications: NotificationsStatus?
    /// Whether AppKit counts Offstage as the active app (`NSApp.isActive`, ofs-4k2), so a sitting can see whether a
    /// hand-back or a deactivation took. False in a normal run, whenever no window the person asked for is open. Nil from
    /// an app that predates it.
    public var isActive: Bool?

    public init(
        pid: Int, version: String, iconState: String, iconReasons: [String], counters: [String: Int],
        suppression: [String: Int], footprint: FootprintStatus, sharedProcesses: [ProcessStatus],
        windows: [WindowStatus]?, launchMs: Double? = nil, menuSessions: [MenuSessionStatus]? = nil,
        credentials: CredentialStatus? = nil, iconDescription: String? = nil, iconDescriptions: [String: String]? = nil,
        pause: PauseStatus? = nil, reveal: RevealStatus? = nil, statusItem: StatusItemStatus? = nil, passkeys: PasskeyStatus? = nil,
        notifications: NotificationsStatus? = nil,
        isActive: Bool? = nil
    ) {
        self.notifications = notifications
        self.isActive = isActive
        self.passkeys = passkeys
        self.statusItem = statusItem
        self.reveal = reveal
        self.pause = pause
        self.iconDescription = iconDescription
        self.iconDescriptions = iconDescriptions
        self.credentials = credentials
        self.menuSessions = menuSessions
        self.launchMs = launchMs
        self.pid = pid
        self.version = version
        self.iconState = iconState
        self.iconReasons = iconReasons
        self.counters = counters
        self.suppression = suppression
        self.footprint = footprint
        self.sharedProcesses = sharedProcesses
        self.windows = windows
    }

    private enum CodingKeys: String, CodingKey {
        case pid, version, counters, suppression, footprint, windows, credentials, pause, reveal, passkeys, notifications
        case launchMs = "launch_ms"
        case iconState = "icon_state"
        case iconReasons = "icon_reasons"
        case iconDescription = "icon_description"
        case iconDescriptions = "icon_descriptions"
        case sharedProcesses = "shared_processes"
        case menuSessions = "menu_sessions"
        case statusItem = "status_item"
        case isActive = "is_active"
    }
}

/// The menubar icon's presence as `status` reports it (ofs-wfs): what a reopen goes by, the dev switch behind
/// `offstage-mcp --dev-status-item`, and the app's own reading without it. `offstage-mcp --dev-status-item` answers the
/// same object, with `changed` for `hidden` and `auto`.
public struct StatusItemStatus: Codable, Equatable, Sendable {
    /// The dev switch: `hidden` while it counts the icon as hidden, `auto` otherwise.
    public var mode: String
    /// Whether a reopen counts the icon as shown now (it opens the menu) or hidden (it shows the fallback window).
    public var shown: Bool
    /// Whether the app's own reading, without the switch, says shown: nothing it can read says hidden.
    public var realShown: Bool
    /// Why the app's own reading says hidden; empty when it says shown.
    public var realReasons: [String]
    /// Whether the dev hook's `hidden` or `auto` changed the switch; nil in `status` and for the hook's `status`.
    public var changed: Bool?
    /// The icon state the status button shows now (ofs-ml8.23): `acting` also during the second after the last call
    /// ends, while `AppStatus.iconState` already says the assessed state. Nil without a status item.
    public var iconShown: String?
    /// What the menu bar beam shows now: `none`, `layers` (Core Animation), `frames` (the timer fallback) or `still`
    /// (Reduce Motion). Nil without a status item.
    public var beam: String?
    /// How the status menu's card is drawn now (ofs-l9d): `cards`, or `plain` (the `menuCardDrawing` default set to
    /// `plain`, or VoiceOver running). Nil without a status item.
    public var menuDrawing: String?
    /// How many sessions wait on a decision, as the status menu's Waiting for You header says (ofs-ly1). Nil without a
    /// status item.
    public var waitingSessions: Int?
    /// What the person's last answer in the status menu did to it (ofs-ly1); nil before the first, and without a status
    /// item.
    public var lastSwap: MenuSwapStatus?

    public init(
        mode: String, shown: Bool, realShown: Bool, realReasons: [String], changed: Bool? = nil, iconShown: String? = nil,
        beam: String? = nil, menuDrawing: String? = nil, waitingSessions: Int? = nil, lastSwap: MenuSwapStatus? = nil
    ) {
        self.mode = mode
        self.shown = shown
        self.realShown = realShown
        self.realReasons = realReasons
        self.changed = changed
        self.iconShown = iconShown
        self.beam = beam
        self.menuDrawing = menuDrawing
        self.waitingSessions = waitingSessions
        self.lastSwap = lastSwap
    }

    private enum CodingKeys: String, CodingKey {
        case mode, shown, changed, beam
        case realShown = "real_shown"
        case realReasons = "real_reasons"
        case iconShown = "icon_shown"
        case menuDrawing = "menu_drawing"
        case waitingSessions = "waiting_sessions"
        case lastSwap = "last_swap"
    }
}

/// What the person's last answer in the status menu did to it (ofs-ly1): `route` `in_place` (the menu stayed open) or
/// `reopened` (AppKit closed it to send a standard item's action, and it opened again); `from` `card` or `submenu`;
/// `next` `question`, `handoff`, `none` (the Waiting for You section went) or `unchanged` (a submenu's answer); `motion`
/// `drop`, `fade` (Reduce Motion) or `none`; and the sessions still waiting on a decision after it.
public struct MenuSwapStatus: Codable, Equatable, Sendable {
    public var route: String
    public var from: String
    public var next: String
    public var motion: String
    public var waitingSessions: Int

    public init(route: String, from: String, next: String, motion: String, waitingSessions: Int) {
        self.route = route
        self.from = from
        self.next = next
        self.motion = motion
        self.waitingSessions = waitingSessions
    }

    private enum CodingKeys: String, CodingKey {
        case route, from, next, motion
        case waitingSessions = "waiting_sessions"
    }
}

/// The person's pause of every session as `status` reports it (ofs-ml8.13), and what it refused. Counts only: no call's
/// arguments and nothing of a page. `offstage-mcp --dev-pause` answers the same object, with `changed` for `on` and `off`.
public struct PauseStatus: Codable, Equatable, Sendable {
    /// True while every session is paused.
    public var paused: Bool
    /// Calls refused since the app started, a steps call stopped between its steps included.
    public var refusedCalls: Int
    /// Calls refused since the pause now in force began; 0 while not paused.
    public var refusedSincePaused: Int
    /// `refusedCalls` by tool name.
    public var refusedByTool: [String: Int]
    /// Whether the dev hook's `on` or `off` changed the pause; nil in `status` and for the hook's `status`.
    public var changed: Bool?

    public init(paused: Bool, refusedCalls: Int, refusedSincePaused: Int, refusedByTool: [String: Int], changed: Bool? = nil) {
        self.paused = paused
        self.refusedCalls = refusedCalls
        self.refusedSincePaused = refusedSincePaused
        self.refusedByTool = refusedByTool
        self.changed = changed
    }

    private enum CodingKeys: String, CodingKey {
        case paused, changed
        case refusedCalls = "refused_calls"
        case refusedSincePaused = "refused_since_paused"
        case refusedByTool = "refused_by_tool"
    }
}

/// The person's reveals as `status` reports them (ofs-925): how many sessions are shown in a reveal window now, the agent
/// calls refused because their session was shown, and the person's pastes in a revealed page (ofs-ml8.14). Counts only:
/// no session id, no call's arguments, nothing of a page or of the person's clipboard.
public struct RevealStatus: Codable, Equatable, Sendable {
    /// Sessions shown to the person in a reveal window now.
    public var shown: Int
    /// Action calls refused because their session was shown, since the app started.
    public var refusedCalls: Int
    /// `refusedCalls` by tool name.
    public var refusedByTool: [String: Int]
    /// The person's pastes in a revealed page that lent them their clipboard, since the app started.
    public var personPastes: Int
    /// Paste commands refused into a view the person was not using while their clipboard was lent; 0 in a correct run.
    public var refusedPasteCommands: Int
    /// Lent pastes a page's write cut short, so the paste pasted nothing.
    public var cutShortPastes: Int

    public init(shown: Int, refusedCalls: Int, refusedByTool: [String: Int], personPastes: Int = 0, refusedPasteCommands: Int = 0,
                cutShortPastes: Int = 0) {
        self.shown = shown
        self.refusedCalls = refusedCalls
        self.refusedByTool = refusedByTool
        self.personPastes = personPastes
        self.refusedPasteCommands = refusedPasteCommands
        self.cutShortPastes = cutShortPastes
    }

    private enum CodingKeys: String, CodingKey {
        case shown
        case refusedCalls = "refused_calls"
        case refusedByTool = "refused_by_tool"
        case personPastes = "person_pastes"
        case refusedPasteCommands = "refused_paste_commands"
        case cutShortPastes = "cut_short_pastes"
    }
}

/// The notifications of the states that wait on the person as `status` reports them (ofs-ml8.5). No page text, path,
/// query, username, password or code: each wait's title is its session's name as the menu row shows it and its body names
/// what waits; a question's body names what it approves, the login's title and the site's host, or the passkey's site
/// (ofs-ab4). An offer of a moved folder's saved logins (`login_offer`, ofs-507) is titled with the old folder's last
/// component and reported with its kind's reason as its body: the notification shows the person where the folder was,
/// this never does. `offstage-mcp --dev-notifications` answers the same object, with `changed` for `off` and `on`.
public struct NotificationsStatus: Codable, Equatable, Sendable {
    /// The system's answer to the notification permission, as last read: `unknown` (not read yet), `not_determined`,
    /// `denied`, `authorized`, `provisional`, or `unavailable` (no notification center: not a bundled app).
    public var authorization: String
    /// Whether this run of the app asked the person for the permission (the system's prompt), which it does at most once,
    /// when the first wait on the person begins.
    public var authorizationRequested: Bool
    /// `on`, `off_for_tests` (the test runs' opt-out: nothing is posted and the permission is never asked) or
    /// `unavailable`.
    public var posting: String
    /// The waits on the person now, oldest first.
    public var waits: [NotificationWaitStatus]
    /// Waits begun, notifications posted, posted ones withdrawn, waits withheld by the opt-out, and clicks, since launch.
    public var began: Int
    public var posted: Int
    public var withdrawn: Int
    public var withheldForTests: Int
    public var clicks: Int
    /// The last click, a real one or the dev hook's simulated one; nil before any.
    public var lastClick: NotificationClickStatus?
    /// Answers chosen in notifications' Options since launch (ofs-ab4), the dev hook's simulated ones included (nil from an
    /// app that predates them), and the last (nil before any).
    public var answers: Int?
    public var lastAnswer: NotificationAnswerStatus?
    /// Whether the dev hook's `off` or `on` changed the opt-out; nil in `status` and for the hook's `status`.
    public var changed: Bool?

    public init(authorization: String, authorizationRequested: Bool, posting: String, waits: [NotificationWaitStatus],
                began: Int, posted: Int, withdrawn: Int, withheldForTests: Int, clicks: Int,
                lastClick: NotificationClickStatus? = nil, answers: Int? = nil, lastAnswer: NotificationAnswerStatus? = nil,
                changed: Bool? = nil) {
        self.answers = answers
        self.lastAnswer = lastAnswer
        self.authorization = authorization
        self.authorizationRequested = authorizationRequested
        self.posting = posting
        self.waits = waits
        self.began = began
        self.posted = posted
        self.withdrawn = withdrawn
        self.withheldForTests = withheldForTests
        self.clicks = clicks
        self.lastClick = lastClick
        self.changed = changed
    }

    private enum CodingKeys: String, CodingKey {
        case authorization, posting, waits, began, posted, withdrawn, clicks, answers, changed
        case authorizationRequested = "authorization_requested"
        case withheldForTests = "withheld_for_tests"
        case lastClick = "last_click"
        case lastAnswer = "last_answer"
    }
}

/// One wait on the person and its notification (ofs-ml8.5).
public struct NotificationWaitStatus: Codable, Equatable, Sendable {
    /// The notification's identifier, which `offstage-mcp --dev-notification-click` names.
    public var id: String
    /// The Claude session that waits.
    public var session: String
    /// `login_approval`, `passkey_creation`, `passkey_sign_in`, `approval` or `handoff`.
    public var kind: String
    public var title: String
    public var body: String
    /// `posted`, `awaiting_authorization`, `withheld_for_tests`, `skipped_menu_open`, `skipped_revealed`,
    /// `not_posted_denied` or `not_posted_unavailable`.
    public var state: String
    /// The titles of the actions in the notification's Options, in order (ofs-ab4): a question's answers as its menu offers
    /// them, then Show in Menu; Show in Menu alone for a question a frame embedded in another site asked. Nil for a wait
    /// with none (a handoff) and from an app that predates them.
    public var actions: [String]?

    public init(id: String, session: String, kind: String, title: String, body: String, state: String, actions: [String]? = nil) {
        self.id = id
        self.session = session
        self.kind = kind
        self.title = title
        self.body = body
        self.state = state
        self.actions = actions
    }
}

/// What a click on a notification did (ofs-ml8.5): it opens Offstage's menu at the session, inside the person's span.
public struct NotificationClickStatus: Codable, Equatable, Sendable {
    public var id: String
    /// The session the menu opened at; nil when the click named none.
    public var session: String?
    /// `status_menu`, `fallback_window`, `bring_forward` (the fallback window was open), `menu_already_open` or `none`.
    public var response: String
    /// True for the dev hook's simulated click, which decides as a click does but puts nothing on the screen.
    public var rehearsal: Bool
    /// Whether the person's span was open when the menu was opened (or would have been).
    public var personSpan: Bool
    /// The session of the menu's first row at that moment: the clicked session, brought to the top.
    public var firstRowSession: String?
    /// `show_in_menu` when it came from the notification's Show in Menu (ofs-ab4); nil for a click on the notification.
    public var action: String?
    /// The answer whose item the menu highlights (ofs-4hx): `allow_for_session`, or `allow_once` for a question without
    /// it; nil when the wait has no question in the menu.
    public var highlight: String?
    /// How it was meant to be shown: `menu_highlight` (the private NSMenu highlighting, in the status menu) or
    /// `rows_first` (nothing highlighted: the highlighting is missing, or the menu did not open for the click); nil without
    /// `highlight`.
    public var highlightRoute: String?
    /// What became of a real click's `menu_highlight`, as the status menu reports it: `pending` (it has not tried yet),
    /// `applied` (the open menu's highlighted item was the Allow item after the call) or `not_applied` (the menu did not
    /// open in time, closed first, no longer had the item, or the highlight did not take after one more try). Nil when none
    /// was tried (a rehearsal, `rows_first`) and from an app that predates it.
    public var highlightResult: String?

    public init(id: String, session: String?, response: String, rehearsal: Bool, personSpan: Bool, firstRowSession: String?,
                action: String? = nil, highlight: String? = nil, highlightRoute: String? = nil, highlightResult: String? = nil) {
        self.id = id
        self.session = session
        self.response = response
        self.rehearsal = rehearsal
        self.personSpan = personSpan
        self.firstRowSession = firstRowSession
        self.action = action
        self.highlight = highlight
        self.highlightRoute = highlightRoute
        self.highlightResult = highlightResult
    }

    private enum CodingKeys: String, CodingKey {
        case id, session, response, rehearsal, action, highlight
        case personSpan = "person_span"
        case firstRowSession = "first_row_session"
        case highlightRoute = "highlight_route"
        case highlightResult = "highlight_result"
    }
}

/// What an answer chosen in a notification's Options did (ofs-ab4): it answers the question as the menu's item of that
/// answer does, inside the person's span, without bringing Offstage forward.
public struct NotificationAnswerStatus: Codable, Equatable, Sendable {
    public var id: String
    /// The session whose question it answers.
    public var session: String
    /// `allow_for_session`, `allow_once` or `deny`.
    public var choice: String
    /// The question's id in the menu (as `offstage-mcp --dev-approval` lists it); nil for a wait with no question.
    public var approval: Int?
    /// Whether the notification's Options offer this answer for the wait's kind.
    public var offered: Bool
    /// True for the dev hook's simulated answer, which decides as the person's does.
    public var rehearsal: Bool
    /// Whether the person's span was open while the answer ran (rehearsed: whether a real answer holds one).
    public var personSpan: Bool
    /// Whether the question was answered: by the person's answer, or, for the dev hook, through its approval path when the
    /// caller asked for it (`--answer`); a rehearsal alone answers nothing.
    public var answered: Bool
    /// Why nothing was answered, nil when it was (or, rehearsed, would be).
    public var reason: String?

    public init(id: String, session: String, choice: String, approval: Int?, offered: Bool, rehearsal: Bool, personSpan: Bool,
                answered: Bool, reason: String? = nil) {
        self.id = id
        self.session = session
        self.choice = choice
        self.approval = approval
        self.offered = offered
        self.rehearsal = rehearsal
        self.personSpan = personSpan
        self.answered = answered
        self.reason = reason
    }

    private enum CodingKeys: String, CodingKey {
        case id, session, choice, approval, offered, rehearsal, answered, reason
        case personSpan = "person_span"
    }
}

/// `offstage-mcp --dev-notification-click`'s answer: the click (or Show in Menu), the answer chosen in the Options
/// (ofs-ab4), or why there was none.
public struct DevNotificationClickAnswer: Codable, Equatable, Sendable {
    /// Whether a wait the app holds now had the notification id.
    public var clicked: Bool
    public var click: NotificationClickStatus?
    public var answer: NotificationAnswerStatus?
    public var reason: String?

    public init(clicked: Bool, click: NotificationClickStatus? = nil, answer: NotificationAnswerStatus? = nil, reason: String? = nil) {
        self.clicked = clicked
        self.click = click
        self.answer = answer
        self.reason = reason
    }
}

/// The agent's stored passkeys as `status` reports them (ofs-0y0.19): how many per site and profile, never a credential
/// ID, an account or a key. Passkeys of a non-persistent session live in memory and are not listed.
public struct PasskeyStatus: Codable, Equatable, Sendable {
    /// One site's passkeys in one profile.
    public struct Site: Codable, Equatable, Sendable {
        /// The relying party ID.
        public var site: String
        /// The profile's name, or nil when no profile has the store any more.
        public var profile: String?
        public var passkeys: Int

        public init(site: String, profile: String?, passkeys: Int) {
            self.site = site
            self.profile = profile
            self.passkeys = passkeys
        }
    }

    /// Every stored passkey.
    public var total: Int
    /// By site, then profile.
    public var sites: [Site]
    /// Why the store could not be listed (a locked Keychain); absent when it could.
    public var problem: String?

    public init(total: Int, sites: [Site], problem: String? = nil) {
        self.total = total
        self.sites = sites
        self.problem = problem
    }
}

/// The credential provider as `status` reports it (ofs-57v.2).
public struct CredentialStatus: Codable, Equatable, Sendable {
    /// The provider's name, such as `1password`.
    public var provider: String
    /// `not_configured`, `ready`, `needs_approval`, `locked` or `unavailable`.
    public var state: String
    /// What the state means or what to do; absent for `ready`.
    public var detail: String?

    public init(provider: String, state: String, detail: String?) {
        self.provider = provider
        self.state = state
        self.detail = detail
    }
}

/// One session row of the status menu, as it shows: the title (the session's name, or folder, id
/// and profile), the line beneath, the badge and the tooltip.
public struct MenuSessionStatus: Codable, Equatable, Sendable {
    public var title: String
    public var subtitle: String?
    public var badge: String
    public var toolTip: String?
    /// True while the session is shown to the person in a reveal window (ofs-925), whatever its badge says; absent
    /// otherwise and from an app that predates it.
    public var shown: Bool?
    /// The questions the session's calls wait on the person for, as the menu shows them under the row (ofs-ml8.8); absent
    /// when there are none and from an app that predates them.
    public var approvals: [MenuApprovalStatus]?
    /// The Claude session the row stands for (ofs-l9d); absent from an app that predates it.
    public var claudeSessionID: String?
    /// The line the menu shows beneath the title (ofs-l9d): "State · tab title", "Needs you · <question>", "Claude session
    /// ended · kept until <time>", or a reveal's note, uncut; absent from an app that predates it.
    public var menuSubtitle: String?

    public init(title: String, subtitle: String?, badge: String, toolTip: String?, shown: Bool? = nil,
                approvals: [MenuApprovalStatus]? = nil, claudeSessionID: String? = nil, menuSubtitle: String? = nil) {
        self.title = title
        self.subtitle = subtitle
        self.badge = badge
        self.toolTip = toolTip
        self.shown = shown
        self.approvals = approvals
        self.claudeSessionID = claudeSessionID
        self.menuSubtitle = menuSubtitle
    }

    private enum CodingKeys: String, CodingKey {
        case title, subtitle, badge, shown, approvals
        case toolTip = "tool_tip"
        case claudeSessionID = "claude_session_id"
        case menuSubtitle = "menu_subtitle"
    }
}

/// A question under a session's menu row (ofs-ml8.8): its text, its second line and its answers' titles, as shown.
public struct MenuApprovalStatus: Codable, Equatable, Sendable {
    public var prompt: String
    /// The line beneath the question, the frame line after it for a question from a frame of another site.
    public var detail: String?
    /// The answers' titles as the menu shows them, in the person's language.
    public var choices: [String]
    /// The same answers, in order, as identifiers that do not depend on the language (`allow_once`, `allow_for_session`,
    /// `deny`), for a reader that compares them (ofs-aoz); absent from an app that predates them.
    public var choiceIDs: [String]?
    /// For a question from a frame embedded in another site, where it comes from, as the menu shows it on its own line
    /// (ofs-l9d); absent otherwise and from an app that predates it.
    public var frameLine: String?

    public init(prompt: String, detail: String?, choices: [String], choiceIDs: [String]? = nil, frameLine: String? = nil) {
        self.prompt = prompt
        self.detail = detail
        self.choices = choices
        self.choiceIDs = choiceIDs
        self.frameLine = frameLine
    }

    private enum CodingKeys: String, CodingKey {
        case prompt, detail, choices
        case choiceIDs = "choice_ids"
        case frameLine = "frame_line"
    }
}

/// The memory the app is responsible for: itself plus every process macOS charges to it.
public struct FootprintStatus: Codable, Equatable, Sendable {
    /// Footprints are in mebibytes, as `footprint(1)` prints them.
    public static let bytesPerMegabyte = 1_048_576.0

    public var hostMb: Double
    /// The host plus every process whose responsible pid is the app (`footprint(1)`'s number).
    public var totalFootprintMb: Double
    /// The processes behind `total_footprint_mb`, other than the host.
    public var responsibleProcesses: [ResponsibleProcess]

    public init(hostMb: Double, totalFootprintMb: Double, responsibleProcesses: [ResponsibleProcess]) {
        self.hostMb = hostMb
        self.totalFootprintMb = totalFootprintMb
        self.responsibleProcesses = responsibleProcesses
    }

    private enum CodingKeys: String, CodingKey {
        case hostMb = "host_mb"
        case totalFootprintMb = "total_footprint_mb"
        case responsibleProcesses = "responsible_processes"
    }
}

/// One process the app is responsible for.
public struct ResponsibleProcess: Codable, Equatable, Sendable {
    public var pid: Int
    /// The executable's name, as the kernel reports it.
    public var name: String
    public var footprintMb: Double

    public init(pid: Int, name: String, footprintMb: Double) {
        self.pid = pid
        self.name = name
        self.footprintMb = footprintMb
    }

    private enum CodingKeys: String, CodingKey {
        case pid, name
        case footprintMb = "footprint_mb"
    }
}

/// One WebKit helper process, as the engine reports it.
public struct ProcessStatus: Codable, Equatable, Sendable {
    public var pid: Int
    /// `web-content`, `networking` or `gpu`.
    public var role: String
    /// `foreground`, `background`, `suspended` or `unknown`.
    public var state: String
    /// User plus system CPU time since the process started.
    public var cpuSeconds: Double
    public var footprintMb: Double
    /// The process macOS holds responsible for this one; the app's own pid when attribution works.
    /// Nil when the responsibility call is unavailable.
    public var responsiblePid: Int?
    /// WebKit's own total of the seconds it has kept this process suspended over the process's life; absent for roles
    /// that are never suspended and when it cannot be read. The wake bench (harness/bench.md) checks a page's dwell with it.
    public var suspendedSeconds: Double?

    public init(
        pid: Int, role: String, state: String, cpuSeconds: Double, footprintMb: Double, responsiblePid: Int?,
        suspendedSeconds: Double? = nil
    ) {
        self.pid = pid
        self.role = role
        self.state = state
        self.cpuSeconds = cpuSeconds
        self.footprintMb = footprintMb
        self.responsiblePid = responsiblePid
        self.suspendedSeconds = suspendedSeconds
    }

    private enum CodingKeys: String, CodingKey {
        case pid, role, state
        case cpuSeconds = "cpu_seconds"
        case footprintMb = "footprint_mb"
        case responsiblePid = "responsible_pid"
        case suspendedSeconds = "suspended_seconds"
    }
}

/// One window of the app, with the properties that keep it out of the user's way.
public struct WindowStatus: Codable, Equatable, Sendable {
    public var number: Int
    public var windowClass: String
    public var isVisible: Bool
    /// `NSWindow.SharingType` by name: `none`, `readOnly` or `readWrite`.
    public var sharingType: String
    public var collectionBehaviorRaw: UInt
    /// The names of the collection behavior bits that are set.
    public var collectionBehavior: [String]
    public var level: Int
    /// The frame in screen coordinates: x, y, width, height.
    public var frame: [Double]
    /// The web views in the window's content: a session window holds every live page of its session (ofs-ml8.2). Nil from
    /// an app that predates the count.
    public var webViews: Int?

    public init(
        number: Int, windowClass: String, isVisible: Bool, sharingType: String, collectionBehaviorRaw: UInt,
        collectionBehavior: [String], level: Int, frame: [Double], webViews: Int? = nil
    ) {
        self.number = number
        self.windowClass = windowClass
        self.isVisible = isVisible
        self.sharingType = sharingType
        self.collectionBehaviorRaw = collectionBehaviorRaw
        self.collectionBehavior = collectionBehavior
        self.level = level
        self.frame = frame
        self.webViews = webViews
    }

    private enum CodingKeys: String, CodingKey {
        case number, level, frame
        case windowClass = "class"
        case isVisible = "is_visible"
        case sharingType = "sharing_type"
        case collectionBehaviorRaw = "collection_behavior_raw"
        case collectionBehavior = "collection_behavior"
        case webViews = "web_views"
    }
}

/// Seconds a session has spent in each state. `hidden` and `live` are the hosting modes of a
/// session that has pages; `unloaded` is time with no page open; `suspended` is the time WebKit
/// kept the session's WebContent processes suspended, which overlaps `hidden`.
public struct TimeInState: Codable, Equatable, Sendable {
    public var hidden: Double
    public var live: Double
    public var suspended: Double
    public var unloaded: Double

    public init(hidden: Double, live: Double, suspended: Double, unloaded: Double) {
        self.hidden = hidden
        self.live = live
        self.suspended = suspended
        self.unloaded = unloaded
    }
}

/// One Claude session as `status --json` reports it.
public struct SessionStatus: Codable, Equatable, Sendable {
    public struct Tab: Codable, Equatable, Sendable {
        public var id: String
        public var url: String?
        public var title: String?

        public init(id: String, url: String?, title: String?) {
            self.id = id
            self.url = url
            self.title = title
        }
    }

    /// What the engine knows about the session's browser; absent until the first call that needs one.
    public struct Browser: Codable, Equatable, Sendable {
        public var hosting: String
        public var timeInState: TimeInState
        public var processes: [ProcessStatus]
        /// The sum of the processes' footprints.
        public var footprintMb: Double
        public var isAudioMuted: Bool?
        public var audioMuteMethod: String?
        public var beepsSuppressed: Int?
        /// Hosting switches the engine made on its own, newest last (ofs-zrb: a hidden page's view replaced because a
        /// timed-out script call kept its process awake, or why it was not; ofs-5uz.11: a screenshot that needed the page
        /// to render, to live and back to hidden); absent when there were none.
        public var automaticSwitches: [AutomaticSwitch]?

        public init(
            hosting: String, timeInState: TimeInState, processes: [ProcessStatus], footprintMb: Double,
            isAudioMuted: Bool?, audioMuteMethod: String?, beepsSuppressed: Int?, automaticSwitches: [AutomaticSwitch]? = nil
        ) {
            self.hosting = hosting
            self.timeInState = timeInState
            self.processes = processes
            self.footprintMb = footprintMb
            self.isAudioMuted = isAudioMuted
            self.audioMuteMethod = audioMuteMethod
            self.beepsSuppressed = beepsSuppressed
            self.automaticSwitches = automaticSwitches
        }

        private enum CodingKeys: String, CodingKey {
            case hosting, processes
            case timeInState = "time_in_state"
            case footprintMb = "footprint_mb"
            case isAudioMuted = "is_audio_muted"
            case audioMuteMethod = "audio_mute_method"
            case beepsSuppressed = "beeps_suppressed"
            case automaticSwitches = "automatic_switches"
        }
    }

    /// One hosting switch the engine made on its own: the fields of the dev hook's switch report that say what happened.
    public struct AutomaticSwitch: Codable, Equatable, Sendable {
        public var tab: String
        public var from: String
        public var to: String
        /// `in-place` (a screenshot's switch to live), `replaced`, or `unchanged` when a refusal kept the view (the reason
        /// says which).
        public var method: String
        public var reason: String?
        public var willSuspend: Bool
        public var elapsedMilliseconds: Double

        public init(tab: String, from: String, to: String, method: String, reason: String?, willSuspend: Bool, elapsedMilliseconds: Double) {
            self.tab = tab
            self.from = from
            self.to = to
            self.method = method
            self.reason = reason
            self.willSuspend = willSuspend
            self.elapsedMilliseconds = elapsedMilliseconds
        }

        private enum CodingKeys: String, CodingKey {
            case tab, from, to, method, reason
            case willSuspend = "will_suspend"
            case elapsedMilliseconds = "elapsed_ms"
        }
    }

    /// The read-only switch (ofs-5uz.32) while it is on: when, who turned it on, and which layers are in place.
    public struct ReadOnly: Codable, Equatable, Sendable {
        /// A layer that is not in place, and why.
        public struct MissingLayer: Codable, Equatable, Sendable {
            public var layer: String
            public var reason: String

            public init(layer: String, reason: String) {
                self.layer = layer
                self.reason = reason
            }
        }

        public var since: Date
        /// `agent` (navigate's `read_only`) or `profile` (the profile's default).
        public var turnedOnBy: String
        /// The layers in place (`navigation-policy`, `rule-list`, `rule-list-reports`, `feature-flags`, `page-wrapper`,
        /// `request-observer`); nil before the session has a browser.
        public var layers: [String]?
        public var missingLayers: [MissingLayer]?

        public init(since: Date, turnedOnBy: String, layers: [String]?, missingLayers: [MissingLayer]?) {
            self.since = since
            self.turnedOnBy = turnedOnBy
            self.layers = layers
            self.missingLayers = missingLayers
        }

        private enum CodingKeys: String, CodingKey {
            case since, layers
            case turnedOnBy = "turned_on_by"
            case missingLayers = "missing_layers"
        }
    }

    public var claudeSessionId: String
    /// The name the agent gave the session with `navigate`'s `session_name`; nil while it has none.
    public var sessionName: String?
    /// Set while the session is read-only (ofs-5uz.32); nil while it is not.
    public var readOnly: ReadOnly?
    public var projectDirectory: String?
    /// `attached` while a helper is connected, otherwise `detached`.
    public var state: String
    public var helperPid: Int
    /// False when the helper that last attached is no longer running.
    public var isHelperAlive: Bool
    /// The session's browser profile, chosen when its helper attached (ofs-5mq.1); nil when Offstage refused to
    /// choose one (`profileProblem`).
    public var profile: String?
    /// The precedence step that chose the profile, or whose value was refused: `flag`, `env`, `map` or `folder`.
    public var profileSource: String?
    /// Why no profile was chosen, in the words the session's tool calls fail with; nil when one was.
    public var profileProblem: String?
    /// Whether the session's browser keeps logins on disk (ofs-5mq.2): true on its profile's persistent store, false on a
    /// non-persistent one (a test harness's session, or a store map Offstage could not use); nil before it has a browser.
    public var savedLogins: Bool?
    /// Why the session keeps no saved logins (ofs-5mq.3): `agent` (navigate's `saved_logins: false`), `profile` (its
    /// `savedLogins` setting is off) or `settings` (the stored settings cannot be read); nil when it uses its profile's.
    /// The agent's is set before the browser opens, the others when it is created.
    public var savedLoginsOff: String?
    /// The ids of the other sessions on the same profile, which share its saved logins live (ofs-5mq.17); nil when there
    /// are none (a session alone, or a test session, which keeps no logins).
    public var profilePeers: [String]?
    /// The folders whose saved logins Offstage offers to carry over to this session's profile because they look moved
    /// (ofs-bkw, ofs-507); nil when no offer is pending. Each names its folder by its last component and its profile's name,
    /// never by a path; only the person answers it, on its notification or in Offstage's Settings.
    public var savedLoginsOffers: [SavedLoginsOfferStatus]?
    /// When a detached session will be ended (its detach time plus the keep time, or a later extension), as an ISO 8601
    /// date; nil while attached. A session shown in a window is ended after it is hidden, once this has passed.
    public var endsAt: Date?
    /// Calls served per tool name.
    public var toolCalls: [String: Int]
    public var toolCallsTotal: Int
    /// The same calls by tool, then by the session's hosting mode when the call started: `hidden`,
    /// `live`, or `none` while the session had no browser.
    public var toolCallsByMode: [String: [String: Int]]
    /// The calls in `toolCalls` that ran as steps of a steps call (ofs-5uz.10), per tool; nil when there were none. The
    /// steps calls themselves are in `toolCalls` under `steps`, so the calls the agent made are the total less these.
    public var toolCallsInSteps: [String: Int]?
    public var tabs: [Tab]
    public var browser: Browser?
    /// Why the browser could not be read, when the engine failed to answer.
    public var browserProblem: String?
    /// The session's idle clock and its last tier 1 (ofs-3jg.4, ofs-3jg.5); nil from an app without one.
    public var idle: SessionIdleStatus?

    public init(
        claudeSessionId: String, projectDirectory: String?, state: String, helperPid: Int, isHelperAlive: Bool,
        profile: String?, toolCalls: [String: Int], toolCallsByMode: [String: [String: Int]] = [:],
        toolCallsInSteps: [String: Int]? = nil,
        tabs: [Tab], browser: Browser?, browserProblem: String?, sessionName: String? = nil,
        profileSource: String? = nil, profileProblem: String? = nil, savedLogins: Bool? = nil,
        endsAt: Date? = nil, profilePeers: [String]? = nil, readOnly: ReadOnly? = nil, savedLoginsOff: String? = nil,
        savedLoginsOffers: [SavedLoginsOfferStatus]? = nil, idle: SessionIdleStatus? = nil
    ) {
        self.idle = idle
        self.savedLoginsOffers = savedLoginsOffers
        self.savedLoginsOff = savedLoginsOff
        self.readOnly = readOnly
        self.profilePeers = profilePeers
        self.endsAt = endsAt
        self.savedLogins = savedLogins
        self.toolCallsInSteps = toolCallsInSteps
        self.profileSource = profileSource
        self.profileProblem = profileProblem
        self.sessionName = sessionName
        self.toolCallsByMode = toolCallsByMode
        self.claudeSessionId = claudeSessionId
        self.projectDirectory = projectDirectory
        self.state = state
        self.helperPid = helperPid
        self.isHelperAlive = isHelperAlive
        self.profile = profile
        self.toolCalls = toolCalls
        self.toolCallsTotal = toolCalls.values.reduce(0, +)
        self.tabs = tabs
        self.browser = browser
        self.browserProblem = browserProblem
    }

    private enum CodingKeys: String, CodingKey {
        case state, profile, tabs, browser
        case claudeSessionId = "claude_session_id"
        case sessionName = "session_name"
        case projectDirectory = "project_directory"
        case helperPid = "helper_pid"
        case isHelperAlive = "is_helper_alive"
        case toolCalls = "tool_calls"
        case toolCallsTotal = "tool_calls_total"
        case toolCallsByMode = "tool_calls_by_mode"
        case toolCallsInSteps = "tool_calls_in_steps"
        case browserProblem = "browser_problem"
        case profileSource = "profile_source"
        case profileProblem = "profile_problem"
        case savedLogins = "saved_logins"
        case savedLoginsOff = "saved_logins_off"
        case profilePeers = "profile_peers"
        case endsAt = "ends_at"
        case readOnly = "read_only"
        case savedLoginsOffers = "saved_logins_offers"
        case idle
    }
}

/// A folder whose saved logins wait, in Offstage's Settings and on a notification, to be carried over to a session's
/// profile (ofs-bkw, ofs-507): its last component and its profile's name (`site~3f9a2c1d5e6b`), which names it to the dev
/// hook. Never a path.
public struct SavedLoginsOfferStatus: Codable, Equatable, Sendable {
    public var folder: String
    public var profile: String

    public init(folder: String, profile: String) {
        self.folder = folder
        self.profile = profile
    }
}

/// The names `AppStatus.iconState` takes, one per state of the menubar icon.
public enum StatusIconStateName {
    public static let noSessions = "no_sessions"
    public static let waiting = "waiting"
    public static let acting = "acting"
    public static let needsYou = "needs_you"
    public static let pausedOrError = "paused_or_error"

    /// In the order the e2e case flips them.
    public static let all = [noSessions, waiting, acting, needsYou, pausedOrError]
}

/// The helper commands that ask for a `StatusReport`.
public enum StatusReportCommand {
    public static let plain = "status-report"
    public static let withWindows = "status-report:windows"
}
