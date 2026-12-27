import Foundation

/// The probe's output folder: screenshots, page text, extractions, the action log. Real-site
/// runs point it at a `results/private/` folder, which git ignores.
@MainActor
final class ProbeOutput {
    let directory: URL
    private let stampFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyyMMdd-HHmmss-SSS"
        return formatter
    }()

    init(directory: URL) throws {
        self.directory = directory
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
    }

    /// A new file name: `<prefix>-<session>-<timestamp>.<ext>`.
    func file(_ prefix: String, session: String, extension pathExtension: String) -> URL {
        directory.appendingPathComponent("\(prefix)-\(session)-\(stampFormatter.string(from: Date())).\(pathExtension)")
    }

    /// Writes `data` readable by this user only.
    func write(_ data: Data, to url: URL) throws {
        try data.write(to: url, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
    }
}

/// One JSON line per command in `<out-dir>/actions.jsonl`: when it ran, how long it took and
/// whether it worked. Typed text and remembered secrets never appear in it.
@MainActor
final class ActionLog {
    private let handle: FileHandle?

    init(file: URL) {
        if !FileManager.default.fileExists(atPath: file.path) {
            FileManager.default.createFile(atPath: file.path, contents: nil, attributes: [.posixPermissions: 0o600])
        }
        handle = try? FileHandle(forWritingTo: file)
        _ = try? handle?.seekToEnd()
    }

    func record(command: String, arguments: ProbeArguments, ok: Bool, milliseconds: Double, error: String?,
                extra: [String: Any] = [:]) {
        var entry: [String: Any] = [
            "t": ISO8601DateFormatter().string(from: Date()), "cmd": command, "ok": ok, "ms": milliseconds,
            "args": Self.loggable(arguments, command: command),
        ]
        if let error { entry["error"] = error }
        for (key, value) in extra { entry[key] = value }
        var line = JSONValues.encode(entry)
        line.append(0x0A)
        try? handle?.write(contentsOf: line)
    }

    /// The arguments without typed text or secret values; long scripts are shortened; a `url` loses its query,
    /// fragment and credentials, as replies do by default.
    static func loggable(_ arguments: ProbeArguments, command: String) -> [String: Any] {
        var kept: [String: Any] = [:]
        for (key, value) in arguments.values {
            switch key {
            case "value": kept[key] = "(secret, not logged)"
            case "text" where command == "type": kept[key] = "(typed text, not logged)"
            case "js": kept[key] = String(String(describing: value).prefix(200))
            case "url": kept[key] = JSONValues.describe(URL(string: String(describing: value)), full: false)
            default: kept[key] = value
            }
        }
        return kept
    }
}
