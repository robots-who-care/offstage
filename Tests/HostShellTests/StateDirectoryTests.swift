import Foundation
import Synchronization
import Testing

@testable import HostShell

/// Each test works in its own folder under the system temporary directory.
private func makeScratchRoot() throws -> StateDirectory {
    let base = FileManager.default.temporaryDirectory.appending(path: "offstage-state-test-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
    return StateDirectory(root: base.appending(path: "Offstage", directoryHint: .isDirectory))
}

private func mode(of url: URL) throws -> Int {
    var status = stat()
    guard lstat(url.path, &status) == 0 else { throw CocoaError(.fileReadNoSuchFile) }
    return Int(status.st_mode & 0o7777)
}

private func create(_ name: String, in directory: URL, mode: mode_t) throws -> URL {
    let url = directory.appending(path: name)
    try Data("x".utf8).write(to: url)
    chmod(url.path, mode)
    return url
}

@Suite("State directory")
struct StateDirectoryTests {
    @Test("prepare creates the root with mode 0700")
    func createsRoot() throws {
        let state = try makeScratchRoot()
        let report = try state.prepare()
        #expect(try mode(of: state.root) == 0o700)
        #expect(report.repaired.isEmpty)
    }

    @Test("prepare repairs loose files and folders, nested ones included")
    func repairsTree() throws {
        let state = try makeScratchRoot()
        try state.prepare()
        let nested = try state.subdirectory(named: "history")
        chmod(nested.path, 0o755)
        let loose = try create("a.json", in: state.root, mode: 0o644)
        let deep = try create("b.db", in: nested, mode: 0o666)
        chmod(state.root.path, 0o750)

        let report = try state.prepare()

        #expect(try mode(of: state.root) == 0o700)
        #expect(try mode(of: nested) == 0o700)
        #expect(try mode(of: loose) == 0o600)
        #expect(try mode(of: deep) == 0o600)
        #expect(Set(report.repaired.map(\.path)) == [state.root.path, nested.path, loose.path, deep.path])
        #expect(report.repaired.first { $0.path == loose.path }?.was == "0644")
        #expect(try state.prepare().repaired.isEmpty)
    }

    @Test("prepareRoot makes only the root private; the walk later repairs the rest")
    func preparesRootOnly() throws {
        let state = try makeScratchRoot()
        #expect(try state.prepareRoot().repaired.isEmpty)
        #expect(try mode(of: state.root) == 0o700)
        let nested = try state.subdirectory(named: "spill")
        chmod(nested.path, 0o755)
        let loose = try create("a.json", in: nested, mode: 0o644)
        chmod(state.root.path, 0o755)

        let report = try state.prepareRoot()

        #expect(report.repaired == [StateDirectory.Repair(path: state.root.path, was: "0755", now: "0700")])
        #expect(try mode(of: nested) == 0o755)
        #expect(try mode(of: loose) == 0o644)
        let walk = try state.repairPermissions()
        #expect(Set(walk.repaired.map(\.path)) == [nested.path, loose.path])
        #expect(try mode(of: nested) == 0o700)
        #expect(try mode(of: loose) == 0o600)
    }

    @Test("a file where the root should be fails prepareRoot too")
    func prepareRootRefusesAFile() throws {
        let state = try makeScratchRoot()
        try Data("x".utf8).write(to: state.root)
        #expect(throws: StateDirectory.Failure.self) { try state.prepareRoot() }
    }

    @Test("a symbolic link is skipped and its target is not changed")
    func skipsSymlinks() throws {
        let state = try makeScratchRoot()
        try state.prepare()
        let outside = try create("outside.txt", in: state.root.deletingLastPathComponent(), mode: 0o644)
        let link = state.root.appending(path: "link")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: outside)

        let report = try state.prepare()

        #expect(try mode(of: outside) == 0o644)
        #expect(report.skipped == [link.path])
    }

    @Test("write creates a 0600 file and replaces it atomically")
    func writesPrivateFiles() throws {
        let state = try makeScratchRoot()
        try state.prepare()
        try state.write(Data("one".utf8), named: "counters.json")
        try state.write(Data("two".utf8), named: "counters.json")
        let url = state.root.appending(path: "counters.json")
        #expect(try mode(of: url) == 0o600)
        #expect(try String(contentsOf: url, encoding: .utf8) == "two")
        #expect(try FileManager.default.contentsOfDirectory(atPath: state.root.path) == ["counters.json"])
    }

    @Test("names that could leave the folder are refused")
    func refusesTraversal() throws {
        let state = try makeScratchRoot()
        try state.prepare()
        for name in ["", ".", "..", "../escape", "a/b"] {
            #expect(throws: StateDirectory.Failure.self) { try state.write(Data(), named: name) }
            #expect(throws: StateDirectory.Failure.self) { try state.subdirectory(named: name) }
        }
    }

    @Test("a file where the root should be is an error, not a repair")
    func rootIsAFile() throws {
        let state = try makeScratchRoot()
        try FileManager.default.createDirectory(at: state.root.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data().write(to: state.root)
        #expect(throws: StateDirectory.Failure.self) { try state.prepare() }
    }

    @Test("the standard location is Application Support/Offstage")
    func standardLocation() {
        #expect(StateDirectory.standard().root.path.hasSuffix("/Library/Application Support/Offstage"))
    }
}

@Suite("State folder launch check")
struct StateFolderLaunchCheckTests {
    @Test("the app's maintenance runs before the mode walk, so the walk sees only what it kept")
    func maintenanceBeforeWalk() throws {
        let state = try makeScratchRoot()
        try state.prepare()
        let removed = try create("removed-by-maintenance.txt", in: state.root, mode: 0o644)
        let kept = try create("kept.txt", in: state.root, mode: 0o644)
        let order = Mutex<[String]>([])

        let (outcome, milliseconds) = HostShell.checkStateFolder(state, after: [
            { order.withLock { $0.append("first") }; unlink(removed.path) },
            { order.withLock { $0.append("second") } },
        ])

        let report = try outcome.get()
        #expect(order.withLock { $0 } == ["first", "second"])
        #expect(report.repaired.map(\.path) == [kept.path], "the removed file was never walked")
        #expect(try mode(of: kept) == 0o600)
        #expect(milliseconds >= 0)
    }
}
