import AppKit
import Foundation

/// A page of the revealed session, as the session window's Tabs list shows it (ofs-0rs). The app describes the session's
/// tabs; a page in this window (the shown tab and its popups, all on the lent stage) names its view, so the window can bring
/// it to the front itself, a reorder inside the person's window.
public struct RevealTab: Sendable, Equatable {
    /// The engine's tab id, which `RevealRequest.showTab` takes.
    public var id: String
    public var title: String?
    /// The address of the tab's document: the last one that committed, never one a navigation is still loading.
    public var url: URL?
    /// The tab whose page opened this one (a popup); nil for a tab the agent opened.
    public var openedBy: String?
    /// The tab's view (`ObjectIdentifier` of its web view): a page in this window when the view is on the stage.
    public var viewID: ObjectIdentifier?

    public init(id: String, title: String?, url: URL?, openedBy: String? = nil, viewID: ObjectIdentifier? = nil) {
        self.id = id
        self.title = title
        self.url = url
        self.openedBy = openedBy
        self.viewID = viewID
    }
}

/// A handoff the agent asked for (`request_human`): what it needs in its own words and when it stops waiting.
public struct RevealHandoff: Sendable, Equatable {
    public var reason: String?
    public var deadline: Date?

    public init(reason: String? = nil, deadline: Date? = nil) {
        self.reason = reason
        self.deadline = deadline
    }
}

/// What the window can say about a read-only session beyond that it is read-only.
public struct RevealReadOnlyFacts: Sendable, Equatable {
    public enum TurnedOnBy: Sendable, Equatable {
        case agent
        case person
    }

    /// Who turned it on; nil when unknown.
    public var turnedOnBy: TurnedOnBy?
    /// Writes of the session's pages that read-only stopped during this reveal (a form's POST, a fetch's PUT).
    public var stoppedWrites: Int

    public init(turnedOnBy: TurnedOnBy? = nil, stoppedWrites: Int = 0) {
        self.turnedOnBy = turnedOnBy
        self.stoppedWrites = stoppedWrites
    }
}

/// The agent's actions held while the person holds its page: since when, and how often it tried to act.
public struct RevealHeldFacts: Sendable, Equatable {
    public var since: Date
    public var attempts: Int
    public var lastAttempt: Date?

    public init(since: Date, attempts: Int = 0, lastAttempt: Date? = nil) {
        self.since = since
        self.attempts = attempts
        self.lastAttempt = lastAttempt
    }
}

/// One thing that waits on the person in the session window, in the order the window shows them: the questions first,
/// with the note an Allow leaves in a question's place, then the handoff, a dialog held for the agent, read-only and the
/// held note.
enum RevealItem: Equatable {
    case question(SessionApprovalRow)
    case allowed(RevealAllowedNote)
    case handoff(RevealHandoff, endedAt: Date?)
    case pausedDialog(String)
    case readOnly(RevealReadOnlyFacts?)
    case held(RevealHeldFacts)

    /// Stable across updates: a card keeps its view, its answer guard and its announcement by it.
    var key: String {
        switch self {
        case .question(let row): "question.\(row.id)" // l10n-ok: an identifier
        case .allowed(let note): "allowed.\(note.approvalID)" // l10n-ok: an identifier
        case .handoff: "handoff" // l10n-ok: an identifier
        case .pausedDialog: "dialog" // l10n-ok: an identifier
        case .readOnly: "readOnly" // l10n-ok: an identifier
        case .held: "held" // l10n-ok: an identifier
        }
    }

    var isQuestion: Bool {
        if case .question = self { true } else { false }
    }

    /// True for what asks the person to act now (a question or a handoff still waiting): its arrival opens the sidebar.
    var asksThePerson: Bool {
        switch self {
        case .question: true
        case .handoff(_, let endedAt): endedAt == nil
        default: false
        }
    }
}

/// The note an Allow leaves where its question was ("Allowed. The agent signs in after you hand the page back.").
struct RevealAllowedNote: Equatable {
    var approvalID: Int
    var at: Date
    /// A login's Allow (the question offers no Allow Once): the agent's sign-in runs once the page is handed back. Other
    /// allows (a passkey the page asked for) take effect at once.
    var signsInAfterHandBack: Bool
}

/// The two ways the window lays out what waits on the person and the session's facts (ofs-0rs): a trailing sidebar when
/// there is room for it beside a page at least 560 points wide, else a bar under the toolbar with Tabs and Session in the
/// toolbar. One model, two presenters.
enum RevealLayoutMode: Equatable {
    case sidebar
    case toolbar
}

enum RevealLayoutPolicy {
    /// The narrowest the page may be beside the sidebar.
    static let pageMinimum: CGFloat = 560
    static let sidebarMinimum: CGFloat = 280
    static let sidebarMaximum: CGFloat = 360
    /// The narrowest content the sidebar shows in: its least width beside the page's.
    static let threshold: CGFloat = pageMinimum + sidebarMinimum
    /// Below this content width the bar puts its answers under its text.
    static let barStackedBelow: CGFloat = 600
    /// How long after a click in the page the sidebar waits before it opens by itself.
    static let clickQuiet: TimeInterval = 0.5

    /// `width` clamped to the sidebar's range.
    static func sidebarWidth(_ width: CGFloat?) -> CGFloat {
        min(max(width ?? sidebarMinimum, sidebarMinimum), sidebarMaximum)
    }

    /// Whether a sidebar `sidebarWidth` wide fits beside the page in content `width` wide.
    static func fits(contentWidth width: CGFloat, sidebarWidth: CGFloat) -> Bool {
        width >= max(threshold, pageMinimum + self.sidebarWidth(sidebarWidth))
    }

    /// The layout for content `width` wide: the sidebar when the person wants it and it fits.
    static func mode(contentWidth width: CGFloat, sidebarWidth: CGFloat, wanted: Bool) -> RevealLayoutMode {
        wanted && fits(contentWidth: width, sidebarWidth: sidebarWidth) ? .sidebar : .toolbar
    }
}

/// What the window shows now, worked out from the request, the session's menu row and what the person did in the window
/// (ofs-0rs). The presenters only draw it.
@MainActor
final class RevealModel {
    let request: RevealRequest
    private let now: @MainActor () -> Date
    /// The session's menu row at the last refresh; nil before the first, or when the menu does not list the session.
    private(set) var row: SessionMenuRow?
    /// The handoff the window shows: the request's at opening, then the row's each time it carries one, so a handoff that
    /// begins while the window is open shows too. Kept once the row drops it, so its card can say it ended.
    private(set) var handoff: RevealHandoff?
    /// Whether the row has carried a handoff during this reveal: a handoff that leaves it has ended.
    private var rowHadHandoff = false
    /// Whether the last row the menu listed carried a handoff: one it carries again after none is a new handoff.
    private var lastRowHadHandoff = false
    private(set) var handoffEndedAt: Date?
    /// Questions answered in this window: gone from it at once, before the row catches up.
    private var answered: Set<Int> = []
    private(set) var allowedNotes: [RevealAllowedNote] = []
    /// The questions' places, in the order they were first seen: an Allow's note stays in its question's place, so the
    /// cards after it do not move up under the pointer that answered.
    private var slots: [Int] = []
    /// Notes the person hid with ×.
    private var hidden: Set<String> = []
    /// The held note was hidden at this many attempts; it shows again on the next one.
    private var heldHiddenAt: Int?

    init(request: RevealRequest, now: @escaping @MainActor () -> Date) {
        self.request = request
        self.now = now
        handoff = request.handoff
    }

    /// The session's row changed (the shell's refresh).
    func update(row: SessionMenuRow?) {
        self.row = row
        if let carried = row?.handoff {
            // A handoff after the last one ended is a new one: its card asks again, even where the person hid the ended one.
            if !lastRowHadHandoff, handoffEndedAt != nil {
                handoffEndedAt = nil
                hidden.remove("handoff") // l10n-ok: an identifier
            }
            // A row without the handoff's words (a call counted before or after its wait carries them) keeps those shown.
            if carried != SessionHandoffRow() || handoff == nil {
                handoff = RevealHandoff(reason: carried.reason, deadline: carried.deadline)
            }
            rowHadHandoff = true
        }
        guard let row else { return }
        lastRowHadHandoff = row.handoff != nil
        answered.formIntersection(row.approvals.map(\.id))
        for approval in row.approvals where !slots.contains(approval.id) { slots.append(approval.id) }
    }

    /// The session's title as its menu row says it now, else as the request said.
    var sessionTitle: String { row?.title ?? request.title }

    var isReadOnly: Bool { row?.isReadOnly ?? (request.readOnlyFacts?() != nil) }

    /// What waits on the person now, in the window's order.
    func items() -> [RevealItem] {
        let date = now()
        var items: [RevealItem] = []
        var questions: [Int: SessionApprovalRow] = [:]
        for question in row?.approvals ?? [] where !answered.contains(question.id) { questions[question.id] = question }
        var notes: [Int: RevealAllowedNote] = [:]
        for note in allowedNotes where !hidden.contains("allowed.\(note.approvalID)") { notes[note.approvalID] = note } // l10n-ok: an identifier
        // The questions in the order they came, each Allow's note in its question's place.
        for id in slots {
            if let question = questions[id] {
                items.append(.question(question))
            } else if let note = notes[id] {
                items.append(.allowed(note))
            }
        }
        if let handoff {
            let ended = handoffEnded(handoff, at: date)
            if ended == nil || !hidden.contains("handoff") { items.append(.handoff(handoff, endedAt: ended)) } // l10n-ok: an identifier
        }
        if let dialog = request.heldDialog?(), !dialog.isEmpty { items.append(.pausedDialog(dialog)) }
        if isReadOnly { items.append(.readOnly(request.readOnlyFacts?())) }
        if let held = request.heldFacts?(), held.attempts > 0, held.attempts > (heldHiddenAt ?? 0) { items.append(.held(held)) }
        return items
    }

    /// When the handoff's wait ended: its deadline passed, or the row that carried it no longer does. Remembered once seen.
    private func handoffEnded(_ handoff: RevealHandoff, at date: Date) -> Date? {
        if let handoffEndedAt { return handoffEndedAt }
        if let deadline = handoff.deadline, date >= deadline {
            handoffEndedAt = deadline
        } else if rowHadHandoff, let row, row.handoff == nil {
            handoffEndedAt = date
        }
        return handoffEndedAt
    }

    /// Whether Hand Back shows in a card (a handoff's, not hidden), so the toolbar's goes.
    func handBackIsInACard(_ items: [RevealItem]) -> Bool {
        items.contains { if case .handoff = $0 { true } else { false } }
    }

    /// The person answered question `id` with `choice` in this window: the question goes, an Allow leaves its note, and
    /// the app is told (`RevealRequest.answer`).
    func answer(_ question: SessionApprovalRow, with choice: SessionApprovalRow.Choice) {
        guard !answered.contains(question.id) else { return }
        answered.insert(question.id)
        if choice != .deny {
            allowedNotes.append(RevealAllowedNote(approvalID: question.id, at: now(),
                                                  signsInAfterHandBack: !question.choices.contains(.allowOnce)))
        }
        request.answer?(question.id, choice)
    }

    /// The person hid a note with ×: an Allow's note, the ended handoff (Hand Back goes back to the toolbar), or the held
    /// note until the agent tries to act again.
    func hide(_ item: RevealItem) {
        switch item {
        case .held(let facts): heldHiddenAt = facts.attempts
        default: hidden.insert(item.key)
        }
    }

    // MARK: Tabs

    /// One row of the Tabs list.
    struct TabRow: Equatable {
        var id: String
        var title: String
        /// The host as shown (Unicode unless it mixes alphabets); nil without one.
        var host: String?
        /// The registrable domain, for the row's letter tile.
        var site: String?
        var isShown: Bool
        /// A page in this window: choosing it is a reorder the window does itself.
        var isInWindow: Bool
        /// Whether choosing it does something: a page in this window, or any tab when the app can show it here.
        var isChoosable: Bool
        var viewID: ObjectIdentifier?
    }

    /// The Tabs list: the app's tabs, or, when it gives none, the pages on the stage. `frontViewID` is the view in front.
    func tabRows(stagePages: [(view: ObjectIdentifier, title: String?, url: URL?)], frontViewID: ObjectIdentifier?,
                 untitled: String) -> [TabRow] {
        let tabs = request.tabs?() ?? []
        let source: [RevealTab] = tabs.isEmpty
            ? stagePages.enumerated().map { RevealTab(id: "stage.\($0.offset)", title: $0.element.title, url: $0.element.url, viewID: $0.element.view) } // l10n-ok: an identifier
            : tabs
        let canShowOthers = request.showTab != nil
        let onStage = Set(stagePages.map(\.view))
        return source.map { tab in
            let parts = tab.url.flatMap { RevealOrigin.hostParts(of: $0, suffixes: .bundled) }
            let host = parts.map { ($0.labels + [$0.site]).joined(separator: ".") }
            let title = tab.title.flatMap { $0.isEmpty ? nil : $0 } ?? host ?? untitled
            let inWindow = tab.viewID.map(onStage.contains) ?? false
            return TabRow(id: tab.id, title: title, host: host, site: parts?.site, isShown: tab.viewID != nil && tab.viewID == frontViewID,
                          isInWindow: inWindow, isChoosable: inWindow || canShowOthers, viewID: tab.viewID)
        }
    }
}
