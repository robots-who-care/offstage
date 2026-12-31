import Foundation

extension StateDirectory {
    /// The folder under the state root that holds each session's downloads, one folder per session (ofs-xqd.7).
    public static let downloadsFolderName = "downloads"

    /// The downloads folder's address; the folder is made when the first download arrives.
    public var downloadsRoot: URL { root.appending(path: Self.downloadsFolderName, directoryHint: .isDirectory) }
}

/// Removes old downloads at launch (ofs-xqd.7): a download is a statement or a backup, and nothing else removes it.
///
/// Every regular file under `<root>/<session>/` older than `retention` (7 days, as for spilled replies) is deleted, then
/// every session folder left empty. Only regular files and plain folders directly under the root are touched; a symbolic
/// link, in any place, is skipped and never followed.
public enum DownloadsAgeOut {
    public static let retention: TimeInterval = 7 * 24 * 60 * 60

    public struct Result: Sendable, Equatable {
        public var removedFiles = 0
        public var removedFolders = 0
        public var skipped = 0
    }

    @discardableResult
    public static func run(root: URL, now: Date = Date(), retention: TimeInterval = DownloadsAgeOut.retention) -> Result {
        var result = Result()
        let manager = FileManager.default
        let keys: [URLResourceKey] = [.isRegularFileKey, .isDirectoryKey, .isSymbolicLinkKey, .contentModificationDateKey]
        guard let sessions = try? manager.contentsOfDirectory(at: root, includingPropertiesForKeys: keys, options: []) else { return result }
        let cutoff = now.addingTimeInterval(-retention)
        for folder in sessions {
            guard let values = try? folder.resourceValues(forKeys: Set(keys)), values.isSymbolicLink != true, values.isDirectory == true else {
                result.skipped += 1
                continue
            }
            let entries = (try? manager.contentsOfDirectory(at: folder, includingPropertiesForKeys: keys, options: [])) ?? []
            for entry in entries {
                guard let entryValues = try? entry.resourceValues(forKeys: Set(keys)), entryValues.isSymbolicLink != true,
                      entryValues.isRegularFile == true else {
                    result.skipped += 1
                    continue
                }
                if let modified = entryValues.contentModificationDate, modified < cutoff, (try? manager.removeItem(at: entry)) != nil {
                    result.removedFiles += 1
                }
            }
            // `rmdir` semantics: only an empty folder goes.
            if (try? manager.contentsOfDirectory(atPath: folder.path))?.isEmpty == true, rmdir(folder.path) == 0 {
                result.removedFolders += 1
            }
        }
        return result
    }
}
