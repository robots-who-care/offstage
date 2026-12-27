import Darwin
import Foundation
import HostShell
import MCPTools

/// Keeps spilled tool output under the app's private state folder: `spill/<session>/<file>`,
/// directories 0700 and files 0600, and never through a symbolic link.
///
/// Files are not removed here. Pruning old spill folders belongs with the idle and history
/// retention work.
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
        let sessionFolder = try sessionFolder(for: session)
        let data = Data(text.utf8)
        let path = sessionFolder + "/" + Self.fileName(label: label)
        try writePrivately(data, to: path)
        return SpillRecord(path: path, characters: text.unicodeScalars.count, bytes: data.count)
    }

    public func saveFile(_ data: Data, session: String, label: String, fileExtension: String) throws -> SpillRecord {
        let sessionFolder = try sessionFolder(for: session)
        let path = sessionFolder + "/" + Self.fileName(label: label, fileExtension: fileExtension)
        try writePrivately(data, to: path)
        return SpillRecord(path: path, characters: 0, bytes: data.count)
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

    /// Keeps ASCII letters, digits, `-` and `_` (at most 64), so a session id cannot name a path.
    static func safeName(_ raw: String, fallback: String) -> String {
        let allowed = Set("abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-_")
        let kept = String(raw.filter { allowed.contains($0) }.prefix(64))
        return kept.isEmpty ? fallback : kept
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
