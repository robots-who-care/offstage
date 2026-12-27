import Darwin
import Foundation
import RelayWire
import Synchronization

/// The profile map (ofs-5mq.1): `profiles.json` in Offstage's state folder, mapping project folders to profiles.
///
/// ```json
/// {"version": 1, "folders": {"~/clients/acme": "acme", "/Volumes/Work/site": "work"}}
/// ```
///
/// - Keys are absolute paths, `~` or `~/...`, canonicalized like the folder profile (`CanonicalFolder`). An entry
///   covers its folder and every folder below it; the longest match by whole components wins.
/// - Values are profile names (`ProfileName`), compared without regard to case.
/// - A key that is not absolute (or `~user/...`) is ignored: nobody can tell which folder it means. A value that is
///   not a valid name keeps its entry, so a session in that folder is refused (the person meant to map it) instead of
///   quietly getting another profile. Two keys naming one folder with different profiles count as such an entry.
/// - Other top-level keys are ignored, so later versions can add settings beside `folders`.
struct ProfileMap: Equatable, Sendable {
    /// What an entry maps its folder to.
    enum Target: Equatable, Sendable {
        case profile(ProfileName)
        /// The entry names no usable profile; a session it covers is refused with this reason.
        case invalid(reason: String)
    }

    struct Entry: Equatable, Sendable {
        /// The key as the file spells it.
        var written: String
        var folder: CanonicalFolder
        var target: Target
    }

    var entries: [Entry]
    /// One line per ignored or unusable entry, for the log and `status --json`.
    var problems: [String]

    /// Usable entries (those that map to a valid profile).
    var usableCount: Int { entries.filter { if case .profile = $0.target { true } else { false } }.count }

    /// The entry with the longest key that is `folder` or one of its parents, by whole components.
    func match(_ folder: CanonicalFolder) -> Entry? {
        let components = folder.keyComponents
        return entries
            .filter { components.starts(with: $0.folder.keyComponents) }
            .max { $0.folder.keyComponents.count < $1.folder.keyComponents.count }
    }

    /// What reading the file gave.
    enum Load: Equatable, Sendable {
        /// No file: there is no map.
        case absent
        case loaded(ProfileMap)
        /// The file cannot be used at all; the reason is Offstage's text, without the file's path.
        case malformed(reason: String)
    }

    /// The largest file read; a bigger one is malformed.
    static let maximumBytes = 1 << 20
    /// How much of a key a problem line quotes: keys are paths, so more than a value.
    static let keyQuoteLimit = 400

    /// A key as a reply to the agent shows it: `…/` and the last component (`~`, `/` and a one-component key as they
    /// are), so the agent never sees the rest of a path from the person's configuration (`status` keeps the whole key).
    static func shortKey(_ written: String) -> String {
        let components = written.split(separator: "/")
        guard let last = components.last else { return written.hasPrefix("/") ? "/" : written }
        if components.count == 1 { return written.hasPrefix("/") ? "/" + last : String(last) }
        return "…/" + last
    }

    /// Reads a map from the file's bytes. `home` expands `~` in keys.
    static func parse(_ data: Data, home: String?) -> Load {
        let object: Any
        do {
            object = try JSONSerialization.jsonObject(with: data, options: [])
        } catch {
            let detail = (error as NSError).userInfo[NSDebugDescriptionErrorKey] as? String
            return .malformed(reason: "it is not valid JSON" + (detail.map { " (\($0))" } ?? ""))
        }
        guard let top = object as? [String: Any] else { return .malformed(reason: "its top level is not a JSON object") }
        guard let version = top["version"] as? NSNumber, CFGetTypeID(version) == CFNumberGetTypeID(), version == 1 else {
            return .malformed(reason: "its \"version\" is not 1")
        }
        guard let folders = top["folders"] as? [String: Any] else {
            return .malformed(reason: "it has no \"folders\" object")
        }
        var groups: [(folder: CanonicalFolder, members: [(written: String, target: Target)])] = []
        var problems: [String] = []
        for (written, value) in folders.sorted(by: { $0.key < $1.key }) {
            guard let folder = CanonicalFolder.mapKey(written, home: home) else {
                problems.append("entry \(ProfileName.quoted(written, limit: keyQuoteLimit)): the key is not an absolute path, ~ or "
                    + "a path starting with ~/, so the entry is ignored")
                continue
            }
            let target: Target
            if let text = value as? String, let name = ProfileName(text) {
                target = .profile(name)
            } else if let text = value as? String {
                target = .invalid(reason: text.isEmpty ? "names an empty profile"
                    : "names \(ProfileName.quoted(text)), which is not a valid profile name (\(ProfileName.rule))")
            } else {
                target = .invalid(reason: "has a value that is not a string")
            }
            if let index = groups.firstIndex(where: { $0.folder.key == folder.key }) {
                groups[index].members.append((written, target))
            } else {
                groups.append((folder, [(written, target)]))
            }
        }
        var entries: [Entry] = []
        for group in groups {
            let first = group.members[0]
            if group.members.allSatisfy({ $0.target == first.target }) {
                if case .invalid(let reason) = first.target {
                    problems.append("entry \(ProfileName.quoted(first.written, limit: keyQuoteLimit)) \(reason); "
                        + "sessions in that folder are refused until it is fixed")
                }
                entries.append(Entry(written: first.written, folder: group.folder, target: first.target))
            } else {
                let keys = group.members.map { ProfileName.quoted($0.written, limit: keyQuoteLimit) }.joined(separator: ", ")
                problems.append("entries \(keys) name one folder with different profiles; sessions in that folder are refused "
                    + "until only one remains")
                // The reason reaches the agent, so it counts the keys instead of quoting them.
                entries.append(Entry(written: first.written, folder: group.folder, target: .invalid(
                    reason: "is one of \(group.members.count) entries naming this folder with different profiles")))
            }
        }
        return .loaded(ProfileMap(entries: entries, problems: problems))
    }
}

/// The map file, read when a session's profile is chosen and read again only when the file changed (its inode, size,
/// modification or status-change time), so asking costs one `stat` most of the time.
final class ProfileMapFile: Sendable {
    let url: URL
    private let home: String?
    private let cache = Mutex<Cached?>(nil)

    private struct Stamp: Equatable {
        var device: dev_t
        var inode: ino_t
        var size: off_t
        var modified: timespec
        var changed: timespec

        static func == (a: Stamp, b: Stamp) -> Bool {
            a.device == b.device && a.inode == b.inode && a.size == b.size
                && a.modified.tv_sec == b.modified.tv_sec && a.modified.tv_nsec == b.modified.tv_nsec
                && a.changed.tv_sec == b.changed.tv_sec && a.changed.tv_nsec == b.changed.tv_nsec
        }
    }

    private struct Cached {
        var stamp: Stamp?
        var load: ProfileMap.Load
    }

    init(url: URL, home: String?) {
        self.url = url
        self.home = home
    }

    /// The map as the file says now, and whether this read found it changed since the last one (so the caller logs
    /// its problems once per change, not once per session).
    func current() -> (load: ProfileMap.Load, changed: Bool) {
        let stamp: Stamp?
        var status = stat()
        if stat(url.path, &status) == 0 {
            stamp = Stamp(device: status.st_dev, inode: status.st_ino, size: status.st_size,
                          modified: status.st_mtimespec, changed: status.st_ctimespec)
        } else if errno == ENOENT {
            return remember(.absent, stamp: nil)
        } else {
            let reason = "it cannot be read (\(String(cString: strerror(errno))))"
            return remember(.malformed(reason: reason), stamp: nil)
        }
        if let cached = cache.withLock({ $0 }), cached.stamp == stamp, stamp != nil { return (cached.load, false) }
        return remember(read(size: Int(status.st_size)), stamp: stamp)
    }

    private func read(size: Int) -> ProfileMap.Load {
        guard size <= ProfileMap.maximumBytes else {
            return .malformed(reason: "it is larger than \(ProfileMap.maximumBytes / 1024) KiB")
        }
        do {
            return ProfileMap.parse(try Data(contentsOf: url), home: home)
        } catch {
            return .malformed(reason: "it cannot be read (\((error as NSError).localizedDescription))")
        }
    }

    private func remember(_ load: ProfileMap.Load, stamp: Stamp?) -> (load: ProfileMap.Load, changed: Bool) {
        cache.withLock { cached in
            let changed = cached?.load != load
            cached = Cached(stamp: stamp, load: load)
            return (load, changed)
        }
    }
}
