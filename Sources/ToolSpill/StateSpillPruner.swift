import Darwin
import Foundation
import HostShell
import MCPTools

/// Deletes spilled tool output under `<state>/spill`: a session's whole folder when the session ends for good
/// (`removeSessionFolder(forKey:activeKeys:)`, the session registry's `SpillPruning` seam), and at launch every spill file
/// older than the retention, then every session folder left empty that no session uses now (`ageOut`).
///
/// It removes only what `StateSpillStore`'s naming could have made, and never through a symbolic link:
///
/// - The spill folder is opened by the state root's real path (`realpath`) with `O_NOFOLLOW_ANY | O_DIRECTORY`, and the
///   descriptor's own path (`F_GETPATH`) must equal that real path plus `/spill`; anything else stops the whole prune.
/// - A session folder must have a name the store builds (`StateSpillStore.isSessionFolderName`). It is opened with
///   `openat(O_NOFOLLOW | O_DIRECTORY)` relative to the spill folder's descriptor, so a link is refused rather than
///   followed, and its own path must be the spill folder's plus its name.
/// - A file must have a name the store builds (`StateSpillStore.isFileName`). It is checked with
///   `fstatat(AT_SYMLINK_NOFOLLOW)` and removed with `unlinkat` relative to its folder's descriptor, so the name is
///   resolved inside that folder only; a link, another file type or someone else's file is left alone.
/// - A folder is removed with `unlinkat(AT_REMOVEDIR)`, which removes only an empty directory, so a folder holding
///   anything the prune left alone stays.
///
/// Everything left alone is counted, and the log gets counts only: no session id, file name or page text.
public struct StateSpillPruner: SpillPruning {
    /// How old a spill file must be, by modification time, for the launch's age-out to remove it: 7 days.
    public static let defaultRetention: TimeInterval = 7 * 24 * 60 * 60

    /// What one prune did. Every entry it looked at lands in exactly one count.
    public struct Report: Sendable, Equatable {
        public var removedFiles = 0
        public var removedFolders = 0
        /// Spill files the age-out kept because they are newer than the retention.
        public var keptFiles = 0
        /// Entries left alone because they are not what the store makes or are not safe to remove: symbolic links,
        /// other file types, someone else's entries, unexpected names, a key that is not a plain folder name, and a
        /// folder that a session or connection still known uses.
        public var skipped = 0
        /// Entries that could not be read or removed because a system call failed.
        public var failed = 0

        public init() {}

        /// Whether the prune found anything at all.
        public var isEmpty: Bool { self == Report() }

        /// The counts in one line, with no names in it.
        public var summary: String {
            "removed \(removedFiles) files and \(removedFolders) folders, kept \(keptFiles) newer files, "
                + "skipped \(skipped), failed \(failed)"
        }
    }

    private let state: StateDirectory
    private let log: @Sendable (String) -> Void

    /// - Parameters:
    ///   - state: The state folder whose `spill` folder is pruned.
    ///   - log: Gets one line of counts per prune that found something (never a name). The app logs it under the
    ///     host category.
    public init(state: StateDirectory, log: @escaping @Sendable (String) -> Void = { _ in }) {
        self.state = state
        self.log = log
    }

    // MARK: Ended sessions

    public func removeSessionFolder(forKey key: String, activeKeys: Set<String>) {
        let report = sessionFolderRemoval(forKey: key, activeKeys: activeKeys)
        if !report.isEmpty { log("spill: an ended session's folder: \(report.summary)") }
    }

    /// Removes every file the store wrote in the folder of the session `key` names, then the folder when that left it
    /// empty. The folder is the one the store would have written to, `safeName` of the key, so a key with `/`, `..` or
    /// other characters can only name a plain folder of the spill folder. Nothing is removed when one of `activeKeys`
    /// would use the same folder, ignoring case as the file system does.
    public func sessionFolderRemoval(forKey key: String, activeKeys: Set<String>) -> Report {
        var report = Report()
        let folder = StateSpillStore.safeName(key, fallback: "session")
        guard StateSpillStore.isSessionFolderName(folder) else {
            report.skipped += 1
            return report
        }
        let inUse = Set(activeKeys.map { StateSpillStore.safeName($0, fallback: "session").lowercased() })
        guard !inUse.contains(folder.lowercased()) else {
            report.skipped += 1
            return report
        }
        switch openSpillFolder() {
        case .missing: break
        case .unsafe: report.skipped += 1
        case .failed: report.failed += 1
        case .opened(let spill):
            defer { close(spill.descriptor) }
            prune(folderNamed: folder, in: spill, removingFilesBefore: nil, folderInUse: { false }, into: &report)
        }
        return report
    }

    // MARK: Age-out

    /// Removes every spill file whose modification time is more than `retention` before `now`, in every session
    /// folder, then every session folder left empty, unless `activeKeys` (read again before each folder is removed)
    /// says a session or connection uses it. Logs the counts and the time it took.
    @discardableResult
    public func ageOut(
        olderThan retention: TimeInterval = StateSpillPruner.defaultRetention, now: Date = Date(),
        activeKeys: () -> Set<String>
    ) -> Report {
        let started = ContinuousClock.now
        let report = agedOutReport(cutoff: now.addingTimeInterval(-retention), activeKeys: activeKeys)
        let milliseconds = Int(((ContinuousClock.now - started) / .milliseconds(1)).rounded())
        log("spill: launch age-out (files older than \(Int(retention / 86_400)) days) in \(milliseconds) ms: \(report.summary)")
        return report
    }

    private func agedOutReport(cutoff: Date, activeKeys: () -> Set<String>) -> Report {
        var report = Report()
        let spill: OpenFolder
        switch openSpillFolder() {
        case .missing: return report
        case .unsafe: report.skipped += 1; return report
        case .failed: report.failed += 1; return report
        case .opened(let opened): spill = opened
        }
        defer { close(spill.descriptor) }
        guard let names = Self.entryNames(in: spill.descriptor) else {
            report.failed += 1
            return report
        }
        for name in names.sorted() {
            guard StateSpillStore.isSessionFolderName(name) else {
                report.skipped += 1
                continue
            }
            let folderInUse = {
                Set(activeKeys().map { StateSpillStore.safeName($0, fallback: "session").lowercased() }).contains(name.lowercased())
            }
            prune(folderNamed: name, in: spill, removingFilesBefore: cutoff, folderInUse: folderInUse, into: &report)
        }
        return report
    }

    // MARK: One folder

    /// Removes the store's files in `name` (all of them, or with `cutoff` only those modified before it), then the
    /// folder itself unless `folderInUse` says otherwise just before; `unlinkat(AT_REMOVEDIR)` keeps a folder that is not
    /// empty.
    private func prune(
        folderNamed name: String, in spill: OpenFolder, removingFilesBefore cutoff: Date?, folderInUse: () -> Bool,
        into report: inout Report
    ) {
        let folder = openat(spill.descriptor, name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard folder >= 0 else {
            switch errno {
            case ENOENT: break
            case ELOOP, ENOTDIR: report.skipped += 1
            default: report.failed += 1
            }
            return
        }
        defer { close(folder) }
        var status = stat()
        guard fstat(folder, &status) == 0 else {
            report.failed += 1
            return
        }
        guard status.st_mode & S_IFMT == S_IFDIR, status.st_uid == getuid(),
              Self.descriptorPath(folder) == spill.path + "/" + name else {
            report.skipped += 1
            return
        }
        guard let names = Self.entryNames(in: folder) else {
            report.failed += 1
            return
        }
        for file in names {
            pruneFile(named: file, in: folder, removingBefore: cutoff, into: &report)
        }
        guard !folderInUse() else { return }
        if unlinkat(spill.descriptor, name, AT_REMOVEDIR) == 0 {
            report.removedFolders += 1
            return
        }
        switch errno {
        case ENOENT, ENOTEMPTY, EEXIST: break
        case ENOTDIR: report.skipped += 1
        default: report.failed += 1
        }
    }

    private func pruneFile(named name: String, in folder: Int32, removingBefore cutoff: Date?, into report: inout Report) {
        guard StateSpillStore.isFileName(name) else {
            report.skipped += 1
            return
        }
        var status = stat()
        guard fstatat(folder, name, &status, AT_SYMLINK_NOFOLLOW) == 0 else {
            if errno != ENOENT { report.failed += 1 }
            return
        }
        guard status.st_mode & S_IFMT == S_IFREG, status.st_uid == getuid() else {
            report.skipped += 1
            return
        }
        if let cutoff {
            let modified = Double(status.st_mtimespec.tv_sec) + Double(status.st_mtimespec.tv_nsec) / 1_000_000_000
            guard modified < cutoff.timeIntervalSince1970 else {
                report.keptFiles += 1
                return
            }
        }
        if unlinkat(folder, name, 0) == 0 {
            report.removedFiles += 1
        } else if errno != ENOENT {
            report.failed += 1
        }
    }

    // MARK: The spill folder

    private struct OpenFolder {
        let descriptor: Int32
        /// The folder's real path, as its descriptor reports it.
        let path: String
    }

    private enum Opening {
        case opened(OpenFolder)
        /// There is no state folder or no spill folder: nothing to prune.
        case missing
        /// The spill folder is a link, not a directory, someone else's, or not where the state root's real path says.
        case unsafe
        case failed
    }

    private func openSpillFolder() -> Opening {
        guard let root = Self.realPath(state.root.path) else { return errno == ENOENT ? .missing : .failed }
        let expected = root + "/" + StateSpillStore.folderName
        let descriptor = open(expected, O_RDONLY | O_DIRECTORY | O_NOFOLLOW_ANY | O_CLOEXEC)
        guard descriptor >= 0 else {
            switch errno {
            case ENOENT: return .missing
            case ELOOP, ENOTDIR: return .unsafe
            default: return .failed
            }
        }
        var status = stat()
        guard fstat(descriptor, &status) == 0 else {
            close(descriptor)
            return .failed
        }
        guard status.st_mode & S_IFMT == S_IFDIR, status.st_uid == getuid(), Self.descriptorPath(descriptor) == expected else {
            close(descriptor)
            return .unsafe
        }
        return .opened(OpenFolder(descriptor: descriptor, path: expected))
    }

    // MARK: System calls

    /// `realpath(3)` of `path`, or nil with `errno` set.
    private static func realPath(_ path: String) -> String? {
        guard let resolved = realpath(path, nil) else { return nil }
        defer { free(resolved) }
        return String(cString: resolved)
    }

    /// The path the kernel holds for an open descriptor (`F_GETPATH`).
    private static func descriptorPath(_ descriptor: Int32) -> String? {
        var buffer = [CChar](repeating: 0, count: Int(MAXPATHLEN))
        let result = buffer.withUnsafeMutableBytes { fcntl(descriptor, F_GETPATH, $0.baseAddress!) }
        guard result == 0 else { return nil }
        return buffer.withUnsafeBufferPointer { String(cString: $0.baseAddress!) }
    }

    /// The names in the directory open at `descriptor`, without `.` and `..`, read through a duplicate so the caller's
    /// descriptor stays open; nil when it cannot be read.
    private static func entryNames(in descriptor: Int32) -> [String]? {
        let copy = dup(descriptor)
        guard copy >= 0 else { return nil }
        guard let stream = fdopendir(copy) else {
            close(copy)
            return nil
        }
        defer { closedir(stream) }
        var names: [String] = []
        while let entry = readdir(stream) {
            let length = Int(entry.pointee.d_namlen)
            let name = withUnsafeBytes(of: entry.pointee.d_name) { bytes in
                String(decoding: bytes.prefix(length), as: UTF8.self)
            }
            if name != "." && name != ".." { names.append(name) }
        }
        return names
    }
}
