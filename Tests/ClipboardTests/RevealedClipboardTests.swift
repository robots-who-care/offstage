import AppKit
import Foundation
import ObjectiveC
import OffstageEngine
@testable import SPIGuard
import Synchronization
import Testing
import WebKit
@_spi(Check) @testable import WebKitEngine

/// The person's editing keys and clipboard in a revealed page (ofs-ml8.14; docs/architecture.md, "Reveal and hide" and
/// "Clipboard"), live, on `clipboard-reveal.html`.
///
/// **What stands in.** The person's clipboard is a pasteboard with a unique name (`PasteboardGate.personEditingStandIn`),
/// seeded with synthetic text; the real general and Find pasteboards are never read or written, and `Untouched` records
/// their change counts and checks both safety nets as every test of the suite does. The person's window is
/// `StandInRevealWindow`, a plain borderless window parked as the engine parks its own (alpha 0 and click-through before
/// it is ever ordered in, ordered to the back, far beyond every display, held there by the parking guard), answering keys
/// as the reveal panel does: the page first, then the edit at WebKit's hand-back. The panel is key in the product, so
/// AppKit offers it the key WebKit hands back; here nothing is key, so `HandBack` stands in for that one routing step: a
/// key event for the stand-in reaching `-[NSApplication sendEvent:]` goes to the stand-in's `performKeyEquivalent`. The
/// person's keys are NSEvents built in memory and handed to the stand-in's `performKeyEquivalent`: nothing is posted, no
/// window is made key or ordered front, the app is never activated. `RevealSentinel` samples this process's windows every
/// 10 ms and exits the moment one shows. A Paste menu WebKit pops up for a revealed page is answered by `MenuSafetyNet`'s
/// chooser, never drawn. Every test runs alone.
extension ClipboardTests {
    // MARK: Stand-ins

    /// Exits the process the moment one of its windows below the status bar level has alpha above zero, or stays on a
    /// display for more than `grace` (as `SessionWindowTests.DisplaySentinel` in WebKitEngineTests, reduced).
    final class RevealSentinel: Sendable {
        static let grace: Duration = .milliseconds(300)
        nonisolated(unsafe) private let timer: DispatchSourceTimer

        init(label: String) {
            let timer = DispatchSource.makeTimerSource(queue: DispatchQueue.global(qos: .userInitiated))
            self.timer = timer
            let firstOnDisplay = Mutex<[Int: ContinuousClock.Instant]>([:])
            timer.schedule(deadline: .now(), repeating: .milliseconds(10))
            timer.setEventHandler {
                let now = ContinuousClock.now
                var seen: Set<Int> = []
                for window in Self.ownWindows() {
                    if window.alpha > 0.01 { Self.abort(label, "window \(window.number) has alpha \(window.alpha) at \(window.bounds)") }
                    guard window.onDisplay else { continue }
                    seen.insert(window.number)
                    let since = firstOnDisplay.withLock { $0[window.number, default: now] }
                    firstOnDisplay.withLock { $0[window.number] = since }
                    if now - since > Self.grace { Self.abort(label, "window \(window.number) stayed on a display at \(window.bounds)") }
                }
                firstOnDisplay.withLock { $0 = $0.filter { seen.contains($0.key) } }
            }
            timer.resume()
        }

        func stop() { timer.cancel() }

        private static func abort(_ label: String, _ reason: String) -> Never {
            FileHandle.standardError.write(Data("REVEAL-CLIPBOARD-ABORT \(label): \(reason); exiting\n".utf8))
            exit(3)
        }

        private static func ownWindows() -> [(number: Int, alpha: Double, onDisplay: Bool, bounds: CGRect)] {
            var count: UInt32 = 0
            CGGetOnlineDisplayList(0, nil, &count)
            var ids = [CGDirectDisplayID](repeating: 0, count: Int(count))
            CGGetOnlineDisplayList(count, &ids, &count)
            let displays = ids.prefix(Int(count)).map(CGDisplayBounds)
            let statusBarLevel = Int(CGWindowLevelForKey(.statusWindow))
            let listed = CGWindowListCopyWindowInfo([.optionOnScreenOnly], kCGNullWindowID) as? [[String: Any]] ?? []
            return listed.compactMap { window in
                guard (window[kCGWindowOwnerPID as String] as? Int32) == getpid(),
                      (window[kCGWindowLayer as String] as? Int ?? 0) < statusBarLevel else { return nil }
                let bounds = (window[kCGWindowBounds as String] as? NSDictionary).flatMap { CGRect(dictionaryRepresentation: $0) } ?? .null
                let alpha = window[kCGWindowAlpha as String] as? Double ?? 1
                return (window[kCGWindowNumber as String] as? Int ?? -1, alpha, displays.contains { $0.intersects(bounds) }, bounds)
            }
        }
    }

    /// The person's reveal window, stood in: parked, transparent and click-through like a host window, but not one, and
    /// answering keys as `HostShell.RevealPanel` does. A key for another window is never answered; otherwise the window's
    /// views see it first (a web view holding the first responder takes it and sends the page its keydown), and only a
    /// key nothing took (the same key, handed back by WebKit when the page left it unhandled) is answered with its edit,
    /// and counted handled.
    @MainActor
    final class StandInRevealWindow: NSWindow {
        var onEdit: (@MainActor (RevealedEdit) -> Void)?
        private(set) var answered: [RevealedEdit] = []
        private var parking: ParkedWindowGuard?

        static func make(size: CGSize = CGSize(width: 1024, height: 768)) -> StandInRevealWindow {
            let window = StandInRevealWindow(contentRect: CGRect(origin: SessionWindow.parkedOrigin, size: size), styleMask: [.borderless],
                                             backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            HostWindowPolicy.apply(to: window)
            ParkedWindowGuard.setConcealed(true, window)
            window.orderBack(nil)
            window.setFrameOrigin(SessionWindow.parkedOrigin)
            let parking = ParkedWindowGuard(window: window, parkedOrigin: SessionWindow.parkedOrigin)
            parking.start()
            window.parking = parking
            return window
        }

        /// Makes `content` the window's content, as the shell's reveal window does.
        func show(_ content: NSView) {
            content.frame = CGRect(origin: .zero, size: frame.size)
            contentView = content
        }

        func shut() {
            parking?.stop()
            contentView = nil
            orderOut(nil)
            close()
        }

        override func performKeyEquivalent(with event: NSEvent) -> Bool {
            guard !(event.windowNumber > 0 && event.windowNumber != windowNumber) else { return false }
            if super.performKeyEquivalent(with: event) { return true }
            guard event.type == .keyDown, let edit = Self.edit(for: event) else { return false }
            answered.append(edit)
            onEdit?(edit)
            return true
        }

        /// The Edit menu's key equivalents, with exactly their modifiers.
        static func edit(for event: NSEvent) -> RevealedEdit? {
            let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask).subtracting([.capsLock, .numericPad, .function])
            switch (event.charactersIgnoringModifiers?.lowercased(), flags) {
            case ("z", .command): return .undo
            case ("z", [.command, .shift]): return .redo
            case ("x", .command): return .cut
            case ("c", .command): return .copy
            case ("v", .command): return .paste
            case ("a", .command): return .selectAll
            default: return nil
            }
        }
    }

    /// The one routing step AppKit takes for the key window, which the stand-in is not: a key event for the stand-in that
    /// reaches `-[NSApplication sendEvent:]` (WebKit's hand-back of a key its page left unhandled) goes to the stand-in's
    /// `performKeyEquivalent`. Test code replacing a method, as the safety nets do; every other event goes on unchanged.
    @MainActor
    enum HandBack {
        static weak var window: StandInRevealWindow?
        private(set) static var handedBack = 0
        private(set) static var unanswered = 0
        static let isInstalled: Bool = install()

        private static func install() -> Bool {
            let selector = #selector(NSApplication.sendEvent(_:))
            guard let method = class_getInstanceMethod(NSApplication.self, selector) else { return false }
            typealias Original = @convention(c) (AnyObject, Selector, NSEvent) -> Void
            let original = unsafeBitCast(method_getImplementation(method), to: Original.self)
            let replacement: @convention(block) (AnyObject, NSEvent) -> Void = { application, event in
                if routed(event) { return }
                original(application, selector, event)
            }
            method_setImplementation(method, imp_implementationWithBlock(replacement))
            return true
        }

        private nonisolated static func routed(_ event: NSEvent) -> Bool {
            guard Thread.isMainThread, event.type == .keyDown || event.type == .keyUp else { return false }
            nonisolated(unsafe) let key = event
            return MainActor.assumeIsolated {
                guard let window, key.windowNumber == window.windowNumber else { return false }
                guard key.type == .keyDown else { return true }
                handedBack += 1
                if !window.performKeyEquivalent(with: key) { unanswered += 1 }
                return true
            }
        }
    }

    /// What `clipboard-reveal.html` recorded.
    struct RevealPage: Decodable {
        struct Key: Decodable, Equatable { let key: String; let shift: Bool; let trusted: Bool; let canceled: Bool }
        struct Paste: Decodable, Equatable { let trusted: Bool; let text: String? }
        struct Input: Decodable, Equatable { let inputType: String; let value: String }
        struct Copy: Decodable, Equatable { let type: String; let trusted: Bool; let selected: String }
        struct Read: Decodable, Equatable { let source: String; let outcome: String; let text: String?; let name: String? }
        struct Write: Decodable, Equatable { let text: String; let outcome: String }
        let keys: [Key]
        let pastes: [Paste]
        let inputs: [Input]
        let copies: [Copy]
        let reads: [Read]
        let writes: [Write]
    }

    /// One revealed session and the stand-ins around it.
    @MainActor
    final class RevealRig {
        static let personText = "fx-reveal-person-clipboard-0001"
        let sentinel: RevealSentinel
        let standIn: NSPasteboard
        let base: Rig
        let window: StandInRevealWindow
        let untouched: Untouched

        private init(sentinel: RevealSentinel, standIn: NSPasteboard, base: Rig, window: StandInRevealWindow, untouched: Untouched) {
            self.sentinel = sentinel
            self.standIn = standIn
            self.base = base
            self.window = window
            self.untouched = untouched
        }

        var engine: WebKitEngine { base.engine }
        var view: WKWebView { base.view }
        var session: SessionID { base.session }

        static func make(_ label: String) async throws -> RevealRig {
            let sentinel = RevealSentinel(label: label)
            #expect(HandBack.isInstalled)
            let status = ClipboardCapture.shared.ensureInstalled()
            try #require(status.isProtecting, "\(status)")
            try #require(DOMPasteRefusal.ensureInstalled().isProtecting)
            try #require(PasteCommandGuard.isInstalled, "the paste command guard: \(status)")
            let untouched = Untouched()
            let standIn = NSPasteboard.withUniqueName()
            PasteboardGate.personEditingStandIn = standIn.name
            PasteboardGate.forPersonEditing {
                standIn.clearContents()
                standIn.setString(personText, forType: .string)
            }
            let base = try await Rig.make(untouched: untouched, page: "clipboard-reveal.html")
            let window = StandInRevealWindow.make()
            HandBack.window = window
            let revealed = try await base.engine.reveal(base.tab) {}
            window.show(revealed.content)
            let engine = base.engine, session = base.session
            window.onEdit = { edit in engine.performRevealedEdit(edit, in: session) }
            window.makeFirstResponder(base.view)
            let rig = RevealRig(sentinel: sentinel, standIn: standIn, base: base, window: window, untouched: untouched)
            _ = try await rig.script("document.getElementById('field').focus(); return true")
            return rig
        }

        /// A script in `view`'s page, sent straight to the view (not through the engine, which refuses an agent's call while
        /// the session is revealed). WebKit runs it with a user gesture, as the person's click would give.
        @discardableResult
        func script(_ source: String, in view: WKWebView? = nil) async throws -> Any? {
            try await (view ?? self.view).callAsyncJavaScript(source, arguments: [:], in: nil, contentWorld: .page)
        }

        func page(_ view: WKWebView? = nil) async throws -> RevealPage {
            let json = try await script("return document.documentElement.dataset.reveal", in: view) as? String ?? "{}"
            return try JSONDecoder().decode(RevealPage.self, from: Data(json.utf8))
        }

        /// The person's key: an NSEvent built in memory for the stand-in, handed to its `performKeyEquivalent` as AppKit
        /// hands a key to the key window. Returns what the window answered.
        @discardableResult
        func press(_ characters: String, _ flags: NSEvent.ModifierFlags = .command, windowNumber: Int? = nil) throws -> Bool {
            let codes: [String: UInt16] = ["a": 0, "z": 6, "x": 7, "c": 8, "v": 9]
            let event = try #require(NSEvent.keyEvent(
                with: .keyDown, location: .zero, modifierFlags: flags, timestamp: ProcessInfo.processInfo.systemUptime,
                windowNumber: windowNumber ?? window.windowNumber, context: nil, characters: characters,
                charactersIgnoringModifiers: characters, isARepeat: false, keyCode: codes[characters] ?? 0))
            return window.performKeyEquivalent(with: event)
        }

        /// Waits up to `limit` for `condition` on the page's record; returns the last record.
        func waitForPage(_ view: WKWebView? = nil, limit: Duration = .seconds(5),
                         _ condition: (RevealPage) -> Bool) async throws -> RevealPage {
            let deadline = ContinuousClock.now + limit
            var state = try await page(view)
            while !condition(state), ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(30))
                state = try await page(view)
            }
            return state
        }

        /// Waits up to `limit` for `condition`.
        func wait(_ limit: Duration = .seconds(3), _ condition: () -> Bool) async -> Bool {
            let deadline = ContinuousClock.now + limit
            while !condition(), ContinuousClock.now < deadline { try? await Task.sleep(for: .milliseconds(20)) }
            return condition()
        }

        var standInText: String? { standIn.string(forType: .string) }

        /// Everything private again: the general name back on the capture board, no loan, the policies back.
        func expectPrivate(_ step: String, sourceLocation: SourceLocation = #_sourceLocation) async throws {
            #expect(NSPasteboard.general === PasteboardGate.captureBoard(.general), "\(step): general", sourceLocation: sourceLocation)
            #expect(!PasteboardGate.isPersonClipboardLent && (PasteboardGate.loanBoard?.pasteboardItems ?? []).isEmpty,
                    "\(step): a loan", sourceLocation: sourceLocation)
            #expect(try await engine.clipboardPolicy(of: session) == .captureForAgent, "\(step)", sourceLocation: sourceLocation)
            #expect(try await engine.clipboardReadPolicy(of: session) == .refuse, "\(step)", sourceLocation: sourceLocation)
            #expect(DOMPasteGate.areRequestsEnabled(in: view.configuration.preferences) == false, "\(step): DOM paste requests",
                    sourceLocation: sourceLocation)
        }

        /// Hides the session, closes the stand-in, gives the person's clipboard back to the system, and runs the suite's
        /// checks. `netMenus`: menus the test let the menu net refuse on purpose.
        func finish(netMenus: Int = 0, sourceLocation: SourceLocation = #_sourceLocation) async {
            MenuSafetyNet.chooser = nil
            engine.conceal(session)
            HandBack.window = nil
            window.shut()
            #expect(HandBack.unanswered == 0, "a key handed back was not answered", sourceLocation: sourceLocation)
            #expect(!NSApp.isActive && NSApp.keyWindow == nil, "the app became active or got a key window", sourceLocation: sourceLocation)
            #expect(NSApp.mainMenu == nil, "a main menu", sourceLocation: sourceLocation)
            await base.finish(netMenus: netMenus, sourceLocation: sourceLocation)
            PasteboardGate.personEditingStandIn = nil
            standIn.releaseGlobally()
            sentinel.stop()
        }
    }

    // MARK: Keys

    @Test("⌘V, ⌘Z, ⇧⌘Z, ⌘A, ⌘C and ⌘X in a revealed page do their edits after the page's keydown: a trusted paste of the person's clipboard, copies and cuts on it, no agent told; a canceled keydown and another window's key do nothing; hiding makes everything private again",
          .runLimit(.minutes(2)), .runsAlone)
    func revealedKeys() async throws {
        let rig = try await RevealRig.make("revealed keys")
        let loans = PasteboardGate.loansMade
        let passed = ClipboardCapture.shared.passedToPersonCount
        #expect(try await rig.engine.clipboardPolicy(of: rig.session) == .personClipboard)
        #expect(try await rig.engine.clipboardReadPolicy(of: rig.session) == .showToPerson)
        await #expect(throws: EngineError.self) { try await rig.engine.setClipboardPolicy(.captureForAgent, for: rig.session) }

        // ⌘V: the page sees the keydown, leaves it, and the paste reads the person's clipboard, lent for it alone.
        #expect(try rig.press("v"))
        var page = try await rig.waitForPage { $0.inputs.contains { $0.inputType == "insertFromPaste" } }
        print("REVEAL-CLIPBOARD-RECORD paste: keys \(page.keys), pastes \(page.pastes), inputs \(page.inputs), answered \(rig.window.answered)")
        #expect(page.keys == [.init(key: "v", shift: false, trusted: true, canceled: false)])
        #expect(page.pastes == [.init(trusted: true, text: RevealRig.personText)])
        #expect(page.inputs.last == .init(inputType: "insertFromPaste", value: RevealRig.personText))
        #expect(rig.window.answered == [.paste] && PasteboardGate.loansMade == loans + 1)
        #expect(await rig.wait { !PasteboardGate.isPersonClipboardLent }, "the loan ended after the paste")
        #expect((PasteboardGate.loanBoard?.pasteboardItems ?? []).isEmpty, "the loan board was emptied")

        // ⌘Z and ⇧⌘Z: the paste undone and redone.
        #expect(try rig.press("z"))
        page = try await rig.waitForPage { $0.inputs.last?.inputType == "historyUndo" }
        #expect(page.inputs.last == .init(inputType: "historyUndo", value: ""), "\(page.inputs)")
        #expect(try rig.press("z", [.command, .shift]))
        page = try await rig.waitForPage { $0.inputs.last?.inputType == "historyRedo" }
        #expect(page.inputs.last == .init(inputType: "historyRedo", value: RevealRig.personText), "\(page.inputs)")

        // ⌘A, then ⌘C: the whole field selected, and the page's copy put on the person's clipboard.
        try await rig.script("document.getElementById('field').value = 'fx-reveal-copied-0002'; return true")
        #expect(try rig.press("a"))
        var selection = ""
        let deadline = ContinuousClock.now + .seconds(3)
        while selection != "0-21", ContinuousClock.now < deadline {
            selection = try await rig.script("const f = document.getElementById('field'); return f.selectionStart + '-' + f.selectionEnd") as? String ?? ""
            if selection != "0-21" { try await Task.sleep(for: .milliseconds(30)) }
        }
        #expect(selection == "0-21", "⌘A selected all: \(selection)")
        #expect(try rig.press("c"))
        #expect(await rig.wait { rig.standInText == "fx-reveal-copied-0002" }, "the copy reached the person's clipboard: \(rig.standInText ?? "nil")")
        page = try await rig.page()
        #expect(page.copies.last == .init(type: "copy", trusted: true, selected: "fx-reveal-copied-0002"), "\(page.copies)")

        // ⌘X: cut onto the person's clipboard.
        try await rig.script("const f = document.getElementById('field'); f.value = 'fx-reveal-cut-0003'; f.select(); return true")
        #expect(try rig.press("x"))
        #expect(await rig.wait { rig.standInText == "fx-reveal-cut-0003" }, "the cut reached the person's clipboard: \(rig.standInText ?? "nil")")
        page = try await rig.waitForPage { $0.inputs.last?.inputType == "deleteByCut" }
        #expect(page.inputs.last == .init(inputType: "deleteByCut", value: ""), "\(page.inputs)")
        #expect(ClipboardCapture.shared.passedToPersonCount == passed + 2)
        #expect(rig.window.answered == [.paste, .undo, .redo, .selectAll, .copy, .cut])

        // A keydown the page cancels: no paste, no loan, nothing answered.
        try await rig.script("document.documentElement.dataset.cancel = 'v'; return true")
        let pastesBefore = page.pastes.count
        #expect(try rig.press("v"))
        page = try await rig.waitForPage { $0.keys.last?.canceled == true }
        try await Task.sleep(for: .milliseconds(500))
        page = try await rig.page()
        #expect(page.keys.last == .init(key: "v", shift: false, trusted: true, canceled: true))
        #expect(page.pastes.count == pastesBefore && PasteboardGate.loansMade == loans + 1 && rig.window.answered.count == 6,
                "a canceled ⌘V pasted: \(page.pastes)")

        // A key for another window: not answered, never reaches the page.
        let keys = page.keys.count
        #expect(try !rig.press("v", windowNumber: 987_654))
        try await Task.sleep(for: .milliseconds(300))
        #expect(try await rig.page().keys.count == keys && rig.window.answered.count == 6)

        // The page's own copy button, clicked by the person: on their clipboard, and no agent told.
        try await rig.script("document.documentElement.dataset.copyText = 'fx-reveal-button-0004'; document.getElementById('copyButton').click(); return true")
        #expect(await rig.wait { rig.standInText == "fx-reveal-button-0004" }, "the page's copy reached the person's clipboard: \(rig.standInText ?? "nil")")
        let notices = try await rig.engine.takePageNotices(in: rig.session)
        #expect(notices.clipboardWrites.isEmpty && notices.withheldClipboardWrites == 0, "an agent was told of the person's writes: \(notices)")
        #expect(HandBack.unanswered == 0 && BeepAttribution.suppressedBeepCount(for: rig.view) == 0, "a key ended in the alert sound")

        // Hidden again: everything private at once, the keys do nothing, and the page's next copy goes to no one.
        rig.engine.conceal(rig.session)
        try await rig.expectPrivate("after the hide")
        #expect(!rig.engine.performRevealedEdit(.paste, in: rig.session))
        try await rig.script("document.documentElement.dataset.copyText = 'fx-reveal-after-0005'; document.getElementById('copyButton').click(); return true")
        _ = try await rig.waitForPage { $0.writes.count == 2 }
        try await Task.sleep(for: ClipboardCapture.quietPeriod + .milliseconds(300))
        #expect(rig.standInText == "fx-reveal-button-0004", "a write after the hide reached the person's clipboard")
        let after = try await rig.base.notices()
        #expect(after.clipboardWrites.isEmpty, "the write made just after the reveal reached the agent: \(after)")
        await rig.finish()
    }

    // MARK: Hidden sessions

    @Test("while a session is revealed, a hidden session's paste command is refused during the person's paste, its write during it ends the loan and is captured privately, its reads are refused; its copies never reach the person's clipboard; no agent sees the person's text",
          .runLimit(.minutes(2)), .runsAlone)
    func hiddenSessionsDuringAReveal() async throws {
        let rig = try await RevealRig.make("hidden sessions")
        let hidden = try await Rig.make(engine: rig.engine, server: rig.base.server, untouched: rig.untouched, page: "clipboard-reveal.html")
        _ = try await rig.script("document.getElementById('field').focus(); return true", in: hidden.view)
        #expect(NativePopupSuppression.isRevealed(rig.view) && !NativePopupSuppression.isRevealed(hidden.view))
        #expect(try await rig.engine.clipboardReadPolicy(of: hidden.session) == .refuse)

        // The hidden page's own reads: no DOM paste request, no paste command.
        let read = try await hidden.page("return await readClipboard('agent')")
        print("REVEAL-CLIPBOARD-RECORD hidden read during a reveal: \(read)")
        #expect(try await rig.page(hidden.view).reads.first?.name == "NotAllowedError")
        #expect(try await hidden.page("return document.execCommand('paste')") == .bool(false))

        // The same instant as the person's paste: a loan open exactly as their ⌘V opens it.
        let refused = PasteboardGate.refusedPasteCommandCount
        let abandoned = PasteboardGate.abandonedLoanCount
        let loan = try #require(RevealedEditing.lend(for: [rig.view]))
        #expect(loan.isOpen && NSPasteboard.general === PasteboardGate.loanBoard)
        #expect(PasteboardGate.loanBoard?.string(forType: .string) == RevealRig.personText)
        // Every paste entry point into the hidden view is refused before WebKit sees it.
        _ = hidden.view.perform(NSSelectorFromString("paste:"), with: nil)
        _ = hidden.view.perform(NSSelectorFromString("pasteAsPlainText:"), with: nil)
        hidden.view.doCommand(by: #selector(NSText.paste(_:)))
        #expect(hidden.view.tryToPerform(#selector(NSText.paste(_:)), with: nil))
        #expect(PasteboardGate.refusedPasteCommandCount == refused + 4, "refused \(PasteboardGate.refusedPasteCommandCount - refused)")
        // The hidden page writes while the loan is open: the loan ends, emptied, and the write lands on the capture board.
        _ = try await hidden.page("const f = document.getElementById('field'); f.value = 'fx-hidden-copy-0006'; f.select(); return document.execCommand('copy')")
        #expect(await rig.wait { !loan.isOpen }, "the hidden page's write did not end the loan")
        #expect(PasteboardGate.abandonedLoanCount == abandoned + 1 && (PasteboardGate.loanBoard?.pasteboardItems ?? []).isEmpty)
        #expect(NSPasteboard.general === PasteboardGate.captureBoard(.general))
        loan.end()
        try await Task.sleep(for: .milliseconds(300))
        var hiddenPage = try await rig.page(hidden.view)
        #expect(hiddenPage.pastes.isEmpty, "the hidden page got a paste: \(hiddenPage.pastes)")
        #expect(rig.standInText == RevealRig.personText, "the hidden page's write reached the person's clipboard")
        // Both sessions could have made that write, one of them the person's: kept private, the hidden session told only
        // that a write was withheld.
        let withheld = try await hidden.notices()
        print("REVEAL-CLIPBOARD-RECORD hidden write during the loan: \(withheld)")
        #expect(withheld.clipboardWrites.isEmpty && withheld.withheldClipboardWrites == 1, "\(withheld)")

        // A hidden copy outside a loan, while the revealed page is idle: private, never on the person's clipboard.
        _ = try await hidden.page("const f = document.getElementById('field'); f.value = 'fx-hidden-copy-0007'; f.select(); return document.execCommand('copy')")
        let second = try await hidden.notices()
        #expect(second.clipboardWrites.isEmpty && second.withheldClipboardWrites == 1, "\(second)")
        #expect(rig.standInText == RevealRig.personText)

        // The person's ⌘V right after: their clipboard still reaches the revealed page, and only it.
        #expect(try rig.press("v"))
        let page = try await rig.waitForPage { !$0.pastes.isEmpty }
        #expect(page.pastes == [.init(trusted: true, text: RevealRig.personText)])
        // A copy in the revealed page while the hidden session could also write stays private: neither the person's
        // clipboard nor an agent gets it.
        try await rig.script("const f = document.getElementById('field'); f.value = 'fx-reveal-ambiguous-0008'; f.select(); return true")
        let kept = ClipboardCapture.shared.keptPrivateCount
        #expect(try rig.press("c"))
        #expect(await rig.wait { ClipboardCapture.shared.keptPrivateCount == kept + 1 }, "the ambiguous copy was not kept private")
        #expect(rig.standInText == RevealRig.personText)

        // After the hide: the hidden view's paste reads nothing of the person's.
        rig.engine.conceal(rig.session)
        try await rig.expectPrivate("after the hide")
        _ = hidden.view.tryToPerform(#selector(NSText.paste(_:)), with: nil)
        try await Task.sleep(for: .milliseconds(500))
        hiddenPage = try await rig.page(hidden.view)
        #expect(!hiddenPage.pastes.contains { $0.text?.contains("fx-reveal") == true }, "the hidden page read the person's text: \(hiddenPage.pastes)")
        let last = try await hidden.engine.takePageNotices(in: hidden.session)
        let revealedNotices = try await rig.engine.takePageNotices(in: rig.session)
        for write in last.clipboardWrites + revealedNotices.clipboardWrites {
            #expect(write.text?.contains("fx-reveal") != true, "an agent got the person's text: \(write)")
        }
        for summary in (try? await hidden.engine.tabs(in: hidden.session)) ?? [] { try? await hidden.engine.closeTab(summary.tab) }
        await rig.finish()
    }

    // MARK: DOM paste and menus

    @Test("a revealed page's navigator.clipboard.readText() shows the person WebKit's Paste menu and, chosen, reads their clipboard lent for it; dismissed or after the hide it is refused; WebKit's context-menu Paste lends it too",
          .runLimit(.minutes(2)), .runsAlone)
    func revealedDOMPaste() async throws {
        let rig = try await RevealRig.make("revealed DOM paste")
        #expect(DOMPasteGate.areRequestsEnabled(in: rig.view.configuration.preferences) == true)
        let loans = PasteboardGate.loansMade
        let chosen = MenuSafetyNet.chosen.count
        let captured = ClipboardCapture.shared.capturedCount

        // Chosen: the menu's Paste item, as the person would pick it.
        MenuSafetyNet.chooser = { menu, _ in menu.items.firstIndex { DOMPasteGate.pasteMenuItem($0) == .domPasteRead } }
        try await rig.script("document.getElementById('readButton').click(); return true")
        var page = try await rig.waitForPage { !$0.reads.isEmpty }
        print("REVEAL-CLIPBOARD-RECORD DOM paste chosen: \(page.reads), menus \(MenuSafetyNet.chosen.suffix(1))")
        #expect(page.reads == [.init(source: "button", outcome: "resolved", text: RevealRig.personText, name: nil)])
        #expect(MenuSafetyNet.chosen.count == chosen + 1 && PasteboardGate.loansMade == loans + 1)
        #expect(await rig.wait { !PasteboardGate.isPersonClipboardLent }, "the loan ended after the read")

        // Dismissed: refused, as the person closing the menu would.
        MenuSafetyNet.chooser = { _, _ in nil }
        try await rig.script("document.getElementById('readButton').click(); return true")
        page = try await rig.waitForPage { $0.reads.count == 2 }
        #expect(page.reads.last?.name == "NotAllowedError", "\(page.reads)")

        // WebKit's context-menu Paste: the item's action lends the clipboard before WebKit grants the page access.
        let item = NSMenuItem(title: "Paste", action: nil, keyEquivalent: "")
        item.identifier = NSUserInterfaceItemIdentifier("WKMenuItemIdentifierPaste")
        #expect(DOMPasteGate.pasteMenuItem(item) == .contextPaste)
        NotificationCenter.default.post(name: NSMenu.willSendActionNotification, object: NSMenu(), userInfo: ["MenuItem": item])
        #expect(PasteboardGate.isPersonClipboardLent && PasteboardGate.loansMade == loans + 2)
        _ = rig.view.tryToPerform(#selector(NSText.paste(_:)), with: nil)
        page = try await rig.waitForPage { !$0.pastes.isEmpty }
        let focused = try await rig.script("return document.activeElement ? document.activeElement.id : 'none'") as? String
        print("REVEAL-CLIPBOARD-RECORD menu paste: pastes \(page.pastes), inputs \(page.inputs), focus \(focused ?? "nil"), loans \(PasteboardGate.loansMade - loans)")
        #expect(page.pastes == [.init(trusted: true, text: RevealRig.personText)])
        #expect(await rig.wait { !PasteboardGate.isPersonClipboardLent }, "the loan ended after the menu's paste")
        #expect(rig.standInText == RevealRig.personText && ClipboardCapture.shared.capturedCount == captured,
                "a loan's own writes reached the capture or the person's clipboard")
        let copyItem = NSMenuItem(title: "Copy", action: nil, keyEquivalent: "")
        copyItem.identifier = NSUserInterfaceItemIdentifier("WKMenuItemIdentifierCopy")
        #expect(DOMPasteGate.pasteMenuItem(copyItem) == nil)

        // Hidden: the request is refused with no menu at all.
        rig.engine.conceal(rig.session)
        try await rig.expectPrivate("after the hide")
        MenuSafetyNet.chooser = { _, _ in 0 }
        try await rig.script("document.getElementById('readButton').click(); return true")
        page = try await rig.waitForPage { $0.reads.count == 3 }
        #expect(page.reads.last?.name == "NotAllowedError" && MenuSafetyNet.chosen.count == chosen + 1, "\(page.reads)")
        // A menu Paste with nothing revealed lends nothing.
        NotificationCenter.default.post(name: NSMenu.willSendActionNotification, object: NSMenu(), userInfo: ["MenuItem": item])
        #expect(!PasteboardGate.isPersonClipboardLent && PasteboardGate.loansMade == loans + 2)
        await rig.finish(netMenus: 1)
    }

    // MARK: The gate's loan

    @Test("the loan boards: a paste's seeded past every change count a page could hold, joined by a second paste, ended by its last holder; a DOM paste read's at the capture board's count; paste commands refused for other views; never on a capture board",
          .runLimit(.minutes(1)))
    func loanBoard() async throws {
        let status = ClipboardCapture.shared.ensureInstalled()
        try #require(status.isProtecting, "\(status)")
        try #require(PasteCommandGuard.isInstalled)
        #expect(PasteCommandGuard.guardedSelectors.contains("paste:") && PasteCommandGuard.guardedSelectors.contains("doCommandBySelector:"),
                "\(PasteCommandGuard.guardedSelectors)")
        let untouched = Untouched()
        let standIn = NSPasteboard.withUniqueName()
        PasteboardGate.personEditingStandIn = standIn.name
        defer {
            PasteboardGate.personEditingStandIn = nil
            standIn.releaseGlobally()
        }
        PasteboardGate.forPersonEditing {
            standIn.clearContents()
            standIn.setString("fx-loan-0009", forType: .string)
            standIn.setString("<b>fx-loan-0009</b>", forType: .html)
        }
        let general = try #require(PasteboardGate.captureBoard(.general))
        let lentBoard = try #require(PasteboardGate.loanBoard)
        let view = NSView()
        let admitsView: @MainActor (NSView) -> Bool = { $0 === view }
        let firstLoan = PasteboardGate.lendPersonClipboard(allowingPastesInto: admitsView)
        let first = try #require(firstLoan)
        #expect(lentBoard.changeCount > general.changeCount, "the loan's change count is not past the capture board's")
        #expect(NSPasteboard.general === lentBoard && NSPasteboard(name: .general) === lentBoard)
        #expect(lentBoard.string(forType: .string) == "fx-loan-0009" && lentBoard.string(forType: .html) == "<b>fx-loan-0009</b>")
        #expect(!PasteboardGate.refusesPasteCommand(into: view) && PasteboardGate.refusesPasteCommand(into: NSView()))
        // Off the main thread the general name is the capture board's, loan or not.
        let offMain = await Task.detached { NSPasteboard.general.name }.value
        #expect(offMain == general.name)
        let secondLoan = PasteboardGate.lendPersonClipboard(allowingPastesInto: admitsView)
        let second = try #require(secondLoan)
        first.end()
        #expect(PasteboardGate.isPersonClipboardLent && second.isOpen, "the second holder lost the loan")
        second.end()
        #expect(!PasteboardGate.isPersonClipboardLent && (lentBoard.pasteboardItems ?? []).isEmpty)
        #expect(NSPasteboard.general === general && !PasteboardGate.refusesPasteCommand(into: NSView()))

        // A loan for a page's DOM paste read stands in at the general capture board's change count, on a board of its own.
        let readLoan = PasteboardGate.lendPersonClipboard(allowingPastesInto: admitsView, count: .matchingCapture)
        let read = try #require(readLoan)
        let matched = try #require(PasteboardGate.openLoanBoard)
        #expect(matched !== lentBoard && matched !== general && NSPasteboard.general === matched)
        #expect(matched.changeCount == general.changeCount && matched.string(forType: .string) == "fx-loan-0009")
        #expect(PasteboardGate.refusesPasteCommand(into: NSView()))
        read.end()
        #expect(!PasteboardGate.isPersonClipboardLent && NSPasteboard.general === general && PasteboardGate.openLoanBoard == nil)
        #expect((general.pasteboardItems ?? []).allSatisfy { $0.string(forType: .string) != "fx-loan-0009" })
        untouched.check()
    }
}
