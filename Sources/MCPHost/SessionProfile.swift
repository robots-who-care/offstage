import MCPTools
import OffstageEngine

/// Maps a profile to how the engine stores its data. Non-persistent until persist-profile-stores (ofs-5mq.2) gives
/// each profile a stable store: that task maps `ResolvedProfile.identity.storeKey` to a store UUID and returns
/// `.persistent(profile:)` here. Sessions on one profile then share its live store (docs/decisions.md, "Persistence
/// model").
struct ProfileStorage: Sendable {
    func options(for profile: ResolvedProfile) -> SessionOptions {
        SessionOptions(storage: .ephemeral)
    }
}

/// Gives each profile its policy (docs/decisions.md, "Agent policies": evaluate on by default, with a per-profile off
/// switch). The host owns it; the session registry reads it for each call (`ProfilePolicyResolving`).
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
