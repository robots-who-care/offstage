import Foundation

/// What a click on a notification brought to the front of the status menu (ofs-4hx, ofs-l9d): its session, and the
/// question it was about. The question is the menu's card while the focus holds; a session without one (a handoff)
/// makes its handoff the card.
public struct StatusMenuFocus: Sendable, Equatable {
    public var claudeSessionID: String?
    public var approvalID: Int?

    public init(claudeSessionID: String?, approvalID: Int? = nil) {
        self.claudeSessionID = claudeSessionID
        self.approvalID = approvalID
    }
}

/// Where each session row and wait goes in the status menu (ofs-l9d), decided apart from AppKit so the tests can read it:
///
/// - **The card.** At most one wait is a card under "Waiting for You": the clicked question (the focus), else the one due
///   soonest (the question whose calls give up first; questions before handoffs, then the oldest). Every other question
///   lives first in its own session row's submenu.
/// - **Sessions.** Attached sessions, the focus first, then the waiting ones by due time, then the rest in the order they
///   started. Past `maximumRows`, the rest go in a More Sessions submenu; a waiting row never folds.
/// - **Recent Sessions.** Detached sessions, whose Claude session ended, in one submenu.
///
/// Titles are `SessionMenuRow.distinguished`: two rows never read the same.
public struct StatusMenuLayout: Sendable, Equatable {
    /// How many session rows the menu shows before the rest fold into More Sessions.
    public static let maximumRows = 8

    /// The wait the card shows.
    public enum Card: Sendable, Equatable {
        case approval(SessionApprovalRow, row: SessionMenuRow)
        case handoff(SessionHandoffRow, row: SessionMenuRow)

        /// The session row the wait belongs to.
        public var row: SessionMenuRow {
            switch self {
            case .approval(_, let row), .handoff(_, let row): row
            }
        }

        /// The question's id, nil for a handoff.
        public var approvalID: Int? {
            if case .approval(let approval, _) = self { return approval.id }
            return nil
        }
    }

    /// The wait the card shows. An answer the person chose in the open menu swaps it for the next wait the menu holds
    /// (`StatusMenu`, ofs-ly1), or nil after the last.
    public internal(set) var card: Card?
    /// The attached sessions shown at the top level, in order.
    public let rows: [SessionMenuRow]
    /// The attached sessions in More Sessions, in order.
    public let foldedRows: [SessionMenuRow]
    /// The detached sessions, in the order given.
    public let recentRows: [SessionMenuRow]

    public init(rows given: [SessionMenuRow], focus: StatusMenuFocus? = nil) {
        let rows = SessionMenuRow.distinguished(given)
        let live = rows.filter { $0.badge != .detached }
        let ordered = Self.ordered(live, focus: focus?.claudeSessionID)
        card = Self.card(in: ordered, focus: focus)
        if ordered.count > Self.maximumRows {
            let waiting = ordered.filter(\.isWaiting).count
            var room = max(Self.maximumRows - waiting, 0)
            var shown: [SessionMenuRow] = []
            var folded: [SessionMenuRow] = []
            for row in ordered {
                if row.isWaiting {
                    shown.append(row)
                } else if room > 0 {
                    shown.append(row)
                    room -= 1
                } else {
                    folded.append(row)
                }
            }
            self.rows = shown
            foldedRows = folded
        } else {
            self.rows = ordered
            foldedRows = []
        }
        recentRows = rows.filter { $0.badge == .detached }
    }

    /// Every row in the menu's order: the top level, More Sessions, then Recent Sessions.
    public var allRows: [SessionMenuRow] { rows + foldedRows + recentRows }

    /// How many attached sessions wait on a decision: a question or a handoff (ofs-ly1). The Waiting for You header shows it.
    public var waitingSessions: Int {
        (rows + foldedRows).filter { !$0.approvals.isEmpty || $0.handoff != nil }.count
    }

    public static func == (lhs: StatusMenuLayout, rhs: StatusMenuLayout) -> Bool {
        lhs.card == rhs.card && lhs.rows == rhs.rows && lhs.foldedRows == rhs.foldedRows && lhs.recentRows == rhs.recentRows
    }

    /// The focus first, then the waiting rows by due time (those with none after, in their order), then the rest in
    /// their order.
    static func ordered(_ rows: [SessionMenuRow], focus: String?) -> [SessionMenuRow] {
        let ranked = rows.enumerated().map { index, row -> (rank: Int, due: Date, index: Int, row: SessionMenuRow) in
            let rank = focus != nil && row.claudeSessionID == focus ? 0 : (row.isWaiting ? 1 : 2)
            return (rank, rank == 1 ? (row.dueDate ?? .distantFuture) : .distantFuture, index, row)
        }
        return ranked.sorted { ($0.rank, $0.due, $0.index) < ($1.rank, $1.due, $1.index) }.map(\.row)
    }

    /// The clicked question, or the focus session's handoff, else the wait due soonest.
    static func card(in rows: [SessionMenuRow], focus: StatusMenuFocus?) -> Card? {
        if let id = focus?.approvalID {
            for row in rows {
                if let approval = row.approvals.first(where: { $0.id == id }) { return .approval(approval, row: row) }
            }
        }
        if let session = focus?.claudeSessionID, focus?.approvalID == nil,
           let row = rows.first(where: { $0.claudeSessionID == session }), let handoff = row.handoff {
            return .handoff(handoff, row: row)
        }
        var best: (due: Date, kind: Int, order: Int, card: Card)?
        for (index, row) in rows.enumerated() {
            for approval in row.approvals {
                let candidate = (approval.deadline ?? .distantFuture, 0, approval.id, Card.approval(approval, row: row))
                if best == nil || (candidate.0, candidate.1, candidate.2) < (best!.due, best!.kind, best!.order) { best = candidate }
            }
            if let handoff = row.handoff {
                let candidate = (handoff.deadline ?? .distantFuture, 1, index, Card.handoff(handoff, row: row))
                if best == nil || (candidate.0, candidate.1, candidate.2) < (best!.due, best!.kind, best!.order) { best = candidate }
            }
        }
        return best?.card
    }
}

/// How the status menu cuts and shortens what it shows (ofs-l9d): the menu has a set width, and a standard item widens
/// the menu rather than cutting its title, so titles, subtitles and paths are cut here, in the middle, with the full
/// text in the item's tooltip. Questions, their details and the frame line are never cut.
enum MenuText {
    /// The most characters of a row's title, of its subtitle, and of a path, at the menu's width of 400 points.
    static let titleBudget = 44
    static let subtitleBudget = 56
    static let pathBudget = 30

    /// `text` cut in the middle to at most `limit` characters, the cut marked with an ellipsis; unchanged when it fits.
    static func middleCut(_ text: String, limit: Int) -> String {
        guard text.count > limit, limit > 2 else { return text }
        let kept = limit - 1
        return String(text.prefix((kept + 1) / 2)) + "\u{2026}" + String(text.suffix(kept / 2))
    }

    /// `path` with the home folder as `~`, when it is inside it (compared without case, as the volume may).
    static func homeRelative(_ path: String, home: String?) -> String {
        guard let home, !home.isEmpty, home != "/" else { return path }
        let folded = { (text: String) in text.folding(options: [.caseInsensitive], locale: nil).precomposedStringWithCanonicalMapping }
        let pathFolded = folded(path), homeFolded = folded(home)
        if pathFolded == homeFolded { return "~" }
        guard pathFolded.hasPrefix(homeFolded + "/"), path.count > home.count else { return path }
        return "~" + path.dropFirst(home.count)
    }

    /// A path for a menu line: the home folder as `~` and, past `limit` characters, the middle folders as one ellipsis
    /// (`~/…/old-location/site`), keeping the first part and the last two; cut in the middle if that is still too long.
    static func shortPath(_ path: String, home: String? = nil, limit: Int = pathBudget) -> String {
        let relative = homeRelative(path, home: home)
        guard relative.count > limit else { return relative }
        var parts = relative.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
        if parts.count > 4 || (parts.count > 3 && parts.first != "") {
            let first = parts.first == "" ? ["", parts[1]] : [parts[0]]
            parts = first + ["\u{2026}"] + parts.suffix(2)
        }
        return middleCut(parts.joined(separator: "/"), limit: limit)
    }

    /// The path of a folder profile's store key (`folder:<path>`), nil for any other key.
    static func folderPath(ofStoreKey key: String) -> String? {
        guard key.hasPrefix("folder:") else { return nil }
        let path = String(key.dropFirst("folder:".count))
        return path.isEmpty ? nil : path
    }

    /// A time of day as the menu shows it ("9:59 AM"), in `locale` and `timeZone`.
    static func time(_ date: Date, locale: Locale, timeZone: TimeZone) -> String {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        return date.formatted(Date.FormatStyle(date: .omitted, time: .shortened, locale: locale, calendar: calendar, timeZone: timeZone))
    }
}
