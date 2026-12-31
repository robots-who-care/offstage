import Credentials

// The engine's half of sign_in (ofs-57v.8; docs/architecture.md, "The sign_in tool"): finding the sign-in form's fields and
// the security origin of their frame, and the provider-resolved secret fill (ofs-57v.5) that puts a saved login's username
// and password into them. The tool asks the credential provider for candidates with that origin; the fill asks the provider
// again, bound to the frame's origin as it is when the value crosses, so a candidate list read earlier can never widen
// where a value goes.

/// What a provider-resolved secret fill fills (ofs-57v.5): which field, from which item, and how it is typed.
public struct SecretFillRequest: Sendable, Equatable {
    /// The field: a ref from a read, or a role or text locator, resolved as an action resolves one. A node id or a point
    /// is refused: the fill must know the element's frame.
    public var target: ElementTarget
    /// The provider's opaque id for the item.
    public var item: CredentialItemID
    public var field: SecretField
    public var entry: TextEntryMode
    /// Whether the value is the item's current one-time code (`CredentialProvider.oneTimeCode`, bound to the frame's origin
    /// as a field is) and not a field; then `field` is ignored. Built by `oneTimeCode(target:item:)`, which types per key.
    public var oneTimeCode = false

    public init(target: ElementTarget, item: CredentialItemID, field: SecretField, entry: TextEntryMode = .automatic) {
        self.target = target
        self.item = item
        self.field = field
        self.entry = entry
    }

    /// A fill of the item's one-time code (fill_totp, ofs-57v.9): typed per key, one trusted key press per digit, and never
    /// pasted: with no key-press route, or for a field inside a frame, it fails as an input route that is not there.
    public static func oneTimeCode(target: ElementTarget, item: CredentialItemID) -> SecretFillRequest {
        var request = SecretFillRequest(target: target, item: item, field: .password, entry: .perKey)
        request.oneTimeCode = true
        return request
    }
}

/// Where a sign-in goes, as the agent gave it: the refs of the username and password fields from a snapshot read, or
/// neither, for the engine to find them (`SignInForm`).
public struct SignInFormRequest: Sendable, Equatable {
    /// The username field's ref, when the agent named the fields.
    public var username: String?
    /// The password field's ref, when the agent named the fields.
    public var password: String?

    public init(username: String? = nil, password: String? = nil) {
        self.username = username
        self.password = password
    }

    /// Whether the agent named a field: then exactly those fields are used, and nothing is looked for.
    public var namesFields: Bool { username != nil || password != nil }
}

/// The sign-in form's fields on a page and the security origin of the frame they are in.
///
/// Found in a new read of the page (which becomes the tab's held read, as a role or text target's does), from the controls
/// the read shows: an input that takes text, is enabled and is not read-only. A password field is an input of type
/// `password`; a username field a text, email or telephone input (or one with no type). The rules:
/// - one password field: it, and as the username field the last username field before it in the same frame, if any, after
///   the password field before it, if any (a field above an earlier form does not count);
/// - several password fields: none is chosen (`SignInFormMiss.severalPasswordFields`): a sign-up form's new and repeated
///   passwords, or two forms on one page, are the agent's to tell apart, by ref;
/// - no password field (a first step that asks for the username alone): the one username field, or else the one email
///   field, or else the one whose name says username, email, login, account or user id; several left is
///   `severalUsernameFields`, none `noFields`.
///
/// The fields given by ref are used as given (each must be in the read and in one frame).
public struct SignInForm: Sendable, Equatable {
    /// The username field's ref; nil when the form has none (a second step that asks for the password alone).
    public var username: String?
    /// The password field's ref; nil for a first step that asks for the username alone.
    public var password: String?
    /// The security origin of the frame that holds the fields (`WKFrameInfo.securityOrigin`, agreed with the frame's own
    /// `self.origin`), never the top page's: what candidates are matched against.
    public var origin: CredentialOrigin
    /// Whether that frame is the main frame.
    public var isMainFrame: Bool

    public init(username: String?, password: String?, origin: CredentialOrigin, isMainFrame: Bool) {
        self.username = username
        self.password = password
        self.origin = origin
        self.isMainFrame = isMainFrame
    }
}

/// Why no sign-in form was chosen (`SignInForm`'s rules). Each lists refs only: no page text.
public enum SignInFormMiss: Sendable, Equatable {
    /// The read shows no password field and no username field that takes text.
    case noFields
    /// More than one password field: their refs, in read order.
    case severalPasswordFields([String])
    /// No password field, and more than one username field the rules cannot choose between: their refs, in read order.
    case severalUsernameFields([String])
    /// The fields given are in different frames: one fill is bound to one frame's origin.
    case differentFrames
    /// A ref given is not a field that takes text (a button, a checkbox, a select): the ref.
    case notATextField(String)
}

/// What looking for the sign-in form found.
public enum SignInFormSearch: Sendable, Equatable {
    case found(SignInForm)
    case missing(SignInFormMiss)
}

/// An engine that cannot sign in refuses both calls, and is never given a provider. `WebKitEngine` has them.
extension BrowserEngine {
    public func signInForm(_ request: SignInFormRequest, in tab: TabID, timeout: Duration) async throws(EngineError) -> SignInFormSearch {
        throw .capabilityUnavailable("this engine cannot sign in")
    }

    public func fillSecret(_ request: SecretFillRequest, from provider: any CredentialProvider, in tab: TabID,
                           timeout: Duration) async throws(EngineError) -> ActionOutcome {
        throw .capabilityUnavailable("this engine cannot fill saved logins")
    }
}
