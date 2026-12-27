import Foundation
import Security

/// Code-signing requirement strings for the XPC peer checks between the app and the helper
/// (spike 5b, `Shared/PeerRequirement.swift`, productionized).
///
/// With a team, the requirement is "Apple-issued certificate, this team, one of these
/// identifiers", which refused ad-hoc, unsigned and wrong-identifier helpers in spike 5b. An
/// ad-hoc build has no team and can only pin identifiers, which anyone can claim; `isWeak`
/// says so, and callers log it.
public struct PeerRequirement: Equatable, Sendable {
    /// The requirement text for `xpc_connection_set_peer_code_signing_requirement`.
    public let text: String
    /// True when no team could be pinned.
    public let isWeak: Bool

    /// Builds the requirement for peers signed as one of `identifiers` by `team`.
    public init(team: String?, identifiers: [String]) {
        let identifierClause = identifiers.map { "identifier \"\($0)\"" }.joined(separator: " or ")
        if let team {
            text = "anchor apple generic and certificate leaf[subject.OU] = \"\(team)\" and (\(identifierClause))"
            isWeak = false
        } else {
            text = "(\(identifierClause))"
            isWeak = true
        }
    }

    /// The requirement the app sets on each helper connection: the helper's identifier, signed
    /// by the app's own team.
    public static func forHelperPeers() -> PeerRequirement {
        PeerRequirement(team: ownTeamIdentifier(), identifiers: [OffstageIdentity.helperIdentifier])
    }

    /// The requirement the helper sets on its connection to the app.
    public static func forAppPeer() -> PeerRequirement {
        PeerRequirement(team: ownTeamIdentifier(), identifiers: [OffstageIdentity.bundleIdentifier])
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

    /// Nil when the text parses as a requirement, otherwise the Security framework's message.
    public var syntaxError: String? {
        var requirement: SecRequirement?
        let status = SecRequirementCreateWithString(text as CFString, [], &requirement)
        guard status != errSecSuccess else { return nil }
        return SecCopyErrorMessageString(status, nil) as String? ?? "OSStatus \(status)"
    }
}
