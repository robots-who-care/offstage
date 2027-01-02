import CryptoKit
import Foundation

/// Who is asking for a passkey (ofs-0y0.18): the calling frame as the engine read it from WebKit, never from page data.
public struct PasskeyCaller: Equatable, Sendable {
    /// The calling frame's security origin (`WKFrameInfo.securityOrigin`).
    public var origin: CredentialOrigin
    /// True when the frame is not same-origin with all of its ancestors (WebAuthn's `sameOriginWithAncestors` false).
    public var isCrossOrigin: Bool
    /// The top-level frame's origin; written into the client data when `isCrossOrigin`.
    public var topOrigin: CredentialOrigin

    public init(origin: CredentialOrigin, isCrossOrigin: Bool = false, topOrigin: CredentialOrigin? = nil) {
        self.origin = origin
        self.isCrossOrigin = isCrossOrigin
        self.topOrigin = topOrigin ?? origin
    }

    /// An origin as a page serializes it (`self.origin`, the client data's `origin`): `scheme://host[:port]`, the host in
    /// `HostName`'s spelling (ASCII, lowercase; IPv6 in brackets), the port only when it is not the scheme's default.
    public static func serialized(_ origin: CredentialOrigin) -> String {
        let host: String = switch HostName(origin.host) {
        case .ipv6(let address)?: "[\(address)]"
        case let name?: name.text
        case nil: origin.host
        }
        return "\(origin.scheme)://\(host)" + (origin.port.map { ":\($0)" } ?? "")
    }
}

/// What a person's approval (ofs-0y0.19) is asked about before a passkey is created or used.
public struct PasskeyApprovalRequest: Sendable {
    public enum Action: Sendable {
        /// A new passkey for this account.
        case create(PasskeyAccount)
        /// A signature with this passkey.
        case signIn(PasskeyRecord)
    }

    public var action: Action
    /// The validated relying party ID the passkey is scoped to.
    public var relyingPartyID: String
    public var caller: PasskeyCaller

    public init(action: Action, relyingPartyID: String, caller: PasskeyCaller) {
        self.action = action
        self.relyingPartyID = relyingPartyID
        self.caller = caller
    }
}

/// Decides whether a passkey may be created or used. The authenticator asks before every creation and every signature,
/// and stops waiting at the request's deadline or when the page aborts (the waiting task is canceled).
public protocol PasskeyApproving: Sendable {
    func approve(_ request: PasskeyApprovalRequest) async -> Bool
    /// The same question answered with the reason (ofs-5uz.34), so the page's tab can be told why a request failed. The
    /// default knows only yes and no: a no is a denial.
    func decide(_ request: PasskeyApprovalRequest) async -> PasskeyApprovalDecision
}

extension PasskeyApproving {
    public func decide(_ request: PasskeyApprovalRequest) async -> PasskeyApprovalDecision {
        await approve(request) ? .allowed : .denied
    }
}

/// How an approval ended (ofs-5uz.34).
public enum PasskeyApprovalDecision: Sendable, Equatable {
    case allowed
    /// The person chose Deny.
    case denied
    /// Nobody answered in time.
    case timedOut
    /// Every session is paused.
    case paused
    /// The request names no Claude session, so nobody could be asked.
    case noSession
    /// The question ended without an answer: the Claude session ended, or the call was canceled.
    case canceled
}

/// What a passkey request came to, for the agent's next reply (ofs-5uz.34). Never holds a credential ID, a user handle or a key.
public enum PasskeyOutcome: String, Sendable, Equatable {
    case created
    case signedIn = "signed-in"
    case denied
    case timedOut = "timed-out"
    case paused
    /// The site has no passkey the request allows.
    case noPasskey = "no-passkey"
    /// The request names no Claude session.
    case noSession = "no-session"
    /// The page gave up, or the question ended with the session.
    case canceled
    /// The Mac was locked when the key was to be made or used (ofs-ub8): the store works only while it is unlocked.
    case locked
    /// The key store failed after the person approved.
    case failed
}

/// One step of a passkey request, told to the observer the caller passes (ofs-5uz.34).
public enum PasskeyProgress: Sendable, Equatable {
    public enum Kind: String, Sendable, Equatable { case create, signIn = "sign-in" }
    /// The request waits for the person's approval.
    case waiting(Kind, relyingPartyID: String)
    /// The request ended, whichever way.
    case finished(Kind, relyingPartyID: String, PasskeyOutcome)
}

public typealias PasskeyObserver = @Sendable (PasskeyProgress) -> Void

/// Approves every request at once. For tests and the in-memory store only: the app's approval is ofs-0y0.19's.
public struct AutomaticPasskeyApproval: PasskeyApproving {
    public init() {}
    public func approve(_ request: PasskeyApprovalRequest) async -> Bool { true }
}

/// A new passkey, as the page receives it (`AuthenticatorAttestationResponse`).
public struct PasskeyRegistration: Equatable, Sendable {
    public var credentialID: Data
    public var clientDataJSON: Data
    /// CBOR: `fmt` "none", an empty `attStmt`, `authData`.
    public var attestationObject: Data
    public var authenticatorData: Data
    /// The public key as a DER SubjectPublicKeyInfo (`getPublicKey()`).
    public var publicKeyDER: Data
    /// Always ES256.
    public var publicKeyAlgorithm: Int { PasskeyAuthenticator.es256 }
    /// The `credProps` extension's output when the page asked for it: every passkey here is discoverable.
    public var credentialProperties: Bool?
}

/// A signature with a stored passkey, as the page receives it (`AuthenticatorAssertionResponse`).
public struct PasskeyAssertion: Equatable, Sendable {
    public var credentialID: Data
    public var clientDataJSON: Data
    public var authenticatorData: Data
    /// DER-encoded ECDSA over `authenticatorData || SHA-256(clientDataJSON)`.
    public var signature: Data
    public var userHandle: Data
    public var signCount: UInt32
}

/// The WebAuthn client and authenticator behind agent-owned passkeys (ofs-0y0.18): it validates a request against the
/// calling frame's origin, asks for approval, and creates or uses a key in its store.
///
/// - **Origin.** Only `PasskeyCaller`, which the engine fills from `WKFrameInfo`; nothing in the options is trusted for
///   it. The relying party ID is checked against it (`RelyingPartyID`).
/// - **Keys.** P-256 (ES256, COSE -7) only, made and kept by the `PasskeyKeyStore`; a request that accepts no ES256 is
///   `NotSupportedError`. Every passkey is discoverable and bound to its relying party ID.
/// - **Attestation** is always `none`, with a zero AAGUID, whatever the page asked for, as WebAuthn lets a client do.
/// - **Flags.** User present and user verified are set on every answer (the approval stands for both); backup eligible
///   and backed up are clear (the keys do not sync). Creation also sets attested credential data.
/// - **Sign count** starts at 0 and the store advances it by one per signature.
/// - **Choice.** A sign-in with several matching passkeys uses the most recently used one.
/// - **A security key** (`authenticatorAttachment` `cross-platform`) is refused with `NotAllowedError`: there is none.
/// - **A locked Mac** (ofs-ub8): a store that refuses because the Mac is locked (`PasskeyStoreError.locked`) gives the authenticator's caller
///   `NotAllowedError` with `lockedMessage` (the bridge shows the page only WebKit's generic text), the observer `locked`, and the log the store's line ("the Mac is locked;
///   Offstage's passkeys sign only while it is unlocked"). Any other store failure is logged with its reason, which
///   names no site and no key material, and after approval the observer hears `failed`.
public struct PasskeyAuthenticator: Sendable {
    /// COSE ES256: ECDSA over P-256 with SHA-256.
    public static let es256 = -7
    /// COSE RS256, which a page that names no algorithm also accepts.
    static let rs256 = -257
    /// How long a request waits for approval when the page gives no timeout, and the bounds a page's timeout is held to,
    /// as browsers bound it.
    public static let defaultTimeout: Duration = .seconds(300)
    public static let timeoutRange: ClosedRange<Duration> = .seconds(15) ... .seconds(600)
    /// What the error says (the agent's reply and the log, never the page) when the store refused because the Mac is locked.
    public static let lockedMessage = "The Mac is locked; Offstage's passkeys sign only while it is unlocked."
    /// What the error says when the page asked for a security key (`authenticatorAttachment` `cross-platform`).
    public static let noSecurityKeyMessage = "Offstage has no security key; it creates platform passkeys only."

    public let store: any PasskeyKeyStore
    public let approval: any PasskeyApproving
    private let suffixList: PublicSuffixList
    private let log: @Sendable (String) -> Void

    /// `log` gets one line when a store call refuses or fails (the app's credentials log), naming the kind of request and
    /// the reason, never the site.
    public init(store: any PasskeyKeyStore, approval: any PasskeyApproving, log: @escaping @Sendable (String) -> Void = { _ in }) {
        self.init(store: store, approval: approval, suffixList: .bundled, log: log)
    }

    init(store: any PasskeyKeyStore, approval: any PasskeyApproving, suffixList: PublicSuffixList,
         log: @escaping @Sendable (String) -> Void = { _ in }) {
        self.store = store
        self.approval = approval
        self.suffixList = suffixList
        self.log = log
    }

    // MARK: Create

    /// `navigator.credentials.create`: a new passkey for `options.account` at the validated relying party ID.
    public func register(_ options: PasskeyCreationOptions, caller: PasskeyCaller,
                         observer: PasskeyObserver? = nil) async throws(PasskeyError) -> PasskeyRegistration {
        let relyingPartyID = try RelyingPartyID.resolve(options.relyingPartyID, for: caller.origin, suffixList: suffixList)
        guard options.algorithms.isEmpty || options.algorithms.contains(Self.es256) else {
            throw .notSupported("Offstage's passkeys use ES256 (COSE -7) only, which pubKeyCredParams does not include.")
        }
        guard options.authenticatorAttachment != "cross-platform" else {
            throw .notAllowed(Self.noSecurityKeyMessage)
        }
        let request = PasskeyApprovalRequest(action: .create(options.account), relyingPartyID: relyingPartyID, caller: caller)
        try await requireApproval(request, timeoutMilliseconds: options.timeoutMilliseconds, observer: observer)
        do throws(PasskeyError) {
            let registration = try await createApproved(options, relyingPartyID: relyingPartyID, caller: caller)
            observer?(.finished(.create, relyingPartyID: relyingPartyID, .created))
            return registration
        } catch {
            observer?(.finished(.create, relyingPartyID: relyingPartyID, Self.outcome(after: error)))
            throw error
        }
    }

    private func createApproved(_ options: PasskeyCreationOptions, relyingPartyID: String,
                                caller: PasskeyCaller) async throws(PasskeyError) -> PasskeyRegistration {
        // After the approval, as an authenticator asks for consent before it reveals that it holds an excluded credential.
        let existing = try await storeCall(.create) { () async throws(PasskeyStoreError) in try await store.credentials(relyingPartyID: relyingPartyID) }
        if existing.contains(where: { options.excludedCredentials.contains($0.credentialID) }) {
            throw .invalidState("A passkey this request excludes is already registered for \(relyingPartyID).")
        }
        let record = try await storeCall(.create) { () async throws(PasskeyStoreError) in
            try await store.createCredential(relyingPartyID: relyingPartyID, account: options.account)
        }
        guard let publicKey = try? P256.Signing.PublicKey(x963Representation: record.publicKey) else {
            throw .notAllowed("The key store returned a public key that is not P-256.")
        }
        let authenticatorData = Self.authenticatorData(relyingPartyID: relyingPartyID, flags: Self.createFlags, signCount: record.signCount,
                                                       attestedCredential: Self.attestedCredentialData(credentialID: record.credentialID, publicKey: publicKey))
        let attestation = CBORValue.map([
            (.text("fmt"), .text("none")),
            (.text("attStmt"), .map([])),
            (.text("authData"), .bytes(authenticatorData)),
        ])
        return PasskeyRegistration(
            credentialID: record.credentialID,
            clientDataJSON: clientData(type: "webauthn.create", challenge: options.challenge, caller: caller),
            attestationObject: attestation.encoded, authenticatorData: authenticatorData, publicKeyDER: publicKey.derRepresentation,
            credentialProperties: options.wantsCredentialProperties ? true : nil)
    }

    // MARK: Get

    /// `navigator.credentials.get`: a signature with a stored passkey of the validated relying party ID.
    public func authenticate(_ options: PasskeyRequestOptions, caller: PasskeyCaller,
                             observer: PasskeyObserver? = nil) async throws(PasskeyError) -> PasskeyAssertion {
        let relyingPartyID = try RelyingPartyID.resolve(options.relyingPartyID, for: caller.origin, suffixList: suffixList)
        let stored = try await storeCall(.signIn) { () async throws(PasskeyStoreError) in try await store.credentials(relyingPartyID: relyingPartyID) }
        let candidates = options.allowedCredentials.isEmpty ? stored : stored.filter { options.allowedCredentials.contains($0.credentialID) }
        guard let record = candidates.first else {
            observer?(.finished(.signIn, relyingPartyID: relyingPartyID, .noPasskey))
            throw .notAllowed("Offstage holds no passkey for \(relyingPartyID) that this request allows.")
        }
        let request = PasskeyApprovalRequest(action: .signIn(record), relyingPartyID: relyingPartyID, caller: caller)
        try await requireApproval(request, timeoutMilliseconds: options.timeoutMilliseconds, observer: observer)
        do throws(PasskeyError) {
            let assertion = try await signApproved(options, record: record, relyingPartyID: relyingPartyID, caller: caller)
            observer?(.finished(.signIn, relyingPartyID: relyingPartyID, .signedIn))
            return assertion
        } catch {
            observer?(.finished(.signIn, relyingPartyID: relyingPartyID, Self.outcome(after: error)))
            throw error
        }
    }

    private func signApproved(_ options: PasskeyRequestOptions, record: PasskeyRecord, relyingPartyID: String,
                              caller: PasskeyCaller) async throws(PasskeyError) -> PasskeyAssertion {
        let clientDataJSON = clientData(type: "webauthn.get", challenge: options.challenge, caller: caller)
        let clientDataHash = Data(SHA256.hash(data: clientDataJSON))
        let flags = Self.getFlags
        let signature = try await storeCall(.signIn) { () async throws(PasskeyStoreError) in
            try await store.sign(credentialID: record.credentialID, relyingPartyID: relyingPartyID) { count in
                Self.authenticatorData(relyingPartyID: relyingPartyID, flags: flags, signCount: count) + clientDataHash
            }
        }
        return PasskeyAssertion(
            credentialID: record.credentialID, clientDataJSON: clientDataJSON,
            authenticatorData: Self.authenticatorData(relyingPartyID: relyingPartyID, flags: flags, signCount: signature.signCount),
            signature: signature.signature, userHandle: record.account.userHandle, signCount: signature.signCount)
    }

    // MARK: Pieces

    /// User present (0x01) and user verified (0x04).
    static let getFlags: UInt8 = 0x01 | 0x04
    /// The sign-in flags plus attested credential data (0x40).
    static let createFlags: UInt8 = getFlags | 0x40

    /// `rpIdHash || flags || signCount` (big-endian), then the attested credential data when given.
    static func authenticatorData(relyingPartyID: String, flags: UInt8, signCount: UInt32, attestedCredential: Data? = nil) -> Data {
        var data = Data(SHA256.hash(data: Data(relyingPartyID.utf8)))
        data.append(flags)
        data.append(contentsOf: withUnsafeBytes(of: signCount.bigEndian, Array.init))
        if let attestedCredential { data.append(attestedCredential) }
        return data
    }

    /// A zero AAGUID, the credential ID's length (two bytes, big-endian) and the ID, then the COSE key.
    static func attestedCredentialData(credentialID: Data, publicKey: P256.Signing.PublicKey) -> Data {
        var data = Data(count: 16)
        data.append(contentsOf: withUnsafeBytes(of: UInt16(credentialID.count).bigEndian, Array.init))
        data.append(credentialID)
        data.append(coseKey(publicKey).encoded)
        return data
    }

    /// The COSE_Key of an EC2 P-256 key for ES256: kty 2, alg -7, crv 1, x, y.
    static func coseKey(_ publicKey: P256.Signing.PublicKey) -> CBORValue {
        let raw = publicKey.rawRepresentation
        return .map([
            (.int(1), .int(2)),
            (.int(3), .int(es256)),
            (.int(-1), .int(1)),
            (.int(-2), .bytes(raw.prefix(32))),
            (.int(-3), .bytes(raw.suffix(32))),
        ])
    }

    private func clientData(type: String, challenge: Data, caller: PasskeyCaller) -> Data {
        WebAuthnEncoding.clientDataJSON(type: type, challenge: challenge, origin: PasskeyCaller.serialized(caller.origin),
                                        crossOrigin: caller.isCrossOrigin, topOrigin: PasskeyCaller.serialized(caller.topOrigin))
    }

    /// The page's timeout held to `timeoutRange`, or `defaultTimeout`.
    static func timeout(milliseconds: Double?) -> Duration {
        guard let milliseconds, milliseconds > 0 else { return defaultTimeout }
        let requested = Duration.milliseconds(Int64(min(milliseconds, 86_400_000)))
        return min(max(requested, timeoutRange.lowerBound), timeoutRange.upperBound)
    }

    /// Asks `approval`, and refuses when it says no, when the timeout passes first, or when the caller's task is canceled
    /// (the page aborted). Tells `observer` that the request waits, and why it ended when it did not go on.
    private func requireApproval(_ request: PasskeyApprovalRequest, timeoutMilliseconds: Double?,
                                 observer: PasskeyObserver?) async throws(PasskeyError) {
        let kind: PasskeyProgress.Kind = switch request.action {
        case .create: .create
        case .signIn: .signIn
        }
        let site = request.relyingPartyID
        observer?(.waiting(kind, relyingPartyID: site))
        let limit = Self.timeout(milliseconds: timeoutMilliseconds)
        let approval = self.approval
        let answer: PasskeyApprovalDecision? = await withTaskGroup(of: PasskeyApprovalDecision?.self) { group in
            group.addTask { await approval.decide(request) }
            group.addTask {
                try? await Task.sleep(for: limit)
                return nil
            }
            let first = await group.next() ?? nil
            group.cancelAll()
            return first
        }
        guard !Task.isCancelled else {
            observer?(.finished(kind, relyingPartyID: site, .canceled))
            throw .aborted
        }
        let outcome: PasskeyOutcome
        switch answer {
        case .allowed?: return
        case .denied?: outcome = .denied
        case .paused?: outcome = .paused
        case .noSession?: outcome = .noSession
        case .canceled?: outcome = .canceled
        case .timedOut?, nil: outcome = .timedOut
        }
        observer?(.finished(kind, relyingPartyID: site, outcome))
        if answer == nil { throw .notAllowed("The passkey request timed out waiting for approval.") }
        throw .notAllowed("The passkey request was not approved.")
    }

    /// What a request that failed after the person's approval came to: the page's abort, the Mac's lock, or a failure.
    static func outcome(after error: PasskeyError) -> PasskeyOutcome {
        switch error {
        case .aborted: .canceled
        case .notAllowed(lockedMessage): .locked
        default: .failed
        }
    }

    /// A store call, its failure as the page's error; each failure is logged by `kind`, with the store's reason.
    private func storeCall<Value>(_ kind: PasskeyProgress.Kind,
                                  _ body: () async throws(PasskeyStoreError) -> Value) async throws(PasskeyError) -> Value {
        do {
            return try await body()
        } catch {
            let request = kind == .create ? "a creation" : "a sign-in"
            switch error {
            case .locked:
                log("passkey: \(request) was refused: \(error)")
                throw .notAllowed(Self.lockedMessage)
            case .unknownCredential:
                log("passkey: \(request) could not be completed: \(error)")
                throw .notAllowed("The passkey is no longer stored.")
            case .unavailable(let reason):
                log("passkey: \(request) could not be completed: \(reason)")
                throw .notAllowed("The passkey store is unavailable: \(reason).")
            }
        }
    }
}
