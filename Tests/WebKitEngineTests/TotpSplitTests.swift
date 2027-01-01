import AppKit
import Credentials
import FixtureCredentials
import Foundation
import MCP
import OffstageEngine
import RelayWire
import SPIGuard
import Synchronization
import Testing
import WebKit
@testable import MCPHost
@testable import MCPTools
@_spi(Check) @testable import WebKitEngine

/// fill_totp on the code entries sign-in pages use (ofs-m0j), on `harness/fixtures/pages/totp-split.html` served on
/// `localhost` (where the fixture provider's `totp` item is): six single-digit boxes of a React-style controlled component
/// (with maxlength 1, and with none, the page keeping one digit per box itself), the same boxes driven from keydown, one real
/// input hidden under six display boxes, and one code field; each submits itself at the sixth digit, moves on when the code
/// is right and empties its boxes with an error when it is wrong.
///
/// - The engine half, in hidden product tabs: which rows make a group (a code's boxes with no maxlength, only as many as the
///   code has characters, of about one width), the clearing that falls back to Backspace keys for a page that undoes the
///   editing command's deletion, and what became of the filled fields (`filledFieldsState`).
/// - The tool end to end (the router, the contract handler and the real session registry over the real engine, the fixture
///   provider on a fixed clock behind the registering wrapper): accepted with no Enter of Offstage's own, rejected and said
///   as `code_rejected` with the page's error readable, a wrong code the page keeps (cleared by Backspace), a page that
///   keeps part of the code and cannot be cleared (reads go through, ofs-fwl), a page that moves on in place, a page that
///   waits for Enter, and the script route (nothing typed). Hidden on the SPI route; live on the SPI route and on the NSEvent
///   route (`.runsAlone`: the live host window is ordered in, transparent and off every display).
///
/// The code is never printed: the page compares it as a call argument, the records the tests read are counts and box
/// numbers, and every reply is searched for every spelling of it. Every test ends with the invisibility and silence checks.
@MainActor
@Suite("fill_totp on split code fields", .serialized, .registryIsolated, .timeLimit(.hangBackstop))
struct TotpSplitTests {
    init() {
        _ = NSApplication.shared
        AppKitPatches.suppressAlertBeeps()
        FixtureServer.inlinePages.withLock { $0[Self.rowsPage] = Self.rowsHTML }
    }

    enum Hosting: String { case hidden, live }

    /// Four rows, each in its own form: six narrow boxes with no maxlength (a code's group), six wide fields (names and the
    /// like), eight narrow boxes (too many for a six-digit code) and six boxes of mixed widths. No script: a digit stays
    /// where it is typed.
    static let rowsPage = "totp-split-rows.html"
    static let rowsHTML = """
        <!doctype html><meta charset="utf-8"><title>Code rows</title>
        <style>input { font: 20px -apple-system, sans-serif; margin: 2px; } .n { width: 36px; } .w { width: 220px; }</style>
        <form id="six"><input class="n" aria-label="six 1"><input class="n"><input class="n"><input class="n"><input class="n"><input class="n"></form>
        <form id="wide"><input class="w" aria-label="wide 1"><input class="w"><input class="w"><input class="w"><input class="w"><input class="w"></form>
        <form id="eight"><input class="n" aria-label="eight 1"><input class="n"><input class="n"><input class="n"><input class="n"><input class="n"><input class="n"><input class="n"></form>
        <form id="mixed"><input class="n" aria-label="mixed 1"><input class="n" style="width:70px"><input class="n"><input class="n" style="width:20px"><input class="n"><input class="n"></form>
        """

    // MARK: The rig

    @MainActor
    struct Rig {
        let engine: WebKitEngine
        let registry: SessionRegistry
        let handler: ContractToolHandler
        let caller: CallerIdentity
        let tab: TabID
        let server: FixtureServer
        let other: FixtureServer
        let provider = FixtureCredentialProvider(clock: TotpFillTests.FixedClock())
        let hosting: Hosting
        let sentinel: NativeSurfaceTests.ScreenSentinel
        let guardian: NSEventInputTests.Guardian
        let activation = NSEventInputTests.ActivationWatch()
        let menus = MenuWatch()
        let safetyNet = NativePopupSuppression.safetyNetCancellationCount
        let popovers = NativePopupSuppression.suppressedPopoverCount
        let suppressedMenus = NativePopupSuppression.suppressedMenuCount
        let clipboard = TextEntryTests.SystemClipboardWatch()

        var view: WKWebView { get throws { try engine.webView(of: tab) } }
        var origin: CredentialOrigin { CredentialOrigin(scheme: "http", host: "localhost", port: Int(other.port))! }
        func url(_ page: String) -> URL { URL(string: "http://localhost:\(other.port)/\(page)")! }

        /// The code the fixture provider gives at the fixed clock; tests only hand it to the page.
        func code() async throws -> String {
            try await provider.oneTimeCode(for: CredentialItemID(rawValue: "fixture/totp"), boundTo: origin).code.revealedString()
        }

        func call(_ tool: V1Tool, _ arguments: [String: MCP.Value] = [:]) async throws -> (text: String, isError: Bool) {
            let result = try await handler.handle(ToolCall(tool: tool, arguments: arguments, caller: caller))
            return (result.content.compactMap { if case .text(let text, _, _) = $0 { text } else { nil } }.joined(separator: "\n"),
                    result.isError ?? false)
        }

        /// fill_totp at `ref` with the fixture's item.
        func fillTotp(_ ref: String, _ extra: [String: MCP.Value] = [:]) async throws -> (text: String, isError: Bool) {
            var arguments: [String: MCP.Value] = ["ref": .string(ref), "item": "fixture/totp"]
            arguments.merge(extra) { _, new in new }
            return try await call(.fillTotp, arguments)
        }

        /// Loads `page` and, unless `expect` is false, has it take the fixed code.
        func load(_ page: String, expect: Bool = true) async throws {
            let (loaded, failed) = try await call(.navigate, ["url": .string(url(page).absoluteString)])
            #expect(!failed, "\(loaded)")
            if expect { _ = try await script("window.__totpExpect = expected", ["expected": try await code()]) }
        }

        /// The refs of the page's text boxes, in order, from a new snapshot read.
        func textboxes() async throws -> [String] {
            _ = try await engine.read(tab, as: .snapshot, timeout: .seconds(20))
            let held = try #require(try engine.readerBridge(for: tab).held)
            return held.lines.filter { $0.role == "textbox" && $0.ref != nil }.compactMap(\.ref)
        }

        /// The ref of the line `name` in a new snapshot read.
        func ref(_ name: String) async throws -> String {
            _ = try await engine.read(tab, as: .snapshot, timeout: .seconds(20))
            let held = try #require(try engine.readerBridge(for: tab).held)
            return try #require(held.lines.first { $0.name == name && $0.ref != nil }?.ref, "no line \"\(name)\"")
        }

        func script(_ body: String, _ arguments: [String: Any] = [:]) async throws -> Any? {
            try await view.callAsyncJavaScript(body, arguments: arguments, in: nil, contentWorld: .page)
        }

        /// What the page saw, as counts and box numbers only: the digit keys' boxes in order, Enter and Backspace keydowns,
        /// whether every key was trusted, pastes, submits and the checks' results (the record the page keeps across a load).
        struct Seen: Equatable {
            var digitBoxes: [Int] = []
            var enters = 0
            var backspaces = 0
            var trusted = true
            var pastes = 0
            var submits = 0
            var results: [Bool] = []
        }

        func seen() async throws -> Seen {
            let text = try await script("""
                const r = JSON.parse(sessionStorage.getItem('totp-record') || 'null');
                if (!r) return 'null';
                const digits = r.keys.filter(k => /^[0-9]$/.test(k.key));
                return JSON.stringify({ digitBoxes: digits.map(k => k.box), enters: r.keys.filter(k => k.key === 'Enter').length,
                  backspaces: r.keys.filter(k => k.key === 'Backspace').length, trusted: r.keys.every(k => k.isTrusted),
                  pastes: r.pastes, submits: r.submits, results: r.results });
                """) as? String ?? "null"
            guard let object = try JSONSerialization.jsonObject(with: Data(text.utf8), options: [.fragmentsAllowed]) as? [String: Any] else {
                return Seen(trusted: false)
            }
            return Seen(digitBoxes: object["digitBoxes"] as? [Int] ?? [], enters: object["enters"] as? Int ?? -1,
                        backspaces: object["backspaces"] as? Int ?? -1, trusted: object["trusted"] as? Bool ?? false,
                        pastes: object["pastes"] as? Int ?? -1, submits: object["submits"] as? Int ?? -1,
                        results: object["results"] as? [Bool] ?? [])
        }

        /// How many characters the page's code fields hold together.
        func heldLength() async throws -> Int {
            try await script("return [...document.querySelectorAll('#entry input')].map(f => f.value).join('').length") as? Int ?? -1
        }

        /// Waits up to 5 s for the page's address to end with `suffix`; the address's query then.
        func waitForAddress(endingWith suffix: String) async throws -> String {
            var search = ""
            for _ in 0..<50 where !search.hasSuffix(suffix) {
                search = (try? await script("return location.search") as? String) ?? ""
                if !search.hasSuffix(suffix) { try await Task.sleep(for: .milliseconds(100)) }
            }
            return search
        }

        static func leaks(_ code: String, in text: String) -> Bool {
            ToolReply.spellings(of: code).contains { text.contains($0) }
        }

        /// Nothing reached the person: no window of this process on screen, none visible but a transparent host window, the
        /// process never active, no window key, no panel, modal, menu or beep, and the clipboard untouched.
        func checkUnseen(_ step: String, sourceLocation: SourceLocation = #_sourceLocation) {
            #expect(NativeSurfaceTests.ScreenSentinel.ownWindowsOnScreen().isEmpty, "\(step): a window on screen", sourceLocation: sourceLocation)
            let visible = NSApp.windows.filter { $0.isVisible && !($0 is NativePopupSuppression.HostWindow && $0.alphaValue == 0) }
            #expect(visible.isEmpty, "\(step): visible \(visible)", sourceLocation: sourceLocation)
            #expect(!NSRunningApplication.current.isActive && !NSApp.isActive, "\(step): the test process became active",
                    sourceLocation: sourceLocation)
            #expect(activation.activations == 0, "\(step): didBecomeActive was posted", sourceLocation: sourceLocation)
            #expect(NSApp.windows.allSatisfy { !$0.isKeyWindow }, "\(step): a window became key", sourceLocation: sourceLocation)
            #expect(!NSApp.windows.contains { $0 is NSPanel }, "\(step): a panel was made", sourceLocation: sourceLocation)
            #expect(NSApp.modalWindow == nil, "\(step): a modal session", sourceLocation: sourceLocation)
            #expect(menus.trackingStarts == 0, "\(step): a menu began to track", sourceLocation: sourceLocation)
            #expect(NativePopupSuppression.safetyNetCancellationCount == safetyNet, "\(step): the menu safety net fired",
                    sourceLocation: sourceLocation)
            #expect(NativePopupSuppression.suppressedPopoverCount == popovers, "\(step): a popover had to be swallowed",
                    sourceLocation: sourceLocation)
            #expect(NativePopupSuppression.suppressedMenuCount == suppressedMenus, "\(step): a menu had to be swallowed",
                    sourceLocation: sourceLocation)
            if let view = try? view {
                #expect(BeepAttribution.suppressedBeepCount(for: view) == 0, "\(step): the page beeped", sourceLocation: sourceLocation)
            }
            #expect(clipboard.unchanged, "\(step): the system clipboard changed", sourceLocation: sourceLocation)
        }

        func stop(sourceLocation: SourceLocation = #_sourceLocation) async {
            guardian.stopped = true
            checkUnseen("end", sourceLocation: sourceLocation)
            if let id = caller.claudeSessionID { await registry.end(claudeSessionID: id) }
            server.stop()
            other.stop()
            #expect(sentinel.samples > 0, "the sentinel never sampled", sourceLocation: sourceLocation)
            sentinel.stop()
            #expect(!NSApp.windows.contains { $0 is NativePopupSuppression.HostWindow && $0.isVisible }, "a host window is left",
                    sourceLocation: sourceLocation)
        }
    }

    /// A rig with one agent tab, hosted `hosting`, on the pair of loopback servers. `nsevent` pins the engine's route to NSEvent
    /// and treats the interaction SPI as missing (for a live tab); `router` replaces the engine's router.
    private func rig(_ label: String, hosting: Hosting = .hidden, nsevent: Bool = false, router: InputRouter? = nil) async throws -> Rig {
        try Task.checkCancellation()
        let sentinel = NativeSurfaceTests.ScreenSentinel(label: label)
        let (server, other) = try await FixtureServer.startPair()
        let redaction = RedactionSet()
        let provider = FixtureCredentialProvider(clock: TotpFillTests.FixedClock())
        let registering = RegisteringCredentialProvider(provider) { resolved, retention in
            redaction.registerResolved(resolved.revealedString(), keptFor: retention.duration)
        }
        let engine = WebKitEngine(redactingWith: redaction.redact)
        if let router { engine.inputRouter = router }
        if nsevent {
            engine.pinInputRoute(.nsevent)
            engine.treatAsMissing(SPIDisableList(entries: NSEventInputTests.interactionSymbols))
        }
        let registry = SessionRegistry(engine: engine)
        let handler = ContractToolHandler(runner: ToolRouter.standard(engine: engine, tabs: registry, credentials: registering),
                                          contract: ResponseContract(redaction: redaction, spillStore: MemorySpill()), gate: registry)
        let id = "totp-split-\(UUID().uuidString.prefix(8))"
        let attachment = registry.ledger.attach(HelperHello(
            claudeSessionID: id, claudeProjectDirectory: "/work/project", currentDirectory: "/work/project",
            parentProcessID: 4500, helperProcessID: 4501, isReconnect: false, profileFlag: nil, profileEnvironment: nil))
        let caller = CallerIdentity(claudeSessionID: id, projectDirectory: "/work/project", connectionID: attachment.connectionID)
        var guardian: NSEventInputTests.Guardian?
        do {
            let opened = try await handler.handle(ToolCall(tool: .tabs, arguments: ["action": "new"], caller: caller))
            let openedText = opened.content.compactMap { if case .text(let text, _, _) = $0 { text } else { nil } }.joined()
            let tab = TabID(String(openedText.prefix { $0 != ":" }))
            try #require(NativePopupSuppression.menuRoute == .menuGate, "the menu gate must be in place before the page loads")
            try engine.webView(of: tab).configuration.userContentController.add(try await ReaderPage.fence())
            _ = try await engine.navigate(tab, to: .url(URL(string: "http://localhost:\(other.port)/totp-split.html")!), timeout: .seconds(30))
            if hosting == .live {
                _ = try await engine.switchHosting(.live, ofTab: tab)
                try #require(try engine.webView(of: tab).window is NativePopupSuppression.HostWindow, "a live tab is in its host window")
            } else {
                try #require(try engine.webView(of: tab).window == nil, "a hidden tab has no window")
            }
            guardian = NSEventInputTests.Guardian(view: try engine.webView(of: tab))
            return Rig(engine: engine, registry: registry, handler: handler, caller: caller, tab: tab, server: server, other: other,
                       hosting: hosting, sentinel: sentinel, guardian: guardian!)
        } catch {
            guardian?.stopped = true
            guardian?.view?.window?.orderOut(nil)
            await registry.end(claudeSessionID: id)
            server.stop()
            other.stop()
            sentinel.stop()
            throw error
        }
    }

    private func exclusive(_ body: () async throws -> Void) async throws {
        try await RegistrySwap.unstubbed {
            try #require(SPIRegistry.isUsable(.interactionByNode))
            try #require(SPIRegistry.isUsable(.interactionKeyPress))
            try await body()
        }
    }

    static let acted = "The page acted on the code by itself after its last digit, so Offstage sent no submit of its own."

    // MARK: The engine half

    @Test("a code's group of boxes with no maxlength is found only with as many narrow boxes of one width as the code has characters",
          .runLimit(.minutes(2)))
    func groupRows() async throws {
        try await exclusive {
            let rig = try await rig("totp-split-rows")
            try await rig.load(Self.rowsPage, expect: false)
            var targets: [String: TextEntryReport.Target] = [:]
            for row in ["six", "wide", "eight", "mixed"] {
                let ref = try await rig.ref("\(row) 1")
                let outcome = try await rig.engine.fillSecret(
                    SecretFillRequest.oneTimeCode(target: .ref(ref), item: CredentialItemID(rawValue: "fixture/totp")),
                    from: rig.provider, in: rig.tab, timeout: .seconds(30))
                #expect(outcome.summary == ActionOutcome.filledSummary, "\(row): \(outcome.summary ?? "")")
                targets[row] = outcome.textEntry?.target
                // Cleared again, as fill_totp clears, so the next row's read is not fill-locked.
                _ = try await rig.engine.perform(.fill(.ref(ref), text: "", replacing: true), in: rig.tab, timeout: .seconds(20))
                #expect(try await rig.engine.fillLock(blocking: rig.tab) == nil, "\(row): the lock lifted")
            }
            #expect(targets["six"] == .oneTimeCodeGroup(boxes: 6), "six narrow boxes: \(String(describing: targets["six"]))")
            for row in ["wide", "eight", "mixed"] {
                #expect(targets[row] == .field, "\(row): \(String(describing: targets[row]))")
            }
            let lengths = try await rig.script("""
                return ['six', 'wide', 'eight', 'mixed'].map(id => [...document.querySelectorAll('#' + id + ' input')].map(f => f.value.length))
                """) as? [[Int]]
            #expect(lengths?.allSatisfy { $0.allSatisfy { $0 == 0 } } == true, "every row was emptied again: \(String(describing: lengths))")
            await rig.stop()
        }
    }

    @Test("emptying a code's boxes falls back to Backspace keys when the page undoes the editing command's deletion; a page that takes the deletion gets none",
          .runLimit(.minutes(2)))
    func clearingByBackspace() async throws {
        try await exclusive {
            for (query, strict) in [("kind=react&nomax&strict&manual", true), ("kind=keydown&strict&manual", true), ("kind=react&nomax&manual", false)] {
                let rig = try await rig("totp-split-clear")
                try await rig.load("totp-split.html?\(query)")
                let refs = try await rig.textboxes()
                let filled = try await rig.engine.fillSecret(
                    SecretFillRequest.oneTimeCode(target: .ref(refs[0]), item: CredentialItemID(rawValue: "fixture/totp")),
                    from: rig.provider, in: rig.tab, timeout: .seconds(30))
                #expect(filled.summary == ActionOutcome.filledSummary, "\(query): \(filled.summary ?? "")")
                #expect(try await rig.heldLength() == 6, "\(query): the page holds the code")
                #expect(try await rig.engine.filledFieldsState(in: rig.tab) == .holding, "\(query)")
                // The clear names the last box, as fill_totp's does when the agent gave that one.
                _ = try await rig.engine.perform(.fill(.ref(refs[refs.count - 1]), text: "", replacing: true), in: rig.tab, timeout: .seconds(20))
                #expect(try await rig.heldLength() == 0, "\(query): every box is empty")
                #expect(try await rig.engine.fillLock(blocking: rig.tab) == nil, "\(query): the lock lifted")
                let seen = try await rig.seen()
                #expect(seen.trusted, "\(query)")
                if strict {
                    #expect(seen.backspaces >= 6, "\(query): emptied by Backspace: \(seen)")
                } else {
                    #expect(seen.backspaces == 0, "\(query): the editing command was enough: \(seen)")
                }
                #expect(seen.submits == 0 && seen.enters == 0, "\(query): nothing was submitted")
                await rig.stop()
            }
        }
    }

    @Test("what became of the filled fields: holding after the fill, emptied by a page that rejected the code, gone when it moved on in place",
          .runLimit(.minutes(2)))
    func filledFields() async throws {
        try await exclusive {
            let rig = try await rig("totp-split-fields")
            try await rig.load("totp-split.html?kind=react&nomax&refuse")
            #expect(try await rig.engine.filledFieldsState(in: rig.tab) == .unknown, "no secret went in yet")
            var refs = try await rig.textboxes()
            _ = try await rig.engine.fillSecret(SecretFillRequest.oneTimeCode(target: .ref(refs[3]), item: CredentialItemID(rawValue: "fixture/totp")),
                                                from: rig.provider, in: rig.tab, timeout: .seconds(30))
            var state = FilledFieldsState.unknown
            for _ in 0..<30 where state != .emptied {
                try await Task.sleep(for: .milliseconds(100))
                state = try await rig.engine.filledFieldsState(in: rig.tab)
            }
            #expect(state == .emptied, "the page emptied the boxes after its check")
            #expect(try await rig.engine.fillLock(blocking: rig.tab) == nil)

            try await rig.load("totp-split.html?kind=react&nomax&spa")
            refs = try await rig.textboxes()
            _ = try await rig.engine.fillSecret(SecretFillRequest.oneTimeCode(target: .ref(refs[0]), item: CredentialItemID(rawValue: "fixture/totp")),
                                                from: rig.provider, in: rig.tab, timeout: .seconds(30))
            state = .unknown
            for _ in 0..<30 where state != .gone {
                try await Task.sleep(for: .milliseconds(100))
                state = try await rig.engine.filledFieldsState(in: rig.tab)
            }
            #expect(state == .gone, "the page took the boxes away")
            #expect(try await rig.waitForAddress(endingWith: "step=done").hasSuffix("step=done"))
            await rig.stop()
        }
    }

    // MARK: The tool, hidden

    /// The accepting pages and the box each case names: the fourth of six boxes (or the first), or the one field.
    static let acceptingPages: [(query: String, box: Int, group: Bool)] = [
        ("kind=react", 3, true), ("kind=react&nomax", 3, true), ("kind=react&nomax&raf", 0, true), ("kind=keydown", 3, true),
        ("kind=keydown&nomax", 3, true), ("kind=covered", 0, false), ("kind=single", 0, false),
    ]

    /// fill_totp on each accepting page: the code typed from the first box, one trusted key per digit and no paste, the page
    /// submits it by itself and loads the next page, Offstage presses no Enter, and no code is in the reply.
    private func expectAccepted(_ rig: Rig, pages: [(query: String, box: Int, group: Bool)], route: String) async throws {
        let code = try await rig.code()
        for (query, box, group) in pages {
            try await rig.load("totp-split.html?\(query)")
            let refs = try await rig.textboxes()
            try #require(refs.count == (group ? 6 : 1), "\(query): \(refs.count) text boxes")
            let reply = try await rig.fillTotp(refs[box])
            let text = Rig.leaks(code, in: reply.text) ? "(holds the code)" : reply.text
            #expect(!reply.isError, "\(query): \(text)")
            #expect(reply.text.contains(Self.acted) && reply.text.contains("The page then loaded a new page."), "\(query): \(text)")
            #expect(reply.text.contains("input: \(route)"), "\(query): \(text)")
            #expect(reply.text.contains(group ? "a one-time-code group of 6 boxes" : "a one-time-code field"), "\(query): \(text)")
            #expect(!Rig.leaks(code, in: reply.text), "\(query): the reply holds the code")
            #expect(try await rig.waitForAddress(endingWith: "verified=1").hasSuffix("verified=1"), "\(query): the page moved on")
            let seen = try await rig.seen()
            #expect(seen.digitBoxes == (group ? Array(0..<6) : Array(repeating: 0, count: 6)), "\(query): \(seen.digitBoxes)")
            #expect(seen.trusted && seen.pastes == 0, "\(query): \(seen)")
            #expect(seen.enters == 0 && seen.submits == 1 && seen.results == [true], "\(query): one submit, the page's own: \(seen)")
            rig.checkUnseen(query)
        }
    }

    @Test("hidden, SPI route: every pattern takes the code from any box, the page submits it by itself and moves on, and Offstage presses no Enter",
          .runLimit(.minutes(4)))
    func acceptedHidden() async throws {
        try await exclusive {
            let rig = try await rig("totp-split-accepted")
            try await expectAccepted(rig, pages: Self.acceptingPages, route: "spi")
            await rig.stop()
        }
    }

    /// fill_totp on pages that reject every code and empty the boxes: `code_rejected`, every box empty, the lock lifted, no
    /// Enter, and the page's error readable with no reload.
    private func expectRejected(_ rig: Rig, queries: [String]) async throws {
        let code = try await rig.code()
        for query in queries {
            try await rig.load("totp-split.html?\(query)&refuse")
            let refs = try await rig.textboxes()
            let reply = try await rig.fillTotp(refs[refs.count - 1])
            let text = Rig.leaks(code, in: reply.text) ? "(holds the code)" : reply.text
            #expect(reply.isError && reply.text.contains(TotpTool.rejectedSentence), "\(query): \(text)")
            #expect(!Rig.leaks(code, in: reply.text))
            #expect(try await rig.heldLength() == 0, "\(query): every box is empty")
            #expect(try await rig.engine.fillLock(blocking: rig.tab) == nil, "\(query): the lock lifted")
            let seen = try await rig.seen()
            #expect(seen.enters == 0 && seen.submits == 1 && seen.results == [false], "\(query): \(seen)")
            let read = try await rig.call(.read, ["mode": "text"])
            #expect(!read.isError && read.text.contains("fx-bad-code"), "\(query): \(read.text.prefix(300))")
            #expect(try await rig.script("return location.search") as? String == "?\(query)&refuse", "\(query): no reload")
            rig.checkUnseen(query)
        }
    }

    @Test("hidden, SPI route: a wrong code the page empties is said as a rejection, typed once, every box empty and the page's error readable without a reload",
          .runLimit(.minutes(3)))
    func rejectedHidden() async throws {
        try await exclusive {
            let rig = try await rig("totp-split-rejected")
            // latency=0: the page empties the boxes before the fill reads them back, which must not make it type the code again.
            try await expectRejected(rig, queries: ["kind=react&nomax&strict", "kind=keydown", "kind=covered", "kind=single&latency=0",
                                                    "kind=react&nomax&latency=0"])
            await rig.stop()
        }
    }

    /// A wrong code the page keeps in the boxes: the code did not take, the call clears every box (by Backspace, for a component
    /// that takes a removal only from that key) and the lock lifts; the page's error reads.
    private func expectKeptCleared(_ rig: Rig, query: String, box: Int) async throws {
        let code = try await rig.code()
        try await rig.load("totp-split.html?\(query)")
        let refs = try await rig.textboxes()
        let reply = try await rig.fillTotp(refs[box])
        let text = Rig.leaks(code, in: reply.text) ? "(holds the code)" : reply.text
        #expect(!reply.isError && reply.text.contains("The code did not take within the settle time"), "\(query): \(text)")
        #expect(reply.text.contains("cleared: the code field (ref \(refs[box])), so the fill lock lifted"), "\(query): \(text)")
        #expect(try await rig.heldLength() == 0, "\(query): every box is empty")
        #expect(try await rig.engine.fillLock(blocking: rig.tab) == nil)
        let seen = try await rig.seen()
        #expect(seen.trusted, "\(query): \(seen)")
        if query.contains("strict") { #expect(seen.backspaces >= 6, "\(query): cleared by Backspace: \(seen)") }
        let read = try await rig.call(.read, ["mode": "text"])
        #expect(!read.isError && read.text.contains("fx-bad-code"), "\(query): \(read.text.prefix(300))")
    }

    /// A page that keeps part of a wrong code and puts it back after any change: the clearing fails, reads go through (ofs-fwl)
    /// and show the error, evaluate stays refused.
    private func expectStuckReadable(_ rig: Rig, query: String) async throws {
        let code = try await rig.code()
        try await rig.load("totp-split.html?\(query)")
        let refs = try await rig.textboxes()
        let reply = try await rig.fillTotp(refs[4])
        let text = Rig.leaks(code, in: reply.text) ? "(holds the code)" : reply.text
        #expect(reply.text.contains("read goes through, with the field and the code left out"), "\(query): \(text)")
        #expect(try await rig.heldLength() == 3, "\(query): the page kept three digits")
        #expect(try await rig.engine.fillLock(blocking: rig.tab) == FillLock(tab: rig.tab, reason: .rejectedCode))
        let read = try await rig.call(.read, ["mode": "text"])
        #expect(!read.isError && read.text.contains("fx-code-stuck"), "\(query): \(read.text.prefix(300))")
        #expect(!Rig.leaks(code, in: read.text))
        let evaluated = try await rig.call(.evaluate, ["script": "return document.getElementById('msg').textContent"])
        #expect(evaluated.isError && evaluated.text.hasPrefix("fill-locked: a field on tab \(rig.tab) still holds part of a one-time code"),
                "\(query): \(evaluated.text.prefix(300))")
        // The page's Cancel lets the digits go: the boxes empty and the lock lifts.
        _ = try await rig.script("document.getElementById('cancel').click()")
        #expect(try await rig.engine.fillLock(blocking: rig.tab) == nil)
    }

    @Test("hidden, SPI route: a wrong code the page keeps is cleared box by box with Backspace; one it will not let go leaves reads through with its error",
          .runLimit(.minutes(3)))
    func keptAndStuckHidden() async throws {
        try await exclusive {
            let rig = try await rig("totp-split-kept")
            try await expectKeptCleared(rig, query: "kind=react&nomax&strict&keep&refuse", box: 3)
            try await expectKeptCleared(rig, query: "kind=single&keep&refuse", box: 0)
            try await expectStuckReadable(rig, query: "kind=react&nomax&stuck&refuse")
            await rig.stop()
        }
    }

    @Test("hidden, SPI route: a page that moves on in place counts as taken; a page that waits for Enter gets it once", .runLimit(.minutes(2)))
    func inPlaceAndManualHidden() async throws {
        try await exclusive {
            let rig = try await rig("totp-split-in-place")
            let code = try await rig.code()
            try await rig.load("totp-split.html?kind=react&nomax&spa")
            var refs = try await rig.textboxes()
            let moved = try await rig.fillTotp(refs[2])
            let movedText = Rig.leaks(code, in: moved.text) ? "(holds the code)" : moved.text
            #expect(!moved.isError && moved.text.contains(Self.acted), "\(movedText)")
            #expect(moved.text.contains("The code field then left the page with no new page loaded: the page took the code and moved on in place"),
                    "\(movedText)")
            #expect(try await rig.seen().enters == 0)

            try await rig.load("totp-split.html?kind=react&nomax&manual")
            refs = try await rig.textboxes()
            let manual = try await rig.fillTotp(refs[0])
            let text = Rig.leaks(code, in: manual.text) ? "(holds the code)" : manual.text
            #expect(!manual.isError && manual.text.contains("and pressed Enter in the field to submit. The page then loaded a new page."), "\(text)")
            let seen = try await rig.seen()
            #expect(seen.enters == 1 && seen.submits == 1 && seen.results == [true], "\(seen)")
            await rig.stop()
        }
    }

    @Test("hidden, script route only: fill_totp types nothing and says input unavailable on every pattern", .runLimit(.minutes(2)))
    func scriptRouteHidden() async throws {
        try await exclusive {
            let rig = try await rig("totp-split-script", router: .scriptOnly)
            for query in ["kind=react&nomax", "kind=covered", "kind=single"] {
                try await rig.load("totp-split.html?\(query)")
                let refs = try await rig.textboxes()
                let reply = try await rig.fillTotp(refs[0])
                #expect(reply.isError && reply.text.hasPrefix("fill failed: input unavailable."), "\(query): \(reply.text)")
                #expect(try await rig.heldLength() == 0, "\(query): nothing was typed")
                #expect(try await rig.seen().digitBoxes.isEmpty, "\(query): no key reached the page")
            }
            await rig.stop()
        }
    }

    // MARK: The tool, live

    @Test("live, SPI route: accepted from any box with no Enter of Offstage's own, rejected with the error readable, a kept code cleared, a stuck one readable",
          .runLimit(.minutes(5)), .runsAlone)
    func liveSPI() async throws {
        try await exclusive {
            let rig = try await rig("totp-split-live", hosting: .live)
            try await expectAccepted(rig, pages: Self.acceptingPages.filter { !$0.query.contains("raf") } + [("kind=react&nomax&raf", 3, true)],
                                     route: "spi")
            try await expectRejected(rig, queries: ["kind=react&nomax&strict", "kind=covered"])
            try await expectKeptCleared(rig, query: "kind=react&nomax&strict&keep&refuse", box: 5)
            try await expectStuckReadable(rig, query: "kind=react&nomax&stuck&refuse")
            await rig.stop()
        }
    }

    @Test("live, NSEvent route (the interaction SPI treated as missing): accepted, rejected with the error readable, and a kept code cleared with Backspace events",
          .runLimit(.minutes(5)), .runsAlone)
    func liveNSEvent() async throws {
        let rig = try await rig("totp-split-nsevent", hosting: .live, nsevent: true)
        try await expectAccepted(rig, pages: [("kind=react&nomax", 3, true), ("kind=keydown", 0, true), ("kind=covered", 0, false),
                                              ("kind=single", 0, false)], route: "nsevent")
        try await expectRejected(rig, queries: ["kind=react&nomax&strict"])
        try await expectKeptCleared(rig, query: "kind=react&nomax&strict&keep&refuse", box: 3)
        await rig.stop()
    }
}
