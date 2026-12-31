import AppKit
import Foundation
import OffstageEngine
import SPIGuard
import Testing
import WebKit
@_spi(Check) @testable import WebKitEngine

/// The console capture (ofs-5uz.30) in hidden product tabs fenced to loopback: every level in order with its text and
/// place, uncaught errors and unhandled rejections, the since-last-read cursor and the whole-document read, a changed
/// document, the buffer's limit, the text cut, a page that cannot tell the capture from its own console (names, lengths,
/// native `toString`, return values, no `window.webkit`), and the fill lock before and during a read. Inline pages on a
/// fixture server; no window is shown and no test writes a file. Each test ends by checking that no window of this
/// process was visible and that the app never became active.
@MainActor
@Suite("Console capture", .serialized, .registryIsolated, .timeLimit(.hangBackstop))
struct ConsoleTests {
    init() { _ = NSApplication.shared }

    static let page = "console.html"
    static let nextPage = "console-next.html"

    /// Each console call sits on its own line, so a test can check the line the capture reports.
    static let pageHTML = """
        <!doctype html><meta charset="utf-8"><title>Console</title>
        <p>console fixture</p>
        <script>
        window.__results = {};
        window.__results.log = console.log('first', 1, { k: [2, 3] }, null, undefined);
        console.info('info text');
        console.warn('warn %s and %d%% of %o', 'thing', 7, { a: 1 });
        console.error(new TypeError('bad type'));
        console.debug('debug text');
        console.assert(1 === 2, 'assert detail');
        console.assert(true, 'never shown');
        console.log('multi\\nline');
        const loop = {}; loop.self = loop; console.log('circular', loop);
        setTimeout(() => { throw new RangeError('uncaught later'); }, 0);
        Promise.reject(new Error('rejected later'));
        Promise.reject('plain reason');
        </script>
        """

    static let nextHTML = "<!doctype html><title>Next</title><p>next</p><script>console.log('next page');</script>"

    @MainActor
    struct Rig {
        let engine: WebKitEngine
        let session: SessionID
        let tab: TabID
        let server: FixtureServer

        var view: WKWebView { try! engine.webView(of: tab) }

        func console(_ range: ConsoleRange = .sinceLastRead) async throws(EngineError) -> ConsoleRead {
            try await engine.console(range, in: tab, timeout: .seconds(20))
        }

        func page(_ body: String) async throws -> Any? {
            try await view.callAsyncJavaScript(body, arguments: [:], in: nil, contentWorld: .page)
        }

        /// Reads, since the cursor, until `count` entries came in (the page's timer and rejections are recorded a moment late).
        func readAfterSettling(expecting count: Int) async throws -> ConsoleRead {
            var all: [ConsoleMessage] = []
            var last = ConsoleRead(messages: [])
            for _ in 0..<100 {
                last = try await console()
                all += last.messages
                if all.count >= count { break }
                try await Task.sleep(for: .milliseconds(50))
            }
            return ConsoleRead(messages: all, dropped: last.dropped, documentChanged: last.documentChanged, url: last.url, title: last.title)
        }

        func stop(sourceLocation: SourceLocation = #_sourceLocation) async {
            for summary in (try? await engine.tabs(in: session)) ?? [] { try? await engine.closeTab(summary.tab) }
            server.stop()
            #expect(ReaderPage.noWindowVisible, "a window of the test process was visible", sourceLocation: sourceLocation)
            #expect(!NSApp.isActive, sourceLocation: sourceLocation)
        }
    }

    private func rig(_ html: String = ConsoleTests.pageHTML) async throws -> Rig {
        AppKitPatches.suppressAlertBeeps()
        let server = try await FixtureServer.start()
        FixtureServer.inlinePages.withLock {
            $0[Self.page] = html
            $0[Self.nextPage] = Self.nextHTML
        }
        do {
            let engine = WebKitEngine()
            let session = try await engine.createSession(SessionOptions(storage: .ephemeral))
            let tab = try await engine.openTab(in: session)
            try engine.webView(of: tab).configuration.userContentController.add(try await ReaderPage.fence())
            _ = try await engine.navigate(tab, to: .url(server.url(Self.page)), timeout: .seconds(30))
            return Rig(engine: engine, session: session, tab: tab, server: server)
        } catch {
            server.stop()
            throw error
        }
    }

    @Test("every level, assertion, uncaught error and rejection is captured in order with its text and place", .runLimit(.minutes(1)))
    func capturesEverything() async throws {
        let rig = try await rig()
        let read = try await rig.readAfterSettling(expecting: 11)
        let texts = read.messages.map(\.text)
        #expect(read.messages.map(\.number) == Array(1...read.messages.count), "numbers count up from 1 with no gap")
        #expect(Array(texts.prefix(8)) == [
            "first 1 {\"k\":[2,3]} null undefined",
            "info text",
            "warn thing and 7% of {\"a\":1}",
            "TypeError: bad type",
            "debug text",
            "Assertion failed: assert detail",
            "multi\nline",
            "circular [object Object]",
        ], "\(texts)")
        #expect(read.messages.prefix(8).map(\.level) == [.log, .info, .warn, .error, .debug, .error, .log, .log])
        #expect(read.messages.prefix(8).allSatisfy { $0.kind == .console })

        // Where: the page's own address, and the line of each call (the script starts on line 3; `first` is on line 5).
        let address = rig.server.url(Self.page).absoluteString
        for (index, message) in read.messages.prefix(8).enumerated() {
            #expect(message.source == address, "message \(index + 1): \(message.source ?? "nil")")
        }
        let expectedLines = [5, 6, 7, 8, 9, 10, 12, 13]
        #expect(read.messages.prefix(8).map(\.line) == expectedLines.map { Optional($0) }, "\(read.messages.prefix(8).map(\.line))")

        let later = read.messages.dropFirst(8).filter { $0.kind != .console }
        let uncaught = try #require(later.first { $0.kind == .uncaught }, "no uncaught error in \(texts)")
        #expect(uncaught.text == "RangeError: uncaught later" && uncaught.level == .error)
        #expect(uncaught.source == address && uncaught.line == 14, "\(String(describing: uncaught.line))")
        let rejections = later.filter { $0.kind == .unhandledRejection }.map(\.text)
        #expect(rejections.sorted() == ["Error: rejected later", "plain reason"], "\(rejections)")
        #expect(read.url == address && read.title == "Console")
        await rig.stop()
    }

    @Test("the cursor: a read returns only what is new, since load returns the whole document, and both move it", .runLimit(.minutes(1)))
    func cursor() async throws {
        let rig = try await rig("<!doctype html><title>C</title><script>console.log('one'); console.log('two');</script>")
        let first = try await rig.console()
        #expect(first.messages.map(\.text) == ["one", "two"] && !first.documentChanged && first.dropped == 0)
        #expect(try await rig.console().messages.isEmpty, "nothing new")
        _ = try await rig.page("console.warn('three'); return 1")
        let third = try await rig.console()
        #expect(third.messages.map(\.text) == ["three"] && third.messages.first?.number == 3)
        let whole = try await rig.console(.sinceLoad)
        #expect(whole.messages.map(\.text) == ["one", "two", "three"])
        #expect(try await rig.console().messages.isEmpty, "since load moved the cursor to the end")
        await rig.stop()
    }

    @Test("a new document starts a new count and is reported as changed; the page before is gone", .runLimit(.minutes(1)))
    func documentChange() async throws {
        let rig = try await rig("<!doctype html><title>C</title><script>console.log('old');</script>")
        #expect(try await rig.console().messages.map(\.text) == ["old"])
        _ = try await rig.engine.navigate(rig.tab, to: .url(rig.server.url(Self.nextPage)), timeout: .seconds(30))
        let next = try await rig.console()
        #expect(next.messages.map(\.text) == ["next page"] && next.messages.first?.number == 1)
        #expect(next.documentChanged, "the tab holds another document than the last read saw")
        #expect(try await rig.console().documentChanged == false)
        await rig.stop()
    }

    @Test("the page keeps the newest 500 entries and the read says how many it lost; long text is cut", .runLimit(.minutes(1)))
    func limits() async throws {
        let rig = try await rig("<!doctype html><title>C</title><script>for (let i = 1; i <= 650; i++) console.log('n' + i);"
            + "console.log('x'.repeat(5000));</script>")
        let read = try await rig.console()
        #expect(read.messages.count == ConsoleRead.bufferSize)
        #expect(read.dropped == 151, "651 entries, 500 kept: \(read.dropped)")
        #expect(read.messages.first?.number == 152 && read.messages.first?.text == "n152")
        let long = try #require(read.messages.last)
        #expect(long.number == 651 && long.text.count == ConsoleMessage.maximumTextLength + 1 && long.text.hasSuffix("\u{2026}"))
        await rig.stop()
    }

    @Test("the page cannot tell its console is captured: names, lengths, native toString, return values, and no window.webkit", .runLimit(.minutes(1)))
    func pageSeesNoDifference() async throws {
        let rig = try await rig()
        _ = try await rig.readAfterSettling(expecting: 11)
        let facts = try #require(try await rig.page("""
            return [console.log.name, console.log.length, String(console.log).includes('[native code]'),
                    console.warn.name, console.assert.name, typeof console.error,
                    window.__results.log === undefined, typeof window.webkit, Object.keys(window).filter(k => k.includes('ffstage')).length,
                    console.log === console.log];
            """) as? [Any])
        #expect(facts[0] as? String == "log" && facts[1] as? Int == 0, "\(facts)")
        #expect(facts[2] as? Bool == true, "String(console.log) shows native code: \(facts)")
        #expect(facts[3] as? String == "warn" && facts[4] as? String == "assert" && facts[5] as? String == "function")
        #expect(facts[6] as? Bool == true, "console.log returns undefined")
        #expect(facts[7] as? String == "undefined", "window.webkit stays undefined (no message handler)")
        #expect((facts[8] as? Int) == 0, "the read function is not enumerable")
        await rig.stop()
    }

    @Test("a held fill lock refuses the read and the cursor stays; a lock that engages during it drops the read", .runLimit(.minutes(1)))
    func fillLock() async throws {
        let rig = try await rig("<!doctype html><title>C</title><script>console.log('a'); console.log('b');</script>")
        let lock = FillLock(tab: rig.tab)
        try rig.engine.engageFillLock(on: rig.tab)
        await #expect(throws: EngineError.fillLocked(lock)) { _ = try await rig.console() }
        try rig.engine.releaseFillLock(on: rig.tab)
        #expect(try await rig.console().messages.map(\.text) == ["a", "b"], "the refused read did not move the cursor")
        _ = try await rig.page("console.log('c'); return 1")
        try rig.engine.engageFillLock(on: rig.tab)
        try rig.engine.releaseFillLock(on: rig.tab)
        #expect(try await rig.console().messages.map(\.text) == ["c"])
        await rig.stop()
    }
}
