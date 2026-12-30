import Foundation
import HostShell
import MCPHost
import MCPTools
import RelayWire

/// What each profile allows, from the Settings window's stored switches (ofs-ml8.19; docs/decisions.md, "Settings v1").
/// The session registry asks on every call that a profile can switch off, and the store answers from memory, so a switch
/// the person changes applies to the next call. Switches are keyed by the profile's identity, never its name.
///
/// While settings.json cannot be used (the store's `problem`: unreadable, not a JSON object, or another `version`), the
/// policy carries the problem, so every tool in `ProfileToolSwitch` is refused for every profile, naming it and the
/// General pane (docs/decisions.md, "An unreadable settings.json refuses the switchable tools", ofs-dc5). The store reads
/// the file again at each use meanwhile, so a fixed or removed file applies at the next call; a missing one is the
/// first run, and the defaults apply.
struct StoredProfilePolicies: ProfilePolicyProviding {
    let settings: SettingsStore

    /// Where the person sees why settings.json cannot be used.
    static let problemPlace = "Offstage Settings, General"

    /// Where the person finds the switch, in words a refusal passes on to the agent.
    static func settingsPlace(for name: String) -> String {
        "Offstage Settings, Profiles, \(name)"
    }

    func policy(for profile: ResolvedProfile) -> ProfilePolicy {
        let (current, problem) = settings.snapshot
        return ProfilePolicy(
            allowsEvaluate: current.allowsEvaluate(storeKey: profile.identity.storeKey),
            settingsPlace: Self.settingsPlace(for: profile.name),
            unreadableSettings: problem.map { ProfilePolicy.UnreadableSettings(problem: $0, place: Self.problemPlace) })
    }
}

/// The app's side of the Profiles pane: the profile map through the tool host's `ProfileSelector` (listed, and rewritten
/// with `StateDirectory.write` keeping the file's other keys), the profiles the registry's sessions use, the name rule,
/// and a named profile's identity, so a rename can carry the profile's switches (ofs-m15).
@MainActor
enum SettingsProfilesWiring {
    static let mapPath = "~/Library/Application Support/Offstage/profiles.json"

    /// `sessionProfiles` gives the profiles the sessions use now (the registry's `knownProfiles()`).
    static func source(
        selector: ProfileSelector, sessionProfiles: @escaping @MainActor () -> [ResolvedProfile], stateDirectory: StateDirectory
    ) -> SettingsProfilesSource {
        SettingsProfilesSource(
            map: { map(selector.mapListing()) },
            saveMap: { rows in
                let entries = rows.map { ProfileMapListing.Entry(key: $0.folder, profile: $0.profile) }
                try stateDirectory.write(try selector.mapFileData(replacingFoldersWith: entries), named: ProfileSelector.mapFileName)
            },
            profiles: { profiles(listing: selector.mapListing(), sessions: sessionProfiles()) },
            validateName: { ProfileName($0)?.value },
            nameRule: ProfileName.rule,
            storeKey: { ProfileIdentity.named($0).storeKey })
    }

    static func map(_ listing: ProfileMapListing?) -> SettingsProfiles.Map {
        guard let listing else {
            return SettingsProfiles.Map(rows: [], problems: [], lockedReason: "There is no profile map in this run.")
        }
        switch listing.state {
        case .absent, .loaded:
            return SettingsProfiles.Map(
                rows: listing.entries.map { SettingsProfiles.MapRow(folder: $0.key, profile: $0.profile) }, problems: listing.problems)
        case .malformed(let reason):
            return SettingsProfiles.Map(rows: [], problems: [], lockedReason: """
                \(mapPath) can't be used: \(reason). Sessions that would take their profile from it are refused. Fix or \
                remove the file; Settings can change the map again once it can be read.
                """)
        }
    }

    /// The profiles the map names, then those the sessions use; the pane keeps the first of each identity.
    static func profiles(listing: ProfileMapListing?, sessions: [ResolvedProfile]) -> [SettingsProfiles.Profile] {
        let named = (listing?.entries ?? []).compactMap { $0.profile.flatMap(ProfileName.init) }.map { name in
            SettingsProfiles.Profile(storeKey: ProfileIdentity.named(name.value).storeKey, name: name.value, detail: "Named in the profile map")
        }
        let used = sessions.map { profile in
            SettingsProfiles.Profile(
                storeKey: profile.identity.storeKey, name: profile.name, detail: detail(of: profile), isUsedBySession: true)
        }
        return named + used
    }

    private static func detail(of profile: ResolvedProfile) -> String {
        switch profile.source {
        case .flag: "Used by a session now, named with --profile"
        case .env: "Used by a session now, named with OFFSTAGE_PROFILE"
        case .map: "Used by a session now, from the profile map"
        case .folder: "A project folder's own profile, used by a session now"
        }
    }
}
