import Foundation

/// What a session in the menubar list is doing, shown as the badge on its row.
///
/// Only the badges the registry can tell today are produced: `driving`, `idle`, `needsYou`, `detached`
/// and `paused` (ofs-ml8.13). `suspended` and `unloaded` need the engine's hosting state, `waitingForApproval`
/// needs the 1Password approval (ofs-ml8.7) and `optedOut` needs the opt-out action (ofs-ml8.9);
/// each later task supplies its own input and the row already knows its wording.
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

    public init(
        claudeSessionID: String, sessionName: String? = nil, projectFolder: String, profile: String, tabTitle: String? = nil,
        isDetached: Bool = false, keepUntil: Date? = nil, callsWorking: Int = 0, callsWaitingForHuman: Int = 0,
        isPaused: Bool = false
    ) {
        self.isPaused = isPaused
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
/// saying) beneath it, and the state badge.
public struct SessionMenuRow: Sendable, Equatable {
    /// How many characters of the Claude session id the label shows.
    public static let shortIDLength = 6

    /// The session's name when the agent gave it one (docs/decisions.md, "Session names"), else
    /// `project folder · 6-character session id · profile` (docs/decisions.md, host plumbing).
    public let title: String
    /// The tab title; for a detached session also when it is kept until. Nil when there is nothing to say.
    public let subtitle: String?
    public let badge: SessionBadge
    /// `project folder · 6-character session id · profile` for a named session, whose title no
    /// longer says them; nil for an unnamed one, whose title already does.
    public let toolTip: String?

    public init(title: String, subtitle: String?, badge: SessionBadge, toolTip: String? = nil) {
        self.title = title
        self.subtitle = subtitle
        self.badge = badge
        self.toolTip = toolTip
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
        let keptUntil = facts.isDetached
            ? facts.keepUntil.map { "kept until " + Self.keepUntilText($0, now: now, locale: locale, timeZone: timeZone) }
            : nil
        let parts = [facts.tabTitle, keptUntil].compactMap { $0 }.filter { !$0.isEmpty }
        subtitle = parts.isEmpty ? nil : parts.joined(separator: " · ")
    }

    /// A detached session is shown as detached whatever it last did; a call waiting for the human
    /// outranks everything else, because only it needs the person. While every session is paused an
    /// attached session says so, even with a call still finishing: no new action of its agent runs.
    private static func badge(for facts: SessionMenuFacts) -> SessionBadge {
        if facts.isDetached { return .detached }
        if facts.callsWaitingForHuman > 0 { return .needsYou }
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
