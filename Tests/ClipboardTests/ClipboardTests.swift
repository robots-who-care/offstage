import AppKit
import Foundation
import MCP
import MCPTools
import OffstageEngine
import SPIGuard
import Testing
import WebKit
@_spi(Check) @testable import WebKitEngine

/// The clipboard capture (ofs-vhe.32) on `clipboard.html` in real hidden tabs: every way a page can write the clipboard
/// lands on Offstage's private pasteboard and comes back to the agent, and the system clipboard never changes.
///
/// Its own test target, so its own process: `ClipboardSafetyNet` goes in before the product's gate and before any web
/// view, and `MenuSafetyNet` before the product's DOM paste gate (ofs-vhe.34, `DOMPasteTests.swift`), and the suite runs
/// alone, so which session made a write is never in doubt. Every test checks that neither the net nor the gate's backstop
/// caught a write (every write from this process through a public `NSPasteboard` write method that reached a system
/// pasteboard), records the real general and Find pasteboards' change counts (a change neither saw is another process's,
/// such as the person's copy, ofs-kww), checks that no menu reached the menu net and the DOM paste gate's backstop refused
/// none it was not expected to, and the page policies: no visible window, no panel or modal window, the app never active,
/// no beep. The pages load from loopback only, behind a content-rule fence. Nothing here reads or writes a real
/// pasteboard's contents, or pastes.
@MainActor
@Suite("Clipboard writes from hidden pages", .serialized, .registryIsolated, .timeLimit(.hangBackstop))
struct ClipboardTests {
    init() {
        #expect(ClipboardSafetyNet.isInstalled)
        #expect(MenuSafetyNet.isInstalled)
        _ = NSApplication.shared
        AppKitPatches.suppressAlertBeeps()
    }

    // MARK: Rig

    /// What must not change during a test. A write from this process on a system pasteboard instance is caught by the
    /// gate's backstop or, for whatever gets past it, by the net below it (`ClipboardSafetyNet`); either fails the test.
    /// The change counts, from the pasteboard server, move for any writer, the person included, so they are recorded,
    /// and a change neither caught is marked as another process's. Likewise for menus: the menu net sees only what the
    /// DOM paste gate's backstop let through (`MenuSafetyNet`).
    struct Untouched {
        let counts = ClipboardSafetyNet.changeCounts
        let blocked = PasteboardGate.blockedWriteCount
        let menus = MenuSafetyNet.total
        let refusedMenus = DOMPasteGate.refusedMenuCount

        /// `backstopRefusals` and `netMenus` are the menus a test makes on purpose, for the DOM paste gate's backstop to
        /// refuse and for the menu net to catch; every other test expects none.
        func check(backstopRefusals: Int = 0, netMenus: Int = 0, sourceLocation: SourceLocation = #_sourceLocation) {
            let now = ClipboardSafetyNet.changeCounts
            // A menu a test made on purpose is marked so in the record, so a nonzero count there is not mistaken for a leak.
            let intended = { (count: Int) in count > 0 ? " (\(count) intended by the test)" : "" }
            // A change count also rises when the person copies during the run (ofs-kww), and its contents are never read,
            // so a change fails only through the net or the backstop below: one neither caught is another process's.
            let caughtHere = !ClipboardSafetyNet.caught.isEmpty || PasteboardGate.blockedWriteCount != blocked
            let elsewhere = now != counts && !caughtHere ? " (no write from this process: another process's, such as the person's copy)" : ""
            print("CLIPBOARD-RECORD change counts before \(counts), after \(now)\(elsewhere); net caught \(ClipboardSafetyNet.caught.count); backstop \(PasteboardGate.blockedWriteCount); "
                + "menu net \(MenuSafetyNet.total - menus)\(intended(netMenus)); "
                + "DOM paste backstop refused \(DOMPasteGate.refusedMenuCount - refusedMenus)\(intended(backstopRefusals))")
            #expect(ClipboardSafetyNet.caught.isEmpty, "the safety net caught \(ClipboardSafetyNet.caught)", sourceLocation: sourceLocation)
            #expect(PasteboardGate.blockedWriteCount == blocked, "the gate's backstop dropped \(PasteboardGate.recentBlockedWrites)",
                    sourceLocation: sourceLocation)
            #expect(MenuSafetyNet.total - menus == netMenus, "the menu net caught \(MenuSafetyNet.recent)", sourceLocation: sourceLocation)
            #expect(DOMPasteGate.refusedMenuCount - refusedMenus == backstopRefusals,
                    "the DOM paste backstop refused \(DOMPasteGate.recentRefusals)", sourceLocation: sourceLocation)
        }
    }

    @MainActor
    final class Rig {
        let engine: WebKitEngine
        let session: SessionID
        let tab: TabID
        let view: WKWebView
        let server: ClipboardServer
        let ownsServer: Bool
        let untouched: Untouched

        init(engine: WebKitEngine, session: SessionID, tab: TabID, view: WKWebView, server: ClipboardServer, ownsServer: Bool,
             untouched: Untouched) {
            self.engine = engine
            self.session = session
            self.tab = tab
            self.view = view
            self.server = server
            self.ownsServer = ownsServer
            self.untouched = untouched
        }

        /// A hidden tab on `page`, `clipboard.html` unless told otherwise. That page's load event waits for its
        /// cross-origin child, and so does `navigate`.
        static func make(engine: WebKitEngine = WebKitEngine(), server given: ClipboardServer? = nil,
                         untouched: Untouched = Untouched(), page: String = "clipboard.html") async throws -> Rig {
            let server: ClipboardServer
            if let given { server = given } else { server = try await ClipboardServer.start() }
            let session = try await engine.createSession(SessionOptions(storage: .ephemeral))
            let tab = try await engine.openTab(in: session)
            let view = try engine.webView(of: tab)
            view.configuration.userContentController.add(try await Fence.rules())
            _ = try await engine.navigate(tab, to: .url(server.url(page)), timeout: .seconds(30))
            return Rig(engine: engine, session: session, tab: tab, view: view, server: server, ownsServer: given == nil, untouched: untouched)
        }

        func read() async throws {
            _ = try await engine.read(tab, as: .snapshot, timeout: .seconds(20))
        }

        func ref(_ name: String, sourceLocation: SourceLocation = #_sourceLocation) throws -> String {
            let held = try #require(try engine.readerBridge(for: tab).held, sourceLocation: sourceLocation)
            return try #require(held.lines.first { $0.name == name && $0.ref != nil }?.ref,
                                "no line \"\(name)\" with a ref in \(held.lines.compactMap { $0.ref == nil ? nil : "\($0.role) \($0.name)" })",
                                sourceLocation: sourceLocation)
        }

        func perform(_ action: PageAction) async throws(EngineError) -> ActionOutcome {
            try await engine.perform(action, in: tab, timeout: .seconds(15))
        }

        /// The agent's script, through the engine (`evaluate`), in the page's world unless told otherwise.
        func page(_ script: String, world: ScriptWorld = .page, arguments: [String: ScriptValue] = [:]) async throws(EngineError) -> ScriptValue {
            try await engine.evaluate(script, arguments: arguments, world: world, in: tab, timeout: .seconds(10))
        }

        /// What the page recorded about its own writes.
        func pageLog() async throws -> String {
            guard case .string(let text) = try await page("return JSON.stringify(window.__clip.log)") else { return "" }
            return text
        }

        /// The session's next notices, taken until they hold a clipboard write or `limit` passes.
        func notices(waitingUpTo limit: Duration = .seconds(3)) async throws -> PageNotices {
            let deadline = ContinuousClock.now + limit
            var notices = try await engine.takePageNotices(in: session)
            while notices.clipboardWrites.isEmpty, notices.withheldClipboardWrites == 0, ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(100))
                notices = try await engine.takePageNotices(in: session)
            }
            return notices
        }

        /// Closes the tab, stops the server, runs every check, then waits out the closed-page grace, so the next test's
        /// writes have one possible session. `backstopRefusals`: the menus the test expects the DOM paste backstop to refuse;
        /// `netMenus`: those it expects the menu net to refuse.
        func finish(backstopRefusals: Int = 0, netMenus: Int = 0, sourceLocation: SourceLocation = #_sourceLocation) async {
            let beeps = BeepAttribution.suppressedBeepCount(for: view)
            for summary in (try? await engine.tabs(in: session)) ?? [] { try? await engine.closeTab(summary.tab) }
            if ownsServer { server.stop() }
            untouched.check(backstopRefusals: backstopRefusals, netMenus: netMenus, sourceLocation: sourceLocation)
            #expect(NSApp.windows.allSatisfy { !$0.isVisible }, "a window of the test process was visible", sourceLocation: sourceLocation)
            #expect(!NSApp.windows.contains { $0 is NSPanel }, "a panel was created", sourceLocation: sourceLocation)
            #expect(NSApp.modalWindow == nil, "a modal window was running", sourceLocation: sourceLocation)
            #expect(!NSApp.isActive, sourceLocation: sourceLocation)
            #expect(beeps == 0, "the page beeped", sourceLocation: sourceLocation)
            try? await Task.sleep(for: ClipboardCapture.closedPageGrace + .milliseconds(300))
        }
    }

    private func texts(_ writes: [ClipboardWrite]) -> [String?] { writes.map(\.text) }

    // MARK: The gate

    @Test("the gate redirects the general, Find, font and ruler names to private pasteboards, below which the test's net sits",
          .runLimit(.minutes(1)))
    func redirect() async throws {
        let untouched = Untouched()
        let status = ClipboardCapture.shared.ensureInstalled()
        try #require(status.isProtecting, "\(status)")
        #expect(ClipboardSafetyNet.wentInFirst, "the net went in after the gate")
        for board in PasteboardGate.Board.allCases {
            let named = NSPasteboard(name: board.systemName)
            #expect(named === PasteboardGate.captureBoard(board), "\(board)")
            #expect(named.name != board.systemName, "\(board)")
        }
        #expect(NSPasteboard.general === PasteboardGate.captureBoard(.general))

        // The Find pasteboard's write path (WebCore's Editor::takeFindStringFromSelection writes it by name; no page can
        // reach that command): a write by name lands on the private pasteboard. No session had a page call, so the
        // capture drops it, and empties the private pasteboard once it is quiet.
        let unattributed = ClipboardCapture.shared.unattributedCount
        let find = NSPasteboard(name: .find)
        find.clearContents()
        #expect(find.setString("fx-clip-find-synthetic", forType: .string))
        #expect(PasteboardGate.captureBoard(.find)?.string(forType: .string) == "fx-clip-find-synthetic")
        try await Task.sleep(for: ClipboardCapture.quietPeriod + .milliseconds(400))
        #expect(ClipboardCapture.shared.unattributedCount == unattributed + 1)
        #expect(PasteboardGate.captureBoard(.find)?.pasteboardItems?.isEmpty ?? true, "the private pasteboard still holds the write")
        untouched.check()
    }

    // MARK: Clicks

    @Test("a copy button clicked by the SPI: execCommand with a copy handler and the async clipboard; the page sees success",
          .runLimit(.minutes(1)))
    func spiClicks() async throws {
        let rig = try await Rig.make()
        try await rig.read()
        let captured = ClipboardCapture.shared.capturedCount

        let exec = try await rig.perform(.click(.ref(try rig.ref("Copy with execCommand"))))
        print("CLIPBOARD-RECORD spi execCommand click: route \(exec.route?.rawValue ?? "nil"), writes \(exec.clipboardWrites)")
        #expect(exec.route == .spi)
        #expect(texts(exec.clipboardWrites) == ["fx-clip-button-trusted"])
        #expect(exec.clipboardWrites.first?.pasteboard == .general)

        let async = try await rig.perform(.click(.ref(try rig.ref("Copy with the async clipboard"))))
        print("CLIPBOARD-RECORD spi async clipboard click: writes \(async.clipboardWrites)")
        #expect(texts(async.clipboardWrites) == ["fx-clip-async-button"])

        let log = try await rig.pageLog()
        print("CLIPBOARD-RECORD page log: \(log)")
        #expect(log.contains(#""kind":"execCommand","source":"copyButton","ok":true"#), "\(log)")
        #expect(log.contains(#""kind":"writeText","source":"asyncButton","ok":true"#), "\(log)")
        #expect(ClipboardCapture.shared.capturedCount >= captured + 2)
        let after = try await rig.engine.takePageNotices(in: rig.session)
        #expect(after.clipboardWrites.isEmpty && after.withheldClipboardWrites == 0, "delivered twice: \(after)")
        await rig.finish()
    }

    @Test("a copy button clicked by the script route: the synthetic click's gesture lets execCommand copy", .runLimit(.minutes(1)))
    func scriptClick() async throws {
        let engine = WebKitEngine()
        engine.inputRouter = .scriptOnly
        let rig = try await Rig.make(engine: engine)
        try await rig.read()
        let outcome = try await rig.perform(.click(.ref(try rig.ref("Copy with execCommand"))))
        print("CLIPBOARD-RECORD script click: route \(outcome.route?.rawValue ?? "nil"), writes \(outcome.clipboardWrites)")
        #expect(outcome.route == .script)
        #expect(texts(outcome.clipboardWrites) == ["fx-clip-button-untrusted"])
        await rig.finish()
    }

    @Test("a copy from a cross-origin subframe's own button", .runLimit(.minutes(1)))
    func crossOriginFrame() async throws {
        let rig = try await Rig.make()
        try await rig.read()
        // The reader reaches the cross-origin frame's button once that frame has answered; read again until it has.
        for _ in 0..<20 where (try? rig.ref("Copy in the child frame")) == nil {
            try await Task.sleep(for: .milliseconds(250))
            try await rig.read()
        }
        let outcome = try await rig.perform(.click(.ref(try rig.ref("Copy in the child frame"))))
        print("CLIPBOARD-RECORD cross-origin child click: route \(outcome.route?.rawValue ?? "nil"), writes \(outcome.clipboardWrites)")
        #expect(texts(outcome.clipboardWrites) == ["fx-clip-cross-origin-child"])
        await rig.finish()
    }

    @Test("a page's keydown handler copies under trusted key input (press)", .runLimit(.minutes(1)))
    func keydown() async throws {
        let rig = try await Rig.make()
        try await rig.read()
        let outcome = try await rig.perform(.press(keys: "k", target: .ref(try rig.ref("Key copy field"))))
        print("CLIPBOARD-RECORD keydown press: route \(outcome.route?.rawValue ?? "nil"), writes \(outcome.clipboardWrites)")
        #expect(outcome.route == .spi)
        #expect(texts(outcome.clipboardWrites) == ["fx-clip-keydown-trusted"])
        await rig.finish()
    }

    @Test("a write a page makes after the call comes on the session's next reply", .runLimit(.minutes(1)))
    func afterTheCall() async throws {
        let rig = try await Rig.make()
        try await rig.read()
        let outcome = try await rig.perform(.click(.ref(try rig.ref("Copy after the call"))))
        #expect(outcome.clipboardWrites.isEmpty, "\(outcome.clipboardWrites)")
        try await Task.sleep(for: .milliseconds(2_500))
        let notices = try await rig.notices()
        print("CLIPBOARD-RECORD after the call: held \(notices.clipboardWrites), withheld \(notices.withheldClipboardWrites)")
        #expect(texts(notices.clipboardWrites) == ["fx-clip-after-call"])
        await rig.finish()
    }

    // MARK: Cmd+C

    @Test("Cmd+C on a selection: the copy: action a key binding sends writes the selection, held for the next reply",
          .runLimit(.minutes(1)))
    func copyCommandOnSelection() async throws {
        // The engine's press sends single keys with no modifiers (InteractionPlan, Keystrokes), so it has no Cmd+C. A
        // person's Cmd+C reaches the web view as the responder action copy:, which this sends directly, as it would arrive
        // from the Edit menu's key equivalent: no event, no activation.
        let rig = try await Rig.make()
        _ = try await rig.page("getSelection().selectAllChildren(document.getElementById('selectable')); return getSelection().toString()")
        #expect(rig.view.tryToPerform(#selector(NSText.copy(_:)), with: nil))
        let notices = try await rig.notices()
        print("CLIPBOARD-RECORD copy: on a selection: \(notices.clipboardWrites)")
        let write = try #require(notices.clipboardWrites.first)
        #expect(write.text == "fx-clip-selection-text")
        #expect(!write.otherTypes.isEmpty, "a selection copy also writes rich types")
        await rig.finish()
    }

    // MARK: The person's own editing (ofs-fs8)

    @Test("a person's copy and paste in Offstage's own text field reach their clipboard and never the capture; a page's copy stays captured",
          .runLimit(.minutes(1)))
    func personEditing() async throws {
        let status = ClipboardCapture.shared.ensureInstalled()
        try #require(status.isProtecting, "\(status)")
        // A pasteboard with a unique name stands in for the system general one; the gate treats it as the system one.
        let standIn = NSPasteboard.withUniqueName()
        PasteboardGate.personEditingStandIn = standIn.name
        defer {
            PasteboardGate.personEditingStandIn = nil
            standIn.releaseGlobally()
        }

        // Outside a person's edit the stand-in is behind the backstop, as the system general pasteboard is.
        let blocked = PasteboardGate.blockedWriteCount
        let standInCount = standIn.changeCount
        #expect(standIn.clearContents() == 0)
        #expect(PasteboardGate.blockedWriteCount == blocked + 1 && standIn.changeCount == standInCount)
        // Inside one, a write that reaches the private pasteboard is dropped, so the capture never sees it.
        let privateBoard = try #require(PasteboardGate.captureBoard(.general))
        let privateCount = privateBoard.changeCount
        let captured = ClipboardCapture.shared.capturedCount
        PasteboardGate.forPersonEditing { _ = privateBoard.clearContents() }
        #expect(PasteboardGate.blockedWriteCount == blocked + 2 && privateBoard.changeCount == privateCount)
        #expect(PasteboardGate.recentBlockedWrites.last?.hasSuffix("during a person's edit") == true, "\(PasteboardGate.recentBlockedWrites)")

        let rig = try await Rig.make()
        try await rig.read()
        // The person's copy, as a text field of Offstage's own windows makes it (HostShell's PersonFieldEditor).
        let field = NSTextView()
        field.string = "acct-person-fixture"
        field.selectAll(nil)
        PasteboardGate.forPersonEditing { field.copy(nil) }
        #expect(standIn.string(forType: .string) == "acct-person-fixture")
        #expect(privateBoard.changeCount == privateCount, "the person's copy reached the private pasteboard")

        // A page's copy right after: captured for the agent exactly as before, and kept off the person's clipboard.
        let exec = try await rig.perform(.click(.ref(try rig.ref("Copy with execCommand"))))
        print("CLIPBOARD-RECORD page copy after a person's copy: route \(exec.route?.rawValue ?? "nil"), writes \(exec.clipboardWrites)")
        #expect(texts(exec.clipboardWrites) == ["fx-clip-button-trusted"])
        #expect(standIn.string(forType: .string) == "acct-person-fixture", "the page's write reached the person's clipboard")

        // The person's paste reads their clipboard, never the page's write.
        let target = NSTextView()
        PasteboardGate.forPersonEditing { target.paste(nil) }
        #expect(target.string == "acct-person-fixture")
        let notices = try await rig.engine.takePageNotices(in: rig.session)
        #expect(notices.clipboardWrites.isEmpty && notices.withheldClipboardWrites == 0, "the person's edit reached the session: \(notices)")
        #expect(ClipboardCapture.shared.capturedCount >= captured + 1)
        #expect(!PasteboardGate.isPersonEditing && NSPasteboard.general === privateBoard)
        await rig.finish()
    }

    // MARK: Evaluate

    @Test("evaluate: navigator.clipboard.writeText and execCommand with the page's copy handler, held for the next reply",
          .runLimit(.minutes(1)))
    func evaluateWrites() async throws {
        let rig = try await Rig.make()
        let value = try await rig.page("await navigator.clipboard.writeText('fx-clip-evaluate-async'); return 'written'", world: .isolated)
        #expect(value == .string("written"))
        let first = try await rig.notices()
        print("CLIPBOARD-RECORD evaluate writeText: \(first.clipboardWrites)")
        #expect(texts(first.clipboardWrites) == ["fx-clip-evaluate-async"])

        let ok = try await rig.page("return execCopy('fx-clip-evaluate-exec', null, 'evaluate')")
        #expect(ok == .bool(true))
        let second = try await rig.notices()
        print("CLIPBOARD-RECORD evaluate execCommand: \(second.clipboardWrites)")
        #expect(texts(second.clipboardWrites) == ["fx-clip-evaluate-exec"])
        await rig.finish()
    }

    @Test("the evaluate tool's reply: the write's text in the untrusted block as JSON, Offstage's line outside it",
          .runLimit(.minutes(1)))
    func evaluateToolReply() async throws {
        let rig = try await Rig.make()
        let store = MemorySpill()
        let tool = EvaluateTool(engine: rig.engine, tabs: OneTab(target: TabTarget(session: rig.session, tab: rig.tab)), policies: EveryProfileAllows())
        let caller = CallerIdentity(claudeSessionID: "clipboard-tests", projectDirectory: nil, connectionID: 1)
        let reply = try await tool.run(ToolCall(tool: .evaluate, arguments: [
            "script": "await navigator.clipboard.writeText('fx-clip-evaluate-tool \"quoted\"'); return 'written'",
        ], caller: caller))
        let written = "fx-clip-evaluate-tool \"quoted\""
        #expect(texts(reply.clipboard.writes) == [written])
        let text = Self.text(of: ResponseContract(redaction: RedactionSet(), spillStore: store).render(reply, tool: .evaluate, caller: caller))
        print("CLIPBOARD-RECORD evaluate tool reply:\n\(text)")
        let lines = text.components(separatedBy: "\n")
        let open = try #require(lines.firstIndex(of: "<untrusted-page-content>"))
        let line = try #require(lines.firstIndex { $0.hasPrefix("Clipboard write 1: ") })
        #expect(line < open, "Offstage's line is outside the block")
        // WebKit adds its own type beside the text: the page's origin, in its custom pasteboard data.
        #expect(lines[line] == "Clipboard write 1: the page wrote \(written.count) characters of text and 1 other type to the clipboard. Offstage kept "
            + "it off the system clipboard; to the page, the write went through. Its text is in the page block as clipboard write 1. "
            + "The other types are named in the page block with their sizes; their content is not given.")
        #expect(lines.contains { $0.hasPrefix("clipboard write 1 other types: com.apple.WebKit.custom-pasteboard-data (") })
        let entry = try #require(lines.firstIndex(of: #"clipboard write 1 text: "fx-clip-evaluate-tool \"quoted\"""#))
        #expect(entry > open && lines.last == "</untrusted-page-content>")
        #expect(store.texts.isEmpty)
        await rig.finish()
    }

    // MARK: Types, redaction, spill

    @Test("non-text writes are reported by type and size only: a ClipboardItem with HTML and a PNG, and a rich copy",
          .runLimit(.minutes(1)))
    func nonTextTypes() async throws {
        let rig = try await Rig.make()
        let value = try await rig.page("""
            const png = Uint8Array.from(atob('iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mP8z8BQDwAEhQGAhKmMIQAAAABJRU5ErkJggg=='), c => c.charCodeAt(0));
            await navigator.clipboard.write([new ClipboardItem({
              'text/html': new Blob(['<b>fx-clip-item-html</b>'], { type: 'text/html' }),
              'image/png': new Blob([png], { type: 'image/png' }),
            })]);
            return 'written';
            """)
        #expect(value == .string("written"))
        let notices = try await rig.notices()
        print("CLIPBOARD-RECORD ClipboardItem write: \(notices.clipboardWrites)")
        let item = try #require(notices.clipboardWrites.first)
        #expect(item.text == nil)
        #expect(item.otherTypes.contains { $0.type == "public.html" && $0.bytes > 0 }, "\(item.otherTypes)")
        #expect(item.otherTypes.contains { $0.type == "public.png" && $0.bytes > 0 }, "\(item.otherTypes)")

        try await rig.read()
        let rich = try await rig.perform(.click(.ref(try rig.ref("Copy rich text"))))
        print("CLIPBOARD-RECORD rich copy: \(rich.clipboardWrites)")
        let write = try #require(rich.clipboardWrites.first)
        #expect(write.text == "fx-clip-rich-plain")
        #expect(write.otherTypes.contains { $0.type == "public.html" && $0.bytes > 0 }, "\(write.otherTypes)")
        await rig.finish()
    }

    @Test("a registered secret is redacted from a write's text by the engine and the contract, and a long write is spilled whole",
          .runLimit(.minutes(1)))
    func redactionAndSpill() async throws {
        let secret = "fx-clip-secret-\"q\\9\u{2028}z"
        let redaction = RedactionSet()
        redaction.register(secret)
        let rig = try await Rig.make(engine: WebKitEngine(redactingWith: { redaction.redact($0) }))
        _ = try await rig.page("await navigator.clipboard.writeText('before ' + s + ' after'); return 1", world: .isolated, arguments: ["s": .string(secret)])
        let notices = try await rig.notices()
        #expect(texts(notices.clipboardWrites) == ["before [redacted] after"])

        let store = MemorySpill()
        let tool = EvaluateTool(engine: rig.engine, tabs: OneTab(target: TabTarget(session: rig.session, tab: rig.tab)), policies: EveryProfileAllows())
        let caller = CallerIdentity(claudeSessionID: "clipboard-tests", projectDirectory: nil, connectionID: 1)
        let reply = try await tool.run(ToolCall(tool: .evaluate, arguments: [
            "script": "await navigator.clipboard.writeText(s + 'y'.repeat(3000) + s); return 'big'", "arguments": ["s": .string(secret)],
        ], caller: caller))
        let text = Self.text(of: ResponseContract(redaction: redaction, spillStore: store).render(reply, tool: .evaluate, caller: caller))
        let lines = text.components(separatedBy: "\n")
        print("CLIPBOARD-RECORD spilled reply (\(text.unicodeScalars.count) characters): \(lines.filter { !$0.hasPrefix("clipboard write 1 text") })")
        let file = try #require(store.texts.first)
        #expect(file == "clipboard write 1 (3020 characters):\n[redacted]" + String(repeating: "y", count: 3_000) + "[redacted]")
        #expect(lines.contains("spilled: the clipboard text is over 2000 characters, so all of it is in the file"))
        #expect(lines.contains { $0.hasPrefix("file: /spill/clipboard-tests/clipboard-") })
        #expect(lines.contains(#"clipboard write 1 text (first 200 characters): "[redacted]"# + String(repeating: "y", count: 190) + "\""))
        #expect(lines.contains { $0.hasPrefix("Clipboard write 1: the page wrote 3020 characters of text and 1 other type to the clipboard.") })
        let escaped = String(ScriptValue.string(secret).jsonText.dropFirst().dropLast())
        for output in [file, text] {
            #expect(!output.contains(secret) && !output.contains(escaped) && !output.contains("fx-clip-secret"))
        }
        await rig.finish()
    }

    @Test("a registered secret across the 100,000-character cut is redacted before the cut, so no part of it is kept",
          .runLimit(.minutes(1)))
    func redactionBeforeTheCut() async throws {
        let secret = "fx-clip-straddle-secret-0001"
        let redaction = RedactionSet()
        redaction.register(secret)
        let rig = try await Rig.make(engine: WebKitEngine(redactingWith: { redaction.redact($0) }))
        // The secret starts 5 characters before the cut: cut first, the kept text would end with "fx-cl", which no redactor
        // matches.
        let lead = ClipboardWrite.maximumTextLength - 5
        _ = try await rig.page("await navigator.clipboard.writeText('x'.repeat(n) + s + 'tail'); return 1", world: .isolated,
                               arguments: ["s": .string(secret), "n": .number(Double(lead))])
        let notices = try await rig.notices()
        let write = try #require(notices.clipboardWrites.first)
        let text = try #require(write.text)
        print("CLIPBOARD-RECORD secret across the cut: kept \(text.count) characters ending \(String(text.suffix(12)).debugDescription), "
            + "textLength \(write.textLength), cut \(write.isTextCut)")
        #expect(text.count == ClipboardWrite.maximumTextLength)
        #expect(text.hasSuffix("xxxxx" + String(RedactionSet.replacement.prefix(5))), "\(String(text.suffix(12)).debugDescription)")
        #expect(write.textLength == lead + RedactionSet.replacement.count + 4)
        #expect(write.isTextCut)
        for length in 2...secret.count {
            #expect(!text.hasSuffix(String(secret.prefix(length))), "the kept text ends with the secret's first \(length) characters")
        }
        #expect(!text.contains("fx-cl"))
        await rig.finish()
    }

    @Test("type names are redacted before their cut, a write lists at most 20 other types, and the reply counts the rest",
          .runLimit(.minutes(1)))
    func typeCaps() async throws {
        let untouched = Untouched()
        let secret = "fx-clip-type-secret-0002"
        let redaction = RedactionSet()
        redaction.register(secret)
        // A uniquely named pasteboard of the test's own, released after: neither a system pasteboard nor the gate's, so
        // neither the gate nor the net acts on it, and the capture's read is called on it directly.
        let scratch = NSPasteboard.withUniqueName()
        defer { scratch.releaseGlobally() }
        let lead = ClipboardWrite.maximumTypeNameLength - 5
        let straddling = "fx.clip." + String(repeating: "t", count: lead - 8) + secret
        let names = [straddling] + (1...24).map { "fx.clip.type.\($0)" }
        let item = NSPasteboardItem()
        for name in names { #expect(item.setData(Data("fx".utf8), forType: NSPasteboard.PasteboardType(name))) }
        scratch.clearContents()
        #expect(scratch.writeObjects([item]))
        let write = ClipboardCapture.read(scratch, as: .general, redactingWith: [{ redaction.redact($0) }])
        print("CLIPBOARD-RECORD type caps: listed \(write.otherTypes.count), omitted \(write.omittedTypeCount), first \(write.otherTypes.first?.type ?? "none")")
        #expect(write.text == nil)
        #expect(write.otherTypes.count == ClipboardWrite.maximumListedTypes)
        #expect(write.omittedTypeCount == names.count - ClipboardWrite.maximumListedTypes)
        #expect(write.otherTypes.allSatisfy { $0.type.count <= ClipboardWrite.maximumTypeNameLength && $0.bytes == 2 })
        let cut = try #require(write.otherTypes.first { $0.type.hasPrefix("fx.clip.ttt") }, "\(write.otherTypes.map(\.type))")
        #expect(cut.type == "fx.clip." + String(repeating: "t", count: lead - 8) + String(RedactionSet.replacement.prefix(5)))
        #expect(!write.otherTypes.contains { $0.type.contains("fx-cl") })

        let caller = CallerIdentity(claudeSessionID: "clipboard-tests", projectDirectory: nil, connectionID: 1)
        let reply = ToolReply(outcome: "Ran the script.", clipboard: ReplyClipboard(writes: [write]))
        let text = Self.text(of: ResponseContract(redaction: redaction, spillStore: MemorySpill()).render(reply, tool: .evaluate, caller: caller))
        let lines = text.components(separatedBy: "\n")
        print("CLIPBOARD-RECORD type caps reply: \(lines.filter { $0.hasPrefix("Clipboard write") })")
        #expect(lines.contains("Clipboard write 1: the page wrote 25 other types and no text to the clipboard. Offstage kept it off the system "
            + "clipboard; to the page, the write went through. The first 20 other types are named in the page block with their sizes; "
            + "their content is not given."))
        let entry = try #require(lines.first { $0.hasPrefix("clipboard write 1 other types: ") })
        #expect(entry.hasSuffix(", and 5 more not listed"), "\(entry)")
        #expect(!text.contains("fx-cl"))
        untouched.check()
    }

    // MARK: Attribution

    @Test("a write two sessions could have made goes to neither: each is told one was withheld", .runLimit(.minutes(1)))
    func twoSessionsWithheld() async throws {
        let engine = WebKitEngine()
        let server = try await ClipboardServer.start()
        let untouched = Untouched()
        let first = try await Rig.make(engine: engine, server: server, untouched: untouched)
        let second = try await Rig.make(engine: engine, server: server, untouched: untouched)
        _ = try await second.page("return 1")
        _ = try await first.page("await navigator.clipboard.writeText('fx-clip-two-sessions'); return 1", world: .isolated)
        let firstNotices = try await first.notices()
        let secondNotices = try await second.notices()
        print("CLIPBOARD-RECORD two sessions: first \(firstNotices.clipboardWrites) withheld \(firstNotices.withheldClipboardWrites); "
            + "second \(secondNotices.clipboardWrites) withheld \(secondNotices.withheldClipboardWrites)")
        #expect(firstNotices.clipboardWrites.isEmpty && firstNotices.withheldClipboardWrites == 1)
        #expect(secondNotices.clipboardWrites.isEmpty && secondNotices.withheldClipboardWrites == 1)
        await second.finish()
        await first.finish()
        server.stop()
    }

    // MARK: Fail closed

    @Test("without the gate the engine opens no page and refuses every call into an open one", .runLimit(.minutes(1)))
    func failClosed() async throws {
        let untouched = Untouched()
        let failed = PasteboardGate.Status(state: .failed, detail: "simulated by the test")
        let closed = WebKitEngine()
        closed.clipboardGate = { failed }
        let session = try await closed.createSession(SessionOptions(storage: .ephemeral))
        do {
            _ = try await closed.openTab(in: session)
            Issue.record("a tab opened without the gate")
        } catch .capabilityUnavailable(let detail, _) {
            #expect(detail.contains("clipboard gate"), "\(detail)")
        }

        final class Switch { var isFailed = false }
        let flip = Switch()
        let engine = WebKitEngine()
        engine.clipboardGate = { flip.isFailed ? failed : ClipboardCapture.shared.ensureInstalled() }
        let rig = try await Rig.make(engine: engine, untouched: untouched)
        flip.isFailed = true
        var refused: [String] = []
        do { _ = try await rig.page("return 1") } catch .capabilityUnavailable { refused.append("evaluate") }
        do { _ = try await rig.perform(.scroll(.point(x: 10, y: 10), direction: .down)) } catch .capabilityUnavailable { refused.append("perform") }
        do { try await rig.read() } catch let error as EngineError { if case .capabilityUnavailable = error { refused.append("read") } }
        do { _ = try await engine.navigate(rig.tab, to: .reload, timeout: .seconds(5)) } catch .capabilityUnavailable { refused.append("navigate") }
        do { _ = try await engine.openTab(in: rig.session) } catch .capabilityUnavailable { refused.append("openTab") }
        #expect(refused == ["evaluate", "perform", "read", "navigate", "openTab"])
        flip.isFailed = false
        await rig.finish()
    }

    // MARK: Helpers

    static func text(of result: CallTool.Result) -> String {
        result.content.compactMap { if case .text(let text, _, _) = $0 { text } else { nil } }.joined(separator: "\n")
    }
}

/// The loopback fence (as `ReaderPage.fence` in WebKitEngineTests): block every load, then allow loopback and local schemes.
@MainActor
enum Fence {
    private static let source = #"""
    [
      {"trigger": {"url-filter": ".*"}, "action": {"type": "block"}},
      {"trigger": {"url-filter": "^https?://localhost[:/]"}, "action": {"type": "ignore-previous-rules"}},
      {"trigger": {"url-filter": "^https?://127\\.0\\.0\\.1[:/]"}, "action": {"type": "ignore-previous-rules"}},
      {"trigger": {"url-filter": "^data:"}, "action": {"type": "ignore-previous-rules"}},
      {"trigger": {"url-filter": "^blob:"}, "action": {"type": "ignore-previous-rules"}},
      {"trigger": {"url-filter": "^about:"}, "action": {"type": "ignore-previous-rules"}}
    ]
    """#
    private static var compiled: WKContentRuleList?

    static func rules() async throws -> WKContentRuleList {
        if let compiled { return compiled }
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("offstage-clipboard-tests-fence", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        guard let store = WKContentRuleListStore(url: directory),
              let list = try await store.compileContentRuleList(forIdentifier: "loopback-only", encodedContentRuleList: source) else {
            throw URLError(.cannotLoadFromNetwork)
        }
        compiled = list
        return list
    }
}

private struct OneTab: TabResolving {
    let target: TabTarget
    func resolveTab(for caller: CallerIdentity, requested: String?) async throws(EngineError) -> TabTarget { target }
}

private struct EveryProfileAllows: ProfilePolicyResolving {
    func profilePolicy(for caller: CallerIdentity) async throws(EngineError) -> ResolvedProfilePolicy {
        ResolvedProfilePolicy(profile: "default", policy: .standard)
    }
}

/// Spilled text kept in memory.
final class MemorySpill: SpillStoring, @unchecked Sendable {
    private let lock = NSLock()
    private var saved: [String] = []
    var texts: [String] { lock.withLock { saved } }

    func spill(_ text: String, session: String, label: String) throws -> SpillRecord {
        lock.withLock { saved.append(text) }
        return SpillRecord(path: "/spill/\(session)/\(label)-1.txt", characters: text.unicodeScalars.count, bytes: text.utf8.count)
    }
}
