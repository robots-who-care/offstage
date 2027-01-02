import Foundation
import MCPTools
import OffstageEngine
import Synchronization

/// The session records on disk (ofs-3jg.8; docs/architecture.md, "Idle tier 2 and restore"): for each session, what a restore
/// after a relaunch needs (ofs-3jg.19, `SessionRegistry.restoreSessionsFromRecords`): its Claude session id, name and whether
/// the agent named it, profile and the choice behind it, project and current folders, its read-only switch and saved-logins
/// opt-out, each tab's id, address, title, opener and history state, which tab is in front, when it was recorded, the idle
/// tier it had reached, and its keep times. One file in the app's state folder, `session-records.json`, written whole and
/// renamed into place (0600) through the `write` the app passes; never in a WebKit store.
///
/// - Written when a session reaches tier 1 (addresses and titles, from the ledger), at tier 2 and tier 3 (with each released
///   tab's history state), after a restore (the history dropped: the pages are loaded again and it is stale), when a keep
///   moves the session's end later (the agent's `keep_days` or the menu's Keep, at the tier on disk), when a session with
///   such a keep detaches, and for every session as the app quits; removed when the session ends. At launch the records
///   within their keep time come back as unloaded sessions and the others go; records of sessions the app does not know are
///   pruned at each keep-time pass, once their keep time passed (`keep_until`, else the later of `extended_until` and a day
///   after they were recorded; `pruneUnknown`).
/// - Never holds a secret, a cookie or a token: a tab's history state (WebKit's opaque `interactionState`, which holds the
///   form state pages saved but never a password field) is written only for a tab no secret ever went into; others keep
///   their address and title only. Addresses and titles are recorded as they are, except that a secret Offstage resolved is
///   replaced as in every reply (`RedactionSet`).
public final class SessionRecordsFile: Sendable {
    public static let fileName = "session-records.json"
    /// The file's format. A file of another version is left alone and not read.
    static let version = 1
    /// How long after it was recorded a record of a session the app does not know is kept.
    public static let unknownRetention: TimeInterval = 24 * 60 * 60

    /// One session's record.
    struct Stored: Codable, Equatable, Sendable {
        struct Tab: Codable, Equatable, Sendable {
            var id: String
            var url: String?
            var title: String?
            /// WebKit's `interactionState`, as it gave it (base64 in the file); nil when the tab's history may hold a secret,
            /// or was not taken (tier 1, after a restore).
            var interactionState: Data?
            /// The tab whose page opened this one (a popup), and whether the agent opened it; nil in records from before the
            /// fields.
            var openedBy: String? = nil
            var openedByAgent: Bool? = nil

            private enum CodingKeys: String, CodingKey {
                case id, url, title
                case interactionState = "interaction_state"
                case openedBy = "opened_by"
                case openedByAgent = "opened_by_agent"
            }
        }

        var claudeSessionID: String
        var sessionName: String?
        var namedByAgent: Bool
        var profile: String?
        var projectDirectory: String?
        var tabs: [Tab]
        var frontTab: String?
        var recordedAt: Date
        /// The idle tier the session had reached when recorded: 0 while its pages are loaded (after a restore), 1, 2, or 3
        /// once its store was released (tier 3, Unload Now, or brought back after a relaunch and not yet restored).
        var tier: Int
        /// When the session is ended if no helper comes back; nil while attached (a keep asked for while attached is
        /// `extendedUntil`).
        var keepUntil: Date?
        // What a relaunch needs to bring the session back as it was (ofs-3jg.19); nil in records from before the fields.
        /// When its helper went away; nil while attached.
        var detachedAt: Date? = nil
        /// The latest keep the agent or the person extended it to.
        var extendedUntil: Date? = nil
        var firstAttachedAt: Date? = nil
        var currentDirectory: String? = nil
        /// The profile part of its last hello and the profile chosen from it, so a reattach with another profile is told
        /// from one with the same.
        var profileChoice: AttachmentLedger.ProfileChoice? = nil
        /// The read-only switch, which only the person turns off, and whether the profile's default was applied.
        var readOnly: AttachmentLedger.ReadOnlyRecord? = nil
        var readOnlyDefaultApplied: Bool? = nil
        var savedLoginsOff: SavedLoginsOff? = nil

        private enum CodingKeys: String, CodingKey {
            case profile, tabs, tier
            case claudeSessionID = "claude_session_id"
            case sessionName = "session_name"
            case namedByAgent = "named_by_agent"
            case projectDirectory = "project_directory"
            case frontTab = "front_tab"
            case recordedAt = "recorded_at"
            case keepUntil = "keep_until"
            case detachedAt = "detached_at"
            case extendedUntil = "extended_until"
            case firstAttachedAt = "first_attached_at"
            case currentDirectory = "current_directory"
            case profileChoice = "profile_choice"
            case readOnly = "read_only"
            case readOnlyDefaultApplied = "read_only_default_applied"
            case savedLoginsOff = "saved_logins_off"
        }
    }

    private struct Contents: Codable {
        var version: Int
        var sessions: [Stored]
    }

    let url: URL
    private let write: @Sendable (Data) throws -> Void
    private let redaction: RedactionSet
    private let records: Mutex<[String: Stored]?> = Mutex(nil)
    private let lastProblem: Mutex<String?> = Mutex(nil)

    /// Records kept in `file`, written through `write` (the app's `StateDirectory.write`: atomic, 0600).
    public init(file: URL, write: @escaping @Sendable (Data) throws -> Void, redaction: RedactionSet = .shared) {
        self.url = file
        self.write = write
        self.redaction = redaction
    }

    /// The records as the file has them (read once, then kept in memory).
    func all() -> [String: Stored] {
        records.withLock { records in
            if let records { return records }
            let loaded = Self.read(url)
            records = loaded
            return loaded
        }
    }

    /// Why the last write failed; nil after a good one.
    var problem: String? { lastProblem.withLock { $0 } }

    /// Replaces the session's record.
    func put(_ stored: Stored) {
        var stored = stored
        stored.tabs = stored.tabs.map { tab in
            var tab = tab
            tab.url = tab.url.map(redaction.redact)
            tab.title = tab.title.map(redaction.redact)
            return tab
        }
        change { $0[stored.claudeSessionID] = stored }
    }

    /// The idle tier the session's record has on disk; nil when it has none.
    func tier(of claudeSessionID: String) -> Int? {
        all()[claudeSessionID]?.tier
    }

    /// Removes the session's record: its session ended.
    func remove(_ claudeSessionID: String) {
        guard all()[claudeSessionID] != nil else { return }
        change { $0[claudeSessionID] = nil }
    }

    /// Drops the records of sessions the app does not know (`known` lists those it does) whose keep time passed, or, for a
    /// record with no keep time, that were recorded more than `unknownRetention` ago: at launch, and at each keep-time pass,
    /// so a record from before a launch never outlives its retention however long the app runs. A record whose keep time is
    /// still ahead stays until then, however old, so a kept session (a week, a month) survives any relaunch within its keep.
    /// Returns how many it dropped.
    @discardableResult
    func pruneUnknown(known: Set<String>, now: Date) -> Int {
        let stale = all().values.filter { stored in
            guard !known.contains(stored.claudeSessionID) else { return false }
            let keep = stored.keepUntil
                ?? max(stored.extendedUntil ?? .distantPast, stored.recordedAt.addingTimeInterval(Self.unknownRetention))
            return keep < now
        }.map(\.claudeSessionID)
        guard !stale.isEmpty else { return 0 }
        change { records in for id in stale { records[id] = nil } }
        return stale.count
    }

    /// Changes the records and writes the file, under the lock, so two changes never reach the disk out of order.
    private func change(_ body: (inout [String: Stored]) -> Void) {
        let problem: String? = records.withLock { records in
            var current = records ?? Self.read(url)
            body(&current)
            records = current
            let contents = Contents(version: Self.version, sessions: current.values.sorted { $0.claudeSessionID < $1.claudeSessionID })
            guard let data = try? Self.encoder.encode(contents) else { return "the records could not be encoded" }
            do {
                try write(data)
                return nil
            } catch {
                return "the records could not be written: \(error)"
            }
        }
        noteProblem(problem)
    }

    private func noteProblem(_ problem: String?) {
        lastProblem.withLock { $0 = problem }
    }

    private static let encoder: JSONEncoder = {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.sortedKeys]
        return encoder
    }()

    private static func read(_ url: URL) -> [String: Stored] {
        guard let data = try? Data(contentsOf: url) else { return [:] }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        guard let contents = try? decoder.decode(Contents.self, from: data), contents.version == version else { return [:] }
        return Dictionary(contents.sessions.map { ($0.claudeSessionID, $0) }, uniquingKeysWith: { _, last in last })
    }
}

extension SessionRecordsFile.Stored {
    /// The record of a session as the ledger has it, at `tier`; `released` gives each released tab's history state, written
    /// only for a tab no secret went into: neither the release nor the ledger, which keeps the mark across restores
    /// (`TabRecord.historyHoldsSecret`), says one may be in it.
    init(_ record: AttachmentLedger.SessionRecord, tier: Int, released: [ReleasedTab] = [], at: Date) {
        let front = record.currentTab.flatMap { tab in record.tabs.contains { $0.tab == tab } ? tab : nil } ?? record.tabs.last?.tab
        let detached = record.state == .detached
        var readOnly = record.readOnly
        readOnly?.layers = nil  // the engine's, for the browser of the time
        self.init(
            claudeSessionID: record.claudeSessionID, sessionName: record.sessionName, namedByAgent: record.sessionName != nil,
            profile: record.profile, projectDirectory: record.projectDirectory,
            tabs: record.tabs.map { tab in
                let kept = released.first { $0.tab == tab.tab }
                return Tab(id: tab.tab.rawValue, url: (kept?.url ?? tab.url)?.absoluteString, title: kept?.title ?? tab.title,
                           interactionState: kept.flatMap { $0.historyHoldsSecret || tab.historyHoldsSecret ? nil : $0.history },
                           openedBy: tab.openedBy?.rawValue, openedByAgent: tab.openedByAgent)
            },
            frontTab: front?.rawValue, recordedAt: at, tier: tier, keepUntil: detached ? record.keepUntil : nil,
            detachedAt: detached ? record.lastDetachedAt : nil, extendedUntil: record.extendedUntil,
            firstAttachedAt: record.firstAttachedAt, currentDirectory: record.currentDirectory, profileChoice: record.profileChoice,
            readOnly: readOnly, readOnlyDefaultApplied: record.readOnlyDefaultApplied, savedLoginsOff: record.savedLoginsOff)
    }
}
