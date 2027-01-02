import Foundation

/// What a session in the menubar list is doing: `status --json` reports it as the row's badge, and the menu shows it as
/// the state word and icon of the row (ofs-l9d).
///
/// Only the badges the registry can tell today are produced: `driving`, `idle`, `needsYou` (a call waiting for the person,
/// such as a login's first fill waiting for their approval, ofs-ml8.8), `detached`,
/// `paused` (ofs-ml8.13) and `shown` (ofs-ml8.3). `suspended` and `unloaded` need the engine's hosting state, `waitingForApproval`
/// needs the 1Password approval (ofs-ml8.7). `optedOut` is not produced: the menu's saved-logins item sets the profile, which
/// is not a state of the session (ofs-ml8.9). Each later task supplies its own input and the row already knows its wording.
public enum SessionBadge: String, CaseIterable, Sendable, Equatable {
    case driving
    case idle
    case suspended
    case unloaded
    case needsYou = "needs you" // l10n-ok: status --json value
    case waitingForApproval = "waiting for approval" // l10n-ok: status --json value
    case optedOut = "opted out" // l10n-ok: status --json value
    case detached
    /// The person paused every session from the status menu (ofs-ml8.13): the agent's actions are refused.
    case paused
    /// The person is looking at the session in a window they opened from its row (ofs-ml8.3): the agent's actions on it are
    /// refused until the window closes.
    case shown
}

/// What the row says about a reveal the person asked for (ofs-2wl): it is waiting for a step of the agent's that was
/// already running, or it could not happen. The note replaces the row's subtitle while it shows.
public enum SessionRevealNote: Sendable, Equatable {
    /// The reveal waits (up to 15 s) for calls already running in the session's pages; nothing is shown yet.
    case waitingForStep
    /// The reveal did not happen; `reason` finishes "Could not show: ".
    case couldNotShow(reason: String)

    /// The reason for a reveal that gave up waiting for a running call. It is English, as `status --json` reports it; the
    /// menu shows its translation (`text(_:)`).
    public static let stepStillRunningReason = "the agent's step is still running" // l10n-ok: status --json, English on purpose

    /// The words `status --json` reports in the row's `subtitle`, in English.
    public var text: String {
        switch self {
        case .waitingForStep: "Waiting for the agent's current step…" // l10n-ok: status --json, English on purpose
        case .couldNotShow(let reason): "Could not show: \(reason)" // l10n-ok: status --json, English on purpose
        }
    }

    /// The words the row shows and VoiceOver reads, in the menu's language. A reason from elsewhere shows as it came,
    /// except the one this module names, which is translated.
    func text(_ strings: MenuStrings) -> String {
        switch self {
        case .waitingForStep: strings.revealWaiting
        case .couldNotShow(let reason):
            strings.revealFailed(reason == Self.stepStillRunningReason ? strings.stepStillRunning : reason)
        }
    }
}

/// A question one of the session's calls waits on the person for (ofs-ml8.8), shown beneath the session's row with its
/// answers: for a login's first fill in the session, "Use the login "GitHub" on https://github.com?" with Allow for This
/// Session and Deny. The app makes it from the tool layer's pending approval; the shell only shows it and reports the
/// person's choice.
public struct SessionApprovalRow: Sendable, Equatable {
    /// An answer the person can choose, as a menu item.
    public enum Choice: String, Sendable, Equatable, CaseIterable {
        case allowOnce = "allow_once"
        case allowForSession = "allow_for_session"
        case deny

        /// The menu item's title, and the notification action's, in the person's language.
        public var title: String { MenuStrings().title(self) }

        /// The menu item's tooltip: what choosing it does.
        public var toolTip: String { MenuStrings().toolTip(self) }
    }

    /// Where the person chose an answer: an item under the question in the status menu, or an action in the Options of
    /// the question's system notification (ofs-ab4). The app's record of the answer names it.
    public enum AnswerSource: Sendable, Equatable {
        case statusMenu
        case notification
        /// The question window the person opened from the card's "?" or Show Full Question… (ofs-gft).
        case questionWindow

        /// How the record of the answer names it: "the status menu", "a notification", "the question window".
        public var phrase: String {
            switch self {
            case .statusMenu: "the status menu" // l10n-ok: the app's record of the answer
            case .notification: "a notification" // l10n-ok: the app's record of the answer
            case .questionWindow: "the question window" // l10n-ok: the app's record of the answer
            }
        }
    }

    /// The pending approval's id, which the answer names.
    public var id: Int
    /// The question, one line.
    public var prompt: String
    /// The line beneath it, nil when there is none.
    public var detail: String?
    /// The answers, in order.
    public var choices: [Choice]
    /// For a question a frame embedded in another site asked (a passkey request from a cross-origin frame), where it comes
    /// from ("It comes from a frame of … inside …."); nil otherwise. The menu shows it on its own line above the answers,
    /// and every answer's VoiceOver label carries it.
    public var frameLine: String?
    /// When the waiting calls give up: the card's "answer by" time, and the order of the questions (the one due soonest
    /// is the menu's card). Nil when unknown.
    public var deadline: Date?
    /// The address of the site the question is about (a login's frame, a passkey's site: scheme, host and port), which
    /// the question window shows with its lock or "Not Secure" (ofs-gft); nil when unknown.
    public var address: URL?

    public init(id: Int, prompt: String, detail: String? = nil, choices: [Choice] = [.allowForSession, .deny],
                frameLine: String? = nil, deadline: Date? = nil, address: URL? = nil) {
        self.address = address
        self.id = id
        self.prompt = prompt
        self.detail = detail
        self.choices = choices
        self.frameLine = frameLine
        self.deadline = deadline
    }

    /// A question about a page's navigation to a local address that the local network fence refused (ofs-e3o), in the
    /// menu's words and the person's language: "Let example.com open 192.168.1.1 on your local network?", naming the page's
    /// site (nil when it has none) and the local host, never the address's path or query.
    public static func localNavigation(id: Int, site: String?, host: String, choices: [Choice] = [.allowOnce, .allowForSession, .deny],
                                       deadline: Date? = nil, localizer: Localizer = .standard) -> SessionApprovalRow {
        let strings = MenuStrings(localizer)
        let prompt = site.map { strings.localNavigationPrompt(site: $0, host: host) } ?? strings.localNavigationPromptUnnamed(host: host)
        return SessionApprovalRow(id: id, prompt: prompt, detail: strings.localNavigationDetail, choices: choices, deadline: deadline)
    }

    /// The line beneath the question with the frame's line after it, as one string (`status --json` reports it so).
    public var fullDetail: String? {
        let parts = [detail, frameLine].compactMap { $0 }.filter { !$0.isEmpty }
        return parts.isEmpty ? nil : parts.joined(separator: " ") // l10n-ok: status --json
    }
}

/// A session's call waiting for the person to take the page over (`request_human`, ofs-ml8.6): the menu's handoff card,
/// whose one answer is Show Session. The reason and the deadline are nil until the handoff's wait carries them.
public struct SessionHandoffRow: Sendable, Equatable {
    /// The agent's own words for what it needs, shown in quotes; nil when it gave none.
    public var reason: String?
    /// When the wait gives up; nil when unknown.
    public var deadline: Date?

    public init(reason: String? = nil, deadline: Date? = nil) {
        self.reason = reason
        self.deadline = deadline
    }
}

/// An offer of a moved folder's saved logins (ofs-bkw, ofs-507): one candidate folder of an offer to the new folder's
/// profile. It is announced by one system notification (`PersonWait.Kind.loginOffer`: Carry Over, Not Now and Open
/// Settings) and shown on the new folder's row in Settings' Profiles pane until it is answered; the status menu does not
/// show it. Only the person sees the locations: `status --json` reports the folder's last component and its profile's
/// name. Nothing waits on the answer, so no session needs the person for it.
public struct SessionLoginOfferRow: Sendable, Equatable {
    /// An answer the person can choose, on the notification or in Settings.
    public enum Choice: String, Sendable, Equatable, CaseIterable {
        case carryOver = "carry_over"
        case notNow = "not_now"

        /// The answer's title, as the notification's action and the Settings button show it.
        public var title: String { NotificationStrings().title(self) }

        /// The Settings button's tooltip: what choosing it does.
        public func toolTip(location: String) -> String { NotificationStrings().toolTip(self, location: location) }
    }

    /// The new folder's profile identity (`storeKey`), which the answer names.
    public var storeKey: String
    /// The old folder's profile name (`site~3f9a2c1d5e6b`), which the answer names.
    public var candidateProfile: String
    /// The old folder's last component.
    public var folderName: String
    /// Where the old folder was, the home folder as `~`: shown to the person only.
    public var location: String
    /// Where the new folder is, the home folder as `~`, which titles the offer's row in Settings; nil when unknown. Shown
    /// to the person only.
    public var newLocation: String?

    /// The prompt's second line.
    public static var detail: String { NotificationStrings().offerDetail }

    /// The prompt: where the logins come from.
    public var prompt: String { NotificationStrings().offerPrompt(location: location) }

    public init(storeKey: String, candidateProfile: String, folderName: String, location: String, newLocation: String? = nil) {
        self.storeKey = storeKey
        self.candidateProfile = candidateProfile
        self.folderName = folderName
        self.location = location
        self.newLocation = newLocation
    }
}

/// A session's profile and whether it keeps saved logins (ofs-ml8.9): what the row's saved-logins item shows and sets. The
/// item writes the profile's `savedLogins` setting, which each new browser on the profile reads when it is created.
public struct SessionProfileLogins: Sendable, Equatable {
    /// The profile's identity (`ProfileIdentity.storeKey`), the key of its settings.
    public var storeKey: String
    /// The profile's name (`ResolvedProfile.name`), which the Profiles pane and `status --json` show.
    public var name: String
    /// The project folder a folder profile is named for, as its name has it without the id suffix (`site` of
    /// `site~3f9a2c1d5e6b`), which the item's tooltip names (ofs-1cv); nil for a profile a person named, whose tooltip names
    /// `name`.
    public var folder: String?
    /// Whether the profile's future browsers keep its saved logins (the setting is on, which is the default).
    public var keepsSavedLogins: Bool
    /// False while the stored settings cannot be used: the item is dimmed, since a write would replace the file.
    public var isEditable: Bool

    public init(storeKey: String, name: String, folder: String? = nil, keepsSavedLogins: Bool = true, isEditable: Bool = true) {
        self.storeKey = storeKey
        self.name = name
        self.folder = folder
        self.keepsSavedLogins = keepsSavedLogins
        self.isEditable = isEditable
    }
}

/// The person holds the session's page in its window (ofs-ml8.4, the human lease): since when, and how often the agent
/// tried to act on it since (each try refused as "human active"). The row says so: "You hold this page · the agent tried
/// 3 times".
public struct SessionHeldPage: Sendable, Equatable {
    public var since: Date
    /// The agent's actions refused while the person holds the page.
    public var agentTries: Int
    public var firstTry: Date?
    public var lastTry: Date?

    public init(since: Date, agentTries: Int = 0, firstTry: Date? = nil, lastTry: Date? = nil) {
        self.since = since
        self.agentTries = agentTries
        self.firstTry = firstTry
        self.lastTry = lastTry
    }
}

/// The facts of one session that the menu row is made from.
public struct SessionMenuFacts: Sendable, Equatable {
    public var claudeSessionID: String
    /// The name the agent gave the session (`navigate`'s `session_name`), nil while it has none.
    public var sessionName: String?
    public var projectFolder: String
    public var profile: String
    public var tabTitle: String?
    public var isDetached: Bool
    public var keepUntil: Date?
    public var callsWorking: Int
    public var callsWaitingForHuman: Int
    /// Whether the person has paused every session (ofs-ml8.13).
    public var isPaused: Bool
    /// Whether the session has a page the person could be shown (ofs-ml8.3): its browser exists and has a tab.
    public var canReveal: Bool
    /// Whether the person is looking at the session in a window now (ofs-ml8.3).
    public var isRevealed: Bool
    /// Whether the session is read-only (ofs-5uz.32): its pages' writes are refused until the person turns it off.
    public var isReadOnly: Bool
    /// The questions the session's calls wait on the person for (ofs-ml8.8), oldest first.
    public var approvals: [SessionApprovalRow]
    /// The session's profile and its saved-logins setting (ofs-ml8.9); nil when the session has no profile.
    public var profileLogins: SessionProfileLogins?
    /// What the person's reveal of the session is doing or why it failed (ofs-2wl); nil when there is nothing to say.
    public var revealNote: SessionRevealNote?
    /// A call of the session waiting for the person to take the page over (`request_human`); nil when none waits.
    public var handoff: SessionHandoffRow?
    /// The person holds the session's page in its window (ofs-ml8.4); nil when they do not.
    public var heldPage: SessionHeldPage?
    /// Whether the session has a browser loaded that Unload Now could take to idle tier 3 (ofs-3jg.10).
    public var canUnload: Bool

    public init(
        claudeSessionID: String, sessionName: String? = nil, projectFolder: String, profile: String, tabTitle: String? = nil,
        isDetached: Bool = false, keepUntil: Date? = nil, callsWorking: Int = 0, callsWaitingForHuman: Int = 0,
        isPaused: Bool = false, canReveal: Bool = false, isRevealed: Bool = false, isReadOnly: Bool = false,
        approvals: [SessionApprovalRow] = [], profileLogins: SessionProfileLogins? = nil,
        revealNote: SessionRevealNote? = nil, handoff: SessionHandoffRow? = nil, heldPage: SessionHeldPage? = nil,
        canUnload: Bool = false
    ) {
        self.canUnload = canUnload
        self.heldPage = heldPage
        self.revealNote = revealNote
        self.profileLogins = profileLogins
        self.isReadOnly = isReadOnly
        self.approvals = approvals
        self.isPaused = isPaused
        self.canReveal = canReveal
        self.isRevealed = isRevealed
        self.claudeSessionID = claudeSessionID
        self.sessionName = sessionName
        self.projectFolder = projectFolder
        self.profile = profile
        self.tabTitle = tabTitle
        self.isDetached = isDetached
        self.keepUntil = keepUntil
        self.callsWorking = callsWorking
        self.callsWaitingForHuman = callsWaitingForHuman
        self.handoff = handoff
    }
}

/// One session of the status menu: its title, the line beneath it, its state and what its submenu offers (ofs-l9d).
/// Choosing Show Session in its submenu shows the session's page to the person (ofs-ml8.3), when it has one.
public struct SessionMenuRow: Sendable, Equatable {
    /// How many characters of the Claude session id the tooltip shows.
    public static let shortIDLength = 6

    /// The session's name when the agent gave it one, else the project folder's name (ofs-4jv). The menu adds a short
    /// suffix, the start of the session id, only when two rows would read the same (`distinguished(_:)`); the profile's
    /// internal id (`name~hash`) is never part of it.
    public internal(set) var title: String
    /// The line `status --json` reports beneath the title: the tab title, "Read-only" first for a read-only session and
    /// "kept until" for a detached one, or a reveal's note. The menu itself shows `menuSubtitle`.
    public let subtitle: String?
    public let badge: SessionBadge
    /// `project folder · 6-character session id · profile`, the profile as a person reads it (a folder profile's name
    /// without its id suffix). Nil for a row made without it (tests).
    public let toolTip: String?
    /// The Claude session the row stands for, which choosing it shows; nil for a row made without one (tests).
    public let claudeSessionID: String?
    /// Whether choosing the row can show the session (ofs-ml8.3): it has a page. A row that cannot is dimmed.
    public let canReveal: Bool
    /// Whether the person is looking at the session in a reveal window now (ofs-ml8.3), whatever the badge says: `status`
    /// reports it (ofs-925).
    public let isRevealed: Bool
    /// Whether the session is read-only (ofs-5uz.32). The subtitle then starts with `readOnlyLabel`, and the row's submenu
    /// has the person's control to turn it off (`SessionMenuItems`).
    public let isReadOnly: Bool
    /// The session's project folder and its profile's name as a person reads it (`shownProfile`), for the question window
    /// (ofs-gft); nil for a row made without them.
    public let projectFolder: String?
    public let profile: String?

    /// The menu line's word for a read-only session.
    public static var readOnlyLabel: String { MenuStrings().readOnly }
    /// `status --json`'s subtitle's first words for a read-only session, in English.
    static let statusReadOnly = "Read-only" // l10n-ok: status --json, English on purpose

    /// The questions the session's calls wait on (ofs-ml8.8). A detached session shows none: no agent is there to take the
    /// answer, and its calls give up at their time limit. The open menu's swap drops the answered and ended ones from a
    /// copy to choose the next card (ofs-ly1).
    public internal(set) var approvals: [SessionApprovalRow]

    /// The session's profile and its saved-logins setting (ofs-ml8.9), which the row's submenu shows as an item.
    public let profileLogins: SessionProfileLogins?

    /// The reveal's note (ofs-2wl), which is the whole subtitle while it shows; nil otherwise.
    public let revealNote: SessionRevealNote?

    /// Whether the agent named the session: a named row's title is its name, and the menu never adds a suffix to it
    /// unless two named rows read the same.
    public let isNamed: Bool
    /// The newest tab's title, which the menu's subtitle carries after the state; nil with no tab.
    public let tabTitle: String?
    /// When a detached session ends unless extended, as text ("3:00 PM", or the date and time when not today).
    public let keptUntil: String?
    /// A call waiting for the person to take the page over; nil when none waits. A detached session has none.
    public internal(set) var handoff: SessionHandoffRow?
    /// The person holds the session's page in its window (ofs-ml8.4); nil when they do not. A detached session has none.
    public let heldPage: SessionHeldPage?
    /// Whether the row's submenu offers Unload Now, and whether it can be chosen now (ofs-3jg.10).
    public let unloadNow: SessionUnloadNow

    /// What VoiceOver reads for the row: its title and the line beneath it, uncut.
    public var accessibilityLabel: String { accessibilityLabel(MenuStrings()) }

    /// `accessibilityLabel` in the tables `strings` reads.
    func accessibilityLabel(_ strings: MenuStrings) -> String {
        guard let line = menuSubtitle(strings), !line.isEmpty else { return title }
        return title.isEmpty ? line : strings.rowLabel(title: title, line: line)
    }

    public init(title: String, subtitle: String?, badge: SessionBadge, toolTip: String? = nil, claudeSessionID: String? = nil,
                canReveal: Bool = false, isRevealed: Bool = false, isReadOnly: Bool = false, approvals: [SessionApprovalRow] = [],
                profileLogins: SessionProfileLogins? = nil, revealNote: SessionRevealNote? = nil,
                isNamed: Bool = true, tabTitle: String? = nil, keptUntil: String? = nil,
                handoff: SessionHandoffRow? = nil, heldPage: SessionHeldPage? = nil, projectFolder: String? = nil, profile: String? = nil,
                unloadNow: SessionUnloadNow = .hidden) {
        self.unloadNow = unloadNow
        self.projectFolder = projectFolder
        self.profile = profile
        self.heldPage = heldPage
        self.revealNote = revealNote
        self.profileLogins = profileLogins
        self.isReadOnly = isReadOnly
        self.approvals = approvals
        self.isRevealed = isRevealed
        self.title = title
        self.subtitle = subtitle
        self.badge = badge
        self.toolTip = toolTip
        self.claudeSessionID = claudeSessionID
        self.canReveal = canReveal
        self.isNamed = isNamed
        // A row made by hand says what it shows in `subtitle`; the menu's line carries it after the state.
        self.tabTitle = tabTitle ?? subtitle
        self.keptUntil = keptUntil
        self.handoff = handoff
    }

    /// Builds the row for a session as of `now`. `locale` and `timeZone` only shape the keep-until text.
    public init(
        _ facts: SessionMenuFacts, now: Date = Date(), locale: Locale = .current, timeZone: TimeZone = .current
    ) {
        let shortID = String(facts.claudeSessionID.prefix(Self.shortIDLength))
        let folder = facts.projectFolder.trimmingCharacters(in: .whitespacesAndNewlines)
        projectFolder = facts.projectFolder
        profile = Self.shownProfile(facts.profile)
        toolTip = [facts.projectFolder, shortID, Self.shownProfile(facts.profile)].joined(separator: " · ") // l10n-ok: names, no words
        if let name = facts.sessionName, !name.isEmpty {
            title = name
            isNamed = true
        } else {
            title = folder.isEmpty ? shortID : folder
            isNamed = false
        }
        badge = Self.badge(for: facts)
        claudeSessionID = facts.claudeSessionID
        // A shown session can always be brought forward again, whatever its page does meanwhile.
        canReveal = facts.canReveal || facts.isRevealed
        isRevealed = facts.isRevealed
        isReadOnly = facts.isReadOnly
        approvals = facts.isDetached ? [] : facts.approvals
        handoff = facts.isDetached ? nil : facts.handoff
        heldPage = facts.isDetached ? nil : facts.heldPage
        unloadNow = SessionUnloadNow.state(for: facts)
        profileLogins = facts.profileLogins
        tabTitle = facts.tabTitle.flatMap { $0.isEmpty ? nil : $0 }
        keptUntil = facts.isDetached
            ? facts.keepUntil.map { Self.keepUntilText($0, now: now, locale: locale, timeZone: timeZone) }
            : nil
        // `status --json`'s line, English on purpose; the menu's own line is `menuSubtitle`.
        let parts = [facts.isReadOnly ? Self.statusReadOnly : nil, facts.tabTitle, keptUntil.map { "kept until " + $0 }] // l10n-ok: status --json
            .compactMap { $0 }.filter { !$0.isEmpty }
        revealNote = facts.revealNote
        subtitle = facts.revealNote?.text ?? (parts.isEmpty ? nil : parts.joined(separator: " · ")) // l10n-ok: status --json
    }

    // MARK: What the menu shows

    /// The state words of the menu's line, in the person's language.
    public static var needsYouLabel: String { MenuStrings().needsYou }
    public static var actingLabel: String { MenuStrings().acting }
    public static var idleLabel: String { MenuStrings().idle }
    public static var pausedLabel: String { MenuStrings().paused }
    public static var shownLabel: String { MenuStrings().shown }
    /// A detached session's line in Recent Sessions.
    public static var endedLabel: String { MenuStrings().ended }
    /// What a handoff's line says after Needs you, and its card's question.
    public static var handoffPrompt: String { MenuStrings().handoffPrompt }

    /// Whether the row waits on the person: a question, a handoff or another call waiting for them. Waiting rows come
    /// first in the menu and never fold into More Sessions.
    public var isWaiting: Bool { badge == .needsYou }

    /// When the soonest of the row's waits gives up; nil when none says.
    public var dueDate: Date? {
        (approvals.compactMap(\.deadline) + [handoff?.deadline].compactMap { $0 }).min()
    }

    /// The line the menu shows beneath the title: "State · tab title", or "Needs you · <question>" for a waiting
    /// session, "Claude session ended · kept until <time>" for a detached one, a reveal's note, or, while the person holds
    /// the session's page and nothing waits on them, "You hold this page · the agent tried 3 times" (ofs-ml8.4). The state
    /// is also a word, never a color or an icon alone.
    public var menuSubtitle: String? { menuSubtitle(MenuStrings()) }

    /// `menuSubtitle` in the tables `strings` reads: its parts side by side through `MenuStrings.join`.
    func menuSubtitle(_ strings: MenuStrings) -> String? {
        if let revealNote { return revealNote.text(strings) }
        if badge == .detached { return keptUntil.map(strings.endedKeptUntil) ?? strings.ended }
        if badge != .needsYou, let heldPage { return strings.heldPage(agentTries: heldPage.agentTries) }
        var parts = [stateWord(strings)]
        var detail = tabTitle
        if badge == .needsYou {
            if let prompt = approvals.first?.prompt {
                detail = prompt
            } else if handoff != nil {
                detail = strings.handoffPrompt
            }
        }
        let bareReadOnly = badge != .needsYou && badge != .shown && badge != .paused && badge != .driving
        if isReadOnly, badge != .needsYou, !bareReadOnly { parts.append(strings.readOnly) }
        if let detail, !detail.isEmpty { parts.append(detail) }
        return strings.joined(parts)
    }

    /// The first word of the menu's line: the row's state ("Idle", "Acting", "Read-only" for an idle read-only row, "Claude
    /// session ended" for a detached one), which also describes its icon to VoiceOver.
    func stateWord(_ strings: MenuStrings) -> String {
        switch badge {
        case .needsYou: strings.needsYou
        case .shown: strings.shown
        case .paused: strings.paused
        case .driving: strings.acting
        case .detached: strings.ended
        default: isReadOnly ? strings.readOnly : strings.idle
        }
    }

    /// `profile` as a person reads it: a folder profile's name (`site~3f9a2c1d5e6b`) without its id suffix, since a
    /// person's own profile names never hold `~`; any other name as it is.
    public static func shownProfile(_ profile: String) -> String {
        guard let separator = profile.firstIndex(of: "~"), separator != profile.startIndex else { return profile }
        return String(profile[..<separator])
    }

    /// `rows` with a short suffix on the titles that would read the same (ofs-4jv): " · " and the start of the session
    /// id, as long as it takes to tell the rows apart (six characters at least). An unnamed row gets it before a named
    /// one: a name the agent chose keeps its words unless two named rows collide. Other rows are left as they are.
    public static func distinguished(_ rows: [SessionMenuRow]) -> [SessionMenuRow] {
        var result = rows
        let groups = Dictionary(grouping: rows.indices, by: { rows[$0].title })
        for (_, indices) in groups where indices.count > 1 {
            let named = indices.filter { rows[$0].isNamed }
            let marked = named.count > 1 ? indices : indices.filter { !rows[$0].isNamed }
            let ids = marked.compactMap { rows[$0].claudeSessionID }
            guard ids.count == marked.count else { continue }
            let longest = ids.map(\.count).max() ?? 0
            var length = min(shortIDLength, longest)
            while length < longest, Set(ids.map { $0.prefix(length) }).count < ids.count { length += 1 }
            for index in marked {
                guard let id = rows[index].claudeSessionID else { continue }
                result[index].title = rows[index].title + " · " + id.prefix(length) // l10n-ok: an id suffix, no words
            }
        }
        return result
    }

    /// A detached session is shown as detached whatever it last did; a call waiting for the human, or a question waiting
    /// for the person's answer (ofs-ml8.8), outranks everything else, because only it needs the person. A session the
    /// person is looking at says so next
    /// (ofs-ml8.3): its agent's actions are refused while it is shown, paused or not. While every session is paused an
    /// attached session says so, even with a call still finishing: no new action of its agent runs.
    private static func badge(for facts: SessionMenuFacts) -> SessionBadge {
        if facts.isDetached { return .detached }
        if facts.callsWaitingForHuman > 0 || !facts.approvals.isEmpty || facts.handoff != nil { return .needsYou }
        if facts.isRevealed { return .shown }
        if facts.isPaused { return .paused }
        return facts.callsWorking > 0 ? .driving : .idle
    }

    /// The time alone when it is today, else the date and time.
    private static func keepUntilText(_ date: Date, now: Date, locale: Locale, timeZone: TimeZone) -> String {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        let time = Date.FormatStyle(date: .omitted, time: .shortened, locale: locale, calendar: calendar, timeZone: timeZone)
        if calendar.isDate(date, inSameDayAs: now) { return date.formatted(time) }
        let dated = Date.FormatStyle(date: .abbreviated, time: .shortened, locale: locale, calendar: calendar, timeZone: timeZone)
        return date.formatted(dated)
    }
}
