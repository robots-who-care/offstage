import Foundation

/// Where a spilled response is kept. The app's implementation writes under its private state
/// folder (`ToolSpill`); tests use their own.
public protocol SpillStoring: Sendable {
    /// Saves `text` in the folder for `session` and returns where it went.
    /// - Parameters:
    ///   - text: The full text, already redacted.
    ///   - session: Names the per-session folder. Only letters, digits, `-` and `_` are kept.
    ///   - label: Names the file, normally the tool.
    func spill(_ text: String, session: String, label: String) throws -> SpillRecord

    /// Saves `data`, a file of the kind `fileExtension` names (`png` for a screenshot, ofs-5uz.11), in the folder for
    /// `session`, named as `spill` names its files, and returns where it went (`characters` is 0). A store that cannot keep
    /// such files throws, which the response contract reports.
    func saveFile(_ data: Data, session: String, label: String, fileExtension: String) throws -> SpillRecord
}

extension SpillStoring {
    public func saveFile(_ data: Data, session: String, label: String, fileExtension: String) throws -> SpillRecord {
        throw SpillFileUnsupported()
    }
}

/// The error of a spill store that keeps text only (`SpillStoring.saveFile`).
public struct SpillFileUnsupported: Error, CustomStringConvertible {
    public init() {}
    public var description: String { "this spill store keeps text only" }
}

/// A spilled response on disk.
public struct SpillRecord: Sendable, Equatable {
    public var path: String
    /// Size of the text in Unicode scalars, the unit of the 8,000 limit.
    public var characters: Int
    /// Size of the file in bytes.
    public var bytes: Int

    public init(path: String, characters: Int, bytes: Int) {
        self.path = path
        self.characters = characters
        self.bytes = bytes
    }
}

/// Deletes a session's spilled files once no reply of that session can be read again: the session registry's seam to the
/// spill folder, so the registry opens no file of its own. The app's implementation is `ToolSpill.StateSpillPruner`.
public protocol SpillPruning: Sendable {
    /// Deletes the spill folder of the session `key` names (`ResponseContract.spillKey`) and the files in it that the
    /// store wrote, unless one of `activeKeys`, the sessions and connections still known, would use the same folder.
    /// Never throws: a file that cannot be removed is left for the launch's age-out.
    func removeSessionFolder(forKey key: String, activeKeys: Set<String>)
}
