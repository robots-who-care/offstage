import Foundation
import MCPTools
import OffstageEngine
import OffstageIdentity
import os

/// Why a session keeps no saved logins (ofs-5mq.3): its browser is on a non-persistent store, so it starts signed out and
/// its cookies and site data are gone when the session ends. `status --json` shows it as `saved_logins_off`.
public enum SavedLoginsOff: String, Codable, Sendable, Equatable {
    /// The agent asked, with `navigate`'s `saved_logins: false`, before the session's browser opened.
    case agent
    /// The profile's `savedLogins` setting is off.
    case profile
    /// The stored settings cannot be read, so a profile set to keep none cannot be told from one that keeps them.
    case settings
}

/// What a persistent store is opened for, as the record of Offstage's own stores keeps it (ofs-5mq.3).
public enum DataStorePurpose: String, Sendable, Equatable {
    /// A profile's saved logins (`profile-stores.json`).
    case profile
    /// The dev hook's store (`offstage-mcp --dev-store`), for end-to-end runs.
    case dev
}

/// Keeps the record of the persistent stores Offstage opens (ofs-5mq.3). The app's writes `data-stores.json` in the state
/// folder (HostShell's `DataStoreRecord`): the launch's store sweep only ever considers a store listed there, so a store
/// Offstage did not open is never moved.
public protocol DataStoreRecording: Sendable {
    /// Notes `store` before the engine opens it, and marks it in use for the app's life.
    func willOpen(_ store: UUID, purpose: DataStorePurpose) throws
    /// Notes that Offstage removed the profile entry that named `store`, so no profile uses it any more.
    func released(_ store: UUID) throws
}

/// Maps a profile to how the engine stores its data (ofs-5mq.2): its saved logins.
///
/// - With a store map (the app's: `profile-stores.json` in the state folder), every profile gets one persistent store,
///   found by `ResolvedProfile.identity.storeKey` and made on the profile's first browser. Every session on the
///   profile gets that store, and the engine keeps one live store object per identifier, so the sessions share one jar:
///   a sign-in in one is seen by the others at once, and by a session started after they ended.
/// - Without one (`ProfileStorage()`: tests and hosts with no state folder), every browser is non-persistent.
/// - A test harness's session (`ProfileRequest.testEphemeral`, from `OFFSTAGE_TEST_EPHEMERAL=1` in its helper's
///   environment) is non-persistent whatever its profile, so test runs leave no store and no entry behind. Honored in
///   every build: it can only make a session forget more.
/// - When the map cannot give a store (its file cannot be used or written), the browser is non-persistent, the log says
///   why, and the session's next reply says that its logins will not be kept.
///
/// - A session that keeps no saved logins (ofs-5mq.3: the agent asked before its browser opened, or the profile's setting
///   says so, or the settings cannot be read) gets a non-persistent store, whatever the map holds; the registry passes the
///   reason (`OptOut`).
///
/// The dev hook `--dev-store` still overrides the profile's store for its session (`SessionRegistry.useDevStore`), but not
/// an opt-out. Every persistent store is noted in the record of Offstage's own stores before the engine opens it
/// (`noteOpening`). The log names profiles by their shown name only: a folder's store key holds its full path, and a store
/// identifier is never logged.
public struct ProfileStorage: Sendable {
    /// What a new browser on a profile gets.
    struct Choice: Equatable, Sendable {
        var options: SessionOptions
        /// Offstage's own line for the session's next reply, when the profile's saved logins could not be used, or its
        /// setting keeps none.
        var notice: String?
        /// Why the browser keeps no saved logins, when an opt-out gave it its store.
        var savedLoginsOff: SavedLoginsOff?
    }

    /// Why a new browser keeps no saved logins (ofs-5mq.3).
    enum OptOut: Equatable, Sendable {
        /// The agent asked, before the session's browser opened.
        case agent
        /// The profile's `savedLogins` setting is off.
        case profile
        /// The stored settings cannot be read: the policy's problem, and where the person sees it.
        case settingsUnreadable(problem: String, place: String)

        var reason: SavedLoginsOff {
            switch self {
            case .agent: .agent
            case .profile: .profile
            case .settingsUnreadable: .settings
            }
        }

        /// What the log says, after the profile's name.
        var logWords: String {
            switch self {
            case .agent: "the agent asked for none"
            case .profile: "its savedLogins setting is off"
            case .settingsUnreadable: "the settings cannot be read"
            }
        }

        /// The session's next reply's line; nil for the agent's own request, which its navigate reply answered.
        func notice(profile: String) -> String? {
            switch self {
            case .agent:
                nil
            case .profile:
                "saved logins: profile \"\(profile)\" is set to keep no saved logins, so this session's browser starts signed out "
                    + "and keeps no cookies or site data after the session ends."
            case .settingsUnreadable(let problem, let place):
                "saved logins: this session's browser keeps no saved logins, because Offstage's settings can't be read (\(problem)), "
                    + "and a profile set to keep none can't be told from one that keeps them. It starts signed out and keeps "
                    + "nothing after the session ends. Only the person using this Mac can fix it: \(place) shows the problem."
            }
        }
    }

    /// The profiles' persistent stores; nil keeps every browser non-persistent.
    public let stores: ProfileStoreMap?
    /// The record of the persistent stores Offstage opens; nil keeps none (tests and hosts with no state folder).
    public let record: (any DataStoreRecording)?
    private let log: @Sendable (String) -> Void

    /// `log` gets one line when a browser cannot have its profile's saved logins, one per test harness session, one per
    /// browser an opt-out keeps from them, and one when the record of Offstage's stores cannot be written; the default
    /// writes to the unified log (category `session`).
    public init(stores: ProfileStoreMap? = nil, record: (any DataStoreRecording)? = nil,
                log: @escaping @Sendable (String) -> Void = ProfileStorage.unifiedLog) {
        self.stores = stores
        self.record = record
        self.log = log
    }

    /// The storage of a new browser on `profile`, for a session whose last hello asked `request` and that keeps no saved
    /// logins for `optOut`, if any.
    func choice(for profile: ResolvedProfile, request: ProfileRequest?, optOut: OptOut? = nil) -> Choice {
        if let optOut, request?.testEphemeral != true {
            log("saved logins: a browser on profile \(profile.name) keeps none (\(optOut.logWords))")
            return Choice(options: SessionOptions(storage: .ephemeral), notice: optOut.notice(profile: profile.name),
                          savedLoginsOff: optOut.reason)
        }
        guard let stores else { return Choice(options: SessionOptions(storage: .ephemeral)) }
        if request?.testEphemeral == true {
            log("saved logins: a test session on profile \(profile.name) keeps none (OFFSTAGE_TEST_EPHEMERAL)")
            return Choice(options: SessionOptions(storage: .ephemeral))
        }
        do {
            return Choice(options: SessionOptions(storage: .persistent(profile: try stores.storeID(for: profile.identity.storeKey))))
        } catch {
            log("saved logins: a browser on profile \(profile.name) keeps no logins, because \(error)")
            return Choice(options: SessionOptions(storage: .ephemeral), notice: Self.notice(profile: profile.name, failure: error))
        }
    }

    /// Notes a persistent store in the record before the engine opens it. A record that cannot be written is logged
    /// (without the identifier) and the browser opens anyway: the launch's sweep then leaves that store alone.
    func noteOpening(_ store: UUID, purpose: DataStorePurpose) {
        guard let record else { return }
        do {
            try record.willOpen(store, purpose: purpose)
        } catch {
            log("data stores: a \(purpose.rawValue) store opens unrecorded, so the launch's sweep leaves it alone: \(error)")
        }
    }

    /// Notes in the record that Offstage removed the profile entry naming `store`.
    func noteReleased(_ store: UUID) {
        guard let record else { return }
        do {
            try record.released(store)
        } catch {
            log("data stores: a forgotten profile store is not marked released, so the launch's sweep leaves it alone: \(error)")
        }
    }

    /// What the session's next reply says when its browser could not have the profile's saved logins.
    static func notice(profile: String, failure: ProfileStoreMap.Failure) -> String {
        "saved logins: this session's browser on profile \"\(profile)\" keeps no logins after it ends, because \(failure). "
            + "Ask the person using this Mac to look at that file in Offstage's state folder."
    }

    public static let unifiedLog: @Sendable (String) -> Void = { line in
        Logger(subsystem: OffstageIdentity.logSubsystem, category: "session").notice("\(line, privacy: .public)")
    }
}

/// Gives each profile its policy: evaluate on by default, with a per-profile off
/// switch. The host owns it; the session registry reads it for each call (`ProfilePolicyResolving`).
///
/// The seam (ofs-5uz.7): the app passes `StoredProfilePolicies` (the Offstage target), which reads the Settings window's
/// stored switches (ofs-ml8.19) on every call and says where they are (`ProfilePolicy.settingsPlace`);
/// `StandardProfilePolicies`, every profile with everything on, is the default for tests and hosts without settings.
/// Session-profile selection (ofs-5mq.1) records each session's profile when its helper attaches (`ProfileSelector`),
/// and the registry asks this provider about that profile.
///
/// A provider keys its settings by `profile.identity` (its `storeKey`), never by `profile.name`: a folder's derived name
/// (`site~3f9a2c1d5e6b`) is for people to read and carries only 48 bits of the folder's key, so two folders could in
/// principle share it, while the identity holds the whole key. The name is for `settingsPlace` and messages.
public protocol ProfilePolicyProviding: Sendable {
    func policy(for profile: ResolvedProfile) -> ProfilePolicy
}

/// Every profile with everything on: the default where there are no stored settings.
public struct StandardProfilePolicies: ProfilePolicyProviding {
    public init() {}

    public func policy(for profile: ResolvedProfile) -> ProfilePolicy { .standard }
}
