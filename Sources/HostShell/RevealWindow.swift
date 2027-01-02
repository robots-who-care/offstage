import AppKit
import Foundation

/// What the app hands the shell to show a session to the person (ofs-ml8.3, ofs-0rs; docs/architecture.md, "Reveal and
/// hide" and "The session window").
///
/// The shell knows nothing of web views: `content` is the view holding the session's live pages (the stage), which the
/// engine has already taken out of the session's parked window, and the shell only gives it a window. Everything past
/// `performEdit` is optional, set after `init`: a window without it leaves the matching part out.
public struct RevealRequest {
    /// The Claude session shown: the key the window and its remembered frame go by.
    public var claudeSessionID: String
    /// The session's name, or its label when it has none (the menu row's title), until the menu's row says otherwise.
    public var title: String
    /// The view holding the session's live pages, as the window's page.
    public var content: NSView
    /// The content size a first reveal starts from (the page's viewport in the session's parked window).
    public var contentSize: CGSize
    /// The address of the page in front, for a page view that is not a web view.
    public var address: @MainActor () -> URL?
    /// The person closed the window (its close button, ⌘W, Hand Back or Couldn't Do It). Runs before the window goes,
    /// while `content` is still in it: the app puts the pages back where they were, then the shell takes the window down
    /// and remembers its frame.
    public var onClose: @MainActor () -> Void
    /// One of the Edit menu's keys the person pressed in the page, which the page saw first and left unhandled
    /// (ofs-ml8.14): the app sends it to the revealed page, with the person's clipboard for a paste. Nil answers the key
    /// without editing.
    public var performEdit: (@MainActor (PersonEditingCommand) -> Void)?

    /// The handoff the agent asked for (`request_human`) when the window opens for one: the window shows its card with
    /// Hand Back. Nil for a reveal the person started from the menu. From the first refresh on, the session's menu row
    /// keeps it current: a handoff the row carries shows (one that begins while the window is open too), and one the row
    /// drops has ended.
    public var handoff: RevealHandoff?
    /// Runs after `onClose` when the person closed the window any way but Couldn't Do It: the page is handed back.
    public var handedBack: (@MainActor () -> Void)?
    /// Runs after `onClose` when the person chose Couldn't Do It; nil leaves the button out.
    public var couldNotDoIt: (@MainActor () -> Void)?
    /// The session's tabs, in the engine's order; nil lists the pages on the stage.
    public var tabs: (@MainActor () -> [RevealTab])?
    /// Shows a tab that is not in the window (by `RevealTab.id`); nil dims those rows and says they open after the
    /// hand-back.
    public var showTab: (@MainActor (String) -> Void)?
    /// The person answered one of the session's questions in the window (the question's id and the answer).
    public var answer: (@MainActor (Int, SessionApprovalRow.Choice) -> Void)?
    /// Turns the session's read-only off (the person's control); nil leaves the button out.
    public var turnOffReadOnly: (@MainActor () -> Void)?
    /// Who turned read-only on and what it stopped; nil when the app has nothing to add to the menu row's read-only.
    public var readOnlyFacts: (@MainActor () -> RevealReadOnlyFacts?)?
    /// Since when the agent's actions are held and how often it tried to act; nil leaves the held note out.
    public var heldFacts: (@MainActor () -> RevealHeldFacts?)?
    /// The text of a dialog of the page held for the agent, which pauses the page; nil or empty when none is.
    public var heldDialog: (@MainActor () -> String?)?
    /// The window became key (true) or stopped being key (false), while it is open: the app's held-page reminder counts
    /// the time it is unfocused. Nil tells nothing.
    public var focusChanged: (@MainActor (Bool) -> Void)?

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

/// A key the session window answers before the page (ofs-0rs), as a browser answers its own shortcuts.
enum RevealKey: Equatable, CaseIterable {
    case back, forward, reload, address, zoomIn, zoomOut, actualSize, sidebar, nextTab, previousTab

    /// The key `event` stands for: ⌘[ ⌘] ⌘R ⌘L, ⌘+ (⌘= and ⇧⌘= too), ⌘−, ⌘0, ⌥⌘I, ⌃Tab and ⌃⇧Tab. Caps Lock, the numeric
    /// pad and Fn aside, no other modifier.
    init?(event: NSEvent) {
        guard event.type == .keyDown else { return nil }
        let modifiers = event.modifierFlags.intersection(.deviceIndependentFlagsMask).subtracting([.capsLock, .numericPad, .function])
        let characters = event.charactersIgnoringModifiers ?? ""
        switch modifiers {
        case .command:
            switch characters {
            case "[": self = .back
            case "]": self = .forward
            case "r": self = .reload
            case "l": self = .address
            case "=", "+": self = .zoomIn
            case "-": self = .zoomOut
            case "0": self = .actualSize
            default: return nil
            }
        case [.command, .shift]:
            guard characters == "+" || characters == "=" else { return nil }
            self = .zoomIn
        case [.command, .option]:
            // Option changes the character on most layouts; the key's code is the I key's.
            guard characters.lowercased() == "i" || event.keyCode == 34 else { return nil }
            self = .sidebar
        case .control:
            guard event.keyCode == 48 else { return nil }
            self = .nextTab
        case [.control, .shift]:
            guard event.keyCode == 48 else { return nil }
            self = .previousTab
        default:
            return nil
        }
    }
}

/// The window a revealed session is shown in (ofs-ml8.3, ofs-0rs).
///
/// - **A titled panel.** Standard chrome: a close button and a resizable frame, no minimize button (the zoom button stays,
///   since the panel is resizable), a unified toolbar with the page's origin, and the page beside a trailing sidebar
///   (`RevealWindowController`). The title is hidden, not shown twice: the toolbar's origin field says where the page is,
///   and the title, which VoiceOver and Mission Control read, is "<host>, Session: <name>". No Window-menu entry
///   (Offstage has no main menu, and the panel is excluded from one). No default button: Return is the page's.
/// - **It stays when Offstage is inactive.** The HIG hides a panel with its app, but a person in a handoff may switch to
///   another app to copy a code and come back, so `hidesOnDeactivate` is off.
/// - **Keys.** ⌘W closes it (hands the page back), ⌘Q is the person's Quit and ⌘, opens Settings, as in Offstage's other
///   windows; the browser's keys (`RevealKey`: ⌘[ ⌘] ⌘R ⌘L ⌘+ ⌘− ⌘0 ⌥⌘I ⌃Tab ⌃⇧Tab) are answered before the page sees
///   them too, as a browser's own shortcuts are. Escape in the sidebar gives the focus back to the page. The Edit menu's
///   keys (⌘Z, ⇧⌘Z, ⌘X, ⌘C, ⌘V, ⌘A; `PersonEditingCommand`) go to the page first, as in Safari: the web view takes the key
///   and sends the page its keydown. If the page cancels it, that is the end of it. If it leaves it unhandled, WebKit
///   hands the key back to AppKit, which offers it to this window again; the web view passes on a key it hands back, and
///   the window then answers it with the edit (`onEditCommand`: the app sends it to the page, with the person's clipboard
///   for a paste, ofs-ml8.14). With the focus in the window's own text instead (the address ⌘L selects in This Page), the
///   window edits that text: ⌘C copies its selection to the person's clipboard and ⌘A selects it all; the page never gets
///   the key. An answered key always counts as handled, so none ends in the alert sound. A key sent to
///   another window (a key a page handed back from a parked session window) is never answered, and there is still no
///   main menu, so an agent's key in a hidden page never becomes an edit.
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
    /// What an Edit menu key nothing in the window took does: the page's edit when the focus is in the page
    /// (`RevealRequest.performEdit`), else the window's own text's; nil answers it without editing.
    var onEditCommand: (@MainActor (PersonEditingCommand) -> Void)?
    /// What a browser key does; returns whether it answered it. Nil leaves the keys to the page.
    var onKey: (@MainActor (RevealKey) -> Bool)?
    /// Escape: returns whether it was answered (the focus was in the sidebar and went back to the page).
    var onEscape: (@MainActor () -> Bool)?
    /// A mouse-down in the window: the sidebar waits after a click in the page before it opens by itself.
    var onMouseDown: (@MainActor (NSEvent) -> Void)?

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
        titleVisibility = .hidden
        toolbarStyle = .unified
        defaultButtonCell = nil
        setAccessibilityTitle(title)
    }

    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { true }

    /// The field editor for the window's plain text fields (the selectable address), made on the first selection: its copy
    /// from the context menu reaches the person's clipboard, as in Offstage's other windows (`PersonFieldEditor`).
    private var personFieldEditor: PersonFieldEditor?

    override func fieldEditor(_ createFlag: Bool, for object: Any?) -> NSText? {
        guard PersonFieldEditor.edits(object) else { return super.fieldEditor(createFlag, for: object) }
        if personFieldEditor == nil, createFlag { personFieldEditor = PersonFieldEditor.make() }
        return personFieldEditor
    }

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

    /// ⌃Tab, ⌃⇧Tab and Escape reach a window as plain keys, not key equivalents, and the page would take them first: they
    /// are answered here, before the first responder sees them.
    override func sendEvent(_ event: NSEvent) {
        if answerBeforeDispatch(event) { return }
        super.sendEvent(event)
    }

    /// What `sendEvent` answers itself: ⌃Tab, ⌃⇧Tab and Escape (when the focus is in the sidebar); a mouse-down is noted.
    /// Returns whether the event was answered.
    func answerBeforeDispatch(_ event: NSEvent) -> Bool {
        switch event.type {
        case .keyDown where !isForAnotherWindow(event):
            if let key = RevealKey(event: event), key == .nextTab || key == .previousTab, onKey?(key) == true { return true }
            let modifiers = event.modifierFlags.intersection(.deviceIndependentFlagsMask).subtracting([.capsLock, .numericPad, .function])
            if event.keyCode == 53, modifiers.isEmpty, onEscape?() == true { return true }
        case .leftMouseDown, .rightMouseDown, .otherMouseDown:
            onMouseDown?(event)
        default:
            break
        }
        return false
    }

    /// ⌘W, ⌘Q and ⌘, with no other modifier (Caps Lock, the numeric pad and Fn aside), then the browser keys but the two
    /// that `sendEvent` answers. Returns whether it answered.
    private func answerShortcut(_ event: NSEvent) -> Bool {
        let modifiers = event.modifierFlags.intersection(.deviceIndependentFlagsMask).subtracting([.capsLock, .numericPad, .function])
        if modifiers == .command {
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
                break
            }
        }
        guard let key = RevealKey(event: event), key != .nextTab, key != .previousTab, let onKey else { return false }
        return onKey(key)
    }
}

/// Where a reveal window opens (ofs-ml8.3). Pure, so it is tested without a display.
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
}

/// The last frame of each session's reveal window, so a reveal reopens where the person left it (the HIG's Launching page),
/// and the session window's sidebar (ofs-0rs): its width and whether the person keeps it shown, one for the app. Kept in
/// the state folder (`reveal-frames.json`, 0600, written atomically) so it survives a relaunch, as a session does; at most
/// `limit` sessions, the most recently closed. Keyed by Claude session id; a file that cannot be read starts empty and is
/// replaced at the next save. Without a state folder (tests) it is kept in memory only.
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
        /// Absent in a file written before the sidebar existed.
        var sidebar: RevealSidebarPreference?
    }

    private let stateDirectory: StateDirectory?
    private let now: @MainActor () -> Date
    private var entries: [String: Entry]?
    private var sidebar: RevealSidebarPreference?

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
        save()
    }

    /// The sidebar as the person left it; the default (shown, at its least width) before they changed it.
    public var sidebarPreference: RevealSidebarPreference {
        _ = load()
        return sidebar ?? RevealSidebarPreference()
    }

    /// Remembers the sidebar's width and shown state, and saves when they changed.
    public func rememberSidebar(_ preference: RevealSidebarPreference) {
        _ = load()
        guard preference != sidebar else { return }
        sidebar = preference
        save()
    }

    private func save() {
        guard let stateDirectory else { return }
        do {
            let encoder = JSONEncoder()
            encoder.dateEncodingStrategy = .iso8601
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            try stateDirectory.write(try encoder.encode(File(frames: entries ?? [:], sidebar: sidebar)), named: Self.fileName)
        } catch {
            HostLog.host.error("cannot save the reveal window frames: \(String(describing: error), privacy: .private)") // l10n-ok: a log line
        }
    }

    private func load() -> [String: Entry] {
        if let entries { return entries }
        var loaded: [String: Entry] = [:]
        if let url = stateDirectory?.root.appending(path: Self.fileName), let data = try? Data(contentsOf: url) {
            let decoder = JSONDecoder()
            decoder.dateDecodingStrategy = .iso8601
            let file = try? decoder.decode(File.self, from: data)
            loaded = file?.frames ?? [:]
            sidebar = file?.sidebar
        }
        entries = loaded
        return loaded
    }
}

/// The session window's sidebar as the person left it (ofs-0rs): its width and whether they keep it shown.
public struct RevealSidebarPreference: Codable, Equatable, Sendable {
    public var width: Double
    public var isShown: Bool

    public init(width: Double = 280, isShown: Bool = true) {
        self.width = width
        self.isShown = isShown
    }
}

/// The Edit menu's keys for the session window's own text (ofs-0rs): the full address in This Page and in the origin
/// field's popover, which are selectable, not editable. Copy puts the selection on the person's clipboard through `copy`
/// (`RevealEnvironment.copy`), Select All selects the whole text, and the others do nothing; the caller answers the key
/// either way, so none ends in the alert sound.
@MainActor
enum RevealTextEditing {
    static func perform(_ command: PersonEditingCommand, in responder: NSResponder?, copy: @MainActor (String) -> Void) {
        guard let textView = responder as? NSTextView else { return }
        switch command {
        case .copy:
            let string = textView.string as NSString
            let selected = textView.selectedRanges.map(\.rangeValue)
                .filter { $0.length > 0 && NSMaxRange($0) <= string.length }
                .map { string.substring(with: $0) }
                .joined()
            if !selected.isEmpty { copy(selected) }
        case .selectAll:
            textView.selectAll(nil)
        case .cut, .paste, .undo, .redo:
            break
        }
    }
}
