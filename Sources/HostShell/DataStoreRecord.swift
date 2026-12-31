import Darwin
import Foundation
import Synchronization

/// The record of the persistent WebKit data stores Offstage opens (ofs-5mq.3), kept in the state folder as
/// `data-stores.json`:
///
/// ```json
/// {"version": 1, "stores": {
///   "0F6B2C8E-…": {"purpose": "profile", "opened": "2026-12-31T10:00:00Z"},
///   "8C1D93A0-…": {"purpose": "dev", "opened": "2026-12-20T09:00:00Z", "held": "2026-12-22T08:00:00Z"}}}
/// ```
///
/// - The session registry notes every persistent store before the engine opens it (`willOpen`), so a store folder whose
///   identifier is listed here is one Offstage opened. The launch's store sweep (`StoreSweep`) considers no other folder.
/// - `purpose` is `profile` (a profile's saved logins) or `dev` (the dev hook's store, for end-to-end runs). `opened` is
///   the last time a browser opened it, kept to the hour.
/// - `released`: Offstage removed the profile entry that named the store (the dev hook `--dev-forget-profile-store`). The
///   sweep never moves a store opened for a profile unless it is released, so a profile map the person edited, lost or
///   broke never makes a profile's logins look orphaned.
/// - `held`: the sweep moved the store to the holding folder. A store the sweep moved that is back in WebKit's folder (a
///   person moved it back) is left alone; the entry goes when the holding copy is deleted (`forgetHeld`).
/// - Stores opened in this process are in use for its whole life, since the engine keeps every store object it opens
///   (`isInUse`); the sweep's move runs under the same lock as `willOpen`, so no store opens while it moves.
/// - Written through the state folder's writer (0600, renamed into place), read again on every use, all under one lock.
///   Top-level keys and entries this version cannot read are kept as they are when it writes. A file that cannot be used
///   (unreadable, not a JSON object, no `"version": 1`, no `"stores"` object, over 1 MiB) is never written over, and the
///   sweep moves nothing while it cannot be used.
/// - An identifier stands for a profile's logins, so no failure's description names one, or the file's path.
public final class DataStoreRecord: Sendable {
    /// The file's name in the state folder.
    public static let fileName = "data-stores.json"
    /// Larger files are not read.
    static let maximumBytes = 1 << 20
    /// How stale `opened` may get before a new open writes it again.
    static let openedResolution: TimeInterval = 60 * 60

    /// What a store was opened for.
    public enum Purpose: String, Sendable, Equatable {
        case profile, dev
    }

    /// What the record says about one store.
    public struct Entry: Sendable, Equatable {
        public var purpose: Purpose
        /// The last time a browser opened it (to the hour).
        public var opened: Date
        /// When Offstage removed the profile entry that named it; nil while a profile may still name it.
        public var released: Date?
        /// When the sweep moved it to the holding folder; nil while it is where WebKit keeps it.
        public var held: Date?

        public init(purpose: Purpose, opened: Date, released: Date? = nil, held: Date? = nil) {
            self.purpose = purpose
            self.opened = opened
            self.released = released
            self.held = held
        }
    }

    /// Why the record could not answer or be written. The descriptions hold no identifier or path.
    public enum Failure: Error, Equatable, CustomStringConvertible, Sendable {
        case unusable(String)
        case notWritten(String)

        public var description: String {
            switch self {
            case .unusable(let reason): "\(DataStoreRecord.fileName) cannot be used: \(reason)"
            case .notWritten(let reason): "\(DataStoreRecord.fileName) could not be written: \(reason)"
            }
        }
    }

    /// What a move under the record's lock came to (`hold`).
    public enum HoldOutcome: Sendable, Equatable {
        /// Moved, and the record says so.
        case moved
        /// Moved, but the record could not say so: the store is in the holding folder all the same.
        case movedUnrecorded(Failure)
        /// Opened in this process: left alone.
        case inUse
        /// No longer a store the sweep may move (the reason in words): left alone.
        case notEligible(String)
        /// The move itself failed (the reason in words): the store stays where it was.
        case moveFailed(String)
    }

    let file: URL
    private let write: @Sendable (Data) throws -> Void
    private let now: @Sendable () -> Date
    /// The stores opened in this process.
    private let opened = Mutex<Set<UUID>>([])

    /// - Parameters:
    ///   - file: `data-stores.json` in the state folder.
    ///   - now: the clock; tests pass their own.
    ///   - write: writes the whole file (the app's is `StateDirectory.write(_:named:)`, 0600 and atomic). What it throws
    ///     is reported by its errno only, since a state folder error names its path.
    public init(file: URL, now: @escaping @Sendable () -> Date = Date.init, write: @escaping @Sendable (Data) throws -> Void) {
        self.file = file
        self.now = now
        self.write = write
    }

    /// The record in `stateDirectory`, written as every state file is.
    public convenience init(stateDirectory: StateDirectory, now: @escaping @Sendable () -> Date = Date.init) {
        self.init(file: stateDirectory.root.appending(path: Self.fileName), now: now) { data in
            try stateDirectory.write(data, named: Self.fileName)
        }
    }

    // MARK: Opening and releasing (the session registry)

    /// Notes `store` before the engine opens it, and marks it in use for this process's life. A store the record lists as
    /// released or held is listed as opened again: something named it and opened it.
    public func willOpen(_ store: UUID, purpose: Purpose) throws(Failure) {
        try opened.withLock { inUse throws(Failure) in
            inUse.insert(store)
            var contents = try read()
            let date = now()
            let before = contents.entries[store]
            var entry = before ?? Entry(purpose: purpose, opened: date)
            entry.purpose = purpose
            entry.released = nil
            entry.held = nil
            if let before, date.timeIntervalSince(before.opened) >= Self.openedResolution { entry.opened = date }
            guard entry != before else { return }
            contents.entries[store] = entry
            try save(contents)
        }
    }

    /// Notes that Offstage removed the profile entry naming `store`. A store the record does not list stays unlisted.
    public func released(_ store: UUID) throws(Failure) {
        try opened.withLock { _ throws(Failure) in
            var contents = try read()
            guard var entry = contents.entries[store], entry.released == nil else { return }
            entry.released = now()
            contents.entries[store] = entry
            try save(contents)
        }
    }

    /// Whether `store` was opened in this process.
    public func isInUse(_ store: UUID) -> Bool {
        opened.withLock { $0.contains(store) }
    }

    // MARK: The sweep

    /// Every entry the record can read.
    public func entries() throws(Failure) -> [UUID: Entry] {
        try opened.withLock { _ throws(Failure) in try read().entries }
    }

    /// Runs `move` for `store` while nothing in this process has opened it and `refusal` finds nothing against its entry
    /// as the record says now, then marks it held, all under the lock `willOpen` takes.
    public func hold(_ store: UUID, refusal: (Entry) -> String?, move: () throws -> Void) -> HoldOutcome {
        opened.withLock { inUse in
            guard !inUse.contains(store) else { return .inUse }
            var contents: Contents
            do throws(Failure) { contents = try read() } catch { return .notEligible(error.description) }
            guard var entry = contents.entries[store] else { return .notEligible("the record no longer lists it") }
            if let reason = refusal(entry) { return .notEligible(reason) }
            do { try move() } catch { return .moveFailed(String(describing: error)) }
            entry.held = now()
            contents.entries[store] = entry
            do throws(Failure) { try save(contents) } catch { return .movedUnrecorded(error) }
            return .moved
        }
    }

    /// Forgets `store` once its holding copy is deleted, if the record still lists it as held.
    public func forgetHeld(_ store: UUID) throws(Failure) {
        try opened.withLock { _ throws(Failure) in
            var contents = try read()
            guard contents.entries[store]?.held != nil else { return }
            contents.entries[store] = nil
            try save(contents)
        }
    }

    /// Forgets the entries of `stores` (the sweep's pruning of stores long gone), unless opened in this process since.
    public func forget(_ stores: Set<UUID>) throws(Failure) {
        try opened.withLock { inUse throws(Failure) in
            var contents = try read()
            let before = contents.entries.count
            for store in stores where !inUse.contains(store) { contents.entries[store] = nil }
            guard contents.entries.count != before else { return }
            try save(contents)
        }
    }

    // MARK: The file

    /// The entries the record can read, and what it keeps as it found it.
    struct Contents {
        var entries: [UUID: Entry] = [:]
        /// Entries this version cannot read, by key, kept for a later version.
        var unread: [String: Any] = [:]
        var others: [String: Any] = [:]
    }

    private func read() throws(Failure) -> Contents {
        var status = stat()
        guard stat(file.path, &status) == 0 else {
            if errno == ENOENT { return Contents() }
            throw .unusable("it cannot be read (\(String(cString: strerror(errno))))")
        }
        guard status.st_size <= Self.maximumBytes else { throw .unusable("it is larger than \(Self.maximumBytes / 1024) KiB") }
        guard let data = FileManager.default.contents(atPath: file.path) else { throw .unusable("it cannot be read") }
        return try Self.parse(data)
    }

    static func parse(_ data: Data) throws(Failure) -> Contents {
        guard let top = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
            throw .unusable("it is not a JSON object")
        }
        guard let version = top["version"] as? NSNumber, CFGetTypeID(version) == CFNumberGetTypeID(), version == 1 else {
            throw .unusable("its \"version\" is not 1")
        }
        guard let stores = top["stores"] as? [String: Any] else { throw .unusable("it has no \"stores\" object") }
        var contents = Contents()
        for (key, value) in stores {
            if let store = UUID(uuidString: key), let entry = entry(from: value) {
                contents.entries[store] = entry
            } else {
                contents.unread[key] = value
            }
        }
        contents.others = top.filter { $0.key != "version" && $0.key != "stores" }
        return contents
    }

    private static func entry(from value: Any) -> Entry? {
        guard let object = value as? [String: Any], let purpose = (object["purpose"] as? String).flatMap(Purpose.init(rawValue:)),
              let opened = date(object["opened"]) else { return nil }
        let released = object["released"].map { date($0) }
        let held = object["held"].map { date($0) }
        // A date that is there but cannot be read makes the entry unreadable, not one with no date.
        if released == .some(nil) || held == .some(nil) { return nil }
        return Entry(purpose: purpose, opened: opened, released: released ?? nil, held: held ?? nil)
    }

    private static func date(_ value: Any?) -> Date? {
        (value as? String).flatMap { try? Date($0, strategy: .iso8601) }
    }

    private static func text(_ date: Date) -> String { date.formatted(.iso8601) }

    private func save(_ contents: Contents) throws(Failure) {
        var stores = contents.unread
        for (store, entry) in contents.entries {
            var object: [String: Any] = ["purpose": entry.purpose.rawValue, "opened": Self.text(entry.opened)]
            if let released = entry.released { object["released"] = Self.text(released) }
            if let held = entry.held { object["held"] = Self.text(held) }
            stores[store.uuidString] = object
        }
        var top = contents.others
        top["version"] = 1
        top["stores"] = stores
        let data: Data
        do {
            data = try JSONSerialization.data(withJSONObject: top, options: [.sortedKeys, .prettyPrinted, .withoutEscapingSlashes])
        } catch {
            throw .notWritten("it could not be encoded")
        }
        do {
            try write(data + Data("\n".utf8))
        } catch {
            throw .notWritten(Self.errnoWords(of: error))
        }
    }

    /// An error in words without its path: the POSIX code's message when there is one, else a generic phrase.
    static func errnoWords(of error: any Error) -> String {
        if case .system(_, _, let code) = error as? StateDirectory.Failure { return String(cString: strerror(code)) }
        let nsError = error as NSError
        if nsError.domain == NSPOSIXErrorDomain { return String(cString: strerror(Int32(nsError.code))) }
        return "the file system refused it"
    }
}
