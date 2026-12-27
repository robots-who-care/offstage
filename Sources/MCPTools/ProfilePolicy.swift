import OffstageEngine

/// What a profile lets the agent do (docs/decisions.md, "Agent policies: dialogs, evaluate and focus": evaluate is on
/// by default, with a per-profile off switch).
///
/// The seam (ofs-5uz.7): the host owns where policies come from (`MCPHost.ProfilePolicyProviding`) and resolves the
/// caller's profile (`ProfilePolicyResolving`, which the session registry implements); tools only read the answer.
/// Every profile has `standard` until profiles get settings: session-profile selection (ofs-5mq.1) names the profile,
/// the Settings window (ofs-ml8.19) stores the switch and says where it is (`settingsPlace`).
public struct ProfilePolicy: Sendable, Equatable {
    /// Where the switch is until a provider says otherwise.
    public static let defaultSettingsPlace = "Offstage's settings for that profile"

    /// Everything allowed: the policy of every profile until the person changes one.
    public static let standard = ProfilePolicy()

    /// Whether the `evaluate` tool may run in this profile's sessions.
    public var allowsEvaluate: Bool
    /// Where the person switches a tool back on for this profile, in words the agent can pass on to them
    /// ("Offstage Settings, Profiles, work"). A refusal says it.
    public var settingsPlace: String

    public init(allowsEvaluate: Bool = true, settingsPlace: String = ProfilePolicy.defaultSettingsPlace) {
        self.allowsEvaluate = allowsEvaluate
        self.settingsPlace = settingsPlace
    }
}

/// The profile a caller's session uses, and its policy.
public struct ResolvedProfilePolicy: Sendable, Equatable {
    public var profile: String
    public var policy: ProfilePolicy

    public init(profile: String, policy: ProfilePolicy) {
        self.profile = profile
        self.policy = policy
    }
}

/// Finds the policy of the profile a caller's session uses. The session registry implements it, from the host's
/// policy provider; it lives above the tools, so tools see only this.
public protocol ProfilePolicyResolving: Sendable {
    func profilePolicy(for caller: CallerIdentity) async throws(EngineError) -> ResolvedProfilePolicy
}

extension ProfilePolicyResolving {
    /// Throws `ProfilePolicyRefusal.evaluateOff` unless the caller's profile lets the agent's script run.
    ///
    /// Every path that runs agent-supplied script calls this first: the `evaluate` tool today, and the `evaluate` step of
    /// `steps` (ofs-5uz.10) unless that step runs through `EvaluateTool` itself. Unlike the fill lock, which the engine
    /// enforces in `BrowserEngine.evaluate`, the engine knows nothing of profiles, so a caller of `BrowserEngine.evaluate`
    /// that skips this skips the switch.
    public func requireEvaluateAllowed(for caller: CallerIdentity) async throws {
        let grant = try await profilePolicy(for: caller)
        guard grant.policy.allowsEvaluate else {
            throw ProfilePolicyRefusal.evaluateOff(profile: grant.profile, settingsPlace: grant.policy.settingsPlace)
        }
    }
}

/// A call the caller's profile does not allow. Typed, so tests and later tools tell it from an engine failure;
/// `ContractToolHandler` turns it into an error reply. Nothing reached the page.
public enum ProfilePolicyRefusal: Error, Sendable, Equatable, CustomStringConvertible {
    /// The profile's evaluate switch is off.
    case evaluateOff(profile: String, settingsPlace: String)

    public var description: String {
        switch self {
        case .evaluateOff(let profile, let settingsPlace):
            "evaluate is switched off for profile \"\(profile)\", so no script ran. Only the person using this Mac can switch "
                + "it back on, in \(settingsPlace); ask them if you need it. To read the page, use read (text or snapshot)."
        }
    }
}
