import Foundation
import Security

/// Code-signing requirement strings for the XPC peer checks between the app and the helper
/// (spike 5b, `Shared/PeerRequirement.swift`, productionized).
///
/// With a team, the requirement is "Apple-issued certificate, this team, one of these
/// identifiers", which refused ad-hoc, unsigned and wrong-identifier helpers in spike 5b. A build
/// with no team (ad hoc) pins each peer by identifier and code directory hash:
/// `identifier "<id>" and cdhash H"<40 hex digits>"`, so only that exact binary passes. A peer whose
/// hash is unknown or malformed is pinned by identifier alone, which any same-user process can
/// claim; `isWeak` says so, `weakness` says why, and callers log it.
public struct PeerRequirement: Equatable, Sendable {
    /// One kind of peer: its signing identifier and, on a build without a team, the cdhash it must have.
    public struct Peer: Equatable, Sendable {
        public var identifier: String
        /// Normalised by `CodeSignature.normalizedCDHash`; a malformed value pins nothing.
        public var cdhash: String?

        public init(identifier: String, cdhash: String? = nil) {
            self.identifier = identifier
            self.cdhash = cdhash
        }
    }

    /// The requirement text for `xpc_connection_set_peer_code_signing_requirement`.
    public let text: String
    /// True when neither a team nor a code hash could be pinned for some allowed peer.
    public let isWeak: Bool
    /// Why the requirement is weak, for the log; nil when it is not.
    public let weakness: String?

    /// Builds the requirement for peers signed as one of `identifiers` by `team`; with no team, by identifier only.
    public init(team: String?, identifiers: [String]) {
        self.init(team: team, peers: identifiers.map { Peer(identifier: $0) })
    }

    /// Builds the requirement for `peers`. With a team the hashes are not used: the text is the team
    /// requirement over the peers' identifiers. With none, each peer with a well-formed hash is pinned to
    /// it, and the rest by identifier only. `reason` explains a weakness the caller already knows of (a
    /// missing or mismatched hash); it is kept only when the result is weak.
    public init(team: String?, peers: [Peer], reason: String? = nil) {
        let identifierClause = peers.map { "identifier \"\($0.identifier)\"" }.joined(separator: " or ")
        if let team {
            text = "anchor apple generic and certificate leaf[subject.OU] = \"\(team)\" and (\(identifierClause))"
            isWeak = false
            weakness = nil
            return
        }
        var clauses: [String] = []
        var malformed: [String] = []
        var unpinned: [String] = []
        for peer in peers {
            if let given = peer.cdhash, let cdhash = CodeSignature.normalizedCDHash(given) {
                clauses.append("(identifier \"\(peer.identifier)\" and cdhash H\"\(cdhash)\")")
            } else {
                clauses.append("identifier \"\(peer.identifier)\"")
                if peer.cdhash != nil { malformed.append(peer.identifier) } else { unpinned.append(peer.identifier) }
            }
        }
        text = "(\(clauses.joined(separator: " or ")))"
        isWeak = !malformed.isEmpty || !unpinned.isEmpty
        guard isWeak else {
            weakness = nil
            return
        }
        var parts: [String] = []
        if let reason { parts.append(reason) }
        if !malformed.isEmpty { parts.append("malformed code hash for \(malformed.joined(separator: ", ")), pinned by identifier only") }
        if parts.isEmpty { parts.append("no team and no code hash to pin for \(unpinned.joined(separator: ", "))") }
        weakness = parts.joined(separator: "; ")
    }

    /// The requirement the helper sets on its connection to the app.
    ///
    /// With a team: the app's identifier signed by that team. Without one: the app's identifier and the
    /// cdhash of the `.app` bundle that contains this helper, read at run time (the helper is signed before
    /// the app, so it cannot carry the app's hash). The bundle is found from the helper's real executable
    /// path and must pass a basic signature check naming the app's identifier; otherwise the requirement
    /// is weak, with the reason in `weakness`.
    public static func forAppPeer(
        team: String? = ownTeamIdentifier(),
        executablePath: String? = CodeSignature.ownExecutablePath(),
        appIdentity: (URL) -> Result<CodeSignature.Identity, CodeSignature.Failure> = {
            CodeSignature.identity(ofCodeAt: $0, requiring: "identifier \"\(OffstageIdentity.bundleIdentifier)\"")
        }
    ) -> PeerRequirement {
        let app = OffstageIdentity.bundleIdentifier
        if let team { return PeerRequirement(team: team, identifiers: [app]) }
        guard let executablePath, let bundle = CodeSignature.enclosingAppBundle(ofExecutable: executablePath) else {
            return PeerRequirement(team: nil, peers: [Peer(identifier: app)],
                                   reason: "this helper is not inside an app bundle, so it has no app code hash to pin")
        }
        switch appIdentity(bundle) {
        case .failure(let failure):
            return PeerRequirement(team: nil, peers: [Peer(identifier: app)],
                                   reason: "the app bundle around this helper failed its signature check (\(failure))")
        case .success(let identity) where identity.identifier != app:
            return PeerRequirement(team: nil, peers: [Peer(identifier: app)],
                                   reason: "the app bundle around this helper is signed as \(identity.identifier), not \(app)")
        case .success(let identity):
            return PeerRequirement(team: nil, peers: [Peer(identifier: app, cdhash: identity.cdhash)])
        }
    }

    /// The Team ID of the running executable's signature, or nil when it is ad-hoc or unsigned.
    public static func ownTeamIdentifier() -> String? {
        var code: SecCode?
        guard SecCodeCopySelf([], &code) == errSecSuccess, let code else { return nil }
        var staticCode: SecStaticCode?
        guard SecCodeCopyStaticCode(code, [], &staticCode) == errSecSuccess, let staticCode else { return nil }
        var information: CFDictionary?
        let flags = SecCSFlags(rawValue: kSecCSSigningInformation)
        guard SecCodeCopySigningInformation(staticCode, flags, &information) == errSecSuccess,
              let dictionary = information as? [String: Any] else { return nil }
        return dictionary[kSecCodeInfoTeamIdentifier as String] as? String
    }

    /// True when the running process `pid` satisfies this requirement.
    ///
    /// XPC admits a peer against one requirement; this answers a narrower question about the same
    /// peer afterwards (is it the helper, or only the app's own client). The pid is that of a live
    /// connection that XPC already vetted, so the pid-reuse window is the connection's lifetime.
    public func isSatisfied(byProcess pid: Int) -> Bool {
        var requirement: SecRequirement?
        guard SecRequirementCreateWithString(text as CFString, [], &requirement) == errSecSuccess,
              let requirement else { return false }
        var code: SecCode?
        let attributes = [kSecGuestAttributePid: pid] as CFDictionary
        guard SecCodeCopyGuestWithAttributes(nil, attributes, [], &code) == errSecSuccess, let code else {
            return false
        }
        return SecCodeCheckValidity(code, [], requirement) == errSecSuccess
    }

    /// True when the code on disk at `url` passes a full static check against this requirement.
    public func isSatisfied(byCodeAt url: URL) -> Bool {
        var requirement: SecRequirement?
        guard SecRequirementCreateWithString(text as CFString, [], &requirement) == errSecSuccess,
              let requirement else { return false }
        var code: SecStaticCode?
        guard SecStaticCodeCreateWithPath(url as CFURL, [], &code) == errSecSuccess, let code else { return false }
        return SecStaticCodeCheckValidity(code, [], requirement) == errSecSuccess
    }

    /// Nil when the text parses as a requirement, otherwise the Security framework's message.
    public var syntaxError: String? {
        var requirement: SecRequirement?
        let status = SecRequirementCreateWithString(text as CFString, [], &requirement)
        guard status != errSecSuccess else { return nil }
        return SecCopyErrorMessageString(status, nil) as String? ?? "OSStatus \(status)"
    }
}
