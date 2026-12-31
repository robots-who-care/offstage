import Foundation
import Testing
@testable import HostShell

/// The launch age-out of saved downloads (ofs-xqd.7), on real files in a scratch folder.
@Suite("Downloads age-out")
struct DownloadsAgeOutTests {
    @Test("files older than the retention go, newer ones stay, an emptied session folder goes, and a symbolic link is never followed")
    func ageOut() throws {
        let scratch = FileManager.default.temporaryDirectory.appending(path: "offstage-ageout-\(UUID().uuidString)", directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: scratch) }
        let root = scratch.appending(path: "downloads", directoryHint: .isDirectory)
        let outside = scratch.appending(path: "outside", directoryHint: .isDirectory)
        let manager = FileManager.default
        try manager.createDirectory(at: root.appending(path: "old-session"), withIntermediateDirectories: true)
        try manager.createDirectory(at: root.appending(path: "mixed-session"), withIntermediateDirectories: true)
        try manager.createDirectory(at: outside, withIntermediateDirectories: true)
        let now = Date()
        func make(_ url: URL, age days: Double) throws {
            try Data("x".utf8).write(to: url)
            try manager.setAttributes([.modificationDate: now.addingTimeInterval(-days * 86_400)], ofItemAtPath: url.path)
        }
        try make(root.appending(path: "old-session/a.bin"), age: 9)
        try make(root.appending(path: "mixed-session/old.bin"), age: 8)
        try make(root.appending(path: "mixed-session/new.bin"), age: 1)
        try make(outside.appending(path: "keep.bin"), age: 30)
        try manager.createSymbolicLink(at: root.appending(path: "link-session"), withDestinationURL: outside)
        try manager.createSymbolicLink(at: root.appending(path: "mixed-session/link.bin"), withDestinationURL: outside.appending(path: "keep.bin"))

        let result = DownloadsAgeOut.run(root: root, now: now)

        #expect(result.removedFiles == 2 && result.removedFolders == 1 && result.skipped == 2, "\(result)")
        #expect(!manager.fileExists(atPath: root.appending(path: "old-session").path))
        #expect(!manager.fileExists(atPath: root.appending(path: "mixed-session/old.bin").path))
        #expect(manager.fileExists(atPath: root.appending(path: "mixed-session/new.bin").path))
        #expect(manager.fileExists(atPath: outside.appending(path: "keep.bin").path), "the link's target is untouched")
        #expect(DownloadsAgeOut.run(root: scratch.appending(path: "missing")) == DownloadsAgeOut.Result())
    }
}
