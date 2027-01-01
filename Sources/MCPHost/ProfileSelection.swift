import Foundation
import OffstageIdentity
import RelayWire
import os

/// Which precedence step chose a session's profile (or refused it), as `status --json` spells it (`profile_source`).
public enum ProfileSource: String, Codable, Sendable, CaseIterable {
    /// `offstage-mcp --profile <name>` in the `claude mcp add` arguments.
    case flag
    /// `OFFSTAGE_PROFILE` in the helper's environment.
    case env
    /// An entry of the profile map, `profiles.json` in the state folder.
    case map
    /// The project folder's own profile: `CLAUDE_PROJECT_DIR`, else the helper's working folder.
    case folder

    /// The step in words, for Offstage's own lines.
    var words: String {
        switch self {
        case .flag: "the --profile argument"
        case .env: "OFFSTAGE_PROFILE"
        case .map: "the profile map"
        case .folder: "the project folder"
        }
    }
}

/// What a profile is, independent of how it was named: the key a persistent store is found by.
///
/// persist-profile-stores (ofs-5mq.2) maps `storeKey` to a stable store UUID. Named profiles from the flag, the
/// environment and the map share one namespace (`--profile work` and a map entry naming `work` are one profile); a
/// folder's profile is keyed by the folder's canonical key, which a name can never equal.
///
/// Everything that keeps state per profile keys it by this (stores, the policy provider's switches, the sharing
/// notice's grouping), never by `ResolvedProfile.name`: a folder profile's name carries only 48 bits of its key.
public enum ProfileIdentity: Codable, Hashable, Sendable {
    /// A profile a person named (lowercase).
    case named(String)
    /// A folder's own profile, by the folder's canonical key (`CanonicalFolder.key`).
    case folder(key: String)

    /// Stable across runs; holds the full folder key for a folder profile, so it is never logged or shown.
    public var storeKey: String {
        switch self {
        case .named(let name): "name:" + name
        case .folder(let key): "folder:" + key
        }
    }

    /// The identity `storeKey` was made from, or nil for a key of neither kind.
    public init?(storeKey: String) {
        if storeKey.hasPrefix("name:") {
            self = .named(String(storeKey.dropFirst(5)))
        } else if storeKey.hasPrefix("folder:") {
            self = .folder(key: String(storeKey.dropFirst(7)))
        } else {
            return nil
        }
    }

    /// What a profile of this identity is called where people read it (`ResolvedProfile.name`): the person's name, or the
    /// folder's derived name, which holds no path.
    public var shownName: String {
        switch self {
        case .named(let name): name
        case .folder(let key): FolderProfileName.name(forKey: key)
        }
    }

    /// The project folder a folder profile is named for, as `shownName` has it without the id suffix (`site` of
    /// `site~3f9a2c1d5e6b`), which holds no path; nil for a profile a person named. What the menu's saved-logins item
    /// names (ofs-1cv), never the id.
    public var folderName: String? {
        switch self {
        case .named: nil
        case .folder(let key): FolderProfileName.readable(key.split(separator: "/").last.map(String.init) ?? "")
        }
    }
}

/// The profile a session uses.
public struct ResolvedProfile: Codable, Equatable, Sendable {
    /// What the menu, `status --json`, the log and refusals call it: a person's name (`work`) or a folder's derived name
    /// (`site~3f9a2c1d5e6b`). For people to read; per-profile state is keyed by `identity`.
    public var name: String
    public var source: ProfileSource
    public var identity: ProfileIdentity

    public init(name: String, source: ProfileSource, identity: ProfileIdentity) {
        self.name = name
        self.source = source
        self.identity = identity
    }
}

/// Why Offstage refused to choose a profile. The session's tool calls fail with `message`; nothing falls through to a
/// lower step, so a typo never quietly puts a session on another profile's logins.
public struct ProfileProblem: Codable, Equatable, Sendable {
    /// The step whose value was refused.
    public var source: ProfileSource
    /// Offstage's words for the agent and `status --json`: what is wrong, the rule, and who fixes it where.
    public var message: String
    /// A short reason with no value and no path in it, for the log.
    public var reason: String
}

/// The outcome of choosing a profile.
public enum ProfileResolution: Codable, Equatable, Sendable {
    case resolved(ResolvedProfile)
    case refused(ProfileProblem)

    var profile: ResolvedProfile? {
        if case .resolved(let profile) = self { profile } else { nil }
    }

    var problem: ProfileProblem? {
        if case .refused(let problem) = self { problem } else { nil }
    }

    /// The step that chose or refused.
    var source: ProfileSource {
        switch self {
        case .resolved(let profile): profile.source
        case .refused(let problem): problem.source
        }
    }
}

/// What a helper's hello says that bears on its profile.
public struct ProfileRequest: Codable, Equatable, Sendable {
    public var flag: String?
    public var environment: String?
    public var projectDirectory: String?
    public var currentDirectory: String
    /// True when the helper's environment had `OFFSTAGE_TEST_EPHEMERAL=1`: a test harness's session, whose browser keeps
    /// no logins on disk whatever its profile (`ProfileStorage`, ofs-5mq.2). Nil otherwise. It does not choose the
    /// profile; it travels with the choice, so a session a hook moves the helper to keeps it too.
    public var testEphemeral: Bool?

    public init(flag: String?, environment: String?, projectDirectory: String?, currentDirectory: String, testEphemeral: Bool? = nil) {
        self.flag = flag
        self.environment = environment
        self.projectDirectory = projectDirectory
        self.currentDirectory = currentDirectory
        self.testEphemeral = testEphemeral
    }

    public init(_ hello: HelperHello) {
        self.init(flag: hello.profileFlag, environment: hello.profileEnvironment,
                  projectDirectory: hello.claudeProjectDirectory, currentDirectory: hello.currentDirectory,
                  testEphemeral: hello.testEphemeral == "1" ? true : nil)
    }

    /// The folder the map and folder steps look at: `CLAUDE_PROJECT_DIR` (resolved against the working folder if it
    /// is relative), else the working folder. Empty values count as unset.
    var folder: CanonicalFolder? {
        if let project = projectDirectory, !project.isEmpty,
           let folder = CanonicalFolder.canonical(project, relativeTo: currentDirectory) {
            return folder
        }
        return CanonicalFolder.canonical(currentDirectory.isEmpty ? "/" : currentDirectory)
    }
}

/// Chooses a session's profile from its hello. The app's one place for the precedence (`ProfileSelector`); the ledger
/// asks it at every attach.
public protocol SessionProfileResolving: Sendable {
    func resolve(_ request: ProfileRequest) -> ProfileResolution
    /// The profile map's state for `status --json`; nil when this resolver has no map file.
    func mapStatus() -> ProfileMapStatus?
}

extension SessionProfileResolving {
    /// What a helper with this hello would get, for `offstage-mcp profile`. Attaches nothing.
    public func preview(_ request: ProfileRequest) -> ProfilePreview {
        let resolution = resolve(request)
        let folder = request.folder.map { $0.lastComponent.isEmpty ? "/" : $0.lastComponent }
        return ProfilePreview(
            profile: resolution.profile?.name, source: resolution.source.rawValue, problem: resolution.problem?.message,
            folder: folder, map: mapStatus() ?? ProfileMapStatus(state: ProfileMapStatus.absent, entries: 0, problems: []))
    }
}

/// The precedence (bead ofs-5mq.1):
///
/// 1. `offstage-mcp --profile <name>`;
/// 2. `OFFSTAGE_PROFILE`;
/// 3. the profile map's longest entry covering the project folder;
/// 4. the project folder's own profile (`CLAUDE_PROJECT_DIR`, else the helper's working folder).
///
/// An empty flag or variable counts as unset. A value that breaks the name rule, a map entry for this folder that names
/// no valid profile, and a map file that cannot be used at all refuse the session instead of falling through: the
/// person named a profile (or meant to map the folder), and guessing another could put the session on another
/// project's logins.
public final class ProfileSelector: SessionProfileResolving {
    /// The map file's name in the state folder.
    public static let mapFileName = "profiles.json"

    let map: ProfileMapFile?
    let home: String?
    private let logger: Logger

    /// - Parameters:
    ///   - mapFile: `profiles.json` in the state folder; nil for no map (tests, and hosts with no state folder).
    ///   - homeDirectory: expands `~` in map keys and shortens the map's path in messages.
    public init(mapFile: URL? = nil, homeDirectory: String? = NSHomeDirectory()) {
        self.home = homeDirectory
        self.map = mapFile.map { ProfileMapFile(url: $0, home: homeDirectory) }
        self.logger = Logger(subsystem: OffstageIdentity.logSubsystem, category: "session")
    }

    public func resolve(_ request: ProfileRequest) -> ProfileResolution {
        for (source, value) in [(ProfileSource.flag, request.flag), (.env, request.environment)] {
            guard let value, !value.isEmpty else { continue }
            guard let name = ProfileName(value) else { return .refused(invalidValue(value, from: source)) }
            return .resolved(ResolvedProfile(name: name.value, source: source, identity: .named(name.value)))
        }
        let folder = request.folder ?? CanonicalFolder(path: "/", key: "/")
        if let map {
            switch currentMap(map) {
            case .absent:
                break
            case .malformed(let reason):
                return .refused(unusableMap(reason: reason, file: map.url))
            case .loaded(let entries):
                if let entry = entries.match(folder) {
                    switch entry.target {
                    case .profile(let name):
                        return .resolved(ResolvedProfile(name: name.value, source: .map, identity: .named(name.value)))
                    case .invalid(let reason):
                        return .refused(invalidEntry(entry.written, reason: reason, file: map.url))
                    }
                }
            }
        }
        return .resolved(ResolvedProfile(name: FolderProfileName.name(for: folder), source: .folder, identity: .folder(key: folder.key)))
    }

    public func mapStatus() -> ProfileMapStatus? {
        guard let map else { return nil }
        switch currentMap(map) {
        case .absent: return ProfileMapStatus(state: ProfileMapStatus.absent, entries: 0, problems: [])
        case .malformed(let reason): return ProfileMapStatus(state: ProfileMapStatus.malformed, entries: 0, problems: [reason])
        case .loaded(let entries):
            return ProfileMapStatus(state: ProfileMapStatus.loaded, entries: entries.usableCount, problems: entries.problems)
        }
    }

    // MARK: The map

    func currentMap(_ map: ProfileMapFile) -> ProfileMap.Load {
        let (load, changed) = map.current()
        if changed { log(load) }
        return load
    }

    /// One line per change of the file. Keys can be full paths, so the problems are private in the log.
    private func log(_ load: ProfileMap.Load) {
        switch load {
        case .absent:
            logger.info("profile map: no profiles.json, so no map")
        case .malformed(let reason):
            logger.error("profile map: profiles.json cannot be used: \(reason, privacy: .public); sessions that would reach the map are refused")
        case .loaded(let entries):
            if entries.problems.isEmpty {
                logger.info("profile map: \(entries.usableCount, privacy: .public) entries")
            } else {
                logger.error("""
                profile map: \(entries.usableCount, privacy: .public) usable entries, \(entries.problems.count, privacy: .public) \
                problem(s): \(entries.problems.joined(separator: "; "), privacy: .private)
                """)
            }
        }
    }

    // MARK: Refusals

    private static let opening = "Offstage could not choose a browser profile for this session, so it did nothing:"

    private func invalidValue(_ value: String, from source: ProfileSource) -> ProfileProblem {
        let quoted = ProfileName.quoted(value)
        let rule = "(\(ProfileName.rule))"
        switch source {
        case .flag:
            return ProfileProblem(source: .flag, message: """
                \(Self.opening) the --profile value \(quoted) in the offstage-mcp arguments is not a valid profile name \(rule). \
                Offstage never falls back to another profile when one was named. Ask the person using this Mac to fix the \
                arguments in Claude Code's MCP settings (claude mcp add), then reconnect the server with /mcp.
                """, reason: "the --profile value is not a valid profile name")
        default:
            return ProfileProblem(source: .env, message: """
                \(Self.opening) OFFSTAGE_PROFILE is \(quoted), which is not a valid profile name \(rule). Offstage never falls \
                back to another profile when one was named. Ask the person using this Mac to fix OFFSTAGE_PROFILE where Claude \
                Code gets its environment, then restart this Claude Code session.
                """, reason: "OFFSTAGE_PROFILE is not a valid profile name")
        }
    }

    /// The agent sees only the key's last component (`ProfileMap.shortKey`); `offstage-mcp status` lists the whole key
    /// for the person, among the map's problems.
    private func invalidEntry(_ key: String, reason: String, file: URL) -> ProfileProblem {
        ProfileProblem(source: .map, message: """
            \(Self.opening) the entry for this project folder in Offstage's profile map (\(shown(file)), key \
            \(ProfileName.quoted(ProfileMap.shortKey(key)))) \(reason). Ask the person using this Mac to fix that entry (offstage-mcp \
            status lists it in full), or to name a profile with --profile or OFFSTAGE_PROFILE. The next call checks the map again.
            """, reason: "the map entry for this folder names no valid profile")
    }

    private func unusableMap(reason: String, file: URL) -> ProfileProblem {
        ProfileProblem(source: .map, message: """
            \(Self.opening) Offstage's profile map (\(shown(file))) cannot be used: \(reason). Sessions with no --profile and no \
            OFFSTAGE_PROFILE take their profile from that map, so Offstage stops rather than guess. Ask the person using this \
            Mac to fix or remove the file, or to name a profile with --profile or OFFSTAGE_PROFILE. The next call checks the \
            map again.
            """, reason: "profiles.json cannot be used")
    }

    /// The map's path with the home folder shown as `~`, so no user name appears in a reply.
    private func shown(_ file: URL) -> String {
        guard let home, !home.isEmpty, file.path.hasPrefix(home + "/") else { return file.path }
        return "~" + file.path.dropFirst(home.count)
    }
}
