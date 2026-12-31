import AppKit
import Darwin
import HostShell
import MCPTools
import OffstageIdentity

/// An `offstage://` link (ofs-ml8.28; docs/architecture.md, "Links and Shortcuts"): what Shortcuts' Open URL action, or a
/// person clicking a link in another app, can ask of Offstage. Each action does exactly what its menu item does:
///
/// | Link | Does what |
/// |---|---|
/// | `offstage://reveal?session=<id or name>` | choosing the session's row in the status menu |
/// | `offstage://settings`, `offstage://settings?pane=general\|profiles\|advanced\|about` | Settings… (at that pane) |
/// | `offstage://pause` | Pause All Sessions |
///
/// No link resumes. Any local process can open a link, an agent's shell included, so a link may stop every agent but never
/// let them act again: only the person's Resume All Sessions ends a pause. `offstage://resume`, in any form, is ignored
/// with a reason that says so.
///
/// A link is read strictly: the scheme and action are compared ignoring case, the action may be written as the host
/// (`offstage://pause`) or the path (`offstage:pause`), and anything else (another query item, a repeated one, a user,
/// port, fragment or a longer path, a session value over `longestSessionValue` characters) makes Offstage ignore the link.
enum OffstageLink: Equatable, Sendable {
    case reveal(session: String)
    case settings(pane: SettingsPane?)
    case pause

    /// What reading a link gave: an action, or why the link is ignored. The reason never repeats a value from the link, so
    /// the log holds no session id, name or folder.
    enum Reading: Equatable, Sendable {
        case link(OffstageLink)
        case ignored(String)
    }

    /// The longest `session` value read; a session id is 36 characters and a name at most 40.
    static let longestSessionValue = 200

    /// Why `offstage://resume`, in any form, does nothing.
    static let noResume = "no link resumes sessions: any app or script can open a link, so only Resume All Sessions in "
        + "Offstage's menu ends a pause"

    static func read(_ url: URL) -> Reading {
        guard let components = URLComponents(url: url, resolvingAgainstBaseURL: false),
              components.scheme?.lowercased() == OffstageIdentity.urlScheme else {
            return .ignored("not an \(OffstageIdentity.urlScheme):// link")
        }
        guard components.user == nil, components.password == nil, components.port == nil, components.fragment == nil else {
            return .ignored("the link has a user, port or fragment, which no action takes")
        }
        let action: String
        if let host = components.host, !host.isEmpty {
            guard components.path.isEmpty || components.path == "/" else {
                return .ignored("the link has a path after its action, which no action takes")
            }
            action = host.lowercased()
        } else {
            let path = components.path.drop { $0 == "/" }
            guard !path.isEmpty, !path.contains("/") else { return .ignored("the link names no action") }
            action = path.lowercased()
        }
        var items: [String: String?] = [:]
        for item in components.queryItems ?? [] {
            guard items.updateValue(item.value, forKey: item.name) == nil else {
                return .ignored("a query item is repeated")
            }
        }
        switch action {
        case "reveal":
            guard Set(items.keys) == ["session"] else { return .ignored("reveal takes one query item, session") }
            let value = (items["session"] ?? nil)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            guard !value.isEmpty else { return .ignored("reveal's session is empty") }
            guard value.count <= longestSessionValue else {
                return .ignored("reveal's session is longer than \(longestSessionValue) characters")
            }
            return .link(.reveal(session: value))
        case "settings":
            guard Set(items.keys).isSubset(of: ["pane"]) else { return .ignored("settings takes only the query item pane") }
            guard items.keys.contains("pane") else { return .link(.settings(pane: nil)) }
            guard let pane = (items["pane"] ?? nil).flatMap({ SettingsPane(rawValue: $0.lowercased()) }) else {
                return .ignored("settings' pane is not one of \(SettingsPane.allCases.map(\.rawValue).joined(separator: ", "))")
            }
            return .link(.settings(pane: pane))
        case "pause":
            guard items.isEmpty else { return .ignored("pause takes no query items") }
            return .link(.pause)
        case "resume":
            return .ignored(Self.noResume)
        default:
            return .ignored("not an action Offstage knows (reveal, settings or pause)")
        }
    }
}

/// A session a reveal link can name: every session the status menu lists, attached or detached.
struct LinkSessionCandidate: Equatable, Sendable {
    var claudeSessionID: String
    var sessionName: String?
}

/// Which session a reveal link's `session` value names.
enum LinkSessionMatch: Equatable, Sendable {
    case session(String)
    case none
    /// More than one session answers to the value; nothing is revealed.
    case ambiguous(Int)

    /// The value names a session by its full Claude session id, by the 6-character id its menu row shows (ids compared
    /// ignoring case), or by its name, compared as session names are for uniqueness (`SessionName.comparisonKey`: case
    /// and width folded, joiners and presentation selectors ignored). Exactly one session must answer, by any of the
    /// three; two or more is ambiguous.
    static func find(_ value: String, among candidates: [LinkSessionCandidate]) -> LinkSessionMatch {
        let lowered = value.lowercased()
        // A value longer than a name can be is never cut down to match one.
        let name = SessionName(sanitizing: value).flatMap { $0.wasShortened ? nil : $0.comparisonKey }
        var matched: [String] = []
        for candidate in candidates where !matched.contains(candidate.claudeSessionID) {
            let id = candidate.claudeSessionID.lowercased()
            let byID = id == lowered
            let byShortID = value.count == SessionMenuRow.shortIDLength && id.hasPrefix(lowered)
            let byName = name != nil && candidate.sessionName.map(SessionName.comparisonKey(of:)) == name
            if byID || byShortID || byName { matched.append(candidate.claudeSessionID) }
        }
        switch matched.count {
        case 0: return .none
        case 1: return .session(matched[0])
        default: return .ambiguous(matched.count)
        }
    }
}

/// Receives the app's `offstage://` links and does what each asks, as the matching menu item does (`OffstageLink`).
///
/// - **Who.** A link is something a person opened (a Shortcut, a click in another app), so each runs inside the
///   person-initiated span, held from the moment it is handled until its action has run (`beginPersonAction` and
///   `endPersonAction`): a window it shows is attributed as the menu's are, and a link that shows nothing (a pause, an
///   unknown session, an ignored link) gives activation back when it is done, so the person's keys never go to Offstage
///   with no window. Any local process can open a link, though, an agent's shell included, so no action here goes beyond
///   what the menu already gives a person, none lifts a pause (there is no resume seam), and nothing reaches a page or an
///   agent.
/// - **When.** Links that arrive before the launch has finished (the link that started the app) wait until it has, then
///   run in order.
/// - **The log** gets one line per link: the action or why it was ignored, and who sent it, never a session id, name or
///   folder. So a resume link, which does nothing, still names the process that tried it. The reveal and the pause add
///   their own lines, as for the menu.
@MainActor
final class AppLinks {
    struct Seams {
        /// The sessions the status menu lists now.
        var sessions: @MainActor () -> [LinkSessionCandidate]
        /// The status menu row's action: the app's reveal (`AppReveal.show`).
        var reveal: @MainActor (_ claudeSessionID: String) async -> Void
        /// Settings…, at a pane when the link names one.
        var showSettings: @MainActor (_ pane: SettingsPane?) -> Void
        /// Pause All Sessions. There is no resume: no link lifts a pause.
        var pauseAll: @MainActor () -> Void
        /// Opens and closes the person-initiated span around one link (`HostShell.beginLink`, `endLink`).
        var beginPersonAction: @MainActor () -> Void
        var endPersonAction: @MainActor () -> Void
    }

    private let seams: Seams
    private let log: @MainActor (String) -> Void
    private var pending: [(url: URL, sender: String?)] = []
    private(set) var isLaunchFinished = false
    /// The latest reveal a link started, for tests to await.
    private(set) var revealTask: Task<Void, Never>?

    init(seams: Seams, log: @escaping @MainActor (String) -> Void = { HostLog.host.notice("\($0, privacy: .public)") }) {
        self.seams = seams
        self.log = log
    }

    /// Links received before the launch finished, still waiting.
    var hasPending: Bool { !pending.isEmpty }

    /// The links still waiting, in order, with who sent each: what a copy a person started hands to launchd's copy
    /// (ofs-y16). They stay here, so that they run in this copy if the hand-over does not go through.
    var pendingLinks: [(url: URL, sender: String?)] { pending }

    /// Handles links from Launch Services; `sender` names the process that sent them, for the log.
    func receive(_ urls: [URL], sender: String?) {
        guard isLaunchFinished else {
            pending += urls.map { ($0, sender) }
            return
        }
        for url in urls { run(url, sender: sender) }
    }

    /// The launch has finished: runs the links that came with it, in order, and every later one at once.
    func launchFinished() {
        guard !isLaunchFinished else { return }
        isLaunchFinished = true
        let waiting = pending
        pending = []
        for link in waiting { run(link.url, sender: link.sender) }
    }

    private func run(_ url: URL, sender: String?) {
        let from = sender.map { " (sent by \($0))" } ?? ""
        seams.beginPersonAction()
        switch OffstageLink.read(url) {
        case .ignored(let reason):
            log("link ignored\(from): \(reason)")
        case .link(.pause):
            log("link: pause every session\(from)")
            seams.pauseAll()
        case .link(.settings(let pane)):
            log("link: open Settings\(pane.map { " at \($0.title)" } ?? "")\(from)")
            seams.showSettings(pane)
        case .link(.reveal(let value)):
            switch LinkSessionMatch.find(value, among: seams.sessions()) {
            case .none:
                log("link: reveal ignored\(from): no session has that id or name")
            case .ambiguous(let count):
                log("link: reveal ignored\(from): \(count) sessions answer to that value")
            case .session(let claudeSessionID):
                log("link: reveal a session\(from)")
                let seams = seams
                revealTask = Task { @MainActor in
                    await seams.reveal(claudeSessionID)
                    seams.endPersonAction()
                }
                return
            }
        }
        seams.endPersonAction()
    }
}

/// The process that sent the Apple event AppKit is handling now (the open of a link), for the log; nil when the event
/// carries no sender. It is read at receipt: `open` usually exits as soon as it has sent the link, so a name that cannot be
/// found any more means the sender has exited, and the line says so.
enum LinkSender {
    static func current() -> String? {
        guard let event = NSAppleEventManager.shared().currentAppleEvent, let pid = senderPID(of: event) else { return nil }
        return describe(pid: pid, name: name(of: pid))
    }

    /// The log text for a sender: `name (pid N)`, or, when no name could be read, that the process has exited.
    static func describe(pid: pid_t, name: String?) -> String {
        if let name, !name.isEmpty { return "\(name) (pid \(pid))" }
        return "a process that has exited (pid \(pid))"
    }

    /// The sender's pid: from its audit token (the kernel's record of who sent the event) when the event has one, else
    /// from the pid attribute.
    private static func senderPID(of event: NSAppleEventDescriptor) -> pid_t? {
        if let token = event.attributeDescriptor(forKeyword: AEKeyword(keySenderAuditTokenAttr))?.data,
           let pid = pid(inAuditToken: token) {
            return pid
        }
        guard let pid = event.attributeDescriptor(forKeyword: AEKeyword(keySenderPIDAttr))?.int32Value, pid > 0 else { return nil }
        return pid
    }

    /// `audit_token_t` is eight 32-bit words; the pid is the sixth (`audit_token_to_pid`).
    static func pid(inAuditToken data: Data) -> pid_t? {
        guard data.count == 8 * MemoryLayout<UInt32>.size else { return nil }
        let pid = data.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: 5 * MemoryLayout<UInt32>.size, as: Int32.self) }
        return pid > 0 ? pid : nil
    }

    private static func name(of pid: pid_t) -> String? {
        if let name = NSRunningApplication(processIdentifier: pid)?.localizedName { return name }
        var buffer = [CChar](repeating: 0, count: 256)
        guard proc_name(pid, &buffer, UInt32(buffer.count)) > 0 else { return nil }
        return String(decoding: buffer.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self)
    }
}
