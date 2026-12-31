import AppKit
import Foundation
import OffstageEngine
import Testing
@testable import WebKitEngine

/// Downloads saved to the session's folder (ofs-xqd.7), over real WebKit and the loopback server: a navigation to an
/// attachment, a link with a `download` attribute, a body that is too large and one that grows past the limit. Nothing is
/// shown or opened.
@MainActor
@Suite("Downloads", .serialized, .registryIsolated, .timeLimit(.hangBackstop))
struct DownloadTests {
    init() { _ = NSApplication.shared }

    @MainActor private struct Rig {
        let engine: WebKitEngine
        let server: LoopbackServer
        let session: SessionID
        let tab: TabID
        let root: URL

        func finish() {
            server.stop()
            try? FileManager.default.removeItem(at: root)
        }

        /// Every notice since the last take, until `done` holds or five seconds pass.
        func downloads(until done: ([DownloadReport]) -> Bool) async throws -> (reports: [DownloadReport], open: [DownloadProgress]) {
            var reports: [DownloadReport] = []
            var open: [DownloadProgress] = []
            let deadline = ContinuousClock.now + .seconds(8)
            while true {
                let notices = try await engine.takePageNotices(in: session)
                open = notices.openDownloads
                for case .download(let report) in notices.events { reports.append(report) }
                if done(reports) || ContinuousClock.now >= deadline { return (reports, open) }
                try await Task.sleep(for: .milliseconds(50))
            }
        }

        var sessionFolder: URL { DownloadPolicy.sessionFolder(in: root, for: session) }
    }

    private func rig(folder: Bool = true, limit: Int64 = DownloadPolicy.maximumBytes) async throws -> Rig {
        let engine = WebKitEngine()
        let root = FileManager.default.temporaryDirectory.appending(path: "offstage-downloads-\(UUID().uuidString)", directoryHint: .isDirectory)
        if folder { engine.downloadsRoot = root }
        engine.downloadByteLimit = limit
        let session = try await engine.createSession(SessionOptions(storage: .ephemeral))
        let tab = try await engine.openTab(in: session)
        return Rig(engine: engine, server: try await LoopbackServer.start(), session: session, tab: tab, root: root)
    }

    private func permissions(_ url: URL) -> Int? {
        (try? FileManager.default.attributesOfItem(atPath: url.path)[.posixPermissions] as? NSNumber)?.intValue
    }

    @Test("a navigation to an attachment saves it in the session's folder, the tab stays on its page, and the next reply has the path, size and type",
          arguments: ["/file", "/inline-file"])
    func navigationDownload(path: String) async throws {
        let rig = try await rig()
        defer { rig.finish() }
        _ = try await rig.engine.navigate(rig.tab, to: .url(rig.server.url("/final")), timeout: .seconds(15))

        _ = try await rig.engine.navigate(rig.tab, to: .url(rig.server.url(path)), timeout: .seconds(10))

        let seen = try await rig.downloads { !$0.isEmpty }
        let report = try #require(seen.reports.first, "no download was reported")
        guard case .saved(let saved, let count) = report.result else { Issue.record("\(report.result)"); return }
        #expect(seen.reports.count == 1 && count == 4 && report.mimeType == "application/octet-stream" && report.tab == rig.tab)
        #expect(report.sourceURL == rig.server.url(path))
        let url = URL(fileURLWithPath: saved)
        #expect(url.deletingLastPathComponent().resolvingSymlinksInPath().path == rig.sessionFolder.resolvingSymlinksInPath().path, "\(saved)")
        #expect(try Data(contentsOf: url) == Data("DATA".utf8))
        #expect(permissions(url) == 0o600 && permissions(rig.sessionFolder) == 0o700)
        if path == "/file" { #expect(url.lastPathComponent == "report.bin", "\(url.lastPathComponent)") }
        let page = try await rig.engine.tabs(in: rig.session).first { $0.tab == rig.tab }
        #expect(page?.url == rig.server.url("/final"), "the tab stayed on its page")

        // The same name again: a number joins it, and the first file is untouched.
        if path == "/file" {
            _ = try await rig.engine.navigate(rig.tab, to: .url(rig.server.url(path)), timeout: .seconds(10))
            let again = try await rig.downloads { !$0.isEmpty }
            guard case .saved(let second, _)? = again.reports.first?.result else { Issue.record("\(again)"); return }
            #expect(URL(fileURLWithPath: second).lastPathComponent == "report-2.bin", "\(second)")
            #expect(try Data(contentsOf: url) == Data("DATA".utf8))
        }
    }

    @Test("a link with a download attribute is saved under the name it gives, and nothing is opened")
    func downloadAttribute() async throws {
        let rig = try await rig()
        defer { rig.finish() }
        _ = try await rig.engine.navigate(rig.tab, to: .url(rig.server.url("/download-link")), timeout: .seconds(15))
        _ = try await rig.engine.evaluate("document.getElementById('dl').click(); return true", arguments: [:], world: .page, in: rig.tab,
                                          timeout: .seconds(10))

        let seen = try await rig.downloads { !$0.isEmpty }
        guard case .saved(let saved, let count)? = seen.reports.first?.result else { Issue.record("\(seen)"); return }
        #expect(count == 5 && URL(fileURLWithPath: saved).lastPathComponent == "renamed.txt", "\(saved)")
        #expect(try String(contentsOfFile: saved, encoding: .utf8) == "hello")
        #expect(seen.reports.first?.mimeType == "text/plain")
        let page = try await rig.engine.tabs(in: rig.session).first { $0.tab == rig.tab }
        #expect(page?.url == rig.server.url("/download-link"))
    }

    @Test("a body larger than the limit is refused before it is written, and one that grows past it is stopped and removed")
    func sizeLimit() async throws {
        let rig = try await rig(limit: 1_024)
        defer { rig.finish() }
        _ = try await rig.engine.navigate(rig.tab, to: .url(rig.server.url("/final")), timeout: .seconds(15))

        _ = try await rig.engine.navigate(rig.tab, to: .url(rig.server.url("/stream-file")), timeout: .seconds(10))

        let seen = try await rig.downloads { !$0.isEmpty }
        #expect(seen.reports.first?.result == .tooLarge(limit: 1_024), "\(seen)")
        let kept = (try? FileManager.default.contentsOfDirectory(atPath: rig.sessionFolder.path)) ?? []
        #expect(kept.isEmpty, "nothing was kept: \(kept)")
        // A small one still goes through the same engine.
        rig.engine.downloadByteLimit = 1_024
        _ = try await rig.engine.navigate(rig.tab, to: .url(rig.server.url("/file")), timeout: .seconds(10))
        let small = try await rig.downloads { !$0.isEmpty }
        if case .saved(_, let count)? = small.reports.first?.result { #expect(count == 4) } else { Issue.record("\(small)") }
    }

    @Test("a length that is over the limit is refused up front")
    func declaredSize() async throws {
        let rig = try await rig(limit: 2)
        defer { rig.finish() }
        _ = try await rig.engine.navigate(rig.tab, to: .url(rig.server.url("/file")), timeout: .seconds(10))
        let seen = try await rig.downloads { !$0.isEmpty }
        #expect(seen.reports.first?.result == .tooLarge(limit: 2), "\(seen)")
        #expect(!FileManager.default.fileExists(atPath: rig.sessionFolder.path) || ((try? FileManager.default.contentsOfDirectory(atPath: rig.sessionFolder.path)) ?? []).isEmpty)
    }

    @Test("an engine with no downloads folder still refuses a navigation to an attachment as a blocked download, and a link's download is refused and reported")
    func noFolder() async throws {
        let rig = try await rig(folder: false)
        defer { rig.finish() }
        _ = try await rig.engine.navigate(rig.tab, to: .url(rig.server.url("/download-link")), timeout: .seconds(15))
        await #expect(throws: EngineError.self) {
            try await rig.engine.navigate(rig.tab, to: .url(rig.server.url("/file")), timeout: .seconds(10))
        }
        _ = try await rig.engine.evaluate("document.getElementById('dl').click(); return true", arguments: [:], world: .page, in: rig.tab,
                                          timeout: .seconds(10))
        let seen = try await rig.downloads { !$0.isEmpty }
        #expect(seen.reports.first?.result == .noFolder, "\(seen)")
    }
}
