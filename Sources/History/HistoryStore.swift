import Foundation
import SQLite3
import Synchronization

/// Where the history store is.
public enum HistoryStoreState: Sendable, Equatable {
    /// Made and not opened yet: records wait for `open()`.
    case notOpened
    /// Open at this schema version: records are written.
    case open(schemaVersion: Int)
    /// Not written this launch, for this reason (a newer schema, a file that could not be opened or made). The file is
    /// left as it is and records are dropped.
    case unavailable(String)
    /// Closed at quit: later records are dropped.
    case closed
}

/// What the store did with the records it was given.
public struct HistoryWriteCounts: Sendable, Equatable {
    /// Records written.
    public var written = 0
    /// Records a write refused (a column's check) or that failed with their transaction.
    public var failed = 0
    /// Records never tried: the store was not open, or the backlog was full.
    public var dropped = 0
    /// Write transactions committed, each holding one batch.
    public var transactions = 0

    public init() {}
}

/// The history database (ofs-5mq.6): `history.sqlite` in the app's state folder, over the system SQLite in WAL mode,
/// written only by the app. See `HistorySchema` for the tables and what no column holds.
///
/// - **Opening.** `open()` opens the file on the store's queue, off the caller's thread: it makes the file 0600 (a
///   symbolic link or another file type is refused), reads the schema version, puts the file in WAL mode, runs SQLite's
///   quick check, migrates (`HistorySchema`), and ends the sessions of helpers with no Claude session id that the last
///   launch left open (`endLeftoverConnectionSessions`). A file with a newer schema is left as it is and nothing is written
///   this launch. A file SQLite cannot read as a database, or whose check fails, is moved aside as
///   `history.corrupt-<UTC time>.sqlite` (with its `-wal` and `-shm` files) and a new one is made. Each case is logged.
/// - **Writing.** `record(_:)` never blocks and never throws: it adds the record to a backlog and, if none is queued,
///   queues a flush on the store's one serial queue. A flush writes the whole backlog in one transaction, so records
///   that arrive while a write runs go in the next batch together. A record a column's check refuses is skipped and the
///   rest of its batch lands. The first failed write is logged; later ones are counted (`counts`). Records made before
///   `open()` wait for it; once the store is unavailable or closed, records are dropped. The backlog holds at most
///   `backlogLimit` records.
/// - **Sessions.** A session is named by its Claude session id, which stays the same across launches, or by its
///   connection key (`connectionKeyPrefix` and a number), which counts from 1 again each launch. A record for a session
///   with no open row opens one; after a relaunch a Claude session id takes its newest open row again, while a connection
///   key never does, since its rows from the last launch were ended at the open.
/// - **Closing.** `close(waitingAtMost:)` writes what is left and closes the connection, which checkpoints the WAL.
///
/// Only the app makes one, over its state folder; tests give it a scratch folder. It knows no default location.
public final class HistoryStore: @unchecked Sendable {
    /// The database's file name in the state folder.
    public static let fileName = "history.sqlite"
    /// The mode of the database and its `-wal` and `-shm` files.
    public static let fileMode: mode_t = 0o600
    /// The most records waiting to be written; more are dropped until the writes catch up.
    public static let backlogLimit = 10_000
    /// How long a write waits for a lock another connection holds (a reader's checkpoint, say).
    static let busyTimeoutMilliseconds = 2_000
    /// How a helper with no Claude session id is named: this and its connection number, which counts from 1 again each
    /// launch (`connection-1`).
    static let connectionKeyPrefix = "connection-"
    /// The end reason of a connection key's session that a launch left open, written at the next open.
    static let relaunchEndReason = "relaunch"

    /// The database file.
    public let file: URL
    private let folder: URL
    private let redaction: HistoryRedaction
    private let log: @Sendable (String) -> Void
    private let now: @Sendable () -> Date
    private let queue = DispatchQueue(label: "offstage.history", qos: .utility)

    /// What callers' threads and the queue share.
    private struct Shared {
        var backlog: [HistoryRecord] = []
        var isFlushQueued = false
        var isAccepting = true
        var hasLoggedFullBacklog = false
        var state: HistoryStoreState = .notOpened
        var counts = HistoryWriteCounts()
    }
    private let shared = Mutex(Shared())

    // Confined to `queue`.
    private var database: SQLiteConnection?
    private var isOpenTried = false
    private var isClosed = false
    /// Each session's open row, by session name.
    private var sessionRows: [String: Int64] = [:]
    private var hasLoggedWriteFailure = false

    /// A store of `fileName` in `folder`. Nothing is read or written until `open()`. Every URL and piece of free text
    /// goes through `redaction` before it is stored; `log` gets one line per event worth logging, never a record's
    /// contents.
    public init(folder: URL, redaction: HistoryRedaction, log: @escaping @Sendable (String) -> Void = { _ in },
                now: @escaping @Sendable () -> Date = { Date() }) {
        self.folder = folder
        self.file = folder.appending(path: Self.fileName)
        self.redaction = redaction
        self.log = log
        self.now = now
    }

    /// Where the store is now.
    public var state: HistoryStoreState { shared.withLock { $0.state } }

    /// What the store did with the records so far.
    public var counts: HistoryWriteCounts { shared.withLock { $0.counts } }

    /// Opens and migrates the file on the store's queue; returns at once. Opening twice does nothing.
    public func open() {
        queue.async { self.openNow() }
    }

    /// Adds `record` to the backlog; it is written in the next batch. Never blocks on the database and never throws.
    public func record(_ record: HistoryRecord) {
        let (queuesFlush, firstFullBacklog) = shared.withLock { shared -> (Bool, Bool) in
            guard shared.isAccepting else {
                shared.counts.dropped += 1
                return (false, false)
            }
            guard shared.backlog.count < Self.backlogLimit else {
                shared.counts.dropped += 1
                defer { shared.hasLoggedFullBacklog = true }
                return (false, !shared.hasLoggedFullBacklog)
            }
            shared.backlog.append(record)
            // Before the open, the open's own flush writes the backlog.
            guard !shared.isFlushQueued, case .open = shared.state else { return (false, false) }
            shared.isFlushQueued = true
            return (true, false)
        }
        if firstFullBacklog {
            log("history: \(Self.backlogLimit) records are waiting to be written; newer ones are dropped until the writes catch up")
        }
        if queuesFlush { queue.async { self.flushBacklog() } }
    }

    /// Returns once every record made before the call is written, failed or dropped (records made before `open()` wait
    /// for it).
    public func flush() async {
        await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
            queue.async {
                self.flushBacklog()
                done.resume()
            }
        }
    }

    /// Writes the backlog and closes the file; later records are dropped. Waits at most `limit` for the queue (a write
    /// in progress) and returns whether it finished in time; the close goes on either way.
    ///
    /// The app calls it on the main thread at quit. A semaphore passes no priority to the queue, so the close is queued at
    /// user-initiated priority and enforces it: that raises the queue, and a write ahead of the close, above its utility
    /// priority while the caller waits.
    @discardableResult
    public func close(waitingAtMost limit: Duration = .seconds(1)) -> Bool {
        shared.withLock { $0.isAccepting = false }
        let finished = DispatchSemaphore(value: 0)
        queue.async(qos: .userInitiated, flags: .enforceQoS) {
            self.closeNow()
            finished.signal()
        }
        let seconds = Double(limit.components.seconds) + Double(limit.components.attoseconds) / 1e18
        return finished.wait(timeout: .now() + seconds) == .success
    }

    // MARK: Opening (on the queue)

    private enum Attempt {
        case open(SQLiteConnection, version: Int, note: String)
        case corrupt(String)
        case unavailable(String)
    }

    private func openNow() {
        guard !isOpenTried, !isClosed else { return }
        isOpenTried = true
        switch openDatabase() {
        case .open(let connection, let version, let note):
            database = connection
            shared.withLock { $0.state = .open(schemaVersion: version) }
            log("history: \(note)")
            flushBacklog()
        case .corrupt(let reason), .unavailable(let reason):
            let dropped = shared.withLock { shared -> Int in
                shared.state = .unavailable(reason)
                shared.isAccepting = false
                shared.isFlushQueued = false
                let dropped = shared.backlog.count
                shared.backlog.removeAll()
                shared.counts.dropped += dropped
                return dropped
            }
            log("history: not written this launch: \(reason)" + (dropped > 0 ? "; \(dropped) waiting records dropped" : ""))
        }
    }

    /// Opens the file; a corrupt one is moved aside and a new one made, once.
    private func openDatabase() -> Attempt {
        let first = attemptOpen()
        guard case .corrupt(let detail) = first else { return first }
        let aside: String
        switch moveAside() {
        case .success(let name): aside = name
        case .failure(let reason):
            return .unavailable("\(Self.fileName) could not be read as a database (\(detail)) and could not be moved aside (\(reason.message))")
        }
        log("history: \(Self.fileName) could not be read as a database (\(detail)); moved it aside as \(aside) and made a new one")
        switch attemptOpen() {
        case .open(let connection, let version, let note): return .open(connection, version: version, note: note)
        case .corrupt(let reason), .unavailable(let reason): return .unavailable("the new \(Self.fileName) could not be opened: \(reason)")
        }
    }

    private func attemptOpen() -> Attempt {
        if let problem = prepareFolder() ?? prepareFile() { return .unavailable(problem) }
        // SQLite's no-follow flag refuses a symbolic link anywhere in the path (the temporary folder's /var, say), so it
        // gets the folder's real path, and refuses only a link in the file's own place.
        guard let resolved = realpath(folder.path, nil) else {
            return .unavailable("its folder could not be resolved (\(String(cString: strerror(errno))))")
        }
        let path = String(cString: resolved) + "/" + Self.fileName
        free(resolved)
        let connection: SQLiteConnection
        do {
            connection = try SQLiteConnection(path: path, flags: SQLITE_OPEN_READWRITE | SQLITE_OPEN_NOFOLLOW | SQLITE_OPEN_NOMUTEX)
        } catch {
            return error.isCorruption ? .corrupt(error.description) : .unavailable("\(Self.fileName) could not be opened: \(error)")
        }
        do {
            try connection.execute("PRAGMA busy_timeout = \(Self.busyTimeoutMilliseconds)")
            let version = Int(try connection.integer("PRAGMA user_version") ?? 0)
            guard (0...HistorySchema.currentVersion).contains(version) else {
                connection.close()
                return .unavailable("\(Self.fileName) has schema version \(version), which this Offstage does not know "
                    + "(it knows up to \(HistorySchema.currentVersion)); the file is left as it is")
            }
            guard try connection.text("PRAGMA journal_mode = WAL")?.lowercased() == "wal" else {
                connection.close()
                return .unavailable("\(Self.fileName) could not be put in WAL mode")
            }
            try connection.execute("PRAGMA synchronous = NORMAL; PRAGMA foreign_keys = ON")
            try connection.setPersistentWAL(false)
            let check = try connection.text("PRAGMA quick_check(1)") ?? "no answer"
            guard check == "ok" else {
                connection.close()
                return .corrupt("quick check: \(check)")
            }
            let applied = try migrate(connection, from: version)
            let ended = try endLeftoverConnectionSessions(connection)
            repairSideFileModes()
            var note = applied.isEmpty
                ? "opened \(Self.fileName) at schema version \(version)"
                : "opened \(Self.fileName) and migrated it from schema version \(version) to \(HistorySchema.currentVersion)"
            if ended > 0 {
                note += "; ended \(ended) session\(ended == 1 ? "" : "s") of helpers with no Claude session id that the last launch left open"
            }
            return .open(connection, version: HistorySchema.currentVersion, note: note)
        } catch {
            connection.close()
            return error.isCorruption ? .corrupt(error.description) : .unavailable("\(Self.fileName) could not be opened: \(error)")
        }
    }

    /// Runs every migration above `version`, each in its own transaction with its version; returns the versions applied.
    private func migrate(_ connection: SQLiteConnection, from version: Int) throws(SQLiteError) -> [Int] {
        var applied: [Int] = []
        for migration in HistorySchema.migrations where migration.version > version {
            try connection.execute("BEGIN IMMEDIATE")
            do {
                try connection.execute(migration.sql)
                try connection.execute("PRAGMA user_version = \(migration.version)")
                try connection.execute("COMMIT")
            } catch {
                try? connection.execute("ROLLBACK")
                throw error
            }
            applied.append(migration.version)
        }
        return applied
    }

    /// Ends every session named by a connection key that has no end: it was left open by an earlier launch (the quit
    /// carries sessions over, and a crash ends nothing), and this launch's helpers count their keys from 1 again, so the
    /// next `connection-1` is a different helper whose records must not land in that row. Its end is the last moment
    /// recorded for it, its reason `relaunch`. Runs before any record of this launch is written; returns how many ended.
    private func endLeftoverConnectionSessions(_ connection: SQLiteConnection) throws(SQLiteError) -> Int64 {
        try connection.run("""
            UPDATE sessions SET end_reason = ?, ended_at = max(started_at,
                coalesce((SELECT max(started_at + duration_ms) FROM tool_calls WHERE session_id = sessions.id), 0),
                coalesce((SELECT max(visited_at) FROM visits WHERE session_id = sessions.id), 0),
                coalesce((SELECT max(occurred_at) FROM credential_events WHERE session_id = sessions.id), 0),
                coalesce((SELECT max(occurred_at) FROM handoffs WHERE session_id = sessions.id), 0),
                coalesce((SELECT max(sampled_at) FROM resource_samples WHERE session_id = sessions.id), 0))
            WHERE ended_at IS NULL AND claude_session_id GLOB ?
            """, [.text(Self.relaunchEndReason), .text(Self.connectionKeyPrefix + "*")])
        return try connection.integer("SELECT changes()") ?? 0
    }

    /// Makes the folder (0700) when it is missing. The app's state folder always exists by now.
    private func prepareFolder() -> String? {
        if mkdir(folder.path, 0o700) == 0 || errno == EEXIST { return nil }
        return "its folder could not be made (\(String(cString: strerror(errno))))"
    }

    /// Makes the file 0600 when it is missing, and makes an existing one's mode 0600 without opening it, so a mode
    /// stricter than 0600 (0400 after a restore, say) is repaired too. A symbolic link, another file type or someone
    /// else's file is refused.
    private func prepareFile() -> String? {
        let path = file.path
        var status = stat()
        if lstat(path, &status) != 0 {
            guard errno == ENOENT else { return "\(Self.fileName) could not be examined (\(String(cString: strerror(errno))))" }
            let descriptor = Darwin.open(path, O_RDONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, Self.fileMode)
            if descriptor >= 0 {
                defer { Darwin.close(descriptor) }
                // The umask may have taken bits away.
                guard fstat(descriptor, &status) == 0 else { return "\(Self.fileName) could not be examined" }
                if status.st_mode & 0o7777 != Self.fileMode, fchmod(descriptor, Self.fileMode) != 0 {
                    return "\(Self.fileName)'s mode could not be made 0600 (\(String(cString: strerror(errno))))"
                }
                return nil
            }
            // Made by someone else since the lstat: examine what is there now.
            guard errno == EEXIST, lstat(path, &status) == 0 else {
                return "\(Self.fileName) could not be made (\(String(cString: strerror(errno))))"
            }
        }
        guard status.st_mode & S_IFMT == S_IFREG, status.st_uid == getuid() else {
            return "\(Self.fileName) is not a regular file of this user"
        }
        // No-follow: a link put in the file's place since the lstat gets its own mode changed, never its target's.
        if status.st_mode & 0o7777 != Self.fileMode, fchmodat(AT_FDCWD, path, Self.fileMode, AT_SYMLINK_NOFOLLOW) != 0 {
            return "\(Self.fileName)'s mode could not be made 0600 (\(String(cString: strerror(errno))))"
        }
        return nil
    }

    /// SQLite gives the `-wal` and `-shm` files the database's mode; this makes sure of it for files left by before.
    private func repairSideFileModes() {
        for suffix in ["-wal", "-shm"] {
            let path = file.path + suffix
            var status = stat()
            guard lstat(path, &status) == 0, status.st_mode & S_IFMT == S_IFREG, status.st_uid == getuid(),
                  status.st_mode & 0o7777 != Self.fileMode else { continue }
            chmod(path, Self.fileMode)
        }
    }

    private struct MoveFailure: Error { let message: String }

    /// Renames the file, then its `-wal` and `-shm` files, to `history.corrupt-<UTC time>[-n].sqlite[-wal|-shm]`,
    /// never over an existing file. A WAL left beside a new file would be replayed into it, so a WAL that cannot be
    /// moved fails the whole move.
    private func moveAside() -> Result<String, MoveFailure> {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(identifier: "UTC")
        formatter.dateFormat = "yyyyMMdd'T'HHmmss'Z'"
        let stamp = formatter.string(from: now())
        for attempt in 1...100 {
            let name = "history.corrupt-\(stamp)\(attempt == 1 ? "" : "-\(attempt)").sqlite"
            let destination = folder.appending(path: name).path
            if renamex_np(file.path, destination, UInt32(RENAME_EXCL)) != 0 {
                if errno == EEXIST { continue }
                return .failure(MoveFailure(message: String(cString: strerror(errno))))
            }
            for suffix in ["-wal", "-shm"] where renamex_np(file.path + suffix, destination + suffix, UInt32(RENAME_EXCL)) != 0 {
                guard errno == ENOENT else {
                    return .failure(MoveFailure(message: "its \(suffix) file stayed (\(String(cString: strerror(errno))))"))
                }
            }
            return .success(name)
        }
        return .failure(MoveFailure(message: "every name for it is taken"))
    }

    // MARK: Writing (on the queue)

    private func flushBacklog() {
        guard let database else {
            // Not open yet: the backlog waits for `openNow`, which flushes it. After a failed open it was dropped.
            shared.withLock { $0.isFlushQueued = false }
            return
        }
        let batch = shared.withLock { shared -> [HistoryRecord] in
            shared.isFlushQueued = false
            defer { shared.backlog.removeAll(keepingCapacity: true) }
            return shared.backlog
        }
        guard !batch.isEmpty else { return }
        write(batch, to: database)
    }

    /// Writes `batch` in one transaction. A record a check refuses is skipped; a failure that ends the transaction
    /// fails the whole batch.
    private func write(_ batch: [HistoryRecord], to database: SQLiteConnection) {
        do {
            try database.execute("BEGIN IMMEDIATE")
        } catch {
            noteWriteFailure(error)
            shared.withLock { $0.counts.failed += batch.count }
            return
        }
        var written = 0, failed = 0
        for record in batch {
            do {
                try insert(record, into: database)
                written += 1
            } catch {
                noteWriteFailure(error)
                failed += 1
                // Some failures (a full disk, an I/O error) make SQLite roll the whole transaction back: nothing of the
                // batch is written, the sessions' rows made in it included.
                guard database.isInTransaction else {
                    sessionRows.removeAll()
                    shared.withLock { $0.counts.failed += batch.count }
                    return
                }
            }
        }
        do {
            try database.execute("COMMIT")
            shared.withLock {
                $0.counts.written += written
                $0.counts.failed += failed
                $0.counts.transactions += 1
            }
        } catch {
            noteWriteFailure(error)
            try? database.execute("ROLLBACK")
            // Rows made in the transaction are gone, the sessions' among them.
            sessionRows.removeAll()
            shared.withLock { $0.counts.failed += batch.count }
        }
    }

    private func insert(_ record: HistoryRecord, into database: SQLiteConnection) throws(SQLiteError) {
        switch record {
        case .sessionStarted(let start):
            _ = try sessionRow(start.session, at: start.at, name: start.name, profile: start.profile, in: database)
        case .sessionEnded(let end):
            let row = try sessionRow(end.session, at: end.at, in: database)
            try database.run("UPDATE sessions SET ended_at = ?, end_reason = ? WHERE id = ?",
                             [.integer(Self.milliseconds(end.at)), .text(redaction.text(end.reason, limit: 32)), .integer(row)])
            sessionRows[end.session] = nil
        case .visit(let visit):
            let row = try sessionRow(visit.session, at: visit.at, in: database)
            let kind: String, from: SQLiteBinding, failure: SQLiteBinding
            switch visit.kind {
            case .visit: (kind, from, failure) = ("visit", .null, .null)
            case .redirect(let source): (kind, from, failure) = ("redirect", .text(redaction.url(source)), .null)
            case .failure(let message):
                (kind, from, failure) = ("failure", .null, .text(redaction.text(message, limit: HistoryRedaction.shortTextLimit)))
            }
            try database.run("""
                INSERT INTO visits (session_id, tab_id, visited_at, kind, url, title, redirected_from, failure)
                VALUES (?, ?, ?, ?, ?, ?, ?, ?)
                """, [.integer(row), .text(visit.tab.rawValue), .integer(Self.milliseconds(visit.at)), .text(kind),
                      .text(redaction.url(visit.url)), optionalText(visit.title, limit: HistoryRedaction.shortTextLimit), from, failure])
        case .toolCall(let call):
            let row = try sessionRow(call.session, at: call.startedAt, in: database)
            try database.run("""
                INSERT INTO tool_calls (session_id, tab_id, tool, mode, phase, description, outcome, started_at, duration_ms)
                VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?)
                """, [.integer(row), call.tab.map { .text($0.rawValue) } ?? .null, .text(redaction.text(call.tool, limit: 32)),
                      optionalText(call.mode, limit: 32), .text(call.phase.rawValue),
                      .text(redaction.text(call.description, limit: HistoryRedaction.descriptionLimit)), .text(call.outcome.rawValue),
                      .integer(Self.milliseconds(call.startedAt)), .integer(Self.milliseconds(call.duration))])
        case .credentialEvent(let event):
            let row = try sessionRow(event.session, at: event.at, in: database)
            try database.run("""
                INSERT INTO credential_events (session_id, occurred_at, tool, origin, item_id, outcome) VALUES (?, ?, ?, ?, ?, ?)
                """, [.integer(row), .integer(Self.milliseconds(event.at)), .text(redaction.text(event.tool, limit: 32)),
                      .text(redaction.origin(of: event.frame)), event.itemID.map { .text($0) } ?? .null, .text(event.outcome.rawValue)])
        case .handoff(let event):
            let row = try sessionRow(event.session, at: event.at, in: database)
            try database.run("""
                INSERT INTO handoffs (session_id, handoff_number, event, occurred_at, duration_ms, refused_actions)
                VALUES (?, ?, ?, ?, ?, ?)
                """, [.integer(row), event.handoff.map { .integer(Int64($0)) } ?? .null, .text(event.event.rawValue),
                      .integer(Self.milliseconds(event.at)), event.duration.map { .integer(Self.milliseconds($0)) } ?? .null,
                      event.refusedActions.map { .integer(Int64($0)) } ?? .null])
        case .resourceSample(let sample):
            let row: SQLiteBinding = try sample.session.map { session throws(SQLiteError) in
                .integer(try sessionRow(session, at: sample.at, in: database))
            } ?? .null
            try database.run("""
                INSERT INTO resource_samples (session_id, sampled_at, footprint_bytes, cpu_percent, process_count, loaded_tabs)
                VALUES (?, ?, ?, ?, ?, ?)
                """, [row, .integer(Self.milliseconds(sample.at)), sample.footprintBytes.map { .integer($0) } ?? .null,
                      sample.cpuPercent.map { .real($0) } ?? .null, sample.processCount.map { .integer(Int64($0)) } ?? .null,
                      sample.loadedTabs.map { .integer(Int64($0)) } ?? .null])
        }
    }

    /// The session's open row: the one this store made or found, else the newest row for it with no end, else a new row
    /// started at `at`. A name or profile given replaces the row's. A Claude session that lives across a relaunch keeps
    /// its row; a connection key finds only rows of this launch, since the open ended the earlier ones (and after a
    /// rolled-back batch cleared `sessionRows`, the lookup finds this launch's committed rows again).
    private func sessionRow(_ session: String, at: Date, name: String? = nil, profile: String? = nil,
                            in database: SQLiteConnection) throws(SQLiteError) -> Int64 {
        let name = optionalText(name, limit: HistoryRedaction.nameLimit)
        let profile = optionalText(profile, limit: HistoryRedaction.nameLimit)
        var row = sessionRows[session]
        if row == nil, case .integer(let found)? = try database.rows(
            "SELECT id FROM sessions WHERE claude_session_id = ? AND ended_at IS NULL ORDER BY id DESC LIMIT 1",
            [.text(session)]).first?.first {
            row = found
        }
        if let row {
            if name != .null || profile != .null {
                try database.run("UPDATE sessions SET name = coalesce(?, name), profile = coalesce(?, profile) WHERE id = ?",
                                 [name, profile, .integer(row)])
            }
            sessionRows[session] = row
            return row
        }
        let made = try database.run("INSERT INTO sessions (claude_session_id, name, profile, started_at) VALUES (?, ?, ?, ?)",
                                    [.text(session), name, profile, .integer(Self.milliseconds(at))])
        sessionRows[session] = made
        return made
    }

    private func optionalText(_ text: String?, limit: Int) -> SQLiteBinding {
        text.map { .text(redaction.text($0, limit: limit)) } ?? .null
    }

    private func noteWriteFailure(_ error: SQLiteError) {
        guard !hasLoggedWriteFailure else { return }
        hasLoggedWriteFailure = true
        log("history: a write failed and was skipped (\(error)); later failures are counted, not logged")
    }

    // MARK: Closing (on the queue)

    private func closeNow() {
        flushBacklog()
        isClosed = true
        database?.close()
        database = nil
        sessionRows.removeAll()
        let (counts, wasOpen) = shared.withLock { shared -> (HistoryWriteCounts, Bool) in
            // What waited for an open that never came.
            shared.counts.dropped += shared.backlog.count
            shared.backlog.removeAll()
            let wasOpen = if case .open = shared.state { true } else { false }
            if case .unavailable = shared.state {} else { shared.state = .closed }
            return (shared.counts, wasOpen)
        }
        guard wasOpen else { return }
        log("history: closed \(Self.fileName): \(counts.written) records written this launch, \(counts.failed) failed, \(counts.dropped) dropped")
    }

    // MARK: Values

    /// Milliseconds since 1970-01-01 UTC.
    static func milliseconds(_ date: Date) -> Int64 {
        Int64((date.timeIntervalSince1970 * 1000).rounded())
    }

    /// Whole milliseconds, never below 0.
    static func milliseconds(_ duration: Duration) -> Int64 {
        let (seconds, attoseconds) = duration.components
        return max(0, seconds * 1000 + attoseconds / 1_000_000_000_000_000)
    }
}
