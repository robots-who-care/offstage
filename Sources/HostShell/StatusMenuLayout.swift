import AppKit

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

/// How the status menu cuts and shortens what it shows (ofs-l9d, ofs-3e4): the menu keeps one width, 400 points, and a
/// standard item widens the menu rather than cutting its title, so titles, subtitles and paths are cut here, in the
/// middle, measured in points in the menu's fonts (`fitted`), with the full text in the item's VoiceOver label (and its
/// tooltip where the item may carry one). A question, its detail and the frame line are never cut where a standard item
/// shows them: their lines are broken at word boundaries to fit the width instead (`wrapped`).
enum MenuText {
    /// The most characters of a row's title, of its subtitle, and of a path: an upper bound; the measured width decides.
    static let titleBudget = 44
    static let subtitleBudget = 56
    static let pathBudget = 30

    /// The room, in points, a standard item of the 400-point menu gives its text before AppKit widens the menu (a title)
    /// or wraps it onto a second line (a subtitle), less a margin: measured on macOS 27.3, where a title widens the menu
    /// past about 366 points and a subtitle wraps past about 283 points. Once any item of the menu has a submenu (a session's
    /// row), every title has about 335 points beside the arrows' column, a view item's title included (AppKit measures it
    /// though the view draws the item), so the top level's titles keep to `submenuTitleWidth`. The item's image and the
    /// state column do not change them.
    static let titleWidth: CGFloat = 358
    static let submenuTitleWidth: CGFloat = 326
    static let subtitleWidth: CGFloat = 274
    /// The fonts AppKit draws a standard item's title and subtitle in.
    static var titleFont: NSFont { .menuFont(ofSize: 0) }
    static var subtitleFont: NSFont { .menuFont(ofSize: NSFont.smallSystemFontSize) }

    /// How wide `text` is in `font`, in points, rounded up.
    static func width(_ text: String, font: NSFont) -> CGFloat {
        ceil(NSAttributedString(string: text, attributes: [.font: font]).size().width)
    }

    /// Where a cut goes: the middle of a title or a path, or the end of a question's last line.
    enum Cut {
        case middle, end
    }

    /// `text` cut (with an ellipsis where the cut is) so that it has at most `limit` characters and fits in `width` points
    /// when drawn in `font`; unchanged when it fits.
    static func fitted(_ text: String, font: NSFont, width: CGFloat, limit: Int? = nil, cut: Cut = .middle) -> String {
        fitted(text, limit: limit, cut: cut) { self.width($0, font: font) <= width }
    }

    /// `text` cut as `fitted` cuts it, to the longest form `fits` accepts (at least its first and last character around the
    /// ellipsis).
    static func fitted(_ text: String, limit: Int? = nil, cut: Cut = .middle, fits: (String) -> Bool) -> String {
        let shortened = { (count: Int) in cut == .middle ? middleCut(text, limit: count) : endCut(text, limit: count) }
        let capped = limit.map(shortened) ?? text
        guard !fits(capped) else { return capped }
        // The longest cut that fits: the width grows with the characters kept, so a binary search finds it.
        var low = 3, high = min(limit ?? text.count, text.count) - 1
        var best = shortened(3)
        while low <= high {
            let middle = (low + high) / 2
            let candidate = shortened(middle)
            if fits(candidate) {
                best = candidate
                low = middle + 1
            } else {
                high = middle - 1
            }
        }
        return best
    }

    /// `text` cut at the end to at most `limit` characters, the cut marked with an ellipsis; unchanged when it fits.
    static func endCut(_ text: String, limit: Int) -> String {
        guard text.count > limit, limit > 1 else { return text }
        return String(text.prefix(limit - 1)).trimmingCharacters(in: .whitespaces) + "\u{2026}"
    }

    /// `text` with its lines broken at spaces so that each fits in `width` points in `font` (a word longer than a line is
    /// broken where it reaches the edge). A line break already in the text stays. Nothing is left out.
    static func wrapped(_ text: String, font: NSFont, width: CGFloat) -> String {
        var lines: [String] = []
        for paragraph in text.components(separatedBy: "\n") {
            var line = ""
            for word in paragraph.split(separator: " ", omittingEmptySubsequences: false).map(String.init) { // l10n-ok: words split at spaces
                let candidate = line.isEmpty ? word : line + " " + word // l10n-ok: a space between words
                if self.width(candidate, font: font) <= width {
                    line = candidate
                    continue
                }
                if !line.isEmpty { lines.append(line) }
                line = ""
                // A word wider than a line goes in pieces, each as long as fits.
                var rest = Substring(word)
                while self.width(String(rest), font: font) > width, rest.count > 1 {
                    var count = rest.count - 1
                    while count > 1, self.width(String(rest.prefix(count)), font: font) > width { count -= 1 }
                    lines.append(String(rest.prefix(count)))
                    rest = rest.dropFirst(count)
                }
                line = String(rest)
            }
            lines.append(line)
        }
        return lines.joined(separator: "\n")
    }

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
