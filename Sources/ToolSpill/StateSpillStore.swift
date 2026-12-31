import Darwin
import Foundation
import HostShell
import MCPTools

/// Keeps spilled tool output under the app's private state folder: `spill/<session>/<file>`,
/// directories 0700 and files 0600, and never through a symbolic link.
///
/// Files are not removed here. `StateSpillPruner` removes them: a session's folder when the session
/// ends for good (the session registry calls it), and at launch every file older than 7 days, then
/// every folder that leaves empty. It removes only names this store builds (`isSessionFolderName`,
/// `isFileName`), so a change to the naming here must keep those two in step. A folder the pruner
/// removed while a reply was being written is made again, once (`writeInSessionFolder`).
public struct StateSpillStore: SpillStoring {
    public enum Failure: Error, CustomStringConvertible {
        case unsafeFolder(String)
        case system(operation: String, path: String, code: Int32)
        case state(StateDirectory.Failure)

        public var description: String {
            switch self {
            case .unsafeFolder(let path): "\(path) is not a plain folder, so nothing was written there"
            case .system(let operation, let path, let code):
                "\(operation) failed for \(path): \(String(cString: strerror(code))) (errno \(code))"
            case .state(let failure): failure.description
            }
        }
    }

    /// The folder under the state root that holds every session's spill folder.
    public static let folderName = "spill"

    private let state: StateDirectory

    public init(state: StateDirectory) {
        self.state = state
    }

    public func spill(_ text: String, session: String, label: String) throws -> SpillRecord {
        let data = Data(text.utf8)
        let path = try writeInSessionFolder(data, session: session, fileName: Self.fileName(label: label))
        return SpillRecord(path: path, characters: text.unicodeScalars.count, bytes: data.count)
    }

    public func saveFile(_ data: Data, session: String, label: String, fileExtension: String) throws -> SpillRecord {
        let path = try writeInSessionFolder(data, session: session,
                                            fileName: Self.fileName(label: label, fileExtension: fileExtension))
        return SpillRecord(path: path, characters: 0, bytes: data.count)
    }

    /// Writes `data` as `fileName` in the session's folder and returns its path. When the folder went away between
    /// making it and opening the file (the pruner removed it as empty, or its session ended meanwhile), it is made
    /// again and the write tried once more.
    private func writeInSessionFolder(_ data: Data, session: String, fileName: String) throws -> String {
        var attempt = 0
        while true {
            let path = try sessionFolder(for: session) + "/" + fileName
            do {
                try writePrivately(data, to: path)
                return path
            } catch Failure.system(let operation, _, let code) where operation == "open" && code == ENOENT && attempt == 0 {
                attempt += 1
            }
        }
    }

    // MARK: Folders

    private func sessionFolder(for session: String) throws -> String {
        let root: URL
        do {
            root = try state.subdirectory(named: Self.folderName)
        } catch {
            throw Failure.state(error)
        }
        let folder = root.path + "/" + Self.safeName(session, fallback: "session")
        try makePlainDirectory(folder)
        return folder
    }

    /// Creates `path` with mode 0700, or accepts it when it already is a real directory.
    private func makePlainDirectory(_ path: String) throws {
        if mkdir(path, StateDirectory.directoryMode) == 0 { return }
        let creationError = errno
        var status = stat()
        guard creationError == EEXIST, lstat(path, &status) == 0 else {
            throw Failure.system(operation: "mkdir", path: path, code: creationError)
        }
        guard status.st_mode & S_IFMT == S_IFDIR else { throw Failure.unsafeFolder(path) }
    }

    // MARK: Files

    private func writePrivately(_ data: Data, to path: String) throws {
        let descriptor = open(path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, StateDirectory.fileMode)
        guard descriptor >= 0 else { throw Failure.system(operation: "open", path: path, code: errno) }
        defer { close(descriptor) }
        var offset = 0
        while offset < data.count {
            let written = data.withUnsafeBytes { Darwin.write(descriptor, $0.baseAddress! + offset, $0.count - offset) }
            guard written > 0 else {
                let code = errno
                unlink(path)
                throw Failure.system(operation: "write", path: path, code: code)
            }
            offset += written
        }
    }

    // MARK: Names

    /// The characters `safeName` keeps.
    private static let nameCharacters = Set("abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-_")

    /// The most characters `safeName` keeps.
    private static let nameLimit = 64

    /// The file extensions this store writes: `txt` for text, `png` for a screenshot and `pdf` for a PDF (`ReplyImage`), and for a
    /// fetched body that is not text `png`, `jpg`, `gif`, `webp`, `pdf` or `bin` (`FetchTool.fileExtension`). The pruner removes
    /// only files with one of them, so a new kind of file must be added here.
    static let fileExtensions: Set<Substring> = ["txt", "png", "pdf", "jpg", "gif", "webp", "bin"]

    /// Keeps ASCII letters, digits, `-` and `_` (at most 64), so a session id cannot name a path.
    static func safeName(_ raw: String, fallback: String) -> String {
        let kept = String(raw.filter { nameCharacters.contains($0) }.prefix(nameLimit))
        return kept.isEmpty ? fallback : kept
    }

    /// Whether `name` is a session folder name as `safeName` builds it: 1 to 64 ASCII letters, digits, `-` and `_`. So
    /// never empty, `.`, `..`, absolute or holding a `/`.
    static func isSessionFolderName<S: StringProtocol>(_ name: S) -> Bool {
        !name.isEmpty && name.count <= nameLimit && name.allSatisfy { nameCharacters.contains($0) }
    }

    /// Whether `name` is a file name as `fileName` builds it: `<label>-<milliseconds>-<random>.<extension>`, with a label
    /// `safeName` keeps, 1 to 16 digits, 8 lowercase hexadecimal digits, and an extension in `fileExtensions`.
    static func isFileName(_ name: String) -> Bool {
        guard let dot = name.lastIndex(of: "."), fileExtensions.contains(name[name.index(after: dot)...]) else { return false }
        let stem = name[..<dot]
        guard let randomDash = stem.lastIndex(of: "-") else { return false }
        let random = stem[stem.index(after: randomDash)...]
        guard random.count == 8, random.allSatisfy({ $0.isASCII && ($0.isNumber || ("a"..."f").contains($0)) }) else { return false }
        let beforeRandom = stem[..<randomDash]
        guard let millisecondsDash = beforeRandom.lastIndex(of: "-") else { return false }
        let milliseconds = beforeRandom[beforeRandom.index(after: millisecondsDash)...]
        guard (1...16).contains(milliseconds.count), milliseconds.allSatisfy({ $0.isASCII && $0.isNumber }) else { return false }
        return isSessionFolderName(beforeRandom[..<millisecondsDash])
    }

    /// `<label>-<milliseconds>-<random>.<extension>` (`txt` unless named): sortable, and unique even within one
    /// millisecond; `O_EXCL` refuses the rare name already taken rather than writing over it. The extension keeps only
    /// what `safeName` keeps, at most 8 characters.
    static func fileName(label: String, fileExtension: String = "txt") -> String {
        let milliseconds = Int(Date().timeIntervalSince1970 * 1000)
        let random = String(UUID().uuidString.prefix(8)).lowercased()
        let kind = String(safeName(fileExtension, fallback: "bin").prefix(8))
        return "\(safeName(label, fallback: "tool"))-\(milliseconds)-\(random).\(kind)"
    }
}
