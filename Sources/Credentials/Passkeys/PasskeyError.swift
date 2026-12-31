/// Why an agent-owned passkey request was refused (ofs-0y0.18), named as the page sees it: each case becomes the
/// `DOMException` (or `TypeError`) a browser rejects the same request with.
public enum PasskeyError: Error, Equatable, Sendable, CustomStringConvertible {
    /// `NotAllowedError`: refused, canceled or timed out, no matching credential, a frame without the permission.
    case notAllowed(String)
    /// `SecurityError`: the relying party ID does not fit the caller's origin, or the origin cannot hold passkeys.
    case security(String)
    /// `NotSupportedError`: no algorithm Offstage's authenticator offers was acceptable.
    case notSupported(String)
    /// `InvalidStateError`: the authenticator already holds a credential the request excluded.
    case invalidState(String)
    /// `TypeError`: the options are not what the WebAuthn interface requires.
    case invalidOptions(String)
    /// `AbortError`: the page aborted the request.
    case aborted

    /// The name the page's rejection carries.
    public var errorName: String {
        switch self {
        case .notAllowed: "NotAllowedError"
        case .security: "SecurityError"
        case .notSupported: "NotSupportedError"
        case .invalidState: "InvalidStateError"
        case .invalidOptions: "TypeError"
        case .aborted: "AbortError"
        }
    }

    /// The message the page's rejection carries.
    public var message: String {
        switch self {
        case .notAllowed(let text), .security(let text), .notSupported(let text), .invalidState(let text), .invalidOptions(let text): text
        case .aborted: "The operation was aborted."
        }
    }

    public var description: String { "\(errorName): \(message)" }
}
