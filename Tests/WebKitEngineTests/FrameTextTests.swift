import AppKit
import Foundation
import OffstageEngine
import Testing
@_spi(Check) @testable import WebKitEngine

/// `read` in text mode against real, hidden web views: one labeled section per iframe, and the
/// main-frame text equal to an independently computed `innerText` (ofs-a83).
@MainActor
@Suite("Read text across frames", .serialized, .registryIsolated, .timeLimit(.hangBackstop))
struct FrameTextTests {
    init() { _ = NSApplication.shared }

    private static let frameHeader = "--- frame "

    // MARK: Frames

    private func registerPages(crossOriginBase: String) {
        FixtureServer.inlinePages.withLock {
            $0["ft-same.html"] = "<!doctype html><title>same</title><p>same-origin frame text</p>"
            $0["ft-cross.html"] = "<!doctype html><title>cross</title><p>cross-origin frame text</p>"
            $0["ft-empty.html"] = "<!doctype html><title>empty</title>"
            $0["ft-host.html"] = """
                <!doctype html><title>host</title><p>main frame text</p>
                <iframe src="/ft-same.html"></iframe>
                <iframe src="\(crossOriginBase)/ft-cross.html"></iframe>
                <iframe src="/ft-empty.html"></iframe>
                """
        }
    }

    @Test("same-origin and cross-origin iframes each add one labeled section", .runLimit(.minutes(1)))
    func framesAreLabeled() async throws {
        let first = try await FixtureServer.start()
        let second = try await FixtureServer.start()
        defer { first.stop(); second.stop() }
        // 127.0.0.1 and localhost are different origins even on one loopback interface.
        let crossBase = "http://localhost:\(second.port)"
        registerPages(crossOriginBase: crossBase)
        let engine = WebKitEngine()
        let session = try await engine.createSession(SessionOptions(storage: .ephemeral))
        let tab = try await engine.openTab(in: session)
        _ = try await engine.navigate(tab, to: .url(first.url("ft-host.html")), timeout: .seconds(15))
        try await waitForFrames(3, in: tab, engine: engine)

        let body = try await engine.read(tab, as: .text, timeout: .seconds(15)).body

        let sections = body.components(separatedBy: "\n\n\(Self.frameHeader)")
        #expect(sections.first?.trimmingCharacters(in: .whitespacesAndNewlines) == "main frame text")
        #expect(sections.count == 3, "main text plus two frames with text; the empty frame is left out")
        #expect(body.components(separatedBy: Self.frameHeader).count - 1 == 2)
        #expect(body.contains("\(Self.frameHeader)\(first.url("ft-same.html").absoluteString) ---\nsame-origin frame text"))
        #expect(body.contains("\(Self.frameHeader)\(crossBase)/ft-cross.html ---\ncross-origin frame text"))
        #expect(NSApp.windows.allSatisfy { !$0.isVisible })
    }

    private func waitForFrames(_ count: Int, in tab: TabID, engine: WebKitEngine) async throws {
        let script = "return document.querySelectorAll('iframe').length"
        for _ in 0..<100 {
            if case .number(let found) = try await engine.evaluate(script, arguments: [:], in: tab, timeout: .seconds(5)), Int(found) == count {
                try await Task.sleep(for: .milliseconds(500))
                return
            }
            try await Task.sleep(for: .milliseconds(100))
        }
        Issue.record("the fixture's \(count) frames never appeared")
    }

    // MARK: Corpus

    /// `navigate` returns on the navigation-finished signal; scripts may still add text after it, so
    /// wait until the body text reads the same three times, 250 ms apart (20 s at most).
    private func waitForStableText(in tab: TabID, engine: WebKitEngine, address: String) async throws {
        let script = "return document.body ? document.body.innerText : ''"
        var previous: String?
        var unchangedReads = 0
        for _ in 0..<80 {
            guard case .string(let current) = try await engine.evaluate(script, arguments: [:], in: tab, timeout: .seconds(20)) else { break }
            unchangedReads = (current == previous && !current.isEmpty) ? unchangedReads + 1 : 0
            if unchangedReads >= 3 { return }
            previous = current
            try await Task.sleep(for: .milliseconds(250))
        }
        Issue.record("\(address): the page text never settled")
    }

    @Test("main-frame text on the 5 corpus pages equals an independent innerText", .runLimit(.seconds(90)),
          .enabled(if: CorpusServer.recordingAvailable, CorpusServer.missing))
    func corpusMainFrameText() async throws {
        let server = try #require(CorpusServer(port: 18771), "the corpus recording is missing (harness/corpus/data)")
        defer { server.stop() }
        let urls = try await server.pageURLs()
        try #require(urls.count == 5, "expected the 5 corpus pages, got \(urls.count)")

        let engine = WebKitEngine()
        let session = try await engine.createSession(SessionOptions(storage: .ephemeral))
        for address in urls {
            let tab = try await engine.openTab(in: session)
            _ = try await engine.navigate(tab, to: .url(URL(string: address)!), timeout: .seconds(60))
            try await waitForStableText(in: tab, engine: engine, address: address)

            // An independent innerText through evaluate (the same agent world since ofs-vhe.2, a separate call).
            let independent = try await engine.evaluate("return document.body ? document.body.innerText : ''",
                                                        arguments: [:], in: tab, timeout: .seconds(20))
            let read = try await engine.read(tab, as: .text, timeout: .seconds(30)).body
            let mainText = read.components(separatedBy: "\n\n\(Self.frameHeader)").first ?? ""

            guard case .string(let expected) = independent else { Issue.record("\(address): evaluate gave \(independent)"); continue }
            #expect(!expected.isEmpty, "\(address): empty page text")
            #expect(mainText == expected, "\(address): main-frame text differs (\(mainText.count) vs \(expected.count) characters)")
        }
    }
}
