import Foundation

/// The profile map as the Settings window's Profiles pane shows and edits it (ofs-ml8.19): every entry of `folders` as
/// the file spells it (ignored and unusable ones included, so the person can see and remove them), and the map's
/// problems as `offstage-mcp status` lists them.
public struct ProfileMapListing: Sendable, Equatable {
    public enum State: Sendable, Equatable {
        /// No file: there is no map, and adding an entry creates one.
        case absent
        case loaded
        /// The file cannot be used at all; the pane must not write over it.
        case malformed(reason: String)
    }

    public struct Entry: Sendable, Equatable {
        /// The key as written: an absolute path, `~` or a path starting with `~/`.
        public var key: String
        /// The profile name as written; nil when the value is not a string.
        public var profile: String?

        public init(key: String, profile: String?) {
            self.key = key
            self.profile = profile
        }
    }

    public var state: State
    /// Sorted by key.
    public var entries: [Entry]
    /// One line per ignored or unusable entry.
    public var problems: [String]

    public init(state: State, entries: [Entry], problems: [String]) {
        self.state = state
        self.entries = entries
        self.problems = problems
    }
}

/// Why the map could not be rewritten.
public enum ProfileMapEditError: Error, Sendable, Equatable, CustomStringConvertible {
    /// The selector has no map file (tests, hosts without a state folder).
    case noMapFile
    /// The file exists and cannot be used, so rewriting it would lose what the person wrote.
    case unusable(reason: String)

    public var description: String {
        switch self {
        case .noMapFile: "there is no profile map file in this run"
        case .unusable(let reason): "profiles.json cannot be used (\(reason)), so Offstage leaves it as it is"
        }
    }
}

extension ProfileSelector {
    /// The map file's entries as written and its problems; nil when this selector has no map file.
    public func mapListing() -> ProfileMapListing? {
        guard let map else { return nil }
        switch currentMap(map) {
        case .absent:
            return ProfileMapListing(state: .absent, entries: [], problems: [])
        case .malformed(let reason):
            return ProfileMapListing(state: .malformed(reason: reason), entries: [], problems: [])
        case .loaded(let parsed):
            let entries = (try? Data(contentsOf: map.url)).flatMap(ProfileMapEdit.entries(in:)) ?? []
            return ProfileMapListing(state: .loaded, entries: entries, problems: parsed.problems)
        }
    }

    /// The map file with `entries` as its `folders`, every other top-level key of the current file kept, for the caller
    /// to write with `StateDirectory.write` (the selector reads it again at the next attach, by its changed stat). An entry
    /// whose `profile` is nil keeps the value the file has for its key. Throws `.unusable` when the file exists and cannot
    /// be used.
    public func mapFileData(replacingFoldersWith entries: [ProfileMapListing.Entry]) throws -> Data {
        guard let map else { throw ProfileMapEditError.noMapFile }
        var original: Data?
        if FileManager.default.fileExists(atPath: map.url.path) {
            let data: Data
            do {
                data = try Data(contentsOf: map.url)
            } catch {
                throw ProfileMapEditError.unusable(reason: "it cannot be read (\((error as NSError).localizedDescription))")
            }
            if case .malformed(let reason) = ProfileMap.parse(data, home: home) { throw ProfileMapEditError.unusable(reason: reason) }
            original = data
        }
        return try ProfileMapEdit.replacingFolders(in: original, with: entries)
    }
}

/// Reads and rewrites the raw file, keeping what the parser ignores.
enum ProfileMapEdit {
    static func entries(in data: Data) -> [ProfileMapListing.Entry]? {
        guard let top = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let folders = top["folders"] as? [String: Any] else { return nil }
        return folders.keys.sorted().map { ProfileMapListing.Entry(key: $0, profile: folders[$0] as? String) }
    }

    static func replacingFolders(in original: Data?, with entries: [ProfileMapListing.Entry]) throws -> Data {
        var top: [String: Any] = [:]
        if let original {
            guard let parsed = (try? JSONSerialization.jsonObject(with: original)) as? [String: Any] else {
                throw ProfileMapEditError.unusable(reason: "its top level is not a JSON object")
            }
            top = parsed
        }
        let previous = top["folders"] as? [String: Any] ?? [:]
        var folders: [String: Any] = [:]
        for entry in entries { folders[entry.key] = entry.profile ?? previous[entry.key] ?? "" }
        top["version"] = 1
        top["folders"] = folders
        return try JSONSerialization.data(withJSONObject: top, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes])
    }
}

extension SessionRegistry {
    /// The profiles the sessions this registry knows use (attached and detached), one per identity, for the Settings
    /// window's tool switches. Never waits on the engine.
    public nonisolated func knownProfiles() -> [ResolvedProfile] {
        var seen = Set<ProfileIdentity>()
        return ledger.snapshot().sessions.compactMap { $0.profileChoice?.resolution.profile }.filter { seen.insert($0.identity).inserted }
    }
}
