/// How a session keeps its pages quiet.
public enum AudioMuteMethod: String, Sendable, Equatable, Codable {
    /// WebKit's page-level mute (private API, guarded). Media keeps playing, silently.
    case pageMute = "page-mute"
    /// The public fallback when the private mute is missing: autoplay blocked and all media
    /// playback suspended, so nothing plays at all.
    case playbackSuspension = "playback-suspension"
}

/// What a session reports about its own silence, for the session diagnostics.
public struct SilenceDiagnostics: Sendable, Equatable, Codable {
    /// True while the session's pages have their audio muted.
    public var isAudioMuted: Bool
    /// The mechanism that is muting them (or would, if the session were muted).
    public var audioMuteMethod: AudioMuteMethod
    /// Alert beeps swallowed on this session's pages since they opened (docs/decisions.md,
    /// "Background sessions make no sound").
    public var beepsSuppressed: Int

    public init(isAudioMuted: Bool, audioMuteMethod: AudioMuteMethod, beepsSuppressed: Int) {
        self.isAudioMuted = isAudioMuted
        self.audioMuteMethod = audioMuteMethod
        self.beepsSuppressed = beepsSuppressed
    }
}

/// Page audio control, per session. Every session starts muted and stays muted until the user
/// asks otherwise (the menubar toggle or an agent request); revealing a session does not unmute
/// it (docs/decisions.md, "Background sessions make no sound").
///
/// This is its own protocol, not part of `BrowserEngine`, so engines and test doubles that do
/// not play sound are unaffected; the session registry asks for
/// `any BrowserEngine & SessionAudioControl`.
public protocol SessionAudioControl: BrowserEngine {
    /// Mutes or unmutes every page of the session, including tabs opened later.
    func setAudioMuted(_ isMuted: Bool, for session: SessionID) async throws(EngineError)

    /// The session's muted state: true from creation until `setAudioMuted(false, ...)`.
    func isAudioMuted(of session: SessionID) async throws(EngineError) -> Bool

    /// The session's muted state, the mechanism, and its swallowed-beep count.
    func silenceDiagnostics(of session: SessionID) async throws(EngineError) -> SilenceDiagnostics
}
