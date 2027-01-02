import AppKit

/// What the General pane's passkeys group shows and changes (ofs-0y0.19): the passkeys Offstage keeps for the agent, by
/// site and profile. The app supplies it (`SettingsPasskeysSource`): the passkeys live in the Keychain through the
/// credentials layer, which the shell does not import.
public enum SettingsPasskeys {
    /// One site's passkeys in one profile.
    public struct Site: Equatable, Sendable {
        /// The site (its relying party ID), as the passkeys are scoped to it.
        public var site: String
        /// The profile's name, or nil when no profile has the store any more.
        public var profile: String?
        public var count: Int
        public var lastUsed: Date
        /// The app's own name for the profile's storage, handed back to `remove`; never shown.
        public var scope: String

        public init(site: String, profile: String?, count: Int, lastUsed: Date, scope: String) {
            self.site = site
            self.profile = profile
            self.count = count
            self.lastUsed = lastUsed
            self.scope = scope
        }
    }

    /// The passkeys as the store has them now.
    public struct Listing: Equatable, Sendable {
        public var rows: [Site]
        /// Why the store could not be read (a locked Keychain); nil when it could.
        public var problem: String?

        public init(rows: [Site], problem: String? = nil) {
            self.rows = rows
            self.problem = problem
        }
    }
}

/// The app's side of the passkeys group. Every closure runs on the main actor, when the pane shows or the person removes a
/// site's passkeys; nothing here shows a window, and nothing reads a key.
public struct SettingsPasskeysSource {
    /// The stored passkeys, by site and profile; read again each time the pane shows.
    public var sites: @MainActor () -> SettingsPasskeys.Listing
    /// Removes every passkey of the site in that profile; answers how many went, or throws why it could not.
    public var remove: @MainActor (SettingsPasskeys.Site) async throws -> Int

    public init(sites: @escaping @MainActor () -> SettingsPasskeys.Listing,
                remove: @escaping @MainActor (SettingsPasskeys.Site) async throws -> Int) {
        self.sites = sites
        self.remove = remove
    }
}

/// How the Last used column words a date (ofs-0gn): short enough to fit the column whole. A date today or yesterday
/// reads "Today, 6:32 PM" or "Yesterday, 6:32 PM" (the time in the person's format); an older one reads as a short date
/// ("12/29/26"). The cell's tooltip has the full date and time ("December 29, 2026 at 6:32 PM").
@MainActor
struct PasskeyLastUsedText {
    let calendar: Calendar
    private let time = DateFormatter()
    private let day = DateFormatter()
    private let whole = DateFormatter()

    /// `calendar` decides the days, in its time zone; tests pass a fixed one and a fixed locale.
    init(calendar: Calendar = .autoupdatingCurrent, locale: Locale = .autoupdatingCurrent) {
        self.calendar = calendar
        let styles: [(DateFormatter, DateFormatter.Style, DateFormatter.Style)] = [(time, .none, .short), (day, .short, .none), (whole, .long, .short)]
        for (formatter, dateStyle, timeStyle) in styles {
            formatter.calendar = calendar
            formatter.timeZone = calendar.timeZone
            formatter.locale = locale
            formatter.dateStyle = dateStyle
            formatter.timeStyle = timeStyle
        }
    }

    /// What the cell shows for `date`, as of `now`.
    func short(_ date: Date, now: Date) -> String {
        if calendar.isDate(date, inSameDayAs: now) { return "Today, " + time.string(from: date) }
        if let yesterday = calendar.date(byAdding: .day, value: -1, to: now), calendar.isDate(date, inSameDayAs: yesterday) {
            return "Yesterday, " + time.string(from: date)
        }
        return day.string(from: date)
    }

    /// The cell's tooltip: the full date and time.
    func full(_ date: Date) -> String {
        whole.string(from: date)
    }
}

/// The General pane's "Agent passkeys" group (ofs-0y0.19): a table of the agent's passkeys (Site, Profile, Passkeys,
/// Last used) with Remove at its trailing end below, the outcome of the last removal, and the group's help; no note, as
/// the heading and the help say what agent passkeys are. Remove takes every passkey of the selected row's site in its
/// profile, at once (Offstage asks the person before each new passkey and at the first sign-in per session, so a removed
/// passkey is easy to make again, and the site keeps only its public half).
@MainActor
final class PasskeysSettingsGroup: NSObject, NSTableViewDataSource, NSTableViewDelegate {
    static let heading = "Agent passkeys"
    static let helpTopic = "agent passkeys"
    static let helpHeading = "Agent passkeys"
    static let helpParagraphs = [
        "When a page asks the agent to create a passkey, Offstage asks you first in its menu bar menu, under the session. If you "
            + "allow it, Offstage makes the passkey for the agent and keeps it in your login keychain, its key in this Mac's "
            + "Secure Enclave. The agent never sees the key, and your own passkeys are never used.",
        "Signing in with one asks you the first time in each Claude session; Allow for This Session covers that site until the "
            + "session ends. Each profile has its own passkeys; a session that keeps no logins keeps its passkeys only until it ends.",
        "Remove deletes the selected site's passkeys for that profile. The site still lists them in its account settings, "
            + "where you can delete them too.",
    ]
    static let siteColumn = "Site"
    static let profileColumn = "Profile"
    static let countColumn = "Passkeys"
    static let lastUsedColumn = "Last used"
    static let noPasskeys = "No passkeys yet."
    static let unavailableText = "Passkeys are not available in this run."
    static let unknownProfile = "No profile"
    static let removeTitle = "Remove"
    /// Site and Profile truncate a long name in the middle; Passkeys holds a count; Last used takes the rest of the
    /// table's width, which fits the widest value ("Yesterday, 10:44 AM") whole, even beside a scroller that does not
    /// overlay the table (ofs-0gn).
    static let siteWidth: CGFloat = 140
    static let profileWidth: CGFloat = 100
    static let countWidth: CGFloat = 60
    static let tableHeight: CGFloat = 120

    enum Column {
        static let site = "site"
        static let profile = "profile"
        static let count = "count"
        static let lastUsed = "lastUsed"
    }

    let group: SettingsGroup
    let view: NSView
    let help: SettingsHelpButton
    let table: NSTableView
    let tableScroll: NSScrollView
    let noPasskeysLabel = NSTextField(labelWithString: PasskeysSettingsGroup.noPasskeys)
    let removeButton = NSButton(title: PasskeysSettingsGroup.removeTitle, target: nil, action: nil)
    let status = SettingsLayout.problemLabel()
    private(set) var rows: [SettingsPasskeys.Site] = []
    /// While a removal runs: Remove stays dimmed.
    private(set) var isRemoving = false
    private let source: SettingsPasskeysSource?
    private let log: @MainActor (String) -> Void
    private let dates: PasskeyLastUsedText
    private let now: @MainActor () -> Date

    /// `dates` and `now` word the Last used column; tests pass a fixed calendar, locale and time.
    init(source: SettingsPasskeysSource?, log: @escaping @MainActor (String) -> Void, dates: PasskeyLastUsedText = PasskeyLastUsedText(),
         now: @escaping @MainActor () -> Date = { Date() }) {
        self.source = source
        self.log = log
        self.dates = dates
        self.now = now
        let width = SettingsGroup.contentWidth()
        table = SettingsLayout.table(columns: [
            (Column.site, Self.siteColumn, Self.siteWidth),
            (Column.profile, Self.profileColumn, Self.profileWidth),
            (Column.count, Self.countColumn, Self.countWidth),
            (Column.lastUsed, Self.lastUsedColumn, width - Self.siteWidth - Self.profileWidth - Self.countWidth),
        ])
        tableScroll = SettingsLayout.scrolled(table, height: Self.tableHeight, width: width)
        tableScroll.autohidesScrollers = true
        // Tiled once at its width now, so Last used has its final width (the rest of the table's) before any row shows.
        tableScroll.frame = NSRect(x: 0, y: 0, width: width, height: Self.tableHeight)
        tableScroll.tile()
        table.sizeLastColumnToFit()
        let tableArea = NSView()
        tableArea.translatesAutoresizingMaskIntoConstraints = false
        tableArea.addSubview(tableScroll)
        noPasskeysLabel.textColor = .secondaryLabelColor
        noPasskeysLabel.translatesAutoresizingMaskIntoConstraints = false
        tableArea.addSubview(noPasskeysLabel)
        NSLayoutConstraint.activate([
            tableArea.widthAnchor.constraint(equalToConstant: width),
            tableScroll.leadingAnchor.constraint(equalTo: tableArea.leadingAnchor),
            tableScroll.topAnchor.constraint(equalTo: tableArea.topAnchor),
            tableScroll.bottomAnchor.constraint(equalTo: tableArea.bottomAnchor),
            noPasskeysLabel.centerXAnchor.constraint(equalTo: tableArea.centerXAnchor),
            noPasskeysLabel.centerYAnchor.constraint(equalTo: tableArea.centerYAnchor, constant: (table.headerView?.frame.height ?? 0) / 2),
        ])
        removeButton.bezelStyle = .push
        removeButton.toolTip = "Delete the selected site's passkeys for that profile"
        let buttons = NSStackView()
        buttons.orientation = .horizontal
        buttons.distribution = .gravityAreas
        buttons.addView(removeButton, in: .trailing)
        buttons.translatesAutoresizingMaskIntoConstraints = false
        buttons.widthAnchor.constraint(equalToConstant: width).isActive = true
        status.preferredMaxLayoutWidth = width
        let content = NSStackView(views: [tableArea, buttons])
        content.orientation = .vertical
        content.alignment = .leading
        content.spacing = 6
        help = SettingsHelpButton(topic: Self.helpTopic, heading: Self.helpHeading, paragraphs: Self.helpParagraphs)
        group = SettingsGroup(title: Self.heading, help: help, rows: [SettingsRow(content: content, status: [status])])
        view = group.view
        super.init()
        table.setAccessibilityLabel("Agent passkeys")
        table.dataSource = self
        table.delegate = self
        removeButton.target = self
        removeButton.action = #selector(removeClicked(_:))
        if source == nil {
            tableArea.isHidden = true
            buttons.isHidden = true
            SettingsLayout.show(Self.unavailableText, in: status)
            status.textColor = .secondaryLabelColor
        }
        refresh()
    }

    /// Reads the passkeys again, keeping the selected row's site and profile selected when it is still listed.
    func refresh() {
        guard let source else { return }
        let selected = table.selectedRow >= 0 && table.selectedRow < rows.count ? rows[table.selectedRow] : nil
        let listing = source.sites()
        rows = listing.rows
        table.reloadData()
        if let selected, let index = rows.firstIndex(where: { $0.site == selected.site && $0.scope == selected.scope }) {
            table.selectRowIndexes(IndexSet(integer: index), byExtendingSelection: false)
        }
        noPasskeysLabel.isHidden = !rows.isEmpty || listing.problem != nil
        if let problem = listing.problem {
            status.textColor = .systemRed
            SettingsLayout.show("Offstage couldn't read its passkeys: \(problem).", in: status)
        } else if !isRemoving {
            SettingsLayout.show(nil, in: status)
        }
        updateControls()
    }

    private func updateControls() {
        let row = table.selectedRow
        let site = row >= 0 && row < rows.count ? rows[row] : nil
        removeButton.isEnabled = site != nil && !isRemoving
        SettingsAccessibility.set(site.map { "Remove the agent's passkeys for \($0.site)" } ?? "Remove the selected site's passkeys", for: removeButton)
    }

    /// The text a row's cell shows in `column`.
    func text(row: Int, column: String) -> String {
        let site = rows[row]
        switch column {
        case Column.site: return site.site
        case Column.profile: return site.profile ?? Self.unknownProfile
        case Column.count: return String(site.count)
        default: return dates.short(site.lastUsed, now: now())
        }
    }

    /// The tooltip of a row's cell in `column`: the full date and time for Last used, none elsewhere.
    func toolTip(row: Int, column: String) -> String? {
        column == Column.lastUsed ? dates.full(rows[row].lastUsed) : nil
    }

    @objc func removeClicked(_ sender: Any?) {
        let row = table.selectedRow
        guard row >= 0, row < rows.count else { return }
        remove(row: row)
    }

    /// Removes the passkeys of row `row`; the outcome shows under the table and the list is read again.
    @discardableResult
    func remove(row: Int) -> Task<Void, Never>? {
        guard let source, row >= 0, row < rows.count, !isRemoving else { return nil }
        let site = rows[row]
        isRemoving = true
        updateControls()
        return Task { @MainActor [weak self] in
            let outcome: String
            do {
                let removed = try await source.remove(site)
                outcome = "Removed \(removed) passkey\(removed == 1 ? "" : "s") for \(site.site)."
                self?.log("settings: removed \(removed) agent passkey(s) for one site")
            } catch {
                outcome = "Offstage couldn't remove the passkeys for \(site.site): \(error)."
                self?.log("settings: could not remove one site's agent passkeys")
            }
            guard let self else { return }
            self.isRemoving = false
            self.refresh()
            self.status.textColor = outcome.hasPrefix("Removed") ? .secondaryLabelColor : .systemRed
            SettingsLayout.show(outcome, in: self.status)
        }
    }

    // MARK: Table

    func numberOfRows(in tableView: NSTableView) -> Int { rows.count }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        guard let column = tableColumn?.identifier.rawValue else { return nil }
        let cell = NSTableCellView()
        let label = SettingsLayout.label(text(row: row, column: column), toolTip: toolTip(row: row, column: column))
        label.translatesAutoresizingMaskIntoConstraints = false
        cell.addSubview(label)
        cell.textField = label
        NSLayoutConstraint.activate([
            label.leadingAnchor.constraint(equalTo: cell.leadingAnchor, constant: 2),
            label.trailingAnchor.constraint(equalTo: cell.trailingAnchor, constant: -2),
            label.centerYAnchor.constraint(equalTo: cell.centerYAnchor),
        ])
        return cell
    }

    func tableViewSelectionDidChange(_ notification: Notification) {
        updateControls()
    }
}
