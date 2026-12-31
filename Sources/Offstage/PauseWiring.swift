import Foundation
import HostShell
import MCPTools
import RelayWire
import Synchronization

/// The app's pause of every session (ofs-ml8.13): the one `SessionPause` every connection's tool calls read, kept in
/// settings.json so it survives a relaunch, and changed only by the person's Pause All Sessions and Resume All Sessions
/// (the status menu, or the reopen fallback window's copy of it), by the `offstage://pause` link (ofs-ml8.28), which only
/// pauses, and by the dev hook `offstage-mcp --dev-pause`. Any local process can open a link, an agent's shell included,
/// so no link ever ends a pause.
///
/// - **Read at launch.** The stored pause is read the first time anything asks: the icon's first refresh, as the shell
///   starts, or the first tool call. A stored pause stays on, so an agent that quits Offstage and lets launchd start it
///   again finds every session still paused.
/// - **Fails closed.** A settings.json that cannot be used (unreadable, not a JSON object, another version) cannot say
///   whether the pause was on, so every session starts paused and the log says why. A missing file is a first run and
///   starts unpaused. The pause then stays on even if the file is fixed later: Resume All Sessions ends it and, like any
///   change of a setting, replaces the unusable file.
/// - **Stored at each change**, through `SettingsStore` (versioned, 0600, written atomically, keys it does not know kept).
///   A write that fails keeps the change in memory until Offstage quits and is logged.
/// - **Logged** once per change, in the `host` category: who changed it and, on a resume, how many calls it refused.
///   No call's arguments and nothing of a page are logged.
final class AppPause: Sendable {
    /// What the tool handler reads on every call.
    let pause: SessionPause
    private let settings: SettingsStore
    private let log: @Sendable (_ message: String, _ isError: Bool) -> Void
    /// One change at a time from the switch to the file, so two changes cannot leave the file holding the older one.
    private let changes = Mutex<Void>(())
    /// Told each time a pause begins (`whenPaused`): the person approvals end the questions waiting (ofs-ml8.8).
    private let pauseObserver = Mutex<(@Sendable () -> Void)?>(nil)

    /// Who changes the pause, for the log line.
    enum Origin: String, Sendable {
        case menu = "the status menu"
        /// `offstage://pause` (ofs-ml8.28), which does what the menu's Pause All Sessions does. A link only pauses:
        /// `setPaused(false, from: .link)` is refused.
        case link = "an offstage:// link"
        case devHook = "the dev hook"
    }

    /// - Parameters:
    ///   - settings: Where the pause is stored (`allSessionsPaused` in settings.json).
    ///   - log: Writes one line of the app's log; `isError` for a pause that could not be stored or read. A test passes
    ///     its own.
    init(settings: SettingsStore, log: @escaping @Sendable (_ message: String, _ isError: Bool) -> Void = AppPause.hostLog) {
        self.settings = settings
        self.log = log
        pause = SessionPause(initiallyPaused: { AppPause.storedPause(in: settings, log: log) })
    }

    /// The pause stored in `settings`, read once at launch. A file that cannot be used reads as paused (fail closed),
    /// with an error line naming its problem; a stored pause reads as paused with a notice line.
    private static func storedPause(in settings: SettingsStore, log: @Sendable (_ message: String, _ isError: Bool) -> Void) -> Bool {
        let (stored, problem) = settings.snapshot
        if let problem {
            log("pause: every session is paused, since the stored pause cannot be read: \(problem); only Resume All Sessions ends it", true)
            return true
        }
        if stored.allSessionsPaused {
            log("pause: every session is still paused, as stored in settings.json; only Resume All Sessions ends it", false)
        }
        return stored.allSessionsPaused
    }

    /// The app's log: the host category, every part public, since it holds only fixed words, counts and why settings.json
    /// could not be read or written (a file error's description, never the file's contents).
    static let hostLog: @Sendable (String, Bool) -> Void = { message, isError in
        if isError {
            HostLog.host.error("\(message, privacy: .public)")
        } else {
            HostLog.host.notice("\(message, privacy: .public)")
        }
    }

    /// Sets what is called, with no lock held, each time a pause begins (from off to on), whoever turned it on.
    func whenPaused(_ handler: @escaping @Sendable () -> Void) {
        pauseObserver.withLock { $0 = handler }
    }

    /// Pauses (true) or resumes (false) every session, stores it and logs it. Asking for the state already in force
    /// changes, stores and logs nothing. A resume from a link changes nothing and logs an error line, since any local
    /// process can open a link. Returns the pause as `status` reports it, with whether this changed it.
    @discardableResult
    func setPaused(_ paused: Bool, from origin: Origin) -> PauseStatus {
        guard paused || origin != .link else {
            log("pause: a resume from \(origin.rawValue) was refused; only Resume All Sessions ends a pause", true)
            return status(changed: false)
        }
        let changed: Bool = changes.withLock { _ in
            let (before, changed) = pause.set(paused)
            guard changed else { return false }
            do {
                try settings.update { $0.allSessionsPaused = paused }
            } catch {
                log("pause: could not store the pause in settings.json (\((error as NSError).localizedDescription)); it applies until Offstage quits", true)
            }
            if paused {
                log("pause: every session paused from \(origin.rawValue)", false)
            } else {
                log("pause: every session resumed from \(origin.rawValue); \(before.refusedSincePaused) call(s) refused while paused", false)
            }
            return true
        }
        if changed, paused { pauseObserver.withLock { $0 }?() }
        return status(changed: changed)
    }

    /// The pause and its refusal counts, as `status` reports them; `changed` only for the dev hook's on and off.
    func status(changed: Bool? = nil) -> PauseStatus {
        let snapshot = pause.snapshot
        return PauseStatus(paused: snapshot.isPaused, refusedCalls: snapshot.refusedCalls,
                           refusedSincePaused: snapshot.refusedSincePaused, refusedByTool: snapshot.refusedByTool, changed: changed)
    }
}
