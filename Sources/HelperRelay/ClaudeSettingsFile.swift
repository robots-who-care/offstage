import Foundation

/// Why a Claude Code settings file was not read or written.
struct SettingsFileError: Error, Equatable, CustomStringConvertible {
    var description: String
}

/// A Claude Code `settings.json`, edited for the Offstage `SessionStart` hook only. Every other key is carried through
/// untouched (the file is parsed and written back as JSON, so the writer sorts keys and re-indents; values stay equal).
/// A file that does not parse, or whose `hooks` do not have the documented shape, is refused and never written.
struct ClaudeSettingsFile {
    /// The file, with a symbolic link resolved so the link itself is kept.
    let url: URL
    private(set) var root: [String: Any]
    private let existed: Bool

    /// Reads the file. A missing file or an empty one reads as `{}`.
    static func load(at location: URL) throws -> ClaudeSettingsFile {
        let url = location.resolvingSymlinksInPath()
        guard FileManager.default.fileExists(atPath: url.path) else {
            return ClaudeSettingsFile(url: url, root: [:], existed: false)
        }
        let data: Data
        do { data = try Data(contentsOf: url) } catch {
            throw SettingsFileError(description: "cannot read \(url.path): \(error.localizedDescription)")
        }
        if data.allSatisfy({ [0x20, 0x09, 0x0A, 0x0D].contains($0) }) {
            return ClaudeSettingsFile(url: url, root: [:], existed: true)
        }
        guard let object = try? JSONSerialization.jsonObject(with: data), let root = object as? [String: Any] else {
            throw SettingsFileError(description: "\(url.path) is not a JSON object Offstage can read; fix it and run this again (nothing was changed)")
        }
        return ClaudeSettingsFile(url: url, root: root, existed: true)
    }

    /// A hook entry of Offstage's kind found in the file.
    struct Found: Equatable {
        var group: Int
        var index: Int
        var command: String
        /// The enclosing group's matcher.
        var matcher: String?
        var timeout: Int?

        /// True when this is exactly the hook `SessionHook` defines for a helper at `helperPath`.
        func isCurrent(helperPath: String) -> Bool {
            command == SessionHook.command(helperPath: helperPath) && matcher == SessionHook.matcher && timeout == SessionHook.timeout
        }
    }

    private static func shapeError(_ url: URL, _ what: String) -> SettingsFileError {
        SettingsFileError(description: "\(url.path): \(what); Offstage will not edit it (nothing was changed)")
    }

    /// The `SessionStart` matcher groups, checked for shape.
    private func groups() throws -> [[String: Any]] {
        guard let hooks = root["hooks"] else { return [] }
        guard let hooksObject = hooks as? [String: Any] else { throw Self.shapeError(url, "\"hooks\" is not an object") }
        guard let start = hooksObject["SessionStart"] else { return [] }
        guard let array = start as? [Any] else { throw Self.shapeError(url, "\"hooks.SessionStart\" is not an array") }
        return try array.map {
            guard let group = $0 as? [String: Any] else { throw Self.shapeError(url, "a \"hooks.SessionStart\" entry is not an object") }
            if let inner = group["hooks"], !(inner is [Any]) { throw Self.shapeError(url, "a group's \"hooks\" is not an array") }
            return group
        }
    }

    /// Every hook whose command is an Offstage helper's `session-event` line, at any path.
    func offstageHooks() throws -> [Found] {
        var found: [Found] = []
        for (groupIndex, group) in try groups().enumerated() {
            for (index, hook) in ((group["hooks"] as? [Any]) ?? []).enumerated() {
                guard let hook = hook as? [String: Any], hook["type"] as? String == "command",
                      let command = hook["command"] as? String, SessionHook.helperPath(ofCommand: command) != nil else { continue }
                found.append(Found(
                    group: groupIndex, index: index, command: command, matcher: group["matcher"] as? String,
                    timeout: hook["timeout"] as? Int))
            }
        }
        return found
    }

    /// Adds Offstage's own matcher group at the end of `hooks.SessionStart`.
    mutating func addHook(helperPath: String) throws {
        _ = try groups()
        var hooks = (root["hooks"] as? [String: Any]) ?? [:]
        var start = (hooks["SessionStart"] as? [Any]) ?? []
        start.append(SessionHook.group(helperPath: helperPath))
        hooks["SessionStart"] = start
        root["hooks"] = hooks
    }

    /// Removes the given hook entries. A group left with no hooks goes too, and so does a `SessionStart` or `hooks` that
    /// ends up empty; a group that still has other hooks keeps them.
    mutating func removeHooks(_ removals: [Found]) throws {
        guard !removals.isEmpty else { return }
        var array = try groups()
        let byGroup = Dictionary(grouping: removals, by: \.group)
        for (groupIndex, found) in byGroup {
            var inner = (array[groupIndex]["hooks"] as? [Any]) ?? []
            for index in found.map(\.index).sorted(by: >) { inner.remove(at: index) }
            array[groupIndex]["hooks"] = inner
        }
        let emptied = Set(byGroup.keys.filter { (array[$0]["hooks"] as? [Any])?.isEmpty ?? false })
        let kept = array.enumerated().filter { !emptied.contains($0.offset) }.map(\.element)
        var hooks = (root["hooks"] as? [String: Any]) ?? [:]
        if kept.isEmpty { hooks.removeValue(forKey: "SessionStart") } else { hooks["SessionStart"] = kept }
        if hooks.isEmpty { root.removeValue(forKey: "hooks") } else { root["hooks"] = hooks }
    }

    /// Writes the file atomically: a temporary file beside it replaces it, keeping its permissions.
    func write() throws {
        let data = try JSONSerialization.data(withJSONObject: root, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes])
            + Data("\n".utf8)
        let directory = url.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let temporary = directory.appendingPathComponent(".offstage-settings-\(UUID().uuidString).tmp")
        do {
            try data.write(to: temporary, options: [.atomic])
            if existed {
                _ = try FileManager.default.replaceItemAt(url, withItemAt: temporary)
            } else {
                try FileManager.default.moveItem(at: temporary, to: url)
            }
        } catch {
            try? FileManager.default.removeItem(at: temporary)
            throw SettingsFileError(description: "cannot write \(url.path): \(error.localizedDescription)")
        }
    }
}
