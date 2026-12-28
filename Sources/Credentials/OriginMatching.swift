import Foundation

/// Decides whether an item's websites cover a frame's origin. Providers use it for candidates and again at every
/// resolve, so a fill is bound to the frame it is for.
public protocol OriginMatching: Sendable {
    /// Whether any item could match a frame with this origin (its scheme and host are fillable at all). A provider
    /// refuses an origin that cannot match before it asks the password manager anything.
    func canMatch(_ origin: CredentialOrigin) -> Bool
    /// Whether an item with these websites may be filled into a frame with this origin.
    func matches(_ websites: [CredentialWebsite], origin: CredentialOrigin) -> Bool
}

/// The provisional matcher until ofs-57v.4 brings registrable-domain matching with a bundled public-suffix list: an
/// item matches only a website whose host equals the frame's host (ignoring case and a trailing dot) on the same port.
/// It is deliberately narrower than 57v.4's rules, so it can miss an item but never offers one for another site:
/// - the frame must be https, or http on a loopback host (localhost, 127.0.0.1, ::1);
/// - a website whose autofill rule is `never` never matches; `exactDomain` and `anywhereOnWebsite` both need the
///   exact host here;
/// - a website stored without a scheme is read as https.
public struct ExactHostMatcher: OriginMatching {
    public init() {}

    public func canMatch(_ origin: CredentialOrigin) -> Bool {
        origin.scheme == "https" || (origin.scheme == "http" && origin.isLoopback)
    }

    public func matches(_ websites: [CredentialWebsite], origin: CredentialOrigin) -> Bool {
        guard canMatch(origin) else { return false }
        return websites.contains { website in
            guard website.autofill != .never, let site = Self.origin(of: website.url) else { return false }
            return site.host == origin.host && site.effectivePort == origin.effectivePort
        }
    }

    /// The origin a stored website names; a URL without a scheme is read as https.
    static func origin(of stored: String) -> CredentialOrigin? {
        let trimmed = stored.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let text = trimmed.contains("://") ? trimmed : "https://" + trimmed
        guard let url = URL(string: text) else { return nil }
        return CredentialOrigin(url: url)
    }
}
