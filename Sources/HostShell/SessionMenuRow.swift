import Foundation

/// What a session in the menubar list is doing, shown as the badge on its row.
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
    case needsYou = "needs you"
    case waitingForApproval = "waiting for approval"
    case optedOut = "opted out"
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

    /// The reason for a reveal that gave up waiting for a running call.
    public static let stepStillRunningReason = "the agent's step is still running"

    /// The words the row shows and VoiceOver reads.
    public var text: String {
        switch self {
        case .waitingForStep: "Waiting for the agent's current step…"
        case .couldNotShow(let reason): "Could not show: \(reason)"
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

        /// The menu item's title.
        public var title: String {
            switch self {
            case .allowOnce: "Allow Once"
            case .allowForSession: "Allow for This Session"
            case .deny: "Deny"
            }
        }

        /// The menu item's tooltip: what choosing it does.
        public var toolTip: String {
            switch self {
            case .allowOnce: "Allow this request only. Offstage asks again the next time."
            case .allowForSession: "Allow this, and the same request again until this Claude session ends."
            case .deny: "Refuse. The agent's call fails and nothing is done."
            }
        }
    }

    /// Where the person chose an answer: an item under the question in the status menu, or an action in the Options of
    /// the question's system notification (ofs-ab4). The app's record of the answer names it.
    public enum AnswerSource: Sendable, Equatable {
        case statusMenu
        case notification

        /// How the record of the answer names it: "the status menu", "a notification".
        public var phrase: String {
            switch self {
            case .statusMenu: "the status menu"
            case .notification: "a notification"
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

    public init(id: Int, prompt: String, detail: String? = nil, choices: [Choice] = [.allowForSession, .deny]) {
        self.id = id
        self.prompt = prompt
        self.detail = detail
        self.choices = choices
    }
}

/// An offer of a moved folder's saved logins (ofs-bkw), shown beneath the row of a session on the new folder's profile: the
/// old folder's location as the prompt ("Saved logins from ~/code/site"), then Carry Over and Not Now. Only the person sees
/// the location: `status --json` reports the folder's last component and its profile's name. Nothing waits on the answer,
/// so the row's badge does not change.
public struct SessionLoginOfferRow: Sendable, Equatable {
    /// An answer the person can choose, as a menu item.
    public enum Choice: String, Sendable, Equatable, CaseIterable {
        case carryOver = "carry_over"
        case notNow = "not_now"

        /// The menu item's title.
        public var title: String {
            switch self {
            case .carryOver: "Carry Over"
            case .notNow: "Not Now"
            }
        }

        /// The menu item's tooltip: what choosing it does.
        public func toolTip(location: String) -> String {
            switch self {
            case .carryOver:
                "This folder's profile takes over the saved logins of \(location), which is no longer there. Browsers open on "
                    + "either profile are closed, and the next one opens with those logins."
            case .notNow:
                "Keep this folder's profile as it is. Offstage won't offer the saved logins of \(location) to this folder again."
            }
        }
    }

    /// The new folder's profile identity (`storeKey`), which the answer names.
    public var storeKey: String
    /// The old folder's profile name (`site~3f9a2c1d5e6b`), which the answer names.
    public var candidateProfile: String
    /// The old folder's last component.
    public var folderName: String
    /// Where the old folder was, the home folder as `~`: shown to the person only.
    public var location: String

    /// The prompt's second line.
    public static let detail = "That folder is gone. Use its saved logins in this folder?"

    /// The prompt: where the logins come from.
    public var prompt: String { "Saved logins from \(location)" }

    public init(storeKey: String, candidateProfile: String, folderName: String, location: String) {
        self.storeKey = storeKey
        self.candidateProfile = candidateProfile
        self.folderName = folderName
        self.location = location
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
    /// The offers of a moved folder's saved logins shown under the row (ofs-bkw), one per candidate folder.
    public var loginOffers: [SessionLoginOfferRow]

    public init(
        claudeSessionID: String, sessionName: String? = nil, projectFolder: String, profile: String, tabTitle: String? = nil,
        isDetached: Bool = false, keepUntil: Date? = nil, callsWorking: Int = 0, callsWaitingForHuman: Int = 0,
        isPaused: Bool = false, canReveal: Bool = false, isRevealed: Bool = false, isReadOnly: Bool = false,
        approvals: [SessionApprovalRow] = [], profileLogins: SessionProfileLogins? = nil,
        revealNote: SessionRevealNote? = nil, loginOffers: [SessionLoginOfferRow] = []
    ) {
        self.loginOffers = loginOffers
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
    }
}

/// One line of the menubar's session list: the label, the tab title (or what else is worth
/// saying) beneath it, and the state badge. Choosing the row shows the session's page to the person (ofs-ml8.3), when it
/// has one.
public struct SessionMenuRow: Sendable, Equatable {
    /// How many characters of the Claude session id the label shows.
    public static let shortIDLength = 6

    /// The session's name when the agent gave it one, else
    /// `project folder · 6-character session id · profile`.
    public let title: String
    /// The tab title; for a detached session also when it is kept until. Nil when there is nothing to say.
    public let subtitle: String?
    public let badge: SessionBadge
    /// `project folder · 6-character session id · profile` for a named session, whose title no
    /// longer says them; nil for an unnamed one, whose title already does.
    public let toolTip: String?
    /// The Claude session the row stands for, which choosing it shows; nil for a row made without one (tests).
    public let claudeSessionID: String?
    /// Whether choosing the row can show the session (ofs-ml8.3): it has a page. A row that cannot is dimmed.
    public let canReveal: Bool
    /// Whether the person is looking at the session in a reveal window now (ofs-ml8.3), whatever the badge says: `status`
    /// reports it (ofs-925).
    public let isRevealed: Bool
    /// Whether the session is read-only (ofs-5uz.32). The subtitle then starts with `readOnlyLabel`, and the menu puts the
    /// person's control to turn it off under the row (`SessionMenuItems`).
    public let isReadOnly: Bool

    /// The subtitle's first words for a read-only session.
    public static let readOnlyLabel = "Read-only"

    /// The questions shown beneath the row, each with its answers (ofs-ml8.8). A detached session shows none: no agent is
    /// there to take the answer, and its calls give up at their time limit.
    public let approvals: [SessionApprovalRow]

    /// The session's profile and its saved-logins setting (ofs-ml8.9), which the menu shows as an item under the row.
    public let profileLogins: SessionProfileLogins?

    /// The reveal's note (ofs-2wl), which is the whole subtitle while it shows; nil otherwise.
    public let revealNote: SessionRevealNote?

    /// The offers of a moved folder's saved logins shown beneath the row (ofs-bkw), each with Carry Over and Not Now.
    public let loginOffers: [SessionLoginOfferRow]

    /// What VoiceOver reads for the row: title, subtitle and badge, so a note's words are read with the row.
    public var accessibilityLabel: String {
        [title, subtitle, badge.rawValue].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: ", ")
    }

    public init(title: String, subtitle: String?, badge: SessionBadge, toolTip: String? = nil, claudeSessionID: String? = nil,
                canReveal: Bool = false, isRevealed: Bool = false, isReadOnly: Bool = false, approvals: [SessionApprovalRow] = [],
                profileLogins: SessionProfileLogins? = nil, revealNote: SessionRevealNote? = nil,
                loginOffers: [SessionLoginOfferRow] = []) {
        self.loginOffers = loginOffers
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
    }

    /// Builds the row for a session as of `now`. `locale` and `timeZone` only shape the keep-until text.
    public init(
        _ facts: SessionMenuFacts, now: Date = Date(), locale: Locale = .current, timeZone: TimeZone = .current
    ) {
        let shortID = String(facts.claudeSessionID.prefix(Self.shortIDLength))
        let label = [facts.projectFolder, shortID, facts.profile].joined(separator: " · ")
        if let name = facts.sessionName, !name.isEmpty {
            title = name
            toolTip = label
        } else {
            title = label
            toolTip = nil
        }
        badge = Self.badge(for: facts)
        claudeSessionID = facts.claudeSessionID
        // A shown session can always be brought forward again, whatever its page does meanwhile.
        canReveal = facts.canReveal || facts.isRevealed
        isRevealed = facts.isRevealed
        isReadOnly = facts.isReadOnly
        approvals = facts.isDetached ? [] : facts.approvals
        profileLogins = facts.profileLogins
        loginOffers = facts.loginOffers
        let keptUntil = facts.isDetached
            ? facts.keepUntil.map { "kept until " + Self.keepUntilText($0, now: now, locale: locale, timeZone: timeZone) }
            : nil
        let parts = [facts.isReadOnly ? Self.readOnlyLabel : nil, facts.tabTitle, keptUntil].compactMap { $0 }.filter { !$0.isEmpty }
        revealNote = facts.revealNote
        subtitle = facts.revealNote?.text ?? (parts.isEmpty ? nil : parts.joined(separator: " · "))
    }

    /// A detached session is shown as detached whatever it last did; a call waiting for the human, or a question waiting
    /// for the person's answer (ofs-ml8.8), outranks everything else, because only it needs the person. A session the
    /// person is looking at says so next
    /// (ofs-ml8.3): its agent's actions are refused while it is shown, paused or not. While every session is paused an
    /// attached session says so, even with a call still finishing: no new action of its agent runs.
    private static func badge(for facts: SessionMenuFacts) -> SessionBadge {
        if facts.isDetached { return .detached }
        if facts.callsWaitingForHuman > 0 || !facts.approvals.isEmpty { return .needsYou }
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
