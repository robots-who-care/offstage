import Foundation
@testable import MCPTools
import OffstageEngine
import Testing

/// The rules for which files an upload may send (ofs-xqd.6), on real files in a scratch folder.
@Suite("upload paths")
struct UploadPathsTests {
    private func scratch() throws -> URL {
        let folder = URL(fileURLWithPath: NSTemporaryDirectory()).appending(path: "offstage-paths-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        return folder
    }

    private func rules(_ root: URL, library: URL? = nil, exception: URL? = nil) -> UploadPaths {
        UploadPaths(allowedRoots: [UploadPaths.canonical(root.path)] + (exception.map { [UploadPaths.canonical($0.path)] } ?? []),
                    deniedRoots: library.map { [UploadPaths.canonical($0.path)] } ?? [],
                    exceptionRoots: exception.map { [UploadPaths.canonical($0.path)] } ?? [])
    }

    private func refusal(_ body: () throws -> [URL]) -> String? {
        do { _ = try body(); return nil } catch let error as EngineError { return EngineToolCall.message(for: error) } catch { return "\(error)" }
    }

    @Test("a relative path resolves in the project folder, and symbolic links are resolved before the folder check")
    func relativeAndLinks() throws {
        let root = try scratch(), outside = try scratch()
        defer { try? FileManager.default.removeItem(at: root); try? FileManager.default.removeItem(at: outside) }
        try Data("a".utf8).write(to: root.appending(path: "a.txt"))
        try Data("secret".utf8).write(to: outside.appending(path: "secret.txt"))
        try FileManager.default.createSymbolicLink(at: root.appending(path: "link.txt"), withDestinationURL: outside.appending(path: "secret.txt"))
        let rules = UploadPaths(allowedRoots: [UploadPaths.canonical(root.path)], deniedRoots: [], exceptionRoots: [])
        let ok = try rules.resolve(["a.txt"], for: FileChooserRequest(), projectDirectory: root.path)
        #expect(ok.map(\.lastPathComponent) == ["a.txt"])
        let escaped = refusal { try rules.resolve(["link.txt"], for: FileChooserRequest(), projectDirectory: root.path) }
        #expect(escaped?.contains("outside the folders uploads may come from") == true, "\(escaped ?? "allowed")")
        let relativeWithoutProject = refusal { try rules.resolve(["a.txt"], for: FileChooserRequest(), projectDirectory: nil) }
        #expect(relativeWithoutProject?.contains("not an absolute path") == true)
        let traversal = refusal { try rules.resolve(["../" + outside.lastPathComponent + "/secret.txt"], for: FileChooserRequest(), projectDirectory: root.path) }
        #expect(traversal?.contains("outside the folders") == true, "\(traversal ?? "allowed")")
    }

    @Test("hidden names are refused anywhere below the allowed folder, the Library never, and the one exception root is allowed inside it")
    func hiddenAndLibrary() throws {
        let root = try scratch(), library = root.appending(path: "Library")
        defer { try? FileManager.default.removeItem(at: root) }
        let exception = library.appending(path: "Application Support/Offstage/downloads")
        try FileManager.default.createDirectory(at: exception, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: root.appending(path: ".ssh"), withIntermediateDirectories: true)
        try Data("k".utf8).write(to: root.appending(path: ".ssh/id"))
        try Data("k".utf8).write(to: library.appending(path: "cookies.db"))
        try Data("d".utf8).write(to: exception.appending(path: "report.csv"))
        try Data("h".utf8).write(to: exception.appending(path: ".hidden"))
        let rules = rules(root, library: library, exception: exception)
        #expect(refusal { try rules.resolve([root.path + "/.ssh/id"], for: FileChooserRequest(), projectDirectory: nil) }?.contains("hidden part") == true)
        #expect(refusal { try rules.resolve([library.path + "/cookies.db"], for: FileChooserRequest(), projectDirectory: nil) }?.contains("Library") == true)
        #expect(try rules.resolve([exception.path + "/report.csv"], for: FileChooserRequest(), projectDirectory: nil).count == 1)
        #expect(refusal { try rules.resolve([exception.path + "/.hidden"], for: FileChooserRequest(), projectDirectory: nil) }?.contains("hidden part") == true)
    }

    @Test("a folder chooser walks the whole tree by the same rules: a hidden file or a link out refuses the folder, and the entry count is capped")
    func folderTree() throws {
        let root = try scratch(), outside = try scratch()
        defer { try? FileManager.default.removeItem(at: root); try? FileManager.default.removeItem(at: outside) }
        let folder = root.appending(path: "photos")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try Data("p".utf8).write(to: folder.appending(path: "p.png"))
        let rules = UploadPaths(allowedRoots: [UploadPaths.canonical(root.path)], deniedRoots: [], exceptionRoots: [])
        let request = FileChooserRequest(allowsDirectories: true)
        #expect(try rules.resolve([folder.path], for: request, projectDirectory: nil).count == 1)
        #expect(refusal { try rules.resolve([root.path + "/photos/p.png"], for: request, projectDirectory: nil) }?.contains("is a file") == true)
        try Data("s".utf8).write(to: outside.appending(path: "s.txt"))
        try FileManager.default.createSymbolicLink(at: folder.appending(path: "out.txt"), withDestinationURL: outside.appending(path: "s.txt"))
        #expect(refusal { try rules.resolve([folder.path], for: request, projectDirectory: nil) }?.contains("outside the folders") == true)
        try FileManager.default.removeItem(at: folder.appending(path: "out.txt"))
        try Data("e".utf8).write(to: folder.appending(path: ".env"))
        #expect(refusal { try rules.resolve([folder.path], for: request, projectDirectory: nil) }?.contains("hidden part") == true)
    }

    @Test("a package inside the folder is walked like any folder: a hidden file or a link out inside x.app refuses the folder, and its entries count toward the cap")
    func folderTreeIntoPackages() throws {
        let root = try scratch(), outside = try scratch()
        defer { try? FileManager.default.removeItem(at: root); try? FileManager.default.removeItem(at: outside) }
        let folder = root.appending(path: "project")
        let contents = folder.appending(path: "x.app/Contents")
        try FileManager.default.createDirectory(at: contents, withIntermediateDirectories: true)
        try Data("p".utf8).write(to: contents.appending(path: "Info.plist"))
        let rules = UploadPaths(allowedRoots: [UploadPaths.canonical(root.path)], deniedRoots: [], exceptionRoots: [])
        let request = FileChooserRequest(allowsDirectories: true)
        #expect(try rules.resolve([folder.path], for: request, projectDirectory: nil).count == 1)

        try Data("SECRET=1".utf8).write(to: contents.appending(path: ".env"))
        let hidden = refusal { try rules.resolve([folder.path], for: request, projectDirectory: nil) }
        #expect(hidden?.contains("hidden part") == true && hidden?.contains("x.app/Contents/.env") == true, "\(hidden ?? "allowed")")
        try FileManager.default.removeItem(at: contents.appending(path: ".env"))

        try Data("s".utf8).write(to: outside.appending(path: "s.txt"))
        try FileManager.default.createSymbolicLink(at: contents.appending(path: "out.txt"), withDestinationURL: outside.appending(path: "s.txt"))
        let linked = refusal { try rules.resolve([folder.path], for: request, projectDirectory: nil) }
        #expect(linked?.contains("outside the folders") == true, "\(linked ?? "allowed")")
        try FileManager.default.removeItem(at: contents.appending(path: "out.txt"))

        // x.app, Contents and Info.plist are three entries already, so these take the folder past the cap.
        for index in 0..<UploadPaths.folderEntryLimit {
            #expect(FileManager.default.createFile(atPath: contents.appending(path: "f\(index)").path, contents: nil))
        }
        let crowded = refusal { try rules.resolve([folder.path], for: request, projectDirectory: nil) }
        #expect(crowded?.contains("holds more than") == true, "\(crowded ?? "allowed")")
    }

    @Test("a folder upload carries only regular files and folders: a link inside it, even to a file in the allowed folders, and a FIFO refuse it")
    func folderTreeSpecialEntries() throws {
        let root = try scratch()
        defer { try? FileManager.default.removeItem(at: root) }
        let folder = root.appending(path: "photos")
        try FileManager.default.createDirectory(at: folder.appending(path: "sub"), withIntermediateDirectories: true)
        try Data("p".utf8).write(to: folder.appending(path: "sub/p.png"))
        try Data("a".utf8).write(to: root.appending(path: "a.txt"))
        let rules = UploadPaths(allowedRoots: [UploadPaths.canonical(root.path)], deniedRoots: [], exceptionRoots: [])
        let request = FileChooserRequest(allowsDirectories: true)
        #expect(try rules.resolve([folder.path], for: request, projectDirectory: nil).count == 1)

        try FileManager.default.createSymbolicLink(at: folder.appending(path: "sub/a.txt"), withDestinationURL: root.appending(path: "a.txt"))
        let linked = refusal { try rules.resolve([folder.path], for: request, projectDirectory: nil) }
        #expect(linked?.contains("photos/sub/a.txt\" is a symbolic link") == true, "\(linked ?? "allowed")")
        try FileManager.default.removeItem(at: folder.appending(path: "sub/a.txt"))

        try FileManager.default.createSymbolicLink(at: folder.appending(path: "more"), withDestinationURL: root)
        let linkedFolder = refusal { try rules.resolve([folder.path], for: request, projectDirectory: nil) }
        #expect(linkedFolder?.contains("is a symbolic link") == true, "\(linkedFolder ?? "allowed")")
        try FileManager.default.removeItem(at: folder.appending(path: "more"))

        #expect(mkfifo(folder.appending(path: "pipe").path, 0o600) == 0)
        let pipe = refusal { try rules.resolve([folder.path], for: request, projectDirectory: nil) }
        #expect(pipe?.contains("is not a regular file or folder") == true, "\(pipe ?? "allowed")")
    }

    @Test("duplicates, the file limit and a count that does not fit the chooser are refused")
    func counts() throws {
        let root = try scratch()
        defer { try? FileManager.default.removeItem(at: root) }
        try Data("a".utf8).write(to: root.appending(path: "a.txt"))
        let rules = UploadPaths(allowedRoots: [UploadPaths.canonical(root.path)], deniedRoots: [], exceptionRoots: [])
        let many = FileChooserRequest(allowsMultipleSelection: true)
        let path = root.path + "/a.txt"
        #expect(refusal { try rules.resolve([path, path], for: many, projectDirectory: nil) }?.contains("listed twice") == true)
        #expect(refusal { try rules.resolve(Array(repeating: path, count: 21), for: many, projectDirectory: nil) }?.contains("at most 20") == true)
        #expect(refusal { try rules.resolve([path, path], for: FileChooserRequest(allowsDirectories: true), projectDirectory: nil) }?.contains("one folder") == true)
    }
}
