import Darwin
import Foundation
import Synchronization

/// Where each profile's saved logins live (ofs-5mq.2): the identifier of one persistent WebKit data store per profile
/// identity (`ProfileIdentity.storeKey`), kept in the state folder as `profile-stores.json`.
///
/// ```json
/// {"version": 1, "stores": {"name:work": "0F6B2C8E-...", "folder:/users/me/site": "8C1D93A0-..."}}
/// ```
///
/// - A profile gets its identifier the first time one of its sessions needs a browser (`storeID(for:)`) and keeps it
///   from then on, across restarts. The file is created then. Every write goes through the writer the app passes
///   (`StateDirectory.write`: 0600, written beside the file and renamed into place).
/// - Keys are identities, never names: a folder's shown name carries only 48 bits of its key. A renamed profile keeps
///   its logins only because the Profiles pane moves its entry (`update`); a moved or renamed folder is a new identity.
/// - A folder key holds a full path, and an identifier names one person's store, so neither reaches a log, a reply or a
///   failure's description: a failure says what is wrong with the file, not what is in it or where it is.
/// - The file is read again on every use (it is small, and used when a browser is created and when the Profiles pane
///   renames a profile), all under one lock, so two writers in the app never lose each other's entry. Other top-level
///   keys are kept when it is written, for later versions.
/// - A file that cannot be used (unreadable, not a JSON object, no `"version": 1`, a `stores` that is not an object of
///   identifiers, over 1 MiB) is never written over: that would orphan every profile's saved logins. `storeID(for:)`
///   throws instead, and the session runs without saved logins until the file is fixed.
/// - Nothing here deletes a store or an entry by itself. The launch's store sweep (ofs-5mq.3) reads every identifier here
///   (`allStoreIDs`) and never moves one of them.
public final class ProfileStoreMap: Sendable {
    /// The file's name in the state folder.
    public static let fileName = "profile-stores.json"
    /// Larger files are not read.
    static let maximumBytes = 1 << 20

    /// Why the map could not answer. The descriptions hold no key, identifier or path.
    public enum Failure: Error, Equatable, CustomStringConvertible, Sendable {
        /// The file is there but cannot be used; the reason says why in words.
        case unusable(String)
        /// The new content could not be written; the reason has no path in it.
        case notWritten(String)

        public var description: String {
            switch self {
            case .unusable(let reason): "\(ProfileStoreMap.fileName) cannot be used: \(reason)"
            case .notWritten(let reason): "\(ProfileStoreMap.fileName) could not be written: \(reason)"
            }
        }
    }

    let file: URL
    private let write: @Sendable (Data) throws -> Void
    private let lock = Mutex(())

    /// - Parameters:
    ///   - file: `profile-stores.json` in the state folder.
    ///   - write: writes the whole file (the app's is `StateDirectory.write(_:named:)`, 0600 and atomic). What it throws is
    ///     reported by its errno only, since a state folder error names its path.
    public init(file: URL, write: @escaping @Sendable (Data) throws -> Void) {
        self.file = file
        self.write = write
    }

    /// The identifier of the store for `storeKey`'s profile: the saved one, or a new one, saved before it is returned.
    public func storeID(for storeKey: String) throws(Failure) -> UUID {
        try lock.withLock { _ throws(Failure) in
            var contents = try read()
            if let saved = contents.stores[storeKey] { return saved }
            let made = UUID()
            contents.stores[storeKey] = made
            try save(contents)
            return made
        }
    }

    /// The identifier saved for `storeKey`'s profile; nil when it has none yet or the file cannot be used. Saves nothing.
    public func existingStoreID(for storeKey: String) -> UUID? {
        lock.withLock { _ in (try? read())?.stores[storeKey] }
    }

    /// Every entry, by store key; empty when the file is missing or cannot be used. Saves nothing. For the places that
    /// name a store's profile (the passkeys Settings and `status` list, ofs-0y0.19), never for a log.
    public func entries() -> [String: UUID] {
        lock.withLock { _ in (try? read())?.stores ?? [:] }
    }

    /// Every store identifier the file names, for the launch's store sweep (ofs-5mq.3), which never moves one of them.
    /// Throws when the file cannot be used, so the sweep moves nothing rather than take a profile's store for an orphan.
    public func allStoreIDs() throws(Failure) -> Set<UUID> {
        try lock.withLock { _ throws(Failure) in Set(try read().stores.values) }
    }

    /// Sets each key's entry to its identifier, or removes it for nil, in one write. Nothing is written when the file
    /// cannot be used, or when nothing would change.
    public func update(_ changes: [String: UUID?]) throws(Failure) {
        try lock.withLock { _ throws(Failure) in
            var contents = try read()
            let before = contents.stores
            for (key, identifier) in changes { contents.stores[key] = identifier }
            guard contents.stores != before else { return }
            try save(contents)
        }
    }

    // MARK: The file

    /// The file's entries and the top-level keys it has besides them.
    struct Contents {
        var stores: [String: UUID] = [:]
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
            guard let text = value as? String, let identifier = UUID(uuidString: text) else {
                throw .unusable("an entry of \"stores\" is not a store identifier")
            }
            contents.stores[key] = identifier
        }
        contents.others = top.filter { $0.key != "version" && $0.key != "stores" }
        return contents
    }

    private func save(_ contents: Contents) throws(Failure) {
        var top = contents.others
        top["version"] = 1
        top["stores"] = contents.stores.mapValues(\.uuidString)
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
        let nsError = error as NSError
        if nsError.domain == NSPOSIXErrorDomain { return String(cString: strerror(Int32(nsError.code))) }
        if let underlying = nsError.userInfo[NSUnderlyingErrorKey] as? NSError, underlying.domain == NSPOSIXErrorDomain {
            return String(cString: strerror(Int32(underlying.code)))
        }
        if let code = Self.errnoCode(in: String(describing: error)) { return String(cString: strerror(code)) }
        return "the file system refused it"
    }

    /// The `errno N` a state folder failure's description ends with, if any.
    private static func errnoCode(in text: String) -> Int32? {
        guard let range = text.range(of: "(errno ", options: .backwards) else { return nil }
        let digits = text[range.upperBound...].prefix { $0.isNumber }
        return Int32(digits)
    }
}
