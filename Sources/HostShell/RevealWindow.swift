import AppKit
import Foundation

/// What the app hands the shell to show a session to the person (ofs-ml8.3; docs/architecture.md, "Reveal and hide").
///
/// The shell knows nothing of web views: `content` is the view holding the session's live pages, which the engine has
/// already taken out of the session's parked window, and the shell only gives it a window.
public struct RevealRequest {
    /// The Claude session shown: the key the window and its remembered frame go by.
    public var claudeSessionID: String
    /// The window's title: the session's name, or its label when it has none (the menu row's title).
    public var title: String
    /// The view holding the session's live pages, as the window's content.
    public var content: NSView
    /// The content size a first reveal starts from (the page's viewport in the session's parked window).
    public var contentSize: CGSize
    /// The address of the page in front, for the window's subtitle; read when the window opens and once a second after.
    public var address: @MainActor () -> URL?
    /// The person closed the window (its close button or ⌘W). Runs before the window goes, while `content` is still its
    /// content: the app puts the pages back where they were, then the shell takes the window down and remembers its frame.
    public var onClose: @MainActor () -> Void
    /// One of the Edit menu's keys the person pressed in the page, which the page saw first and left unhandled
    /// (ofs-ml8.14): the app sends it to the revealed page, with the person's clipboard for a paste. Nil answers the key
    /// without editing.
    public var performEdit: (@MainActor (PersonEditingCommand) -> Void)?

    public init(claudeSessionID: String, title: String, content: NSView, contentSize: CGSize,
                address: @escaping @MainActor () -> URL? = { nil }, onClose: @escaping @MainActor () -> Void,
                performEdit: (@MainActor (PersonEditingCommand) -> Void)? = nil) {
        self.claudeSessionID = claudeSessionID
        self.title = title
        self.content = content
        self.contentSize = contentSize
        self.address = address
        self.onClose = onClose
        self.performEdit = performEdit
    }
}

/// The window a revealed session is shown in (ofs-ml8.3; docs/macos-design.md, "Reveal window").
///
/// - **A titled panel.** Its title is the session's name and its subtitle the address of the page in front, so the person
///   sees which site they type into. Standard chrome: a close button and a resizable frame, no minimize button (the zoom
///   button stays, since the panel is resizable), a unified toolbar that holds the title and subtitle, and the page as the
///   content with nothing drawn around it. No Window-menu entry (Offstage has no main menu, and the panel is excluded from
///   one).
/// - **It stays when Offstage is inactive.** The HIG hides a panel with its app, but a person in a handoff may switch to
///   another app to copy a code and come back, so `hidesOnDeactivate` is off.
/// - **Keys.** ⌘W closes it (hides the session), ⌘Q is the person's Quit and ⌘, opens Settings, as in Offstage's other
///   windows; these are answered before the page sees them, as a browser's own shortcuts are. The Edit menu's keys (⌘Z,
///   ⇧⌘Z, ⌘X, ⌘C, ⌘V, ⌘A; `PersonEditingCommand`) go to the page first, as in Safari: the web view takes the key and sends
///   the page its keydown. If the page cancels it, that is the end of it. If it leaves it unhandled, WebKit hands the key
///   back to AppKit, which offers it to this window again; the web view passes on a key it hands back, and the window then
///   answers it with the edit (`onEditCommand`: the app sends it to the page, with the person's clipboard for a paste,
///   ofs-ml8.14). An answered key always counts as handled, so none ends in the alert sound. A key sent to another window
///   (a key a page handed back from a parked session window) is never answered, and there is still no main menu, so an
///   agent's key in a hidden page never becomes an edit.
/// - **On the person's Space**, over a full-screen app too, like Offstage's other windows.
///
/// Building it shows nothing: it is deferred and reaches the window server only when the coordinator's presenter orders it
/// in.
@MainActor
final class RevealPanel: NSPanel {
    static let toolbarIdentifier = NSToolbar.Identifier("offstage.reveal")
    /// The smallest content a person can size it to.
    nonisolated static let minimumContentSize = NSSize(width: 480, height: 320)

    /// What ⌘, does; nil leaves the key to the page.
    var onSettingsShortcut: (@MainActor () -> Void)?
    /// What ⌘Q does; nil leaves the key to the page.
    var onQuitShortcut: (@MainActor () -> Void)?
    /// What an Edit menu key the page left unhandled does (`RevealRequest.performEdit`); nil answers it without editing.
    var onEditCommand: (@MainActor (PersonEditingCommand) -> Void)?

    init(title: String, contentSize: CGSize) {
        super.init(contentRect: NSRect(origin: .zero, size: contentSize), styleMask: [.titled, .closable, .resizable],
                   backing: .buffered, defer: true)
        self.title = title
        isReleasedWhenClosed = false
        hidesOnDeactivate = false
        isFloatingPanel = false
        becomesKeyOnlyIfNeeded = false
        isExcludedFromWindowsMenu = true
        collectionBehavior = [.moveToActiveSpace, .fullScreenAuxiliary]
        contentMinSize = Self.minimumContentSize
        titleVisibility = .visible
        toolbarStyle = .unified
        let toolbar = NSToolbar(identifier: Self.toolbarIdentifier)
        toolbar.allowsUserCustomization = false
        toolbar.autosavesConfiguration = false
        toolbar.displayMode = .iconOnly
        self.toolbar = toolbar
        setAccessibilityTitle(title)
    }

    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { true }

    /// True for a key sent to another window: one with a window number that is not this window's. A key built with no
    /// window (number 0), as the tests build them, is taken as this window's.
    func isForAnotherWindow(_ event: NSEvent) -> Bool {
        event.windowNumber > 0 && event.windowNumber != windowNumber
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        guard !isForAnotherWindow(event) else { return false }
        if event.type == .keyDown, answerShortcut(event) { return true }
        // The page first: a web view holding the first responder takes the key and sends the page its keydown. When the
        // page leaves it unhandled, WebKit sends the same key back through AppKit, the web view passes it on, and nothing
        // in the window takes it: that is the hand-back, answered with the edit.
        if super.performKeyEquivalent(with: event) { return true }
        guard let command = PersonEditingCommand(event: event) else { return false }
        onEditCommand?(command)
        return true
    }

    /// ⌘W, ⌘Q and ⌘, with no other modifier (Caps Lock, the numeric pad and Fn aside). Returns whether it answered.
    private func answerShortcut(_ event: NSEvent) -> Bool {
        let modifiers = event.modifierFlags.intersection(.deviceIndependentFlagsMask).subtracting([.capsLock, .numericPad, .function])
        guard modifiers == .command else { return false }
        switch event.charactersIgnoringModifiers {
        case "w":
            performClose(nil)
            return true
        case "q":
            guard let onQuitShortcut else { return false }
            onQuitShortcut()
            return true
        case ",":
            guard let onSettingsShortcut else { return false }
            onSettingsShortcut()
            return true
        default:
            return false
        }
    }
}

/// One revealed session's window: builds the panel, places it, keeps its subtitle current and takes it down
/// (ofs-ml8.3). The coordinator holds it while the window is open.
@MainActor
final class RevealWindowController: NSObject, NSWindowDelegate {
    let panel: RevealPanel
    let request: RevealRequest
    /// The person asked to close the window: the coordinator hides the session, then calls `close()`, all before AppKit
    /// closes it.
    private let onCloseRequest: @MainActor () -> Void
    private(set) var isClosed = false

    init(request: RevealRequest, frame: NSRect?, screens: [NSRect], onCloseRequest: @escaping @MainActor () -> Void) {
        self.request = request
        self.onCloseRequest = onCloseRequest
        panel = RevealPanel(title: request.title, contentSize: request.contentSize)
        super.init()
        panel.delegate = self
        panel.onEditCommand = request.performEdit
        panel.contentView = request.content
        place(saved: frame, screens: screens)
        refreshSubtitle()
    }

    /// The saved frame when it is still on a display, else the first reveal's: the page's size, fitted to the main display
    /// and centered on it.
    private func place(saved: NSRect?, screens: [NSRect]) {
        let main = screens.first ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
        panel.setContentSize(RevealPlacement.contentSize(for: request.contentSize, in: main))
        let frame = RevealPlacement.frame(saved: saved, defaultSize: panel.frame.size, screens: screens)
        panel.setFrame(frame, display: false)
    }

    /// Shows the address of the page in front as the subtitle (`RevealPlacement.subtitle`), when it changed.
    func refreshSubtitle() {
        let subtitle = RevealPlacement.subtitle(for: request.address()) ?? ""
        if panel.subtitle != subtitle { panel.subtitle = subtitle }
    }

    /// Ends a sheet on the window (the open panel of a page's file chooser) as canceled, so the page gets its answer before
    /// it leaves the window.
    func endSheet() {
        if let sheet = panel.attachedSheet { panel.endSheet(sheet, returnCode: .cancel) }
    }

    /// Takes the window down: a sheet on it is ended, the content is given back (the panel keeps an empty view), and the
    /// panel closes, unless AppKit is closing it already (the close button or ⌘W). Calling it again does nothing.
    func close() {
        guard !isClosed else { return }
        isClosed = true
        endSheet()
        if panel.contentView === request.content { panel.contentView = NSView(frame: request.content.frame) }
        if !isClosingByPerson { panel.close() }
    }

    /// True while AppKit closes the window for the person's close button or ⌘W.
    private var isClosingByPerson = false

    // MARK: NSWindowDelegate

    /// The close button and ⌘W: the coordinator hides the session first, while the pages are still in the window, then
    /// AppKit closes the window. Always true: a refused close would end in the alert sound (NSWindow.performClose).
    func windowShouldClose(_ sender: NSWindow) -> Bool {
        guard !isClosed else { return true }
        isClosingByPerson = true
        onCloseRequest()
        return true
    }
}

/// Where a reveal window opens and what its subtitle says (ofs-ml8.3). Pure, so it is tested without a display.
enum RevealPlacement {
    /// The share of the main display's visible frame a first reveal may take.
    static let maximumShare: CGFloat = 0.9

    /// `size` (the page's viewport) fitted into `visible`: at most `maximumShare` of it in each direction, and at least the
    /// panel's minimum.
    static func contentSize(for size: CGSize, in visible: NSRect) -> CGSize {
        let width = min(max(size.width, RevealPanel.minimumContentSize.width), visible.width * maximumShare)
        let height = min(max(size.height, RevealPanel.minimumContentSize.height), visible.height * maximumShare)
        return CGSize(width: width.rounded(), height: height.rounded())
    }

    /// The frame to open at. `saved` is the session's last frame: kept when its top edge (where the title bar is) lies on
    /// one of `screens` (their visible frames), shrunk to fit that screen if it has become smaller. Otherwise a frame of
    /// `defaultSize` centered on the first screen, the main display.
    static func frame(saved: NSRect?, defaultSize: CGSize, screens: [NSRect]) -> NSRect {
        if let saved, saved.width > 0, saved.height > 0,
           let screen = screens.first(where: { $0.contains(NSPoint(x: saved.midX, y: saved.maxY - 1)) }) {
            var frame = saved
            frame.size.width = min(frame.width, screen.width)
            frame.size.height = min(frame.height, screen.height)
            frame.origin.x = min(max(frame.minX, screen.minX), screen.maxX - frame.width)
            frame.origin.y = min(max(frame.minY, screen.minY), screen.maxY - frame.height)
            return frame
        }
        let main = screens.first ?? NSRect(origin: .zero, size: defaultSize)
        let width = min(defaultSize.width, main.width), height = min(defaultSize.height, main.height)
        return NSRect(x: (main.midX - width / 2).rounded(), y: (main.midY - height / 2).rounded(), width: width, height: height)
    }

    /// The subtitle for the page at `url`: the host (and a port other than the scheme's own) for https, the scheme too for
    /// anything else, so a page that is not encrypted says so; nil for no address or one with no host (`about:blank`).
    static func subtitle(for url: URL?) -> String? {
        guard let url, let scheme = url.scheme?.lowercased(), let host = url.host(percentEncoded: false), !host.isEmpty else {
            return nil
        }
        let port = url.port.map { ":\($0)" } ?? ""
        return scheme == "https" ? host + port : "\(scheme)://\(host)\(port)"
    }
}

/// The last frame of each session's reveal window, so a reveal reopens where the person left it (docs/macos-design.md,
/// "Reveal window", from the HIG's Launching page). Kept in the state folder (`reveal-frames.json`, 0600, written atomically)
/// so it survives a relaunch, as a session does; at most `limit` sessions, the most recently closed. Keyed by Claude session
/// id; a file that cannot be read starts empty and is replaced at the next save. Without a state folder (tests) it is kept in
/// memory only.
@MainActor
public final class RevealFrameMemory {
    public static let fileName = "reveal-frames.json"
    /// The most sessions remembered.
    public static let limit = 64

    private struct Entry: Codable, Equatable {
        var frame: [Double]
        var savedAt: Date
    }

    private struct File: Codable {
        var version = 1
        var frames: [String: Entry]
    }

    private let stateDirectory: StateDirectory?
    private let now: @MainActor () -> Date
    private var entries: [String: Entry]?

    public init(stateDirectory: StateDirectory?, now: @escaping @MainActor () -> Date = { Date() }) {
        self.stateDirectory = stateDirectory
        self.now = now
    }

    /// The session's last frame, or nil when it has none.
    public func frame(for claudeSessionID: String) -> NSRect? {
        guard let values = load()[claudeSessionID]?.frame, values.count == 4 else { return nil }
        return NSRect(x: values[0], y: values[1], width: values[2], height: values[3])
    }

    /// Remembers `frame` as the session's last, dropping the oldest beyond `limit`, and saves. A failed save keeps it in
    /// memory until the app quits.
    public func remember(_ frame: NSRect, for claudeSessionID: String) {
        var entries = load()
        entries[claudeSessionID] = Entry(frame: [frame.minX, frame.minY, frame.width, frame.height].map(Double.init), savedAt: now())
        if entries.count > Self.limit {
            let kept = entries.sorted { $0.value.savedAt > $1.value.savedAt }.prefix(Self.limit)
            entries = Dictionary(uniqueKeysWithValues: kept.map { ($0.key, $0.value) })
        }
        self.entries = entries
        guard let stateDirectory else { return }
        do {
            let encoder = JSONEncoder()
            encoder.dateEncodingStrategy = .iso8601
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            try stateDirectory.write(try encoder.encode(File(frames: entries)), named: Self.fileName)
        } catch {
            HostLog.host.error("cannot save the reveal window frames: \(String(describing: error), privacy: .private)")
        }
    }

    private func load() -> [String: Entry] {
        if let entries { return entries }
        var loaded: [String: Entry] = [:]
        if let url = stateDirectory?.root.appending(path: Self.fileName), let data = try? Data(contentsOf: url) {
            let decoder = JSONDecoder()
            decoder.dateDecodingStrategy = .iso8601
            loaded = (try? decoder.decode(File.self, from: data))?.frames ?? [:]
        }
        entries = loaded
        return loaded
    }
}
