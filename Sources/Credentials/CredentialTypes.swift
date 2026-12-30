import Foundation

/// A frame's security origin: what a fill is bound to. Built from `WKFrameInfo.securityOrigin` (scheme, host, port)
/// by the fill path, which the page cannot forge. Scheme and host are lowercased, a trailing dot is dropped from the
/// host, and a port equal to the scheme's default is stored as nil, so equal origins compare equal.
public struct CredentialOrigin: Hashable, Sendable, CustomStringConvertible {
    public let scheme: String
    public let host: String
    /// Nil for the scheme's default port (443 for https, 80 for http).
    public let port: Int?

    /// Nil when the scheme or host is empty, the scheme has characters a scheme cannot have, or the port is out of
    /// range. `port` 0 means the default, as WebKit reports it.
    public init?(scheme: String, host: String, port: Int?) {
        let scheme = scheme.lowercased()
        var host = host.lowercased()
        if host.hasPrefix("["), host.hasSuffix("]") { host = String(host.dropFirst().dropLast()) }
        if host.hasSuffix(".") { host.removeLast() }
        guard let first = scheme.unicodeScalars.first, CharacterSet.lowercaseLetters.contains(first),
              scheme.unicodeScalars.allSatisfy({ CharacterSet.alphanumerics.contains($0) || "+-.".unicodeScalars.contains($0) }),
              !host.isEmpty, !host.contains("/"), !host.unicodeScalars.contains(where: { CharacterSet.whitespacesAndNewlines.contains($0) })
        else { return nil }
        if let port, port < 0 || port > 65_535 { return nil }
        self.scheme = scheme
        self.host = host
        let normalized = port == 0 ? nil : port
        self.port = normalized == Self.defaultPort(for: scheme) ? nil : normalized
    }

    /// The origin of a URL; nil without a scheme and host.
    public init?(url: URL) {
        guard let scheme = url.scheme, let host = url.host(percentEncoded: false) else { return nil }
        self.init(scheme: scheme, host: host, port: url.port)
    }

    /// The port in effect: the explicit one, or the scheme's default.
    public var effectivePort: Int? { port ?? Self.defaultPort(for: scheme) }

    /// True for hosts that never leave the Mac: localhost, 127.0.0.0/8 and ::1, in any spelling `HostName` reads
    /// (`127.1`, `[0:0:0:0:0:0:0:1]`).
    public var isLoopback: Bool { HostName(host)?.isLoopback ?? false }

    public var description: String {
        let shownHost = host.contains(":") ? "[\(host)]" : host
        return "\(scheme)://\(shownHost)" + (port.map { ":\($0)" } ?? "")
    }

    public static func defaultPort(for scheme: String) -> Int? {
        switch scheme {
        case "https": 443
        case "http": 80
        default: nil
        }
    }
}

/// An item as a provider identifies it: opaque to everyone else, and stable while the item exists. It is what a
/// candidate list gives the agent and what a fill asks for (`sign_in`'s opaque id, ofs-57v.8).
public struct CredentialItemID: Hashable, Sendable, CustomStringConvertible {
    public let rawValue: String

    public init(rawValue: String) {
        self.rawValue = rawValue
    }

    public var description: String { rawValue }
}

/// A website an item is for, with the password manager's autofill rule for it.
public struct CredentialWebsite: Equatable, Sendable {
    /// How the password manager says the item may be filled on this website.
    public enum Autofill: String, Equatable, Sendable {
        /// Any page of the website, subdomains included.
        case anywhereOnWebsite
        /// Only the exact host (and port).
        case exactDomain
        /// Never.
        case never
    }

    /// The URL as the item stores it (it may lack a scheme).
    public var url: String
    public var autofill: Autofill

    public init(url: String, autofill: Autofill) {
        self.url = url
        self.autofill = autofill
    }
}

/// An item offered for a fill: what a candidate list shows, with no secret.
public struct CredentialCandidate: Equatable, Sendable {
    public var id: CredentialItemID
    public var title: String
    public var websites: [CredentialWebsite]
    /// The item's username; nil when the item has none or its details were not read.
    public var username: String?
    /// Whether the item has a one-time code; nil when its details were not read.
    public var hasOneTimeCode: Bool?
    /// Which of the person's password manager accounts the item is in, as the person labelled it in Settings (the short
    /// name, else the account as typed); nil for a provider that has no accounts to tell apart.
    public var account: String?

    public init(id: CredentialItemID, title: String, websites: [CredentialWebsite], username: String?, hasOneTimeCode: Bool?,
                account: String? = nil) {
        self.id = id
        self.title = title
        self.websites = websites
        self.username = username
        self.hasOneTimeCode = hasOneTimeCode
        self.account = account
    }
}

/// An account that did not answer a candidate search, and why (`CredentialProvider.searchCandidates(for:)`).
public struct UnansweredAccount: Equatable, Sendable {
    /// The account's place in the person's list, from 1: what logs and status name it by.
    public var position: Int
    /// The account's label, as candidates carry it (`CredentialCandidate.account`).
    public var label: String
    /// Why it did not answer. Its text can quote the account, so show only its `kind` unless the text is scrubbed first.
    public var error: CredentialError

    public init(position: Int, label: String, error: CredentialError) {
        self.position = position
        self.label = label
        self.error = error
    }
}

/// What a candidate search gave: the candidates of every account that answered, and the accounts that did not.
public struct CandidateSearch: Equatable, Sendable {
    /// The matching items of the accounts that answered, in the order of the person's account list.
    public var candidates: [CredentialCandidate]
    /// The accounts that did not answer, in list order; empty when every account answered.
    public var unanswered: [UnansweredAccount]

    public init(candidates: [CredentialCandidate], unanswered: [UnansweredAccount] = []) {
        self.candidates = candidates
        self.unanswered = unanswered
    }
}

/// The fields a fill may ask for.
public enum SecretField: String, Equatable, Sendable, CaseIterable {
    case username
    case password
}

/// A request for one field of an item, bound to the origin of the frame being filled.
public struct SecretRequest: Equatable, Sendable {
    public var item: CredentialItemID
    public var field: SecretField
    /// The security origin of the frame the value will be filled into.
    public var origin: CredentialOrigin

    public init(item: CredentialItemID, field: SecretField, origin: CredentialOrigin) {
        self.item = item
        self.field = field
        self.origin = origin
    }
}

/// A one-time code and its period, so a caller can tell how long it stays valid (fill_totp's rollover wait,
/// ofs-57v.9).
public struct OneTimeCode: Sendable {
    public var code: SecretValue
    /// The code's period; codes change at multiples of it since the Unix epoch.
    public var period: Duration

    public init(code: SecretValue, period: Duration) {
        self.code = code
        self.period = period
    }

    /// How long the code read at `date` stays valid.
    public func remaining(at date: Date) -> Duration {
        let periodSeconds = Double(period.components.seconds) + Double(period.components.attoseconds) / 1e18
        guard periodSeconds > 0 else { return .zero }
        let elapsed = date.timeIntervalSince1970.truncatingRemainder(dividingBy: periodSeconds)
        return .milliseconds(Int64(((periodSeconds - elapsed) * 1000).rounded(.down)))
    }
}
