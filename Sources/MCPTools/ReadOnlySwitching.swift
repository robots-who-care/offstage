import Foundation
import OffstageEngine

/// Who turned a session read-only (ofs-5uz.32).
public enum ReadOnlySource: String, Sendable, Codable, Equatable {
    /// An agent's `navigate` call with `read_only: true`.
    case agent
    /// The profile's default (`readOnly` in its settings entry), when the session first needed it.
    case profile
}

/// A session's read-only state as the tools and status see it.
public struct ReadOnlyStatus: Sendable, Equatable {
    public var since: Date
    public var turnedOnBy: ReadOnlySource
    /// The layers in place; nil before the session has a browser (they go on when it is created).
    public var layers: ReadOnlyLayers?

    public init(since: Date, turnedOnBy: ReadOnlySource, layers: ReadOnlyLayers? = nil) {
        self.since = since
        self.turnedOnBy = turnedOnBy
        self.layers = layers
    }
}

/// What an agent's request to turn read-only on did.
public struct ReadOnlyTurnOn: Sendable, Equatable {
    public var wasAlreadyOn: Bool
    /// What the engine did to the open tabs; nil before the session has a browser, whose views then start with every layer.
    public var change: ReadOnlyChange?

    public init(wasAlreadyOn: Bool, change: ReadOnlyChange? = nil) {
        self.wasAlreadyOn = wasAlreadyOn
        self.change = change
    }
}

/// What the tools ask of the session registry about the read-only switch (ofs-5uz.32). There is no way to turn it off
/// here: only the person's control in the app does, so no tool can.
public protocol ReadOnlySwitching: Sendable {
    /// Turns read-only on for the caller's session; on already, it changes nothing.
    func turnOnReadOnly(for caller: CallerIdentity) async throws(EngineError) -> ReadOnlyTurnOn

    /// The caller's read-only state, nil while it is off. Never creates a browser.
    func readOnlyStatus(for caller: CallerIdentity) async -> ReadOnlyStatus?
}

extension ReadOnlySwitching {
    /// Throws `EngineError.readOnly(refusal)` while the caller's session is read-only.
    public func refuseWhileReadOnly(_ refusal: ReadOnlyRefusal, for caller: CallerIdentity) async throws(EngineError) {
        if await readOnlyStatus(for: caller) != nil { throw .readOnly(refusal) }
    }
}

/// The read-only check of a tool built over anything (`ToolRouter.standard` passes the registry): a resolver that cannot
/// switch has no read-only session to refuse.
enum ReadOnlyCheck {
    static func refuse(_ refusal: ReadOnlyRefusal, for caller: CallerIdentity, using resolver: Any) async throws(EngineError) {
        try await (resolver as? any ReadOnlySwitching)?.refuseWhileReadOnly(refusal, for: caller)
    }
}
