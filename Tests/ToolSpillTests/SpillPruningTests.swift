import Foundation
import HostShell
import Synchronization
import Testing
@testable import ToolSpill

/// A state folder of the test's own under the system temporary directory, with a sentinel file and a store-named file
/// beside `spill`, which no prune may touch.
private struct Scratch {
    let state: StateDirectory
    let spill: URL
    let sentinel: URL
    let besideSpill: URL

    init() throws {
        let base = FileManager.default.temporaryDirectory.appending(path: "offstage-spill-prune-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        state = StateDirectory(root: base.appending(path: "Offstage", directoryHint: .isDirectory))
        try state.prepare()
        spill = try state.subdirectory(named: StateSpillStore.folderName)
        sentinel = state.root.appending(path: "sentinel.txt")
        try write(sentinel, age: 30 * 86_400)
        let history = try state.subdirectory(named: "history")
        besideSpill = history.appending(path: StateSpillStore.fileName(label: "read"))
        try write(besideSpill, age: 30 * 86_400)
    }

    /// A folder outside the state folder altogether, for link targets.
    static func elsewhere() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appending(path: "offstage-spill-elsewhere-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    func folder(_ name: String) throws -> URL {
        let url = spill.appending(path: name, directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    /// Writes a store-named file in the session folder `session`, modified `age` seconds ago.
    @discardableResult
    func storeFile(in session: String, label: String = "read", fileExtension: String = "txt", age: TimeInterval = 0) throws -> URL {
        let url = try folder(session).appending(path: StateSpillStore.fileName(label: label, fileExtension: fileExtension))
        try write(url, age: age)
        return url
    }

    func expectUntouched(sourceLocation: SourceLocation = #_sourceLocation) {
        #expect(exists(sentinel), "the sentinel beside spill", sourceLocation: sourceLocation)
        #expect(exists(besideSpill), "the store-named file outside spill", sourceLocation: sourceLocation)
    }
}

private func write(_ url: URL, age: TimeInterval) throws {
    try Data("page text".utf8).write(to: url)
    try setModified(url, age: age)
}

private func setModified(_ url: URL, age: TimeInterval) throws {
    try FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(-age)], ofItemAtPath: url.path)
}

/// Whether anything (a link included, without following it) is at `url`.
private func exists(_ url: URL) -> Bool {
    var status = stat()
    return lstat(url.path, &status) == 0
}

private func isLink(_ url: URL) -> Bool {
    var status = stat()
    return lstat(url.path, &status) == 0 && status.st_mode & S_IFMT == S_IFLNK
}

private func names(in url: URL) -> Set<String> {
    Set((try? FileManager.default.contentsOfDirectory(atPath: url.path)) ?? [])
}

private let eightDays: TimeInterval = 8 * 86_400
private let oneDay: TimeInterval = 86_400

@Suite("Spill pruning: an ended session's folder")
struct SpillSessionEndTests {
    @Test("every file the store wrote goes, then the folder; other sessions and everything beside spill stay")
    func removesTheFolder() throws {
        let scratch = try Scratch()
        let store = StateSpillStore(state: scratch.state)
        let text = try store.spill("page text", session: "claude-a", label: "read")
        let image = try store.saveFile(Data([0x89, 0x50]), session: "claude-a", label: "screenshot", fileExtension: "png")
        let other = try store.spill("other", session: "claude-b", label: "read")

        let report = StateSpillPruner(state: scratch.state).sessionFolderRemoval(forKey: "claude-a", activeKeys: ["claude-b"])

        #expect(report.removedFiles == 2 && report.removedFolders == 1 && report.skipped == 0 && report.failed == 0)
        #expect(!exists(URL(fileURLWithPath: text.path)) && !exists(URL(fileURLWithPath: image.path)))
        #expect(!exists(scratch.spill.appending(path: "claude-a")))
        #expect(exists(URL(fileURLWithPath: other.path)))
        scratch.expectUntouched()
    }

    @Test("a session that never spilled finds nothing to do")
    func nothingToDo() throws {
        let scratch = try Scratch()
        #expect(StateSpillPruner(state: scratch.state).sessionFolderRemoval(forKey: "claude-a", activeKeys: []).isEmpty)
        let missing = StateDirectory(root: try Scratch.elsewhere().appending(path: "no-state-here"))
        #expect(StateSpillPruner(state: missing).sessionFolderRemoval(forKey: "claude-a", activeKeys: []).isEmpty)
    }

    @Test("a file with a name the store does not build is kept, with its folder, and counted")
    func strayFileKept() throws {
        let scratch = try Scratch()
        try scratch.storeFile(in: "claude-a")
        let folder = try scratch.folder("claude-a")
        for stray in ["notes.txt", ".DS_Store", "read-1-abcdef01.json"] { try write(folder.appending(path: stray), age: 0) }

        let report = StateSpillPruner(state: scratch.state).sessionFolderRemoval(forKey: "claude-a", activeKeys: [])

        #expect(report.removedFiles == 1 && report.removedFolders == 0 && report.skipped == 3)
        #expect(names(in: folder) == ["notes.txt", ".DS_Store", "read-1-abcdef01.json"])
    }

    @Test("a key that is not a plain folder name reaches only the folder the store would have written, inside spill")
    func mappedKeys() throws {
        let scratch = try Scratch()
        let outside = try scratch.state.subdirectory(named: "outside")
        let outsideFile = outside.appending(path: StateSpillStore.fileName(label: "read"))
        try write(outsideFile, age: 0)
        let near = try scratch.storeFile(in: "claudea")
        let other = try scratch.storeFile(in: "claude-a")
        let long = try scratch.storeFile(in: String(repeating: "a", count: 64))
        let pruner = StateSpillPruner(state: scratch.state)

        for key in ["..", ".", "", "../outside", "/tmp", "/", "a/b", scratch.state.root.appending(path: "outside").path] {
            _ = pruner.sessionFolderRemoval(forKey: key, activeKeys: [])
        }
        #expect(exists(outsideFile) && exists(near) && exists(other) && exists(long))

        let dotted = pruner.sessionFolderRemoval(forKey: "claude.a", activeKeys: [])
        #expect(dotted.removedFiles == 1 && dotted.removedFolders == 1 && !exists(near))
        let over = pruner.sessionFolderRemoval(forKey: String(repeating: "a", count: 65), activeKeys: [])
        #expect(over.removedFiles == 1 && over.removedFolders == 1 && !exists(long))
        #expect(exists(other))
    }

    @Test("a folder an active key would use is kept, ignoring case and the characters the store drops")
    func activeKeyKeepsTheFolder() throws {
        let scratch = try Scratch()
        let file = try scratch.storeFile(in: "claude-a")
        let pruner = StateSpillPruner(state: scratch.state)

        for active in ["claude-a", "CLAUDE-A", "claude-a/", "claude-a."] {
            #expect(pruner.sessionFolderRemoval(forKey: "claude-a", activeKeys: [active]).skipped == 1, "active \(active)")
            #expect(exists(file))
        }
        #expect(pruner.sessionFolderRemoval(forKey: "claude-a", activeKeys: ["claude-b"]).removedFiles == 1)
    }

    @Test("a symbolic link planted as the session folder is left alone, and its target untouched")
    func linkedFolderLeftAlone() throws {
        let scratch = try Scratch()
        let elsewhere = try Scratch.elsewhere()
        let target = elsewhere.appending(path: StateSpillStore.fileName(label: "read"))
        try write(target, age: eightDays)
        let link = scratch.spill.appending(path: "linked")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: elsewhere)

        let report = StateSpillPruner(state: scratch.state).sessionFolderRemoval(forKey: "linked", activeKeys: [])

        #expect(report.skipped == 1 && report.removedFiles == 0 && report.removedFolders == 0)
        #expect(isLink(link) && exists(target))
    }

    @Test("a symbolic link planted as a spill file is left alone, and its target untouched")
    func linkedFileLeftAlone() throws {
        let scratch = try Scratch()
        let elsewhere = try Scratch.elsewhere()
        let target = elsewhere.appending(path: "target.txt")
        try write(target, age: eightDays)
        let link = try scratch.folder("claude-a").appending(path: StateSpillStore.fileName(label: "read"))
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: target)

        let report = StateSpillPruner(state: scratch.state).sessionFolderRemoval(forKey: "claude-a", activeKeys: [])

        #expect(report.skipped == 1 && report.removedFiles == 0 && report.removedFolders == 0)
        #expect(isLink(link) && exists(target))
    }

    @Test("a spill folder that is itself a link is not entered")
    func linkedSpillFolder() throws {
        let scratch = try Scratch()
        let elsewhere = try Scratch.elsewhere()
        let session = elsewhere.appending(path: "claude-a")
        try FileManager.default.createDirectory(at: session, withIntermediateDirectories: true)
        let target = session.appending(path: StateSpillStore.fileName(label: "read"))
        try write(target, age: eightDays)
        try FileManager.default.removeItem(at: scratch.spill)
        try FileManager.default.createSymbolicLink(at: scratch.spill, withDestinationURL: elsewhere)
        let pruner = StateSpillPruner(state: scratch.state)

        #expect(pruner.sessionFolderRemoval(forKey: "claude-a", activeKeys: []).skipped == 1)
        let aged = pruner.ageOut(olderThan: oneDay, activeKeys: { [] })
        #expect(aged.skipped == 1 && aged.removedFiles == 0 && aged.removedFolders == 0)
        #expect(exists(target) && isLink(scratch.spill))
        scratch.expectUntouched()
    }

    @Test("the log gets counts only: no session id, file name or path")
    func logsCountsOnly() throws {
        let scratch = try Scratch()
        let lines = Mutex<[String]>([])
        let pruner = StateSpillPruner(state: scratch.state, log: { line in lines.withLock { $0.append(line) } })
        let file = try scratch.storeFile(in: "claude-private-session", label: "read-snapshot")
        try write(file.deletingLastPathComponent().appending(path: "stray-name.json"), age: 0)

        pruner.removeSessionFolder(forKey: "claude-private-session", activeKeys: [])
        try scratch.storeFile(in: "claude-other-session", label: "screenshot", fileExtension: "png", age: eightDays)
        pruner.ageOut(activeKeys: { ["claude-private-session"] })

        let logged = lines.withLock { $0 }
        #expect(logged.count == 2)
        #expect(logged.first == "spill: an ended session's folder: removed 1 files and 0 folders, kept 0 newer files, skipped 1, failed 0")
        for line in logged {
            for forbidden in ["claude-private", "claude-other", "read-snapshot", "screenshot", "stray", ".txt", ".png", ".json",
                              scratch.state.root.path, "/"] {
                #expect(!line.contains(forbidden), "\(line) holds \(forbidden)")
            }
        }
    }
}

@Suite("Spill pruning: the launch age-out")
struct SpillAgeOutTests {
    @Test("old files go, then folders left empty; new files, strays and active folders stay; nothing beside spill is touched")
    func agesOut() throws {
        let scratch = try Scratch()
        let gone = [try scratch.storeFile(in: "old-session", age: eightDays),
                    try scratch.storeFile(in: "old-session", label: "screenshot", fileExtension: "png", age: eightDays)]
        let oldMixed = try scratch.storeFile(in: "mixed", age: eightDays)
        let newMixed = try scratch.storeFile(in: "mixed", age: oneDay)
        let oldActive = try scratch.storeFile(in: "active-session", age: eightDays)
        let emptyInactive = try scratch.folder("empty-inactive")
        let emptyConnection = try scratch.folder("connection-3")
        let oldBesideStray = try scratch.storeFile(in: "stray-session", age: eightDays)
        let stray = try scratch.folder("stray-session").appending(path: "keep-me.json")
        try write(stray, age: eightDays)
        let topStray = scratch.spill.appending(path: "notes.txt")
        try write(topStray, age: eightDays)
        let oddFolder = try scratch.folder("odd.name")
        let pruner = StateSpillPruner(state: scratch.state)

        let report = pruner.ageOut(olderThan: 7 * oneDay, activeKeys: { ["active-session", "connection-3"] })

        #expect(report.removedFiles == 5, "two in old-session, one each in mixed, active-session and stray-session")
        #expect(report.removedFolders == 2, "old-session and empty-inactive")
        #expect(report.keptFiles == 1 && report.skipped == 3 && report.failed == 0)
        #expect(gone.allSatisfy { !exists($0) } && !exists(oldMixed) && !exists(oldActive) && !exists(oldBesideStray))
        #expect(!exists(scratch.spill.appending(path: "old-session")) && !exists(emptyInactive))
        #expect(exists(newMixed) && exists(stray) && exists(topStray) && exists(oddFolder))
        #expect(exists(scratch.spill.appending(path: "active-session")), "an active session's folder stays even when emptied")
        #expect(exists(emptyConnection), "a live connection's folder stays even when empty")
        #expect(exists(scratch.spill))
        scratch.expectUntouched()
    }

    @Test("the active keys are read again before each folder is removed")
    func activeKeysReadPerFolder() throws {
        let scratch = try Scratch()
        _ = try scratch.folder("a-session")
        _ = try scratch.folder("b-session")
        let reads = Mutex(0)
        // The second session attaches while the age-out runs: after the first folder's check.
        let report = StateSpillPruner(state: scratch.state).ageOut(activeKeys: {
            reads.withLock { $0 += 1; return $0 == 1 ? [] : ["b-session"] }
        })
        #expect(reads.withLock { $0 } == 2)
        #expect(report.removedFolders == 1)
        #expect(!exists(scratch.spill.appending(path: "a-session")) && exists(scratch.spill.appending(path: "b-session")))
    }

    @Test("a linked session folder and a linked file are skipped by the age-out, their targets untouched")
    func agesOutAroundLinks() throws {
        let scratch = try Scratch()
        let elsewhere = try Scratch.elsewhere()
        let folderTarget = elsewhere.appending(path: StateSpillStore.fileName(label: "read"))
        try write(folderTarget, age: eightDays)
        let linkedFolder = scratch.spill.appending(path: "linked")
        try FileManager.default.createSymbolicLink(at: linkedFolder, withDestinationURL: elsewhere)
        let fileTarget = elsewhere.appending(path: "target.txt")
        try write(fileTarget, age: eightDays)
        let linkedFile = try scratch.folder("claude-a").appending(path: StateSpillStore.fileName(label: "read"))
        try FileManager.default.createSymbolicLink(at: linkedFile, withDestinationURL: fileTarget)

        let report = StateSpillPruner(state: scratch.state).ageOut(olderThan: oneDay, activeKeys: { [] })

        #expect(report.skipped == 2 && report.removedFiles == 0 && report.removedFolders == 0)
        #expect(isLink(linkedFolder) && isLink(linkedFile) && exists(folderTarget) && exists(fileTarget))
        #expect(names(in: elsewhere) == [folderTarget.lastPathComponent, "target.txt"])
    }

    @Test("a state folder with no spill folder has nothing to age out")
    func noSpillFolder() throws {
        let scratch = try Scratch()
        try FileManager.default.removeItem(at: scratch.spill)
        #expect(StateSpillPruner(state: scratch.state).ageOut(activeKeys: { [] }).isEmpty)
        scratch.expectUntouched()
    }
}

@Suite("Spill pruning: the store's names")
struct SpillNameTests {
    @Test("every name the store builds is one the pruner recognizes")
    func storeNamesRecognized() throws {
        for label in ["read", "read-snapshot", "screenshot", "clipboard", "steps", "fetch", "../odd label!", "", String(repeating: "x", count: 90)] {
            // The fetch tool's binary bodies (ofs-5uz.9) add jpg, gif, webp and bin.
            for fileExtension in ["txt", "png", "pdf", "jpg", "gif", "webp", "bin"] {
                let name = StateSpillStore.fileName(label: label, fileExtension: fileExtension)
                #expect(StateSpillStore.isFileName(name), "\(name)")
            }
        }
        for session in ["claude-a", UUID().uuidString, UUID().uuidString.lowercased(), "connection-12", "../../etc", "", "a.b"] {
            #expect(StateSpillStore.isSessionFolderName(StateSpillStore.safeName(session, fallback: "session")), "\(session)")
        }
    }

    @Test("names the store does not build are refused")
    func foreignNamesRefused() {
        for name in ["read-1-abcdef01.json", "fetch-1-abcdef01.exe", "read-1-abcdef01.TXT", "read-abcdef01.txt", "read-1-ABCDEF01.txt", "read-1-abcdef0.txt",
                     "read-1-abcdef012.txt", "-1-abcdef01.txt", "read.x-1-abcdef01.txt", ".read-1-abcdef01.txt",
                     "read-1-abcdef01.txt.bak", "read-12345678901234567-abcdef01.txt", "read--abcdef01.txt", "read-1x-abcdef01.txt",
                     "../read-1-abcdef01.txt", "a/read-1-abcdef01.txt", "read-1-abcdeg01.txt", "notes.txt", "", ".", ".."] {
            #expect(!StateSpillStore.isFileName(name), "\(name)")
        }
        for name in ["", ".", "..", "a/b", "/abs", "a.b", "a b", "ä", String(repeating: "a", count: 65)] {
            #expect(!StateSpillStore.isSessionFolderName(name), "\(name)")
        }
        #expect(StateSpillStore.isSessionFolderName(String(repeating: "a", count: 64)))
    }
}
