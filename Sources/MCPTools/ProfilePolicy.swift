import OffstageEngine

/// A tool the person can switch off per profile: the Profiles pane's checkboxes (evaluate is on by default,
/// with a per-profile off switch). The set of switched tools is this enum: every gate on one
/// goes through `ProfilePolicyResolving.requireAllowed(_:for:)`, so a new case is refused while the stored switches cannot
/// be read (ofs-dc5) with no other change.
public enum ProfileToolSwitch: String, CaseIterable, Sendable {
    case evaluate

    /// The tool the switch turns off.
    public var tool: V1Tool {
        switch self {
        case .evaluate: .evaluate
        }
    }

    /// What the agent can do instead while the tool is refused, said at the end of a refusal.
    var instead: String {
        switch self {
        case .evaluate: "To read the page, use read (text or snapshot)."
        }
    }
}

/// What a profile lets the agent do: evaluate is on by default, with a per-profile off switch.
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

    /// Whether the `evaluate` tool may run in this profile's sessions, as its switch says.
    public var allowsEvaluate: Bool
    /// Where the person switches a tool back on for this profile, in words the agent can pass on to them
    /// ("Offstage Settings, Profiles, work"). A refusal says it.
    public var settingsPlace: String
    /// Set while the stored switches cannot be read (ofs-dc5): every switched tool is then refused, whatever its
    /// switch says, since a switch the
    /// person turned off can't be told from one left on.
    public var unreadableSettings: UnreadableSettings?
    /// Whether the profile's sessions start read-only (ofs-5uz.32): the profile's `readOnly` setting. Off by default.
    public var readOnlyByDefault: Bool
    /// Whether the profile's browsers use its saved logins (ofs-5mq.3): false when its `savedLogins` setting is off. On by
    /// default.
    public var keepsSavedLogins: Bool

    public init(allowsEvaluate: Bool = true, settingsPlace: String = ProfilePolicy.defaultSettingsPlace,
                unreadableSettings: UnreadableSettings? = nil, readOnlyByDefault: Bool = false, keepsSavedLogins: Bool = true) {
        self.allowsEvaluate = allowsEvaluate
        self.settingsPlace = settingsPlace
        self.unreadableSettings = unreadableSettings
        self.readOnlyByDefault = readOnlyByDefault
        self.keepsSavedLogins = keepsSavedLogins
    }

    /// Whether a new browser on this profile keeps no saved logins: its setting says so, or the stored settings cannot be
    /// read, so a profile the person set to keep none cannot be told from one that keeps them (the side that keeps less,
    /// as for the tool switches). Read when each browser is created.
    public var keepsNoSavedLogins: Bool { !keepsSavedLogins || unreadableSettings != nil }

    /// Whether a session on this profile starts read-only: its setting says so, or the stored settings cannot be read, so a
    /// profile the person set to start read-only cannot be told from one that does not (the safe side, as for the tool
    /// switches). Applied once per session, when it first needs it; only the person turns it off.
    public var startsReadOnly: Bool { readOnlyByDefault || unreadableSettings != nil }

    /// Why the stored switches cannot be read, and where the person sees it.
    public struct UnreadableSettings: Sendable, Equatable {
        /// The problem, in the store's words ("settings.json is not a JSON object").
        public var problem: String
        /// Where the person sees the problem and fixes it ("Offstage Settings, General").
        public var place: String

        public init(problem: String, place: String) {
            self.problem = problem
            self.place = place
        }
    }

    /// Whether the switch `toolSwitch` is on, as stored.
    public func isSwitchedOn(_ toolSwitch: ProfileToolSwitch) -> Bool {
        switch toolSwitch {
        case .evaluate: allowsEvaluate
        }
    }

    /// Why a call to the tool `toolSwitch` turns off is refused in `profile`'s sessions, or nil when it may run.
    public func refusal(for toolSwitch: ProfileToolSwitch, profile: String) -> ProfilePolicyRefusal? {
        if let unreadableSettings {
            return .settingsUnreadable(toolSwitch, problem: unreadableSettings.problem, place: unreadableSettings.place)
        }
        guard isSwitchedOn(toolSwitch) else {
            switch toolSwitch {
            case .evaluate: return .evaluateOff(profile: profile, settingsPlace: settingsPlace)
            }
        }
        return nil
    }

    /// Whether the tool `toolSwitch` turns off may run now.
    public func allows(_ toolSwitch: ProfileToolSwitch) -> Bool {
        refusal(for: toolSwitch, profile: "") == nil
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
    /// Throws the `ProfilePolicyRefusal` the caller's profile gives for the tool `toolSwitch` turns off: the switch is
    /// off, or the stored switches cannot be read (every switched tool then, for every profile, ofs-dc5).
    public func requireAllowed(_ toolSwitch: ProfileToolSwitch, for caller: CallerIdentity) async throws {
        let grant = try await profilePolicy(for: caller)
        if let refusal = grant.policy.refusal(for: toolSwitch, profile: grant.profile) { throw refusal }
    }

    /// Throws a `ProfilePolicyRefusal` unless the caller's profile lets the agent's script run.
    ///
    /// Every path that runs agent-supplied script calls this first: the `evaluate` tool today, and the `evaluate` step of
    /// `steps` (ofs-5uz.10) unless that step runs through `EvaluateTool` itself. Unlike the fill lock, which the engine
    /// enforces in `BrowserEngine.evaluate`, the engine knows nothing of profiles, so a caller of `BrowserEngine.evaluate`
    /// that skips this skips the switch.
    public func requireEvaluateAllowed(for caller: CallerIdentity) async throws {
        try await requireAllowed(.evaluate, for: caller)
    }
}

/// A call the caller's profile does not allow. Typed, so tests and later tools tell it from an engine failure;
/// `ContractToolHandler` turns it into an error reply. Nothing reached the page.
public enum ProfilePolicyRefusal: Error, Sendable, Equatable, CustomStringConvertible {
    /// The profile's evaluate switch is off.
    case evaluateOff(profile: String, settingsPlace: String)
    /// The stored switches cannot be read, so the switched tool is refused for every profile until they can (ofs-dc5).
    case settingsUnreadable(ProfileToolSwitch, problem: String, place: String)

    public var description: String {
        switch self {
        case .evaluateOff(let profile, let settingsPlace):
            "evaluate is switched off for profile \"\(profile)\", so no script ran. Only the person using this Mac can switch "
                + "it back on, in \(settingsPlace); ask them if you need it. To read the page, use read (text or snapshot)."
        case .settingsUnreadable(let toolSwitch, let problem, let place):
            "\(toolSwitch.tool.rawValue) is refused for every profile while Offstage's settings can't be read (\(problem)), so "
                + "nothing ran: a tool the person can switch off per profile stays off until then, since Offstage can't tell "
                + "whether they did. Only the person using this Mac can fix it: \(place) shows the problem, and changing any "
                + "setting there writes a new file (a file fixed or removed by hand counts from the next call); ask them if you "
                + "need \(toolSwitch.tool.rawValue). \(toolSwitch.instead)"
        }
    }
}
