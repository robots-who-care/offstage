import AppKit

/// Who asks Offstage to quit, as the quit warning sees it (ofs-aua). Only the person's own Quit can be warned about.
/// Every other way a quit starts goes on exactly as before and never reaches the warning: each asks AppKit to terminate
/// directly (or sends the quit event that makes AppKit ask), and `applicationShouldTerminate` answers it as it always has.
/// The decision still names them, so that the rule is written down and tested.
public enum QuitAsker: String, CaseIterable, Sendable, Equatable {
    /// The person, from Offstage's own controls: the status menu's Quit (⌘Q while the menu is open too), the fallback
    /// window's Quit, and ⌘Q in a window of Offstage's while it is the key window.
    case person
    /// macOS ending the session: a logout, restart or shutdown (`QuitOrigin.system`), which is answered at once and never
    /// cancelled.
    case system
    /// SIGTERM from launchd or `kill`: the SIGTERM path writes the stores and exits.
    case signal
    /// `offstage-mcp --dev-quit` (dev builds only).
    case devHook
    /// A quit Apple Event from another process with no quit reason: AppleScript's `quit`, a Homebrew cask's
    /// `uninstall quit:`.
    case otherProcess
}

/// One session Offstage hosts, as the quit warning counts and names it.
public struct QuitWarningSession: Sendable, Equatable {
    public var claudeSessionID: String
    /// The name the agent gave the session, nil while it has none.
    public var sessionName: String?
    /// The last path component of the session's project folder.
    public var projectFolder: String
    /// True when no helper is attached: nothing is using the session now, so the warning does not count it.
    public var isDetached: Bool

    public init(claudeSessionID: String, sessionName: String? = nil, projectFolder: String, isDetached: Bool = false) {
        self.claudeSessionID = claudeSessionID
        self.sessionName = sessionName
        self.projectFolder = projectFolder
        self.isDetached = isDetached
    }

    /// The session as the menu row knows it.
    public init(_ facts: SessionMenuFacts) {
        self.init(claudeSessionID: facts.claudeSessionID, sessionName: facts.sessionName, projectFolder: facts.projectFolder,
                  isDetached: facts.isDetached)
    }
}

/// What the quit warning says (ofs-aua): the alert's message, its informative text and its controls' titles.
///
/// The message counts the connected sessions; the informative text names them, one per line, then says what quitting
/// does to them. A session is named by the name its agent gave it, else by its project folder; two unnamed sessions of
/// one folder add their 6-character session ids, as the menu's rows do. At most `listLimit` lines name sessions: past
/// that the last line says how many more there are.
public struct QuitWarning: Sendable, Equatable {
    public static let quitTitle = "Quit"
    public static let cancelTitle = "Cancel"
    public static let suppressionTitle = "Don't ask again"
    /// The most lines the informative text gives to session names, the "and N more" line included.
    public static let listLimit = 5

    /// The connected sessions' labels, in the order given.
    public let sessionLabels: [String]

    public init(sessionLabels: [String]) {
        self.sessionLabels = sessionLabels
    }

    /// The warning for `sessions`, the connected ones only, in the order given.
    public init(sessions: [QuitWarningSession]) {
        self.init(sessionLabels: Self.labels(for: sessions.filter { !$0.isDetached }))
    }

    public var sessionCount: Int { sessionLabels.count }

    /// For example "2 sessions are using Offstage. Quit anyway?".
    public var messageText: String {
        sessionCount == 1
            ? "1 session is using Offstage. Quit anyway?"
            : "\(sessionCount) sessions are using Offstage. Quit anyway?"
    }

    /// The sessions, one per line, a blank line, then what quitting does to them.
    public var informativeText: String {
        let consequence = sessionCount == 1
            ? "Quitting closes its pages and stops any call it is making; Offstage starts again on its agent's next browser call."
            : "Quitting closes their pages and stops any calls they are making; Offstage starts again on an agent's next browser call."
        return (listedLines + ["", consequence]).joined(separator: "\n")
    }

    /// The lines that name the sessions: every label when they fit in `listLimit` lines, else the first
    /// `listLimit - 1` and a line saying how many more there are.
    public var listedLines: [String] {
        guard sessionLabels.count > Self.listLimit else { return sessionLabels }
        let shown = sessionLabels.prefix(Self.listLimit - 1)
        return Array(shown) + ["and \(sessionLabels.count - shown.count) more"]
    }

    /// Each session's label: its name, else its project folder, on one line. Unnamed sessions whose folder label is not
    /// unique among `sessions` add their 6-character session ids.
    static func labels(for sessions: [QuitWarningSession]) -> [String] {
        let bases = sessions.map { session -> (label: String, isNamed: Bool) in
            if let name = session.sessionName.map(oneLine), !name.isEmpty { return (name, true) }
            let folder = oneLine(session.projectFolder)
            return (folder.isEmpty ? shortID(session) : folder, false)
        }
        var counts: [String: Int] = [:]
        for base in bases { counts[base.label, default: 0] += 1 }
        return zip(sessions, bases).map { session, base in
            guard !base.isNamed, counts[base.label, default: 0] > 1, base.label != shortID(session) else { return base.label }
            return "\(base.label) · \(shortID(session))"
        }
    }

    private static func shortID(_ session: QuitWarningSession) -> String {
        String(session.claudeSessionID.prefix(SessionMenuRow.shortIDLength))
    }

    /// `text` with every line break as a space, so one session is one line of the list.
    private static func oneLine(_ text: String) -> String {
        text.split(whereSeparator: \.isNewline).joined(separator: " ").trimmingCharacters(in: .whitespaces)
    }
}

/// Whether the person's Quit warns first (ofs-aua): only the person's own Quit, only while the warning is on, and only
/// while at least one session has a helper attached (idle or driving; a detached session does not count).
public enum QuitWarningDecision: Sendable, Equatable {
    /// Why the quit goes on at once.
    public enum Skip: String, Sendable, Equatable {
        case notThePerson = "not the person's Quit"
        case turnedOff = "the warning is turned off"
        case noConnectedSession = "no session is connected"
    }

    /// Quit at once, exactly as before.
    case quitNow(Skip)
    /// Show the alert first; nothing of the quit starts until the person chooses Quit.
    case warn(QuitWarning)

    public static func decide(asker: QuitAsker, sessions: [QuitWarningSession], isEnabled: Bool) -> QuitWarningDecision {
        guard asker == .person else { return .quitNow(.notThePerson) }
        guard isEnabled else { return .quitNow(.turnedOff) }
        let warning = QuitWarning(sessions: sessions)
        return warning.sessionCount == 0 ? .quitNow(.noConnectedSession) : .warn(warning)
    }
}

/// The person's answer to the quit warning.
public enum QuitWarningAnswer: Sendable, Equatable {
    case quit(dontAskAgain: Bool)
    case cancel(dontAskAgain: Bool)

    /// Whether "Don't ask again" was checked when the person answered.
    public var dontAskAgain: Bool {
        switch self {
        case .quit(let dontAskAgain), .cancel(let dontAskAgain): dontAskAgain
        }
    }
}

/// The quit warning's alert (ofs-aua): a standard `NSAlert` with Quit (the default button, Return), Cancel (Escape) and
/// a "Don't ask again" checkbox, shown as a window of its own instead of through `runModal()`.
///
/// Without a modal loop the run loop goes on serving everything it serves while no alert is up: a logout's quit event,
/// the SIGTERM path's main-queue block, the helpers' traffic and the menu's refresh. So a logout, restart, shutdown or
/// SIGTERM that comes while the alert is up proceeds exactly as it would without it, and the coordinator takes the alert
/// down (`PersonWindowCoordinator.closeQuitWarning`). The buttons are pointed at this object rather than at the alert's
/// modal answer. VoiceOver reads the panel as a dialog: the message, the informative text, the buttons and the checkbox,
/// each by its own text.
///
/// Building it shows nothing: the alert's panel is deferred and reaches the window server only when the coordinator's
/// presenter orders it in (measured on macOS 27.3: the panel's window number stays -1 after `layout()`).
@MainActor
final class QuitWarningAlertController: NSObject {
    let warning: QuitWarning
    let alert: NSAlert
    private var answered: (@MainActor (QuitWarningAnswer) -> Void)?

    /// `answered` is called once, when the person chooses Quit or Cancel; never after `close()`.
    init(warning: QuitWarning, answered: @escaping @MainActor (QuitWarningAnswer) -> Void) {
        self.warning = warning
        self.answered = answered
        alert = NSAlert()
        super.init()
        alert.alertStyle = .warning
        alert.messageText = warning.messageText
        alert.informativeText = warning.informativeText
        let quit = alert.addButton(withTitle: QuitWarning.quitTitle)
        let cancel = alert.addButton(withTitle: QuitWarning.cancelTitle)
        // NSAlert gives the first button Return and a button titled Cancel Escape; both are set here so a change of
        // title cannot take them away.
        quit.keyEquivalent = "\r"
        cancel.keyEquivalent = "\u{1b}"
        for (index, button) in [quit, cancel].enumerated() {
            button.tag = index
            button.target = self
            button.action = #selector(chooseButton(_:))
        }
        alert.showsSuppressionButton = true
        alert.suppressionButton?.title = QuitWarning.suppressionTitle
        alert.suppressionButton?.state = .off
        alert.layout()
        // A panel hides while its app is inactive by default. Offstage has no Dock icon to bring it back with, so the
        // alert stays where it is when the person clicks another app, as the Settings window does.
        alert.window.hidesOnDeactivate = false
    }

    /// The alert's panel, which the coordinator presents and attributes.
    var window: NSWindow { alert.window }

    /// The Quit and Cancel buttons, in that order.
    var buttons: [NSButton] { alert.buttons }

    /// The "Don't ask again" checkbox.
    var suppressionButton: NSButton? { alert.suppressionButton }

    /// Quit or Cancel was chosen (a click, Return or Escape). (Not `perform(_:)`; see `MenuItemAction`.)
    @objc(chooseButton:) func chooseButton(_ sender: NSButton) {
        guard let answered else { return }
        self.answered = nil
        let dontAskAgain = alert.suppressionButton?.state == .on
        answered(sender.tag == 0 ? .quit(dontAskAgain: dontAskAgain) : .cancel(dontAskAgain: dontAskAgain))
    }

    /// Takes the alert down. After this the buttons answer nothing.
    func close() {
        answered = nil
        window.orderOut(nil)
    }
}
