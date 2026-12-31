import Foundation
import OffstageEngine

/// Which files the upload tool may hand to a page, and whether they fit the chooser the page opened (ofs-xqd.6).
///
/// The agent names files; a page that a prompt-injected agent was sent to would receive them. So a path is checked before
/// anything reaches the page:
///
/// - It is absolute, `~/...`, or relative to the session's project folder (`CallerIdentity.projectDirectory`), and symbolic
///   links are resolved before any other check, so a link cannot lead out of an allowed folder.
/// - It must lie inside an allowed folder: the session's project folder, the system's temporary folders, the person's
///   Downloads folder and Offstage's own downloads folder for the session (`extraRoots`).
/// - Nothing under the person's Library folder, and nothing with a hidden component (a name starting with a dot, below the
///   allowed folder: `.env`, `.ssh`, `.git`), is ever sent, whatever folder allows it. The one exception to the Library
///   rule is an extra root, Offstage's downloads folder for this session only, which lives there.
/// - It exists, is readable by Offstage, and is a regular file, or a folder when the chooser takes folders. A folder's
///   whole tree, packages included, is checked entry by entry by the same rules, and every entry must be a regular file
///   or a folder: a symbolic link or a special file inside refuses it (at most `folderEntryLimit` entries).
/// - The count fits the chooser: one file unless it takes several, one folder for a folder chooser, at most `fileLimit`.
struct UploadPaths: Sendable {
    /// The most files one answer may carry.
    static let fileLimit = 20
    /// The most entries a folder may hold for a folder chooser.
    static let folderEntryLimit = 2_000

    var allowedRoots: [String]
    var deniedRoots: [String]
    /// Roots that are allowed although a denied root contains them.
    var exceptionRoots: [String]

    /// The rules for `caller`: its project folder, the temporary folders, the person's Downloads folder, and `extraRoots`
    /// (Offstage's downloads folder for the session). `home` is the person's home folder; a test passes a scratch one.
    static func standard(for caller: CallerIdentity, extraRoots: [String] = [], home: String = NSHomeDirectory()) -> UploadPaths {
        var allowed = ["/private/tmp", NSTemporaryDirectory(), home + "/Downloads"]
        if let project = caller.projectDirectory, project.hasPrefix("/") { allowed.append(project) }
        return UploadPaths(allowedRoots: allowed.map(Self.canonical) + extraRoots.map(Self.canonical),
                           deniedRoots: [Self.canonical(home + "/Library")],
                           exceptionRoots: extraRoots.map(Self.canonical))
    }

    /// The files to hand to the chooser, resolved. Throws `invalidRequest`, naming the path and the rule, before any file is
    /// opened for the page.
    func resolve(_ paths: [String], for request: FileChooserRequest, projectDirectory: String?) throws(EngineError) -> [URL] {
        guard !paths.isEmpty else { throw .invalidRequest("give paths: the files to upload, as absolute paths") }
        guard paths.count <= Self.fileLimit else { throw .invalidRequest("at most \(Self.fileLimit) files per upload, not \(paths.count)") }
        if request.allowsDirectories {
            guard paths.count == 1 else { throw .invalidRequest("this chooser takes one folder; give one path") }
        } else if !request.allowsMultipleSelection, paths.count > 1 {
            throw .invalidRequest("this chooser takes one file, not \(paths.count): give one path")
        }
        var seen = Set<String>()
        var urls: [URL] = []
        for given in paths {
            let url = try resolveOne(given, projectDirectory: projectDirectory)
            guard seen.insert(url.path).inserted else { throw .invalidRequest("\(Self.quoted(given)) is listed twice") }
            let isFolder = (try? url.resourceValues(forKeys: [.isDirectoryKey]))?.isDirectory == true
            if request.allowsDirectories {
                guard isFolder else { throw .invalidRequest("\(Self.quoted(given)) is a file, and this chooser takes a folder") }
                try checkTree(of: url, named: given)
            } else if isFolder {
                throw .invalidRequest("\(Self.quoted(given)) is a folder, and this chooser takes files")
            } else {
                var status = stat()
                guard stat(url.path, &status) == 0, status.st_mode & S_IFMT == S_IFREG else {
                    throw .invalidRequest("\(Self.quoted(given)) is not a regular file")
                }
            }
            urls.append(url)
        }
        return urls
    }

    // MARK: One path

    private func resolveOne(_ given: String, projectDirectory: String?) throws(EngineError) -> URL {
        guard !given.isEmpty, !given.contains("\0") else { throw .invalidRequest("a path is empty or malformed") }
        var path = given
        if path == "~" || path.hasPrefix("~/") { path = NSHomeDirectory() + path.dropFirst() }
        if !path.hasPrefix("/") {
            guard let projectDirectory, projectDirectory.hasPrefix("/") else {
                throw .invalidRequest("\(Self.quoted(given)) is not an absolute path, and this session has no project folder to resolve it in")
            }
            path = projectDirectory + "/" + path
        }
        let url = URL(fileURLWithPath: Self.canonical(path))
        guard FileManager.default.fileExists(atPath: url.path) else { throw .invalidRequest("\(Self.quoted(given)) does not exist") }
        try check(url.path, named: given)
        guard FileManager.default.isReadableFile(atPath: url.path) else { throw .invalidRequest("\(Self.quoted(given)) is not readable") }
        return url
    }

    /// Whether the resolved `path` may be sent, else the refusal naming `given`.
    private func check(_ path: String, named given: String) throws(EngineError) {
        if let root = exceptionRoots.first(where: { Self.isInside(path, $0) }) {
            guard !Self.hasHiddenComponent(path, below: root) else { throw Self.hidden(given) }
            return
        }
        if deniedRoots.contains(where: { Self.isInside(path, $0) }) {
            throw .invalidRequest("\(Self.quoted(given)) is in the Library folder, which Offstage never uploads from")
        }
        guard let root = allowedRoots.filter({ Self.isInside(path, $0) }).max(by: { $0.count < $1.count }) else {
            throw .invalidRequest("\(Self.quoted(given)) is outside the folders uploads may come from: this session's project folder, the temporary folders, Downloads and Offstage's downloads folder for the session. Copy the file into one of them first")
        }
        guard !Self.hasHiddenComponent(path, below: root) else { throw Self.hidden(given) }
    }

    private static func hidden(_ given: String) -> EngineError {
        .invalidRequest("\(quoted(given)) has a hidden part (a name starting with a dot), which Offstage never uploads")
    }

    // MARK: Folders

    /// Every entry of the folder passes the same rules (so a link inside it cannot lead out), is a regular file or a folder,
    /// and there are not too many. The page receives the whole tree, so the walk goes into packages (`x.app`, `x.bundle`)
    /// as into any folder, and a symbolic link is refused rather than followed: one to a folder would carry a tree this walk
    /// never saw.
    private func checkTree(of folder: URL, named given: String) throws(EngineError) {
        var count = 0
        // The path form yields each entry's path relative to the folder, and does not follow a link into another folder.
        guard let walker = FileManager.default.enumerator(atPath: folder.path) else {
            throw .invalidRequest("\(Self.quoted(given)) cannot be listed")
        }
        while let relative = walker.nextObject() as? String {
            count += 1
            guard count <= Self.folderEntryLimit else {
                throw .invalidRequest("\(Self.quoted(given)) holds more than \(Self.folderEntryLimit) entries: give a smaller folder")
            }
            let path = folder.path + "/" + relative
            let name = (given.hasSuffix("/") ? given : given + "/") + relative
            if (relative as NSString).lastPathComponent.hasPrefix(".") { throw Self.hidden(name) }
            try check(Self.canonical(path), named: name)
            var status = stat()
            guard lstat(path, &status) == 0 else { throw .invalidRequest("\(Self.quoted(name)) cannot be read") }
            switch status.st_mode & S_IFMT {
            case S_IFREG, S_IFDIR:
                continue
            case S_IFLNK:
                throw .invalidRequest("\(Self.quoted(name)) is a symbolic link, which Offstage never uploads inside a folder: give a folder without it")
            default:
                throw .invalidRequest("\(Self.quoted(name)) is not a regular file or folder, which Offstage never uploads: give a folder without it")
            }
        }
    }

    // MARK: Paths

    /// `path` standardized with its symbolic links resolved. A name that does not exist yet keeps its text.
    static func canonical(_ path: String) -> String {
        var resolved = URL(fileURLWithPath: path).standardizedFileURL.resolvingSymlinksInPath().path
        while resolved.count > 1, resolved.hasSuffix("/") { resolved.removeLast() }
        return resolved
    }

    static func isInside(_ path: String, _ root: String) -> Bool {
        path == root || path.hasPrefix(root.hasSuffix("/") ? root : root + "/")
    }

    private static func hasHiddenComponent(_ path: String, below root: String) -> Bool {
        let rest = path.dropFirst(root.count)
        return rest.split(separator: "/").contains { $0.hasPrefix(".") }
    }

    /// A path the agent gave, shortened in a reply to its last 80 characters: the end names the file, and for an entry of a
    /// folder, which one.
    static func quoted(_ text: String) -> String {
        "\"" + (text.count > 80 ? "…" + String(text.suffix(80)) : text) + "\""
    }
}
