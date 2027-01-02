import AppKit
import Foundation
import SPIGuard
import Testing

@testable import HostShell

/// The reveal window (ofs-ml8.3), driven through the coordinator with a stand-in presenter: no window is ordered in, made
/// key or activated, and nothing reaches the window server.
@MainActor
private struct RevealRig {
    let counters = HostCounters()
    let presenter = StandInPresenter()
    let frames: RevealFrameMemory
    let coordinator: PersonWindowCoordinator
    let screens: [NSRect]

    init(screens: [NSRect] = [NSRect(x: 0, y: 0, width: 1440, height: 875)], frames: RevealFrameMemory? = nil) throws {
        let base = FileManager.default.temporaryDirectory.appending(path: "offstage-reveal-window-test-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        let state = StateDirectory(root: base.appending(path: "Offstage", directoryHint: .isDirectory))
        try state.prepare()
        let firstRun = FirstRunStore(stateDirectory: state)
        try firstRun.record(.skipped)
        let menu = StatusMenu()
        self.screens = screens
        self.frames = frames ?? RevealFrameMemory(stateDirectory: state)
        coordinator = PersonWindowCoordinator(
            counters: counters, presenter: presenter,
            statusMenu: .init(presence: { StatusItemPresence(isVisible: true, isInMenubar: true, systemVisibility: nil) }, menu: { menu.menu }),
            firstRunStore: firstRun, iconRenderer: nil, revealFrames: self.frames, screens: { screens })
    }

    func expectNothingShown(sourceLocation: SourceLocation = #_sourceLocation) {
        for window in presenter.presented + presenter.broughtForward {
            #expect(!window.isVisible, sourceLocation: sourceLocation)
            #expect(window.windowNumber <= 0, "the window reached the window server", sourceLocation: sourceLocation)
        }
    }
}

/// The page's view as a key equivalent sees it (ofs-ml8.14): like a web view holding the first responder, it takes a key it
/// has not seen (the page gets its keydown) and passes on the same key when it comes back (the page left it unhandled,
/// and WebKit re-sent it).
@MainActor
private final class KeyTakingPage: NSView {
    /// Whether the view takes a key the first time it sees it.
    var takesNewKeys = true
    private(set) var seen: [NSEvent] = []

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        defer { seen.append(event) }
        return takesNewKeys && !seen.contains { $0 === event }
    }
}

/// What the app's side of a reveal saw: the page's view, each close, and each edit the window sent.
@MainActor
private final class PageStandIn {
    let content: NSView
    var address: URL? = URL(string: "https://checkout.example:8443/pay?id=1")
    private(set) var closes: [Bool] = []
    private(set) var edits: [PersonEditingCommand] = []

    init(content: NSView = NSView(frame: NSRect(x: 0, y: 0, width: 1280, height: 800))) {
        self.content = content
    }

    /// The request the app makes. Its close handler records whether the content was still in the window then.
    func request(_ id: String = "claude-a", title: String = "Checkout bug") -> RevealRequest {
        let content = content
        return RevealRequest(claudeSessionID: id, title: title, content: content, contentSize: content.frame.size,
                             address: { [weak self] in self?.address }, onClose: { [weak self] in
                                 self?.closes.append(content.window != nil)
                                 // The app takes its pages back, as the engine's conceal does: the stage becomes the parked
                                 // window's content again, which takes it out of the person's window.
                                 content.removeFromSuperview()
                             }, performEdit: { [weak self] command in self?.edits.append(command) })
    }
}

/// A key-down event for a window that was never ordered in (window number 0), or for the window numbered `windowNumber`.
@MainActor
private func key(_ characters: String, _ flags: NSEvent.ModifierFlags = .command, windowNumber: Int = 0) throws -> NSEvent {
    let codes: [String: UInt16] = ["a": 0, "x": 7, "c": 8, "v": 9, "q": 12, "w": 13, "z": 6, "l": 37, ",": 43]
    return try #require(NSEvent.keyEvent(
        with: .keyDown, location: .zero, modifierFlags: flags, timestamp: 0, windowNumber: windowNumber, context: nil,
        characters: characters, charactersIgnoringModifiers: characters, isARepeat: false, keyCode: codes[characters] ?? 0))
}

@MainActor
@Suite("Reveal window, with a stand-in presenter (ofs-ml8.3)", .serialized)
struct RevealWindowTests {
    @Test("the panel is titled after the page's host and the session, its title hidden, closable and resizable with no minimize, out of the Window menu, kept when inactive")
    func panelChrome() throws {
        _ = NSApplication.shared
        let rig = try RevealRig()
        let page = PageStandIn()
        rig.coordinator.showReveal(page.request())
        let panel = try #require(rig.coordinator.revealPanel(for: "claude-a"))
        let controller = try #require(rig.coordinator.revealController(for: "claude-a"))
        #expect(panel.title == "checkout.example:8443, Session: Checkout bug", "the host of an https page, with its port, then the session")
        #expect(panel.accessibilityTitle() == panel.title)
        #expect(panel.titleVisibility == .hidden && panel.subtitle.isEmpty, "the origin field says where the page is, once")
        #expect(panel.defaultButtonCell == nil, "no default button: Return is the page's")
        #expect(panel.styleMask.contains(.titled) && panel.styleMask.contains(.closable) && panel.styleMask.contains(.resizable))
        #expect(!panel.styleMask.contains(.miniaturizable), "no minimize button")
        #expect(panel.isExcludedFromWindowsMenu)
        #expect(!panel.hidesOnDeactivate, "a person switching to another app for a code keeps the window")
        #expect(!panel.isReleasedWhenClosed && !panel.isFloatingPanel)
        #expect(panel.toolbar === controller.toolbar.toolbar && panel.toolbarStyle == .unified)
        #expect(panel.toolbar?.allowsUserCustomization == false)
        #expect(panel.collectionBehavior.contains(.moveToActiveSpace) && panel.collectionBehavior.contains(.fullScreenAuxiliary))
        #expect(panel.canBecomeKey && panel.canBecomeMain)
        #expect(page.content.superview === controller.pageContainer && panel.contentViewController === controller.split,
                "the page fills the window's page side, with nothing drawn around it")
        #expect(!(panel is PersonWindow), "the Edit keys are the page's (ofs-ml8.14), not a person field editor's")
        rig.expectNothingShown()
    }

    @Test("showing presents it in place, attributed, in a person span; choosing it again brings it forward, never a second")
    func presentsAttributed() throws {
        _ = NSApplication.shared
        let rig = try RevealRig()
        let page = PageStandIn()
        rig.coordinator.showReveal(page.request())
        let panel = try #require(rig.coordinator.revealPanel(for: "claude-a"))
        #expect(rig.presenter.presented.count == 1 && rig.presenter.presented.first === panel)
        #expect(rig.counters.isPersonWindow(panel))
        #expect(rig.counters.isRiderAnchor(panel), "the text input windows over it are the person's")
        #expect(rig.counters.scopes.isOpen(.humanReveal))
        #expect(rig.coordinator.revealedSessions == ["claude-a"])
        rig.coordinator.showReveal(page.request())
        #expect(rig.presenter.presented.count == 1, "never a second window for one session")
        #expect(rig.presenter.broughtForward.count == 1 && rig.presenter.broughtForward.first === panel)
        #expect(rig.coordinator.bringRevealForward("claude-a") && !rig.coordinator.bringRevealForward("claude-b"))
        rig.expectNothingShown()
    }

    @Test("the person's close hides the session first, with the page still in it, then closes, remembers the frame and yields")
    func personCloses() throws {
        _ = NSApplication.shared
        let rig = try RevealRig()
        let page = PageStandIn()
        rig.coordinator.showReveal(page.request())
        let panel = try #require(rig.coordinator.revealPanel(for: "claude-a"))
        let controller = try #require(panel.delegate as? RevealWindowController)
        panel.setFrame(NSRect(x: 100, y: 120, width: 900, height: 700), display: false)
        rig.presenter.runScheduled()
        #expect(controller.windowShouldClose(panel), "never refused: a refused close ends in the alert sound")
        #expect(page.closes == [true], "the close handler ran once, while the page was still in the window")
        #expect(rig.coordinator.revealedSessions.isEmpty && rig.coordinator.revealPanel(for: "claude-a") == nil)
        #expect(rig.frames.frame(for: "claude-a") == NSRect(x: 100, y: 120, width: 900, height: 700))
        #expect(rig.presenter.yields == 1, "activation goes back (the seam for ofs-ml8.15)")
        rig.presenter.runScheduled()
        #expect(!rig.counters.scopes.isOpen(.humanReveal), "the span closes after the grace")
        #expect(page.content.window !== panel)
        rig.expectNothingShown()
    }

    @Test("a handoff the session's row brings while the window is open shows its card through the shell's refresh, with Couldn't Do It; the row dropping it ends it")
    func handoffThroughTheRefresh() throws {
        _ = NSApplication.shared
        let rig = try RevealRig()
        let page = PageStandIn()
        var request = page.request()
        request.couldNotDoIt = {}
        rig.coordinator.showReveal(request)
        let controller = try #require(rig.coordinator.revealController(for: "claude-a"))
        func row(_ handoff: SessionHandoffRow?) -> SessionMenuRow {
            SessionMenuRow(title: "Checkout bug", subtitle: nil, badge: .shown, claudeSessionID: "claude-a", handoff: handoff)
        }
        rig.coordinator.refresh(sessionRows: [row(nil)])
        #expect(controller.items.isEmpty, "a reveal the person started has no handoff card")
        rig.coordinator.refresh(sessionRows: [row(SessionHandoffRow(reason: "Solve the captcha"))])
        guard case .handoff(let handoff, let endedAt)? = controller.items.first else {
            Issue.record("no handoff card: \(controller.items)")
            return
        }
        #expect(handoff == RevealHandoff(reason: "Solve the captcha") && endedAt == nil)
        let card = try #require(controller.sidebar.cardsStack.arrangedSubviews.first as? RevealCardView)
        #expect(card.content.answers.map(\.title) == ["Couldn't Do It", "Hand Back"])
        rig.coordinator.refresh(sessionRows: [row(nil)])
        guard case .handoff(_, let ended)? = controller.items.first else {
            Issue.record("the ended card went: \(controller.items)")
            return
        }
        #expect(ended != nil, "the row no longer carries it: it ended")
        rig.expectNothingShown()
    }

    @Test("a reveal the app ends itself closes without the close handler; the next one opens at the remembered frame")
    func appCloses() throws {
        _ = NSApplication.shared
        let rig = try RevealRig()
        let page = PageStandIn()
        rig.coordinator.showReveal(page.request())
        let panel = try #require(rig.coordinator.revealPanel(for: "claude-a"))
        panel.setFrame(NSRect(x: 200, y: 150, width: 800, height: 600), display: false)
        #expect(rig.coordinator.closeReveal("claude-a") && !rig.coordinator.closeReveal("claude-a"))
        #expect(page.closes.isEmpty, "the app hid it, so its close handler does not run")
        #expect(page.content.superview == nil, "the page's view is given back")
        rig.coordinator.showReveal(page.request())
        let reopened = try #require(rig.coordinator.revealPanel(for: "claude-a"))
        #expect(reopened !== panel)
        #expect(reopened.frame == NSRect(x: 200, y: 150, width: 800, height: 600), "at the last position and size")
        rig.expectNothingShown()
    }

    @Test("⌘W closes as the close button does, ⌘Q is the person's Quit, ⌘, opens Settings; Edit keys nothing took are answered; foreign keys are not")
    func keys() throws {
        _ = NSApplication.shared
        AppKitPatches.suppressAlertBeeps()
        let beeps = HostCounters().snapshot().alertBeepsSuppressed
        let rig = try RevealRig()
        let page = PageStandIn()
        rig.coordinator.showReveal(page.request())
        let panel = try #require(rig.coordinator.revealPanel(for: "claude-a"))
        var quits = 0, settings = 0
        panel.onQuitShortcut = { quits += 1 }
        panel.onSettingsShortcut = { settings += 1 }
        #expect(panel.performKeyEquivalent(with: try key("q")) && quits == 1)
        #expect(panel.performKeyEquivalent(with: try key(",")) && settings == 1)
        // The content takes no key, so an Edit key reaches the window unhandled and is answered (ofs-ml8.14).
        for characters in ["a", "c", "v"] {
            #expect(panel.performKeyEquivalent(with: try key(characters)), "\(characters) answered")
        }
        #expect(page.edits == [.selectAll, .copy, .paste])
        #expect(panel.performKeyEquivalent(with: try key("l")), "⌘L is the window's: the full address")
        #expect(page.edits == [.selectAll, .copy, .paste], "not an Edit key")
        let elsewhere = 987_654
        for characters in ["w", "q", ",", "a", "c", "v"] {
            #expect(!panel.performKeyEquivalent(with: try key(characters, windowNumber: elsewhere)), "\(characters) for another window")
        }
        #expect(!panel.performKeyEquivalent(with: try key("w", [.command, .shift])))
        #expect(quits == 1 && settings == 1 && page.closes.isEmpty && page.edits == [.selectAll, .copy, .paste])
        #expect(panel.performKeyEquivalent(with: try key("w")))
        #expect(page.closes == [true], "⌘W hid the session like the close button")
        #expect(rig.coordinator.revealPanel(for: "claude-a") == nil)
        #expect(HostCounters().snapshot().alertBeepsSuppressed == beeps, "no alert sound")
        rig.expectNothingShown()
    }

    @Test("an Edit key goes to the page first; only the same key handed back unhandled is answered with the edit, and always counts as handled (ofs-ml8.14)")
    func editKeysAfterThePage() throws {
        _ = NSApplication.shared
        AppKitPatches.suppressAlertBeeps()
        let beeps = HostCounters().snapshot().alertBeepsSuppressed
        let rig = try RevealRig()
        let content = KeyTakingPage(frame: NSRect(x: 0, y: 0, width: 1280, height: 800))
        let page = PageStandIn(content: content)
        rig.coordinator.showReveal(page.request())
        let panel = try #require(rig.coordinator.revealPanel(for: "claude-a"))
        #expect(content.superview === rig.coordinator.revealController(for: "claude-a")?.pageContainer)

        let cases: [(String, NSEvent.ModifierFlags, PersonEditingCommand)] = [
            ("z", .command, .undo), ("z", [.command, .shift], .redo), ("x", .command, .cut),
            ("c", .command, .copy), ("v", .command, .paste), ("a", .command, .selectAll),
        ]
        for (characters, flags, command) in cases {
            let event = try key(characters, flags)
            let before = page.edits.count
            // The page's turn: the view takes it, nothing is edited.
            #expect(panel.performKeyEquivalent(with: event), "\(command): the page took the key")
            #expect(page.edits.count == before, "\(command): edited before the page left it unhandled")
            // The page left it unhandled: WebKit re-sends the same event, the view passes it on, the window answers.
            #expect(panel.performKeyEquivalent(with: event), "\(command): answered at the hand-back")
            #expect(page.edits.count == before + 1 && page.edits.last == command, "\(command): \(page.edits)")
        }
        #expect(page.edits == cases.map(\.2))

        // A page that cancels the keydown: WebKit never re-sends it, so nothing more happens.
        let canceled = try key("v")
        #expect(panel.performKeyEquivalent(with: canceled))
        #expect(page.edits.count == cases.count, "a canceled key was edited")
        // A key for another window is not answered on either pass.
        let foreign = try key("v", windowNumber: 987_654)
        #expect(!panel.performKeyEquivalent(with: foreign) && !panel.performKeyEquivalent(with: foreign))
        #expect(page.edits.count == cases.count && content.seen.filter { $0 === foreign }.isEmpty)
        // With no edit handler the key is still answered, so it never ends in the alert sound.
        panel.onEditCommand = nil
        content.takesNewKeys = false
        #expect(panel.performKeyEquivalent(with: try key("c")))
        #expect(page.edits.count == cases.count)
        #expect(HostCounters().snapshot().alertBeepsSuppressed == beeps, "no alert sound")
        #expect(NSApp.mainMenu == nil, "no main menu")
        rig.expectNothingShown()
    }

    @Test("the origin field and the title follow the page's address at the refresh; a page with no host says Empty Page")
    func originFollows() throws {
        _ = NSApplication.shared
        let rig = try RevealRig()
        let page = PageStandIn()
        rig.coordinator.showReveal(page.request())
        let panel = try #require(rig.coordinator.revealPanel(for: "claude-a"))
        let controller = try #require(rig.coordinator.revealController(for: "claude-a"))
        #expect(controller.origin.security == .secure && controller.origin.site == "checkout.example")
        page.address = URL(string: "http://127.0.0.1:18461/handoff.html")
        rig.coordinator.refresh()
        #expect(controller.origin.security == .notSecure && controller.origin.site == "127.0.0.1", "a page that is not encrypted says so")
        #expect(controller.toolbar.originField.origin == controller.origin)
        #expect(panel.title == "127.0.0.1:18461, Session: Checkout bug" && panel.subtitle.isEmpty)
        page.address = URL(string: "about:blank")
        rig.coordinator.refresh()
        #expect(controller.origin.words == .emptyPage && panel.title == "Empty Page, Session: Checkout bug")
        rig.expectNothingShown()
    }

    @Test("two sessions get two windows, each closed on its own")
    func twoSessions() throws {
        _ = NSApplication.shared
        let rig = try RevealRig()
        let first = PageStandIn(), second = PageStandIn()
        rig.coordinator.showReveal(first.request("claude-a", title: "A"))
        rig.coordinator.showReveal(second.request("claude-b", title: "B"))
        #expect(rig.coordinator.revealedSessions == ["claude-a", "claude-b"])
        #expect(rig.presenter.presented.count == 2)
        rig.coordinator.closeReveal("claude-a")
        #expect(rig.coordinator.revealedSessions == ["claude-b"])
        #expect(rig.presenter.yields == 0, "the person still has a window open")
        rig.coordinator.closeReveal("claude-b")
        #expect(rig.presenter.yields == 1)
        rig.expectNothingShown()
    }
}

@MainActor
@Suite("Reveal window placement and frame memory (ofs-ml8.3)")
struct RevealPlacementTests {
    private let main = NSRect(x: 0, y: 0, width: 1440, height: 875)
    private let side = NSRect(x: 1440, y: 0, width: 1920, height: 1055)

    @Test("a first reveal is the page's size, fitted to 90% of the main display, at least the minimum, centered")
    func firstReveal() {
        #expect(RevealPlacement.contentSize(for: CGSize(width: 1280, height: 800), in: main) == CGSize(width: 1280, height: 788))
        #expect(RevealPlacement.contentSize(for: CGSize(width: 200, height: 100), in: main) == RevealPanel.minimumContentSize)
        let frame = RevealPlacement.frame(saved: nil, defaultSize: CGSize(width: 1000, height: 700), screens: [main, side])
        #expect(frame == NSRect(x: 220, y: 88, width: 1000, height: 700))
    }

    @Test("a saved frame is kept while its title bar is on a display, shrunk and moved to fit it, and dropped when off every display")
    func savedFrame() {
        let onSide = NSRect(x: 1600, y: 100, width: 1000, height: 800)
        #expect(RevealPlacement.frame(saved: onSide, defaultSize: .zero, screens: [main, side]) == onSide)
        let tooBig = NSRect(x: 100, y: -300, width: 2000, height: 1100)
        let fitted = RevealPlacement.frame(saved: tooBig, defaultSize: .zero, screens: [main])
        #expect(fitted == NSRect(x: 0, y: 0, width: 1440, height: 875), "the main display became smaller: \(fitted)")
        let gone = NSRect(x: 4000, y: 100, width: 800, height: 600)
        #expect(RevealPlacement.frame(saved: gone, defaultSize: CGSize(width: 800, height: 600), screens: [main, side])
            == NSRect(x: 320, y: 138, width: 800, height: 600), "the display it was on is gone: centered on the main one")
    }

    @Test("frames are kept per session in reveal-frames.json (0600), survive a new memory, and the oldest go past the limit")
    func memory() throws {
        let base = FileManager.default.temporaryDirectory.appending(path: "offstage-reveal-frames-test-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        let state = StateDirectory(root: base.appending(path: "Offstage", directoryHint: .isDirectory))
        try state.prepare()
        var clock = Date(timeIntervalSince1970: 1_800_000_000)
        let memory = RevealFrameMemory(stateDirectory: state, now: { clock })
        #expect(memory.frame(for: "claude-a") == nil)
        memory.remember(NSRect(x: 10, y: 20, width: 800, height: 600), for: "claude-a")
        memory.remember(NSRect(x: 30, y: 40, width: 900, height: 700), for: "claude-b")
        let file = state.root.appending(path: RevealFrameMemory.fileName)
        let attributes = try FileManager.default.attributesOfItem(atPath: file.path)
        #expect((attributes[.posixPermissions] as? NSNumber)?.intValue == 0o600)
        let reread = RevealFrameMemory(stateDirectory: state)
        #expect(reread.frame(for: "claude-a") == NSRect(x: 10, y: 20, width: 800, height: 600))
        #expect(reread.frame(for: "claude-b") == NSRect(x: 30, y: 40, width: 900, height: 700))
        for index in 0..<RevealFrameMemory.limit {
            clock = clock.addingTimeInterval(1)
            memory.remember(NSRect(x: index, y: 0, width: 500, height: 400), for: "claude-\(index)")
        }
        let trimmed = RevealFrameMemory(stateDirectory: state)
        #expect(trimmed.frame(for: "claude-a") == nil && trimmed.frame(for: "claude-b") == nil, "the oldest were dropped")
        #expect(trimmed.frame(for: "claude-0") != nil)
        try Data("not json".utf8).write(to: file)
        #expect(RevealFrameMemory(stateDirectory: state).frame(for: "claude-0") == nil, "an unreadable file starts empty")
    }
}

@MainActor
@Suite("The watchdog allows the revealed window and what AppKit shows for it (ofs-ml8.3)")
struct RevealWatchdogTests {
    @Test("small windows over a reveal window are the person's; large ones, small ones elsewhere and small ones over their other windows are steals")
    func riders() {
        var tally = WindowTally()
        let panel = CGRect(x: 100, y: 100, width: 1000, height: 700)
        let settings = CGRect(x: 3000, y: 100, width: 700, height: 500)
        tally.record(visible: [
            1: panel,
            2: CGRect(x: 400, y: 300, width: 66, height: 22),     // the input source indicator over a field
            3: CGRect(x: 1050, y: 760, width: 82, height: 50),    // the accent menu at the window's edge
            4: CGRect(x: 2000, y: 100, width: 66, height: 22),    // small, but away from the person's window
            5: CGRect(x: 150, y: 150, width: 600, height: 500),   // over it, but too large to be a text input window
            6: settings,                                          // Settings: the person's, but not a reveal window
            7: CGRect(x: 3100, y: 200, width: 66, height: 22),    // small, over Settings only
        ], personWindows: [1, 6], riderAnchors: [1])
        #expect(tally.attributed == [1, 2, 3, 6])
        #expect(tally.unattributed == [4, 5, 7])
        // With no reveal window on a display, nothing rides.
        var alone = WindowTally()
        alone.record(visible: [2: CGRect(x: 400, y: 300, width: 66, height: 22)], personWindows: [], riderAnchors: [1])
        #expect(alone.unattributed == [2])
        // A person's window that does not accept riders carries none, even over its own area.
        var plain = WindowTally()
        plain.record(visible: [1: panel, 2: CGRect(x: 400, y: 300, width: 66, height: 22)], personWindows: [1])
        #expect(plain.attributed == [1] && plain.unattributed == [2])
    }

    @Test("only the windows marked to accept riders are rider anchors, and only once they have a number")
    func riderAnchors() {
        let counters = HostCounters()
        let reveal = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 10, height: 10), styleMask: [.titled], backing: .buffered, defer: true)
        reveal.isReleasedWhenClosed = false
        let other = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 10, height: 10), styleMask: [.titled], backing: .buffered, defer: true)
        other.isReleasedWhenClosed = false
        counters.attributePersonWindow(reveal, acceptsRiders: true)
        counters.attributePersonWindow(other)
        #expect(counters.isPersonWindow(reveal) && counters.isPersonWindow(other))
        #expect(counters.isRiderAnchor(reveal) && !counters.isRiderAnchor(other))
        #expect(counters.riderAnchorNumbers().isEmpty, "a window never ordered in has no number")
    }

    @Test("the person's windows include their child windows and sheets, which a window never ordered in does not have")
    func childrenAndSheets() {
        let counters = HostCounters()
        let panel = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 10, height: 10), styleMask: [.titled], backing: .buffered, defer: true)
        panel.isReleasedWhenClosed = false
        counters.attributePersonWindow(panel)
        #expect(counters.personWindowNumbers().isEmpty, "a window never ordered in has no number")
    }

    @Test("the window list carries each visible window's bounds")
    func bounds() {
        let own: Int32 = 4242
        let displays = [CGRect(x: 0, y: 0, width: 1920, height: 1080)]
        let windows: [[String: Any]] = [
            [kCGWindowNumber as String: 7, kCGWindowOwnerPID as String: own, kCGWindowLayer as String: 0, kCGWindowAlpha as String: 1.0,
             kCGWindowBounds as String: CGRect(x: 10, y: 20, width: 300, height: 200).dictionaryRepresentation],
        ]
        #expect(OnScreenWindows.ownVisibleWindows(in: windows, ownProcessID: own, displays: displays) == [7: CGRect(x: 10, y: 20, width: 300, height: 200)])
    }
}
