import Foundation
import Testing
@testable import WebKitEngine

/// The name and place of a saved download (ofs-xqd.7), apart from WebKit.
@Suite("Download policy", .registryIsolated, .timeLimit(.hangBackstop))
struct DownloadPolicyTests {
    @Test("a suggested name keeps only its last component, with no control characters, no leading dot and a length limit")
    func safeNames() {
        let cases: [(String, String)] = [
            ("report.csv", "report.csv"),
            ("../../etc/passwd", "passwd"),
            ("a/b\\c:d.txt", "d.txt"),
            (".hidden", "hidden"),
            ("...", "download"),
            ("", "download"),
            ("/", "download"),
            ("tab\tname\u{0}\n.pdf", "tabname.pdf"),
            ("bidi\u{202E}fdp.exe", "bidifdp.exe"),
            ("  spaced name.txt  ", "spaced name.txt"),
        ]
        for (suggested, expected) in cases {
            #expect(DownloadPolicy.safeName(suggested) == expected, "\(suggested.debugDescription)")
        }
        let long = String(repeating: "a", count: 300) + ".pdf"
        let kept = DownloadPolicy.safeName(long)
        #expect(kept.count == DownloadPolicy.nameLimit && kept.hasSuffix(".pdf"), "\(kept.count)")
    }

    @Test("a taken name gets a number before its extension, and a folder name keeps only plain characters")
    func uniqueNames() {
        let folder = URL(fileURLWithPath: "/private/tmp/offstage-downloads-policy", isDirectory: true)
        var taken: Set<String> = ["report.csv", "report-2.csv", "notes"]
        func next(_ name: String) -> String {
            let url = DownloadPolicy.destination(in: folder, suggestedName: name) { taken.contains($0) }
            taken.insert(url.lastPathComponent)
            return url.lastPathComponent
        }
        #expect(next("report.csv") == "report-3.csv")
        #expect(next("report.csv") == "report-4.csv")
        #expect(next("notes") == "notes-2")
        #expect(next("fresh.txt") == "fresh.txt")
        #expect(DownloadPolicy.destination(in: folder, suggestedName: "x/../y.txt") { _ in false }.deletingLastPathComponent().path == folder.path)
        #expect(DownloadPolicy.folderName(for: "A1b-2_c/../../x") == "A1b-2_cx")
        #expect(DownloadPolicy.folderName(for: "///") == "session")
    }
}
