import Foundation
import HostShell
@testable import MCPTools
@testable import Offstage
import OffstageEngine
import Testing
import WebKitEngine

/// The extra upload folder `ToolHost` gives the upload tool (ofs-xqd.6, ofs-xqd.7): the calling session's own downloads
/// folder, never the downloads root or another session's folder.
@Suite("The tool host's upload roots (ofs-xqd.7)")
struct ToolHostUploadRootsTests {
    @Test("a session's uploads may come from its own downloads folder, the one the engine saves in; a file in another session's folder or loose in the root is refused")
    func ownDownloadsOnly() throws {
        // A scratch home whose Library holds the state folder, as the person's does: the Library is denied, and the extra
        // root is the only way through it.
        let home = FileManager.default.temporaryDirectory.appending(path: "offstage-upload-roots-\(UUID().uuidString)", directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: home) }
        let state = StateDirectory(root: home.appending(path: "Library/Application Support/Offstage", directoryHint: .isDirectory))
        let mine = SessionID("3f0c1d2e-0000-4000-8000-000000000001"), theirs = SessionID("9a8b7c6d-0000-4000-8000-000000000002")
        let own = DownloadPolicy.sessionFolder(in: state.downloadsRoot, for: mine)
        let other = DownloadPolicy.sessionFolder(in: state.downloadsRoot, for: theirs)
        let roots = ToolHost.uploadRoots(downloadsRoot: state.downloadsRoot)
        #expect(roots(mine) == [own.path])
        #expect(roots(theirs) == [other.path])

        for folder in [own, other] { try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true) }
        try Data("mine".utf8).write(to: own.appending(path: "receipt.pdf"))
        try Data("bank".utf8).write(to: other.appending(path: "statement.pdf"))
        try Data("loose".utf8).write(to: state.downloadsRoot.appending(path: "loose.pdf"))
        let caller = CallerIdentity(claudeSessionID: "claude-mine", projectDirectory: nil, connectionID: 1)
        let rules = UploadPaths.standard(for: caller, extraRoots: roots(mine), home: home.path)
        let allowed = try rules.resolve([own.path + "/receipt.pdf"], for: FileChooserRequest(), projectDirectory: nil)
        #expect(allowed.map(\.lastPathComponent) == ["receipt.pdf"])
        for refused in [other.path + "/statement.pdf", state.downloadsRoot.path + "/loose.pdf"] {
            do {
                _ = try rules.resolve([refused], for: FileChooserRequest(), projectDirectory: nil)
                Issue.record("\(refused) was allowed")
            } catch {
                #expect(EngineToolCall.message(for: error).contains("in the Library folder"), "\(EngineToolCall.message(for: error))")
            }
        }
    }
}
