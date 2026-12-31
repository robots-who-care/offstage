import Foundation
import OffstageEngine

/// How a download is saved (ofs-xqd.7): where, under what name, and how large it may be.
///
/// The name comes from the page or the server (`Content-Disposition`, a link's `download` attribute), so it is never used
/// as it comes: only its last path component, with control characters and path separators removed, no leading dot (a hidden
/// file), at most 120 characters with the extension kept, and `download` when nothing is left. The file is made inside the
/// session's downloads folder only, never over a file that exists (a number joins a taken name: `report-2.csv`).
public enum DownloadPolicy {
    /// The largest download saved: 200 MB. A response that says it is larger is refused before any byte is written, and one
    /// that grows past it is stopped and removed.
    static let maximumBytes: Int64 = 200 * 1_024 * 1_024

    /// The longest file name kept.
    static let nameLimit = 120

    /// The name a download is saved under.
    static func safeName(_ suggested: String) -> String {
        // Both separators: a Windows-style name from a server must not name a folder either.
        let last = suggested.split(whereSeparator: { $0 == "/" || $0 == "\\" || $0 == ":" }).last.map(String.init) ?? ""
        var name = String(String.UnicodeScalarView(last.unicodeScalars.filter { scalar in
            !(scalar.properties.generalCategory == .control || scalar.properties.generalCategory == .format
                || scalar.properties.generalCategory == .lineSeparator || scalar.properties.generalCategory == .paragraphSeparator)
        }))
        name = name.trimmingCharacters(in: .whitespaces)
        while name.hasPrefix(".") { name.removeFirst() }
        guard !name.isEmpty else { return "download" }
        if name.count > nameLimit {
            let ext = (name as NSString).pathExtension
            let keptExtension = ext.count <= 16 && !ext.isEmpty ? "." + ext : ""
            name = String(name.prefix(nameLimit - keptExtension.count)) + keptExtension
        }
        return name
    }

    /// The path in `folder` for `suggested`: the safe name when free, else `name-2.ext`, `name-3.ext`, and past 1,000 a
    /// random one. `exists` says whether a name is taken.
    static func destination(in folder: URL, suggestedName suggested: String, exists: (String) -> Bool) -> URL {
        let name = safeName(suggested)
        if !exists(name) { return folder.appending(path: name, directoryHint: .notDirectory) }
        let stem = (name as NSString).deletingPathExtension
        let ext = (name as NSString).pathExtension
        for number in 2...1_000 {
            let candidate = ext.isEmpty ? "\(stem)-\(number)" : "\(stem)-\(number).\(ext)"
            if !exists(candidate) { return folder.appending(path: candidate, directoryHint: .notDirectory) }
        }
        let random = String(UUID().uuidString.prefix(8)).lowercased()
        return folder.appending(path: ext.isEmpty ? "\(stem)-\(random)" : "\(stem)-\(random).\(ext)", directoryHint: .notDirectory)
    }

    /// The folder a session's downloads are saved in, under `root` (the state folder's `downloads`). The upload tool allows
    /// this folder, and no other session's, so the app names it with this function as the engine does.
    public static func sessionFolder(in root: URL, for session: SessionID) -> URL {
        root.appending(path: folderName(for: session.rawValue), directoryHint: .isDirectory)
    }

    /// The folder's name for a session: its id as `safeName` of the spill store keeps characters.
    static func folderName(for session: String) -> String {
        let kept = String(session.filter { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-" || $0 == "_") }.prefix(64))
        return kept.isEmpty ? "session" : kept
    }
}
