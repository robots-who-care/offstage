import Foundation

/// `navigator.credentials.create({ publicKey })` as the shim forwards it (ofs-0y0.18): the page's options with every
/// binary value as base64url. All of it is page data. It says what to create, never who is asking: the origin comes from
/// the calling frame (`PasskeyCaller`).
public struct PasskeyCreationOptions: Equatable, Sendable {
    /// `rp.id`, as the page wrote it; nil when it named none (the origin's host is used).
    public var relyingPartyID: String?
    /// `rp.name`.
    public var relyingPartyName: String
    public var account: PasskeyAccount
    public var challenge: Data
    /// The COSE algorithms of `pubKeyCredParams` entries of type `public-key`, in the page's order; empty when the page
    /// passed none, which WebAuthn reads as ES256 or RS256.
    public var algorithms: [Int]
    /// `excludeCredentials` IDs of type `public-key`.
    public var excludedCredentials: [Data]
    /// `authenticatorSelection.authenticatorAttachment`: `platform`, `cross-platform`, or nil.
    public var authenticatorAttachment: String?
    /// `options.timeout` in milliseconds, when given.
    public var timeoutMilliseconds: Double?
    /// Whether the page asked for the `credProps` extension's output.
    public var wantsCredentialProperties: Bool

    public init(relyingPartyID: String?, relyingPartyName: String, account: PasskeyAccount, challenge: Data, algorithms: [Int],
                excludedCredentials: [Data] = [], authenticatorAttachment: String? = nil, timeoutMilliseconds: Double? = nil,
                wantsCredentialProperties: Bool = false) {
        self.relyingPartyID = relyingPartyID
        self.relyingPartyName = relyingPartyName
        self.account = account
        self.challenge = challenge
        self.algorithms = algorithms
        self.excludedCredentials = excludedCredentials
        self.authenticatorAttachment = authenticatorAttachment
        self.timeoutMilliseconds = timeoutMilliseconds
        self.wantsCredentialProperties = wantsCredentialProperties
    }

    /// Reads the forwarded options; `invalidOptions` (the page's `TypeError`) for anything the WebAuthn interface does not
    /// allow: a missing required member, a value of the wrong type, a user handle outside 1 to 64 bytes.
    public init(json: [String: Any]) throws(PasskeyError) {
        let rp = try PasskeyJSON.object(json["rp"], "rp")
        let user = try PasskeyJSON.object(json["user"], "user")
        relyingPartyID = try PasskeyJSON.optionalString(rp["id"], "rp.id")
        relyingPartyName = try PasskeyJSON.string(rp["name"], "rp.name")
        let userHandle = try PasskeyJSON.bytes(user["id"], "user.id")
        guard (1...64).contains(userHandle.count) else {
            throw .invalidOptions("user.id must be 1 to 64 bytes long; it is \(userHandle.count).")
        }
        account = PasskeyAccount(userHandle: userHandle, name: try PasskeyJSON.string(user["name"], "user.name"),
                                 displayName: try PasskeyJSON.string(user["displayName"], "user.displayName"))
        challenge = try PasskeyJSON.bytes(json["challenge"], "challenge")
        var algorithms: [Int] = []
        for parameter in try PasskeyJSON.array(json["pubKeyCredParams"], "pubKeyCredParams") {
            let entry = try PasskeyJSON.object(parameter, "pubKeyCredParams entry")
            let type = try PasskeyJSON.string(entry["type"], "pubKeyCredParams type")
            let algorithm = try PasskeyJSON.integer(entry["alg"], "pubKeyCredParams alg")
            // A type this client does not know is skipped, as the specification says.
            if type == "public-key" { algorithms.append(algorithm) }
        }
        self.algorithms = algorithms
        excludedCredentials = try PasskeyJSON.descriptors(json["excludeCredentials"], "excludeCredentials")
        if let selection = json["authenticatorSelection"], !(selection is NSNull) {
            let selection = try PasskeyJSON.object(selection, "authenticatorSelection")
            authenticatorAttachment = try PasskeyJSON.optionalString(selection["authenticatorAttachment"], "authenticatorAttachment")
        } else {
            authenticatorAttachment = nil
        }
        timeoutMilliseconds = try PasskeyJSON.optionalNumber(json["timeout"], "timeout")
        wantsCredentialProperties = PasskeyJSON.flag(json["extensions"], "credProps")
    }
}

/// `navigator.credentials.get({ publicKey })` as the shim forwards it (ofs-0y0.18). Page data, like the creation options.
public struct PasskeyRequestOptions: Equatable, Sendable {
    public var challenge: Data
    /// `rpId`, as the page wrote it; nil when it named none.
    public var relyingPartyID: String?
    /// `allowCredentials` IDs of type `public-key`; empty means any discoverable credential for the relying party.
    public var allowedCredentials: [Data]
    public var timeoutMilliseconds: Double?

    public init(challenge: Data, relyingPartyID: String?, allowedCredentials: [Data] = [], timeoutMilliseconds: Double? = nil) {
        self.challenge = challenge
        self.relyingPartyID = relyingPartyID
        self.allowedCredentials = allowedCredentials
        self.timeoutMilliseconds = timeoutMilliseconds
    }

    public init(json: [String: Any]) throws(PasskeyError) {
        challenge = try PasskeyJSON.bytes(json["challenge"], "challenge")
        relyingPartyID = try PasskeyJSON.optionalString(json["rpId"], "rpId")
        allowedCredentials = try PasskeyJSON.descriptors(json["allowCredentials"], "allowCredentials")
        timeoutMilliseconds = try PasskeyJSON.optionalNumber(json["timeout"], "timeout")
    }
}

/// Reading the forwarded options' JSON values, each refusal naming the member as the page wrote it.
enum PasskeyJSON {
    static func object(_ value: Any?, _ name: String) throws(PasskeyError) -> [String: Any] {
        guard let object = value as? [String: Any] else { throw .invalidOptions("\(name) is required and must be an object.") }
        return object
    }

    static func array(_ value: Any?, _ name: String) throws(PasskeyError) -> [Any] {
        guard let array = value as? [Any] else { throw .invalidOptions("\(name) is required and must be a sequence.") }
        return array
    }

    static func string(_ value: Any?, _ name: String) throws(PasskeyError) -> String {
        guard let text = value as? String else { throw .invalidOptions("\(name) is required and must be a string.") }
        return text
    }

    static func optionalString(_ value: Any?, _ name: String) throws(PasskeyError) -> String? {
        guard let value, !(value is NSNull) else { return nil }
        return try string(value, name)
    }

    static func optionalNumber(_ value: Any?, _ name: String) throws(PasskeyError) -> Double? {
        guard let value, !(value is NSNull) else { return nil }
        guard let number = value as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID(), number.doubleValue.isFinite else {
            throw .invalidOptions("\(name) must be a number.")
        }
        return number.doubleValue
    }

    static func integer(_ value: Any?, _ name: String) throws(PasskeyError) -> Int {
        guard let number = value as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID(), number.doubleValue.isFinite,
              number.doubleValue.rounded(.towardZero) == number.doubleValue, abs(number.doubleValue) <= Double(Int32.max) else {
            throw .invalidOptions("\(name) must be an integer.")
        }
        return number.intValue
    }

    /// A binary value the shim wrote as base64url.
    static func bytes(_ value: Any?, _ name: String) throws(PasskeyError) -> Data {
        guard let text = value as? String, let data = WebAuthnEncoding.data(base64URL: text) else {
            throw .invalidOptions("\(name) is required and must be an ArrayBuffer or ArrayBufferView.")
        }
        return data
    }

    /// The IDs of a credential descriptor list's `public-key` entries; an absent list is empty.
    static func descriptors(_ value: Any?, _ name: String) throws(PasskeyError) -> [Data] {
        guard let value, !(value is NSNull) else { return [] }
        var ids: [Data] = []
        for item in try array(value, name) {
            let entry = try object(item, "\(name) entry")
            let type = try string(entry["type"], "\(name) type")
            let id = try bytes(entry["id"], "\(name) id")
            if type == "public-key" { ids.append(id) }
        }
        return ids
    }

    /// Whether an optional object has `key` set to true.
    static func flag(_ value: Any?, _ key: String) -> Bool {
        (value as? [String: Any])?[key] as? Bool ?? false
    }
}
