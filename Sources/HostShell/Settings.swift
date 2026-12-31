import Foundation
import Synchronization

/// How long a session is kept after Claude Code detaches from it (ofs-ml8.19): the
/// General pane's one setting. The default is 24 hours.
public enum DetachedKeep: Int, CaseIterable, Sendable, Equatable {
    case oneHour = 3_600
    case eightHours = 28_800
    case oneDay = 86_400
    case threeDays = 259_200
    case oneWeek = 604_800

    public static let standard = DetachedKeep.oneDay

    public var seconds: TimeInterval { TimeInterval(rawValue) }

    /// The words the pop-up button shows.
    public var title: String {
        switch self {
        case .oneHour: "1 hour"
        case .eightHours: "8 hours"
        case .oneDay: "24 hours"
        case .threeDays: "3 days"
        case .oneWeek: "1 week"
        }
    }
}

/// One profile's tool switches, as the Profiles pane stores them. Keyed in `OffstageSettings.profiles` by the profile's
/// identity (`ProfileIdentity.storeKey` in MCPHost), never by its name: a folder profile's name carries only part of its
/// key. `name` is kept for the pane, which lists a switched profile even when no session uses it now.
public struct ProfileToolSettings: Sendable, Equatable {
    public var name: String
    /// Whether the `evaluate` tool may run in this profile's sessions. On by default.
    public var allowsEvaluate: Bool
    /// Whether this profile's sessions start read-only (ofs-5uz.32): the entry's `readOnly`. Off by default. Set in the
    /// file for now; the Profiles pane keeps it when it changes the entry's other switches.
    public var startsReadOnly: Bool
    /// Whether this profile's browsers use its saved logins (ofs-5mq.3): false when the entry's `savedLogins` is false, and
    /// then each new browser starts signed out and keeps nothing after its session ends. On by default. Set in the file
    /// for now; the Profiles pane keeps it when it changes the entry's other switches.
    public var keepsSavedLogins: Bool

    public init(name: String, allowsEvaluate: Bool = true, startsReadOnly: Bool = false, keepsSavedLogins: Bool = true) {
        self.name = name
        self.allowsEvaluate = allowsEvaluate
        self.startsReadOnly = startsReadOnly
        self.keepsSavedLogins = keepsSavedLogins
    }
}

/// A pane of the Settings window, in toolbar order. About comes last (ofs-ml8.22).
public enum SettingsPane: String, CaseIterable, Sendable, Equatable {
    case general, profiles, advanced, about

    /// The toolbar label and the window title while the pane shows.
    public var title: String {
        switch self {
        case .general: "General"
        case .profiles: "Profiles"
        case .advanced: "Advanced"
        case .about: "About"
        }
    }

    /// The SF Symbol of the toolbar item.
    var symbolName: String {
        switch self {
        case .general: "gearshape"
        case .profiles: "person.2"
        case .advanced: "gearshape.2"
        case .about: "info.circle"
        }
    }
}

/// What the person has set in the Settings window (ofs-ml8.19). Everything has a default, so a missing or unusable file
/// means the defaults.
public struct OffstageSettings: Sendable, Equatable {
    public static let currentVersion = 1

    public var detachedKeep: DetachedKeep
    /// Tool switches by profile identity (`storeKey`). A profile with no entry allows everything.
    public var profiles: [String: ProfileToolSettings]
    /// The pane the Settings window showed last, restored when it opens again.
    public var lastPane: SettingsPane?
    /// Whether the person's Quit asks first while a Claude Code session is connected (ofs-aua). On by default; the quit
    /// warning's "Don't ask again" turns it off, and the General pane's switch shows and changes it.
    public var warnsBeforeQuitting: Bool
    /// Whether the person has paused every session from the status menu (ofs-ml8.13). Off by default. It is kept here so
    /// a relaunch, an agent's included, keeps the pause: only the person's Resume All Sessions ends it.
    public var allSessionsPaused: Bool

    public init(
        detachedKeep: DetachedKeep = .standard, profiles: [String: ProfileToolSettings] = [:], lastPane: SettingsPane? = nil,
        warnsBeforeQuitting: Bool = true, allSessionsPaused: Bool = false
    ) {
        self.detachedKeep = detachedKeep
        self.profiles = profiles
        self.lastPane = lastPane
        self.warnsBeforeQuitting = warnsBeforeQuitting
        self.allSessionsPaused = allSessionsPaused
    }

    /// Whether `evaluate` may run in the profile with identity `storeKey`.
    public func allowsEvaluate(storeKey: String) -> Bool {
        profiles[storeKey]?.allowsEvaluate ?? true
    }

    /// Whether the sessions of the profile with identity `storeKey` start read-only (ofs-5uz.32).
    public func startsReadOnly(storeKey: String) -> Bool {
        profiles[storeKey]?.startsReadOnly ?? false
    }

    /// Whether the browsers of the profile with identity `storeKey` use its saved logins (ofs-5mq.3).
    public func keepsSavedLogins(storeKey: String) -> Bool {
        profiles[storeKey]?.keepsSavedLogins ?? true
    }
}

/// Keeps `OffstageSettings` in `settings.json` in the state folder (0600, written atomically by `StateDirectory.write`).
///
/// ```json
/// {"version": 1, "detachedKeepSeconds": 86400,
///  "profiles": {"name:work": {"name": "work", "tools": {"evaluate": false}, "readOnly": true, "savedLogins": false}},
///  "settingsPane": "profiles", "warnBeforeQuitting": true, "allSessionsPaused": false}
/// ```
///
/// - Read once, on first use, and kept in memory: every reader (the policy provider on each tool call, the ledger at each
///   detach, the window) reads the copy in memory, so a change made through `update` applies at the next read, with no
///   restart. The app is the file's only writer.
/// - Keys this version does not know are kept when it writes, at the top level, in each profile and in `tools`, so a
///   later version's settings survive a round trip through this one. A profile entry removed in memory is removed from
///   the file, unknown keys and all.
/// - A file that cannot be read or decoded gives the defaults and a `problem`; it is replaced only when the person changes
///   a setting. A value that is not one of the offered choices (a keep time of 2 hours) reads as its default. While
///   there is a problem the tools a profile can switch off are refused (the app's policy provider, ofs-dc5), so the file
///   is read again at each use until it can be used: a file fixed or removed by hand applies at the next read. A missing
///   file is not a problem (the first run): the defaults apply.
/// - A failed write keeps the change in memory, so it applies until Offstage quits, and throws so the window can say so.
public final class SettingsStore: Sendable {
    public static let fileName = "settings.json"

    public let stateDirectory: StateDirectory

    private struct Loaded: Sendable {
        var settings: OffstageSettings
        /// The file as last read or written, so a write keeps what this version does not know.
        var raw: Data?
        var problem: String?
    }

    private let loaded = Mutex<Loaded?>(nil)
    private let writeLock = Mutex<Void>(())
    private let keepObservers = Mutex<[@Sendable () -> Void]>([])

    public init(stateDirectory: StateDirectory) {
        self.stateDirectory = stateDirectory
    }

    public var fileURL: URL { stateDirectory.root.appending(path: Self.fileName) }

    /// The settings in force now.
    public var current: OffstageSettings {
        loaded.withLock { state in Self.ensure(&state, from: fileURL).settings }
    }

    /// Why the file could not be used, if it could not (the defaults are in force).
    public var problem: String? {
        loaded.withLock { state in Self.ensure(&state, from: fileURL).problem }
    }

    /// The settings in force and the file's problem, from one read: what the policy provider asks on each call.
    public var snapshot: (settings: OffstageSettings, problem: String?) {
        loaded.withLock { state in
            let current = Self.ensure(&state, from: fileURL)
            return (current.settings, current.problem)
        }
    }

    /// The keep time in force now, in seconds. Read at each detach.
    public var detachedKeepSeconds: TimeInterval { current.detachedKeep.seconds }

    /// Calls `observer` after each `update` that changes the keep time, as soon as the change is in memory (a failed write
    /// does not hold it back). It runs on the updating thread and must only schedule work.
    public func onDetachedKeepChange(_ observer: @escaping @Sendable () -> Void) {
        keepObservers.withLock { $0.append(observer) }
    }

    /// Changes the settings in memory, then writes the file. The change applies at once, even when the write throws.
    /// `change` runs under the store's lock, so it must not read the store itself.
    public func update(_ change: (inout OffstageSettings) -> Void) throws {
        // One writer at a time from the in-memory change to the file, so two updates cannot land out of order and leave
        // the older file over the newer. `loaded` stays a leaf lock: readers never wait for a write.
        try writeLock.withLock { _ in
            let (settings, raw, keepChanged): (OffstageSettings, Data?, Bool) = loaded.withLock { state in
                var current = Self.ensure(&state, from: fileURL)
                let before = current.settings.detachedKeep
                change(&current.settings)
                state = current
                return (current.settings, current.raw, current.settings.detachedKeep != before)
            }
            if keepChanged { for observer in keepObservers.withLock({ $0 }) { observer() } }
            let data = try Self.encode(settings, over: raw)
            try stateDirectory.write(data, named: Self.fileName)
            loaded.withLock { state in
                state?.raw = data
                state?.problem = nil
            }
        }
    }

    /// The state in memory, reading the file on first use, and again at each use while it could not be used (ofs-dc5).
    /// A file still unusable keeps what is in memory (a change whose write failed applies until Offstage quits), with
    /// the newest reason; one that can be used now, or is gone, replaces it.
    private static func ensure(_ state: inout Loaded?, from url: URL) -> Loaded {
        if let current = state, current.problem == nil { return current }
        let fresh = read(url)
        guard var current = state, fresh.problem != nil else {
            state = fresh
            return fresh
        }
        current.problem = fresh.problem
        state = current
        return current
    }

    // MARK: The file

    private static func read(_ url: URL) -> Loaded {
        // Only a file that is not there is "missing" (a first run: the defaults, no problem). Any other failure, a dangling
        // link or a folder that cannot be searched included, is a problem, so the switchable tools stay refused (ofs-dc5).
        let data: Data
        do {
            data = try Data(contentsOf: url)
        } catch {
            if isNoSuchFile(error) { return Loaded(settings: OffstageSettings()) }
            return Loaded(settings: OffstageSettings(), problem: "settings.json cannot be read (\((error as NSError).localizedDescription))")
        }
        guard let top = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
            return Loaded(settings: OffstageSettings(), problem: "settings.json is not a JSON object")
        }
        guard let version = integer(top["version"]), version == OffstageSettings.currentVersion else {
            return Loaded(settings: OffstageSettings(), problem: "settings.json's \"version\" is not \(OffstageSettings.currentVersion)")
        }
        return Loaded(settings: decode(top), raw: data)
    }

    /// Whether `error` says the file does not exist (ENOENT), as opposed to existing but unreadable. A dangling symbolic link
    /// reads as no such file too, so it is checked apart: a link whose target is gone is a problem, not a first run.
    private static func isNoSuchFile(_ error: Error) -> Bool {
        let error = error as NSError
        let posix = (error.userInfo[NSUnderlyingErrorKey] as? NSError).flatMap { $0.domain == NSPOSIXErrorDomain ? $0.code : nil }
        let noSuchFile = (error.domain == NSCocoaErrorDomain && error.code == NSFileReadNoSuchFileError && (posix == nil || posix == Int(ENOENT)))
            || (error.domain == NSPOSIXErrorDomain && error.code == Int(ENOENT))
        guard noSuchFile, let path = error.userInfo[NSFilePathErrorKey] as? String ?? (error.userInfo[NSURLErrorKey] as? URL)?.path else {
            return noSuchFile
        }
        // lstat succeeds on a dangling link: something is there, so it is not a missing file.
        var info = stat()
        return lstat(path, &info) != 0
    }

    static func decode(_ top: [String: Any]) -> OffstageSettings {
        var settings = OffstageSettings()
        if let seconds = integer(top[Key.keep]), let keep = DetachedKeep(rawValue: seconds) { settings.detachedKeep = keep }
        for (storeKey, value) in top[Key.profiles] as? [String: Any] ?? [:] {
            guard let entry = value as? [String: Any] else { continue }
            let tools = entry[Key.tools] as? [String: Any] ?? [:]
            settings.profiles[storeKey] = ProfileToolSettings(
                name: entry[Key.name] as? String ?? storeKey, allowsEvaluate: boolean(tools[Key.evaluate]) ?? true,
                startsReadOnly: boolean(entry[Key.readOnly]) ?? false, keepsSavedLogins: boolean(entry[Key.savedLogins]) ?? true)
        }
        settings.lastPane = (top[Key.pane] as? String).flatMap(SettingsPane.init(rawValue:))
        settings.warnsBeforeQuitting = boolean(top[Key.warnBeforeQuitting]) ?? true
        settings.allSessionsPaused = boolean(top[Key.allSessionsPaused]) ?? false
        return settings
    }

    /// The file for `settings`, keeping every key of `raw` (the previous file) that this version does not set.
    ///
    /// A profile entry that `decode` read from `raw` but `settings` no longer holds was removed in memory (an undone
    /// switch, a renamed profile's switches carried to its new name), so it leaves the file too, with any keys this
    /// version does not know. A profile value that is not a JSON object was never read, and is kept.
    static func encode(_ settings: OffstageSettings, over raw: Data?) throws -> Data {
        var top = raw.flatMap { (try? JSONSerialization.jsonObject(with: $0)) as? [String: Any] } ?? [:]
        top["version"] = OffstageSettings.currentVersion
        top[Key.keep] = settings.detachedKeep.rawValue
        var profiles = top[Key.profiles] as? [String: Any] ?? [:]
        for (storeKey, value) in profiles where value is [String: Any] && settings.profiles[storeKey] == nil {
            profiles.removeValue(forKey: storeKey)
        }
        for (storeKey, profile) in settings.profiles {
            var entry = profiles[storeKey] as? [String: Any] ?? [:]
            entry[Key.name] = profile.name
            var tools = entry[Key.tools] as? [String: Any] ?? [:]
            tools[Key.evaluate] = profile.allowsEvaluate
            entry[Key.tools] = tools
            // Written only when on, so a file that never had it keeps its shape.
            if profile.startsReadOnly { entry[Key.readOnly] = true } else { entry.removeValue(forKey: Key.readOnly) }
            if profile.keepsSavedLogins { entry.removeValue(forKey: Key.savedLogins) } else { entry[Key.savedLogins] = false }
            profiles[storeKey] = entry
        }
        top[Key.profiles] = profiles
        if let pane = settings.lastPane { top[Key.pane] = pane.rawValue }
        top[Key.warnBeforeQuitting] = settings.warnsBeforeQuitting
        top[Key.allSessionsPaused] = settings.allSessionsPaused
        return try JSONSerialization.data(withJSONObject: top, options: [.prettyPrinted, .sortedKeys])
    }

    /// A JSON number that is a whole number, not a Boolean (JSONSerialization gives both as NSNumber).
    private static func integer(_ value: Any?) -> Int? {
        guard let number = value as? NSNumber, CFGetTypeID(number) == CFNumberGetTypeID(), !CFNumberIsFloatType(number) else { return nil }
        return number.intValue
    }

    /// A JSON `true` or `false`, not a number.
    private static func boolean(_ value: Any?) -> Bool? {
        guard let number = value as? NSNumber, CFGetTypeID(number) == CFBooleanGetTypeID() else { return nil }
        return number.boolValue
    }

    private enum Key {
        static let keep = "detachedKeepSeconds"
        static let profiles = "profiles"
        static let name = "name"
        static let tools = "tools"
        static let evaluate = "evaluate"
        static let readOnly = "readOnly"
        static let savedLogins = "savedLogins"
        static let pane = "settingsPane"
        static let warnBeforeQuitting = "warnBeforeQuitting"
        static let allSessionsPaused = "allSessionsPaused"
    }
}
