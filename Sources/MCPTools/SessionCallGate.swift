/// What every tool call asks the host before it runs and after it ends (ofs-5mq.1), whatever the tool.
///
/// The session registry implements it: a session whose browser profile could not be chosen (an invalid `--profile`,
/// `OFFSTAGE_PROFILE` or profile-map entry) takes no calls at all, and a session whose browser was closed because it
/// attached again with another profile hears so once, in its next reply. Both are Offstage's own words, outside the
/// untrusted block.
public protocol SessionCallGate: Sendable {
    /// Throws a `SessionRefusal` when the caller's session must not run this call. It only checks, with no effect per call:
    /// the steps tool admits its own call and then each step (`StepsToolHandler`). The registry's one write is a refused
    /// profile's fresh check, which a second admit finds already stored.
    func admit(_ caller: CallerIdentity) async throws
    /// Offstage's lines for the caller's next reply, each given once.
    func takeNotices(for caller: CallerIdentity) async -> [String]
}

/// A call the host refused before any tool ran; `ContractToolHandler` turns it into an error reply with this text.
public struct SessionRefusal: Error, Sendable, Equatable, CustomStringConvertible {
    public var message: String

    public init(message: String) {
        self.message = message
    }

    public var description: String { message }
}
