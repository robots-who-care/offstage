import Darwin
import Foundation
import OffstageIdentity

extension StateDirectory {
    /// The folder under the state root where the launch's store sweep puts orphaned data stores (ofs-5mq.3), each kept 7
    /// days before a later sweep deletes it.
    public static let storeHoldingFolderName = "store-holding"
    /// The lock file that keeps two copies of Offstage from sweeping at once.
    public static let storeSweepLockName = ".store-sweep.lock"

    public var storeHoldingRoot: URL { root.appending(path: Self.storeHoldingFolderName, directoryHint: .isDirectory) }
}

/// The launch's sweep of orphaned WebKit data stores (ofs-5mq.3): reversible and conservative, because the stores in that
/// folder hold the person's real logins.
///
/// **What it considers.** Only the folders directly inside Offstage's own WebKit folders (`Roots`: the data root,
/// `~/Library/WebKit/<bundle id>/WebsiteDataStore`, and the caches root beside it), named as WebKit names a store (its
/// identifier as a lowercase UUID), that the record of Offstage's own stores lists (`DataStoreRecord`, written before each
/// store opens). It never lists or follows anything else: a link, a file, an unknown name or an unrecorded store is left
/// alone and logged by name.
///
/// **What it moves.** A recorded store that is none of these: named by a profile in `profile-stores.json` (counted, never
/// named); opened for a profile and not released by Offstage; opened in this process (in use); changed (any file's
/// modification or status change), opened or released in the last 24 hours; moved before and back again; or one whose
/// folder cannot be fully measured. Such an orphan's folders are renamed (never copied) into a folder of their own under
/// the state folder's `store-holding`, with a `held.json` naming where they came from, and the log gives the store's
/// identifier, size and file count, never anything inside it. At most 10 moves per launch; the rest are logged and wait
/// for the next launch.
///
/// **What it deletes.** Only what it moved itself: a holding folder named as the sweep names them, held 7 days or more,
/// is deleted whole (links inside it are removed, never followed), logged with its size, and its record entry goes.
///
/// It moves nothing while `profile-stores.json` or the record cannot be used, when a root is not a plain folder named
/// `WebsiteDataStore`, or when another copy of Offstage holds the sweep's lock. Roots are always passed in: nothing here
/// knows where the person's folders are, so a test cannot reach them by default (`Roots.app` gives the app's, and only for
/// Offstage's own bundle identifier).
public struct StoreSweep: Sendable {
    /// Where WebKit keeps the app's persistent stores and their caches, one folder per store identifier.
    public struct Roots: Sendable, Equatable {
        public var data: URL
        public var caches: URL

        public init(data: URL, caches: URL) {
            self.data = data
            self.caches = caches
        }

        /// The app's own roots under `home`, or nil unless `bundleIdentifier` is Offstage's (a test process, an unbundled
        /// tool), so no other app's folders are ever swept.
        public static func app(home: URL, bundleIdentifier: String?) -> Roots? {
            guard let bundleIdentifier, bundleIdentifier == OffstageIdentity.bundleIdentifier else { return nil }
            return Roots(data: home.appending(path: "Library/WebKit/\(bundleIdentifier)/WebsiteDataStore", directoryHint: .isDirectory),
                         caches: home.appending(path: "Library/Caches/\(bundleIdentifier)/WebKit/WebsiteDataStore", directoryHint: .isDirectory))
        }
    }

    /// The sweep's bounds.
    public struct Limits: Sendable, Equatable {
        /// The most stores moved in one launch.
        public var maximumMoves: Int
        /// How long a store must be untouched (and unopened, unreleased) before it is moved.
        public var untouched: TimeInterval
        /// How long a moved store is held before it is deleted.
        public var held: TimeInterval

        public static let standard = Limits(maximumMoves: 10, untouched: 24 * 60 * 60, held: 7 * 24 * 60 * 60)

        public init(maximumMoves: Int, untouched: TimeInterval, held: TimeInterval) {
            self.maximumMoves = maximumMoves
            self.untouched = untouched
            self.held = held
        }
    }

    /// What one sweep did. Names are store folder names (identifiers in lowercase); none is a store a profile names.
    public struct Report: Sendable, Equatable {
        public struct Store: Sendable, Equatable {
            public var name: String
            public var bytes: Int64
            public var files: Int
        }

        /// Why nothing was moved at all, when nothing could be.
        public var skipped: String?
        public var moved: [Store] = []
        /// Moved, though the record could not say so.
        public var movedUnrecorded: [String] = []
        public var purged: [Store] = []
        /// Orphans left for a later launch by the cap.
        public var deferred: [String] = []
        public var profileStores = 0
        public var unreleasedProfileStores = 0
        public var recent = 0
        public var inUse = 0
        public var movedBackBefore = 0
        public var unmeasurable: [String] = []
        public var moveFailures: [String] = []
        /// Entries in the roots (and in the holding folder) the sweep does not recognize, by name.
        public var unrecognized: [String] = []
        /// Moved stores still held.
        public var stillHeld = 0
        /// Record entries of stores long gone that were forgotten.
        public var pruned = 0
    }

    public let roots: Roots
    let state: StateDirectory
    let record: DataStoreRecord
    let profileStores: @Sendable () throws -> Set<UUID>
    let limits: Limits
    let now: @Sendable () -> Date
    let log: @Sendable (String) -> Void

    /// - Parameters:
    ///   - roots: the WebKit folders to sweep; the app passes `Roots.app`, tests scratch folders.
    ///   - state: the state folder, which holds the holding folder and the lock.
    ///   - record: the record of Offstage's own stores.
    ///   - profileStores: every store identifier `profile-stores.json` names; throws when that file cannot be used.
    ///   - log: one line per move, deletion and kind of entry left alone, and a summary.
    public init(roots: Roots, state: StateDirectory, record: DataStoreRecord, profileStores: @escaping @Sendable () throws -> Set<UUID>,
                limits: Limits = .standard, now: @escaping @Sendable () -> Date = Date.init, log: @escaping @Sendable (String) -> Void) {
        self.roots = roots
        self.state = state
        self.record = record
        self.profileStores = profileStores
        self.limits = limits
        self.now = now
        self.log = log
    }

    /// The most unrecognized names one log line lists.
    static let namesLogged = 20

    /// Sweeps once: deletes what was held long enough, then moves orphans, then forgets record entries of stores long gone.
    @discardableResult
    public func run() -> Report {
        var report = Report()
        let lockPath = state.root.appending(path: StateDirectory.storeSweepLockName).path
        let descriptor = open(lockPath, O_RDWR | O_CREAT | O_NOFOLLOW | O_CLOEXEC, StateDirectory.fileMode)
        guard descriptor >= 0 else { return finish(skipping: "its lock file cannot be opened (\(String(cString: strerror(errno))))", report) }
        defer { close(descriptor) }
        guard flock(descriptor, LOCK_EX | LOCK_NB) == 0 else { return finish(skipping: "another copy of Offstage is sweeping", report) }
        let date = now()
        purgeHeld(at: date, into: &report)
        if let problem = rootProblem() { return finish(skipping: problem, report) }
        let named: Set<UUID>
        let entries: [UUID: DataStoreRecord.Entry]
        do { named = try profileStores() } catch { return finish(skipping: "profile-stores.json cannot be used (\(error))", report) }
        do { entries = try record.entries() } catch { return finish(skipping: "\(error)", report) }
        let found = listRoots(into: &report)
        var orphans: [(id: UUID, name: String, facts: Facts, folders: [(label: String, url: URL)])] = []
        for (name, folders) in found.sorted(by: { $0.key < $1.key }) {
            guard let id = Self.storeIdentifier(named: name) else { continue }
            if named.contains(id) {
                report.profileStores += 1
                continue
            }
            guard let entry = entries[id] else {
                report.unrecognized.append(name)
                continue
            }
            if record.isInUse(id) {
                report.inUse += 1
                continue
            }
            if let reason = refusal(of: entry, at: date) {
                count(reason, into: &report)
                continue
            }
            guard let facts = Self.measure(folders.map(\.url)) else {
                report.unmeasurable.append(name)
                continue
            }
            if facts.newest > date.addingTimeInterval(-limits.untouched) {
                report.recent += 1
                continue
            }
            orphans.append((id, name, facts, folders))
        }
        orphans.sort { ($0.facts.newest, $0.name) < ($1.facts.newest, $1.name) }
        for orphan in orphans.prefix(limits.maximumMoves) {
            move(orphan.id, name: orphan.name, facts: orphan.facts, folders: orphan.folders, at: date, profileStores: named, into: &report)
        }
        report.deferred = orphans.dropFirst(limits.maximumMoves).map(\.name)
        prune(entries: entries, found: Set(found.keys), named: named, at: date, into: &report)
        return finish(skipping: nil, report)
    }

    // MARK: Deciding

    /// Why the record's entry rules a store out, as a reason `count` knows, or nil.
    private func refusal(of entry: DataStoreRecord.Entry, at date: Date) -> String? {
        if entry.held != nil { return Reason.movedBack }
        if entry.purpose == .profile && entry.released == nil { return Reason.unreleasedProfile }
        let cutoff = date.addingTimeInterval(-limits.untouched)
        if entry.opened > cutoff || (entry.released ?? .distantPast) > cutoff { return Reason.recent }
        return nil
    }

    private enum Reason {
        static let movedBack = "the sweep moved it before, and it is back"
        static let unreleasedProfile = "it was opened for a profile, and Offstage has not released it"
        static let recent = "it was opened or released in the last day"
    }

    private func count(_ reason: String, into report: inout Report) {
        switch reason {
        case Reason.movedBack: report.movedBackBefore += 1
        case Reason.unreleasedProfile: report.unreleasedProfileStores += 1
        default: report.recent += 1
        }
    }

    /// The identifier a store folder's name stands for, when it is named as WebKit names one: the identifier in lowercase.
    static func storeIdentifier(named name: String) -> UUID? {
        guard let id = UUID(uuidString: name), id.uuidString.lowercased() == name else { return nil }
        return id
    }

    /// Why the roots cannot be swept, or nil: each must be named `WebsiteDataStore`, lie outside the state folder, and be a
    /// plain folder where it exists.
    private func rootProblem() -> String? {
        let statePath = state.root.standardizedFileURL.path + "/"
        for root in [roots.data, roots.caches] {
            guard root.lastPathComponent == "WebsiteDataStore" else { return "a store root is not a WebsiteDataStore folder" }
            guard !(root.standardizedFileURL.path + "/").hasPrefix(statePath) else { return "a store root is inside the state folder" }
            var status = stat()
            if lstat(root.path, &status) == 0, status.st_mode & S_IFMT != S_IFDIR { return "a store root is not a plain folder" }
        }
        return nil
    }

    /// Every store-shaped folder in the roots, by name, with the folders it has (`data`, `caches`). Anything else directly
    /// in a root is noted as unrecognized.
    private func listRoots(into report: inout Report) -> [String: [(label: String, url: URL)]] {
        var found: [String: [(label: String, url: URL)]] = [:]
        for (label, root) in [("data", roots.data), ("caches", roots.caches)] {
            let names = (try? FileManager.default.contentsOfDirectory(atPath: root.path)) ?? []
            for name in names.sorted() {
                let url = root.appending(path: name, directoryHint: .isDirectory)
                var status = stat()
                guard Self.storeIdentifier(named: name) != nil, lstat(url.path, &status) == 0, status.st_mode & S_IFMT == S_IFDIR else {
                    if !report.unrecognized.contains(name) { report.unrecognized.append(name) }
                    continue
                }
                found[name, default: []].append((label, url))
            }
        }
        return found
    }

    // MARK: Measuring

    /// A store's size and when anything in it last changed.
    struct Facts: Equatable {
        var bytes: Int64 = 0
        var files = 0
        var newest = Date.distantPast
    }

    /// Walks `folders` without following links: regular files' sizes, and the newest modification or status change of
    /// any entry, the folders' own included. Nil when any part cannot be read, so a store is never moved half-seen.
    static func measure(_ folders: [URL]) -> Facts? {
        var facts = Facts()
        var pending = folders.map(\.path)
        var visited = 0
        while let path = pending.popLast() {
            var status = stat()
            guard lstat(path, &status) == 0 else { return nil }
            visited += 1
            // A store far larger than any WebKit makes is left for a person to look at.
            guard visited <= 200_000 else { return nil }
            let changed = max(date(status.st_mtimespec), date(status.st_ctimespec))
            if changed > facts.newest { facts.newest = changed }
            switch status.st_mode & S_IFMT {
            case S_IFDIR:
                guard let names = try? FileManager.default.contentsOfDirectory(atPath: path) else { return nil }
                pending += names.map { path + "/" + $0 }
            case S_IFREG:
                facts.files += 1
                facts.bytes += Int64(status.st_size)
            default:
                break
            }
        }
        return facts
    }

    private static func date(_ time: timespec) -> Date {
        Date(timeIntervalSince1970: TimeInterval(time.tv_sec) + TimeInterval(time.tv_nsec) / 1e9)
    }

    // MARK: Moving

    private struct MoveFailure: Error, CustomStringConvertible {
        let description: String
    }

    private func move(_ id: UUID, name: String, facts: Facts, folders: [(label: String, url: URL)], at date: Date,
                      profileStores named: Set<UUID>, into report: inout Report) {
        let holding = state.storeHoldingRoot
        let destination = holding.appending(path: "\(name)-\(Int(date.timeIntervalSince1970))", directoryHint: .isDirectory)
        let outcome = record.hold(id, refusal: { entry in
            if named.contains(id) { return "a profile names it now" }
            return refusal(of: entry, at: date)
        }, move: {
            try Self.makeHoldingRoot(holding)
            guard mkdir(destination.path, StateDirectory.directoryMode) == 0 else {
                throw MoveFailure(description: "its holding folder cannot be made (\(String(cString: strerror(errno))))")
            }
            var moved: [String: String] = [:]
            for (index, folder) in folders.enumerated() {
                let target = destination.appending(path: folder.label).path
                if rename(folder.url.path, target) == 0 {
                    moved[folder.label] = folder.url.path
                } else if index == 0 {
                    let reason = String(cString: strerror(errno))
                    rmdir(destination.path)
                    throw MoveFailure(description: "it cannot be renamed into the holding folder (\(reason))")
                } else {
                    log("store sweep: store \(name)'s \(folder.label) folder stayed where it was (\(String(cString: strerror(errno))))")
                }
            }
            Self.writeHeldNote(in: destination, name: name, movedAt: date, facts: facts, from: moved)
        })
        switch outcome {
        case .moved:
            report.moved.append(Report.Store(name: name, bytes: facts.bytes, files: facts.files))
            log("store sweep: moved orphaned store \(name) (\(Self.size(facts.bytes)), \(facts.files) files, unchanged for "
                + "\(Self.days(date.timeIntervalSince(facts.newest)))) into \(StateDirectory.storeHoldingFolderName); it is deleted "
                + "after \(Self.days(limits.held)), and moving its folders back restores it")
        case .movedUnrecorded(let failure):
            report.moved.append(Report.Store(name: name, bytes: facts.bytes, files: facts.files))
            report.movedUnrecorded.append(name)
            log("store sweep: moved orphaned store \(name) (\(Self.size(facts.bytes)), \(facts.files) files) into "
                + "\(StateDirectory.storeHoldingFolderName), but \(failure)")
        case .inUse:
            report.inUse += 1
        case .notEligible(let reason):
            log("store sweep: left store \(name) alone: \(reason)")
        case .moveFailed(let reason):
            report.moveFailures.append(name)
            log("store sweep: left store \(name) where it was: \(reason)")
        }
    }

    /// Makes the holding folder (0700) unless it is there as a plain folder; anything else in its place stops the move.
    private static func makeHoldingRoot(_ holding: URL) throws {
        if mkdir(holding.path, StateDirectory.directoryMode) == 0 { return }
        var status = stat()
        guard errno == EEXIST, lstat(holding.path, &status) == 0, status.st_mode & S_IFMT == S_IFDIR else {
            throw MoveFailure(description: "the holding folder is not a plain folder")
        }
    }

    /// `held.json` beside the moved folders: when, how large, and where each came from, so a person can move it back.
    private static func writeHeldNote(in folder: URL, name: String, movedAt date: Date, facts: Facts, from: [String: String]) {
        let note: [String: Any] = ["version": 1, "store": name, "moved": date.formatted(.iso8601), "bytes": facts.bytes,
                                   "files": facts.files, "from": from]
        guard let data = try? JSONSerialization.data(withJSONObject: note, options: [.sortedKeys, .prettyPrinted, .withoutEscapingSlashes])
        else { return }
        let path = folder.appending(path: heldNoteName).path
        let descriptor = open(path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, StateDirectory.fileMode)
        guard descriptor >= 0 else { return }
        _ = data.withUnsafeBytes { Darwin.write(descriptor, $0.baseAddress, $0.count) }
        close(descriptor)
    }

    static let heldNoteName = "held.json"

    // MARK: Deleting what was held

    /// A holding folder's store name and the time in its name, when it is named as `move` names them.
    static func heldEntry(named name: String) -> (store: String, moved: Date)? {
        guard name.count > 37, name[name.index(name.startIndex, offsetBy: 36)] == "-" else { return nil }
        let store = String(name.prefix(36))
        guard storeIdentifier(named: store) != nil, let seconds = Int(name.dropFirst(37)), seconds > 0 else { return nil }
        return (store, Date(timeIntervalSince1970: TimeInterval(seconds)))
    }

    private func purgeHeld(at date: Date, into report: inout Report) {
        let holding = state.storeHoldingRoot
        var status = stat()
        guard lstat(holding.path, &status) == 0 else { return }
        guard status.st_mode & S_IFMT == S_IFDIR else {
            report.unrecognized.append(StateDirectory.storeHoldingFolderName)
            return
        }
        let names = (try? FileManager.default.contentsOfDirectory(atPath: holding.path)) ?? []
        for name in names.sorted() {
            let folder = holding.appending(path: name, directoryHint: .isDirectory)
            var entryStatus = stat()
            guard let held = Self.heldEntry(named: name), lstat(folder.path, &entryStatus) == 0, entryStatus.st_mode & S_IFMT == S_IFDIR else {
                report.unrecognized.append("\(StateDirectory.storeHoldingFolderName)/\(name)")
                continue
            }
            let note = Self.heldNote(in: folder)
            let moved = note.moved ?? held.moved
            guard date.timeIntervalSince(moved) >= limits.held else {
                report.stillHeld += 1
                continue
            }
            var facts = Self.measure([folder]) ?? Facts()
            if let bytes = note.bytes, let files = note.files {
                facts.bytes = bytes
                facts.files = files
            }
            do {
                try FileManager.default.removeItem(at: folder)
            } catch {
                log("store sweep: could not delete held store \(held.store) (\((error as NSError).localizedFailureReason ?? "the file system refused it"))")
                continue
            }
            report.purged.append(Report.Store(name: held.store, bytes: facts.bytes, files: facts.files))
            log("store sweep: deleted store \(held.store) (\(Self.size(facts.bytes)), \(facts.files) files), held since "
                + "\(moved.formatted(.iso8601))")
            if let id = Self.storeIdentifier(named: held.store) {
                do { try record.forgetHeld(id) } catch { log("store sweep: \(error)") }
            }
        }
    }

    /// What a holding folder's `held.json` says (when it moved, and the store's own size), when it is a small regular file.
    private static func heldNote(in folder: URL) -> (moved: Date?, bytes: Int64?, files: Int?) {
        let path = folder.appending(path: heldNoteName).path
        var status = stat()
        guard lstat(path, &status) == 0, status.st_mode & S_IFMT == S_IFREG, status.st_size <= 64 * 1024,
              let data = FileManager.default.contents(atPath: path),
              let note = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { return (nil, nil, nil) }
        let moved = (note["moved"] as? String).flatMap { try? Date($0, strategy: .iso8601) }
        return (moved, (note["bytes"] as? NSNumber)?.int64Value, (note["files"] as? NSNumber)?.intValue)
    }

    // MARK: Forgetting stores long gone

    /// Forgets record entries whose store has no folder in either root, that no profile names, that are not held or in
    /// use, and that were last opened (and released) longer ago than the holding time.
    private func prune(entries: [UUID: DataStoreRecord.Entry], found: Set<String>, named: Set<UUID>, at date: Date,
                       into report: inout Report) {
        let cutoff = date.addingTimeInterval(-limits.held)
        let gone = entries.filter { id, entry in
            !found.contains(id.uuidString.lowercased()) && !named.contains(id) && entry.held == nil && !record.isInUse(id)
                && entry.opened < cutoff && (entry.released ?? .distantPast) < cutoff
        }
        guard !gone.isEmpty else { return }
        do {
            try record.forget(Set(gone.keys))
            report.pruned = gone.count
        } catch {
            log("store sweep: \(error)")
        }
    }

    // MARK: The log

    private func finish(skipping reason: String?, _ report: Report) -> Report {
        var report = report
        report.skipped = reason
        if let reason { log("store sweep: moved nothing: \(reason)") }
        if !report.unrecognized.isEmpty {
            let shown = report.unrecognized.prefix(Self.namesLogged).map(Self.quoted).joined(separator: ", ")
            let more = report.unrecognized.count > Self.namesLogged ? " and \(report.unrecognized.count - Self.namesLogged) more" : ""
            log("store sweep: left alone \(report.unrecognized.count) entries Offstage did not record making: \(shown)\(more)")
        }
        if !report.deferred.isEmpty {
            log("store sweep: \(report.deferred.count) more orphaned stores wait for a later launch (at most "
                + "\(limits.maximumMoves) are moved per launch): \(report.deferred.joined(separator: ", "))")
        }
        if !report.unmeasurable.isEmpty {
            log("store sweep: left alone stores that could not be fully read: \(report.unmeasurable.joined(separator: ", "))")
        }
        log("store sweep: moved \(report.moved.count), deleted \(report.purged.count), still held \(report.stillHeld); left alone "
            + "\(report.profileStores) profile stores, \(report.unreleasedProfileStores) other stores opened for a profile, "
            + "\(report.recent) changed in the last day, \(report.inUse) in use, \(report.movedBackBefore) moved back, "
            + "\(report.unrecognized.count) not recorded; forgot \(report.pruned) records of stores long gone")
        return report
    }

    /// A name as the log shows it: control and format characters escaped, at most 80 characters.
    private static func quoted(_ name: String) -> String {
        var shown = ""
        for scalar in name.unicodeScalars.prefix(80) {
            switch scalar.properties.generalCategory {
            case .control, .format: shown += String(format: "\\u{%04X}", scalar.value)
            default: shown.unicodeScalars.append(scalar)
            }
        }
        return "\"" + shown + "\""
    }

    static func size(_ bytes: Int64) -> String {
        if bytes < 1024 { return "\(bytes) bytes" }
        if bytes < 1024 * 1024 { return String(format: "%.1f KB", Double(bytes) / 1024) }
        return String(format: "%.1f MB", Double(bytes) / (1024 * 1024))
    }

    /// A span in whole days, or hours under a day, rounded.
    static func days(_ interval: TimeInterval) -> String {
        let days = Int((interval / (24 * 60 * 60)).rounded())
        if days >= 1 { return days == 1 ? "1 day" : "\(days) days" }
        let hours = Int((interval / 3600).rounded())
        return hours == 1 ? "1 hour" : "\(hours) hours"
    }
}
