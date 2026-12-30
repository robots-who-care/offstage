import MCPTools
import OffstageEngine
import OffstageIdentity
import os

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
/// The dev hook `--dev-store` still overrides all of this for its session (`SessionRegistry.useDevStore`). The log
/// names profiles by their shown name only: a folder's store key holds its full path, and a store identifier is never
/// logged.
public struct ProfileStorage: Sendable {
    /// What a new browser on a profile gets.
    struct Choice: Equatable, Sendable {
        var options: SessionOptions
        /// Offstage's own line for the session's next reply, when the profile's saved logins could not be used.
        var notice: String?
    }

    /// The profiles' persistent stores; nil keeps every browser non-persistent.
    public let stores: ProfileStoreMap?
    private let log: @Sendable (String) -> Void

    /// `log` gets one line when a browser cannot have its profile's saved logins, and one per test harness session; the
    /// default writes to the unified log (category `session`).
    public init(stores: ProfileStoreMap? = nil, log: @escaping @Sendable (String) -> Void = ProfileStorage.unifiedLog) {
        self.stores = stores
        self.log = log
    }

    /// The storage of a new browser on `profile`, for a session whose last hello asked `request`.
    func choice(for profile: ResolvedProfile, request: ProfileRequest?) -> Choice {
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
