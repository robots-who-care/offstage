import Foundation

/// Offstage's state folder, `~/Library/Application Support/Offstage`, and the permission rules
/// for everything in it: directories 0700, files 0600, nothing readable by other users.
///
/// Everything the app persists (history, spill files, counters) goes under this one root, so a
/// single check at launch can make the whole tree private again after a restore, a copy or a
/// module that forgot to set modes. The app makes the root private on the launch path
/// (`prepareRoot()`) and checks the rest of the tree off it (`repairPermissions()`), because the
/// tree grows with every spilled read and a walk of 2,000 entries took about 60 ms of launch.
public struct StateDirectory: Sendable {
    /// The mode of every directory in the tree.
    public static let directoryMode: mode_t = 0o700
    /// The mode of every regular file in the tree.
    public static let fileMode: mode_t = 0o600

    /// A mode change `repairPermissions()` made.
    public struct Repair: Sendable, Equatable, Codable {
        public let path: String
        public let was: String
        public let now: String
    }

    /// What `repairPermissions()` found.
    public struct RepairReport: Sendable, Equatable, Codable {
        public let repaired: [Repair]
        /// Entries left alone: symbolic links (a `chmod` would follow them out of the tree),
        /// other file types, and entries owned by someone else.
        public let skipped: [String]
    }

    public enum Failure: Error, CustomStringConvertible {
        case invalidName(String)
        case notADirectory(String)
        case system(operation: String, path: String, code: Int32)

        public var description: String {
            switch self {
            case .invalidName(let name): "'\(name)' is not a plain file name"
            case .notADirectory(let path): "\(path) exists and is not a directory"
            case .system(let operation, let path, let code):
                "\(operation) failed for \(path): \(String(cString: strerror(code))) (errno \(code))"
            }
        }
    }

    /// The root folder.
    public let root: URL

    public init(root: URL) {
        self.root = root
    }

    /// `~/Library/Application Support/Offstage` for the current user.
    public static func standard() -> StateDirectory {
        let applicationSupport = FileManager.default.homeDirectoryForCurrentUser
            .appending(path: "Library/Application Support", directoryHint: .isDirectory)
        return StateDirectory(root: applicationSupport.appending(path: "Offstage", directoryHint: .isDirectory))
    }

    /// Creates the root with mode 0700 if it is missing, then makes every mode in the tree
    /// right, in one call (tests and tools; the app splits it, see `prepareRoot()`).
    @discardableResult
    public func prepare() throws(Failure) -> RepairReport {
        try createDirectory(at: root)
        return try repairPermissions()
    }

    /// Creates the root with mode 0700 if it is missing and makes the root's own mode right, nothing below it. A
    /// private root keeps other users out of everything in it whatever the entries' own modes, so the app calls this on
    /// the launch path, before any module writes, and leaves the walk of the tree (`repairPermissions()`) to a
    /// background queue.
    @discardableResult
    public func prepareRoot() throws(Failure) -> RepairReport {
        try createDirectory(at: root)
        return switch try repairMode(at: root.path) {
        case .repaired(let repair): RepairReport(repaired: [repair], skipped: [])
        case .skipped: RepairReport(repaired: [], skipped: [root.path])
        case .right, .gone: RepairReport(repaired: [], skipped: [])
        }
    }

    /// Creates `name` under the root with mode 0700 and returns it.
    public func subdirectory(named name: String) throws(Failure) -> URL {
        try requirePlainName(name)
        let url = root.appending(path: name, directoryHint: .isDirectory)
        try createDirectory(at: url)
        return url
    }

    /// Writes `data` to `name` under the root with mode 0600. The file is written beside its
    /// destination and renamed into place, so a reader sees the old or the new content, never
    /// a partial write.
    public func write(_ data: Data, named name: String) throws(Failure) {
        try requirePlainName(name)
        let destination = root.appending(path: name).path
        let temporary = root.appending(path: ".\(name).writing").path
        unlink(temporary)
        let descriptor = open(temporary, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, Self.fileMode)
        guard descriptor >= 0 else { throw .system(operation: "open", path: temporary, code: errno) }
        let written = data.withUnsafeBytes { Darwin.write(descriptor, $0.baseAddress, $0.count) }
        let writeError = errno
        close(descriptor)
        guard written == data.count else {
            unlink(temporary)
            throw .system(operation: "write", path: temporary, code: writeError)
        }
        guard rename(temporary, destination) == 0 else {
            let renameError = errno
            unlink(temporary)
            throw .system(operation: "rename", path: destination, code: renameError)
        }
    }

    /// Sets every directory under the root (and the root) to 0700 and every regular file to
    /// 0600. Symbolic links are never followed or changed. An entry that disappears during the
    /// walk (a spill file a session removed, a write's temporary file renamed into place) is
    /// passed over, since the app's sessions may be running while it walks.
    public func repairPermissions() throws(Failure) -> RepairReport {
        var repaired: [Repair] = []
        var skipped: [String] = []
        for path in try entryPaths() {
            switch try repairMode(at: path) {
            case .repaired(let repair): repaired.append(repair)
            case .skipped: skipped.append(path)
            case .right, .gone: break
            }
        }
        return RepairReport(repaired: repaired, skipped: skipped)
    }

    /// What `repairMode` did with one entry.
    private enum ModeOutcome {
        case right, gone, skipped
        case repaired(Repair)
    }

    /// Makes one entry's mode right. `.skipped` is a link, another file type or someone else's
    /// entry; `.gone` an entry that no longer exists.
    private func repairMode(at path: String) throws(Failure) -> ModeOutcome {
        var status = stat()
        guard lstat(path, &status) == 0 else {
            if errno == ENOENT { return .gone }
            throw .system(operation: "lstat", path: path, code: errno)
        }
        guard status.st_uid == getuid(), let wanted = Self.wantedMode(for: status.st_mode) else { return .skipped }
        let current = status.st_mode & 0o7777
        guard current != wanted else { return .right }
        guard chmod(path, wanted) == 0 else {
            if errno == ENOENT { return .gone }
            throw .system(operation: "chmod", path: path, code: errno)
        }
        return .repaired(Repair(path: path, was: Self.octal(current), now: Self.octal(wanted)))
    }

    private static func wantedMode(for fileType: mode_t) -> mode_t? {
        switch fileType & S_IFMT {
        case S_IFDIR: directoryMode
        case S_IFREG: fileMode
        default: nil
        }
    }

    private static func octal(_ mode: mode_t) -> String {
        "0" + String(mode, radix: 8)
    }

    /// The root and everything below it, parents before children. A symbolic link is listed
    /// but never entered.
    private func entryPaths() throws(Failure) -> [String] {
        var paths = [root.path]
        var pending = [root.path]
        while let directory = pending.popLast() {
            let names: [String]
            do {
                names = try FileManager.default.contentsOfDirectory(atPath: directory)
            } catch {
                // A folder below the root that went away since it was listed is passed over.
                if directory != root.path, access(directory, F_OK) != 0, errno == ENOENT { continue }
                throw .system(operation: "list", path: directory, code: EIO)
            }
            for name in names.sorted() {
                let path = directory + "/" + name
                paths.append(path)
                var status = stat()
                if lstat(path, &status) == 0, status.st_mode & S_IFMT == S_IFDIR { pending.append(path) }
            }
        }
        return paths
    }

    private func createDirectory(at url: URL) throws(Failure) {
        let path = url.path
        if mkdir(path, Self.directoryMode) == 0 { return }
        let creationError = errno
        var status = stat()
        guard creationError == EEXIST, lstat(path, &status) == 0 else {
            throw .system(operation: "mkdir", path: path, code: creationError)
        }
        guard status.st_mode & S_IFMT == S_IFDIR else { throw .notADirectory(path) }
    }

    private func requirePlainName(_ name: String) throws(Failure) {
        guard !name.isEmpty, name != ".", name != "..", !name.contains("/") else { throw .invalidName(name) }
    }
}
