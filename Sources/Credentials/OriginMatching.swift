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

/// The origin matcher both providers use (ofs-57v.4; docs/feasibility.md section 5, "Domain binding"). `origin` is
/// always the security origin of the frame the value goes into (`WKFrameInfo.securityOrigin` of the target element's
/// frame), never the top page's: a login form in a frame from another site is matched against that site.
///
/// - **Scheme.** The frame must be https, or http on a loopback host (`localhost`, 127.0.0.0/8, `::1`). There is no
///   override: nothing a caller passes widens it.
/// - **Websites** are read as URLs, one stored without a scheme as https. Only http and https websites match; another
///   scheme (an app link, ftp) never does. A website whose autofill rule is `never` never matches, and an unknown rule
///   reaches the matcher as `never` (the providers map it so).
/// - **Hosts** are compared in their canonical form (`HostName`): Unicode names as punycode, lowercase, no trailing
///   dot, IP addresses canonical. A host that is not valid matches nothing.
/// - **Anywhere on website** (`anywhereOnWebsite`): the website's host and the frame's must have the same registrable
///   domain under the bundled public suffix list (`PublicSuffixList`), so `example.com` covers `login.example.com`
///   but `example.co.uk` never covers `other.co.uk`, nor `a.github.io` `b.github.io`. Hosts with no registrable
///   domain are compared exactly: IP addresses, `.local` names, single labels such as `localhost`, and a public
///   suffix itself.
/// - **Exact domain** (`exactDomain`): the hosts must be equal.
/// - **Ports.** A website that names a port matches a frame on that port only. One that names none (or its own
///   scheme's default) matches a frame on the frame's default port only, so `http://example.com` covers
///   `https://example.com` but not `https://example.com:8443`.
public struct RegistrableDomainMatcher: OriginMatching {
    private let customList: PublicSuffixList?

    /// The list registrable domains come from: the bundled one unless a test gave another. The bundled list is parsed
    /// on its first use (about 8 ms and a megabyte), not when a provider makes its matcher at launch.
    public var suffixList: PublicSuffixList { customList ?? .bundled }

    public init() {
        customList = nil
    }

    /// A matcher over another list, for tests.
    init(suffixList: PublicSuffixList) {
        customList = suffixList
    }

    public func canMatch(_ origin: CredentialOrigin) -> Bool {
        guard let host = HostName(origin.host) else { return false }
        return origin.scheme == "https" || (origin.scheme == "http" && host.isLoopback)
    }

    public func matches(_ websites: [CredentialWebsite], origin: CredentialOrigin) -> Bool {
        guard canMatch(origin), let frameHost = HostName(origin.host) else { return false }
        return websites.contains { matches($0, frame: origin, frameHost: frameHost) }
    }

    private func matches(_ website: CredentialWebsite, frame: CredentialOrigin, frameHost: HostName) -> Bool {
        guard website.autofill != .never, let site = Self.origin(of: website.url),
              site.scheme == "https" || site.scheme == "http", let siteHost = HostName(site.host) else { return false }
        if let port = site.port {
            guard port == frame.effectivePort else { return false }
        } else {
            guard frame.port == nil else { return false }
        }
        if siteHost == frameHost { return true }
        switch website.autofill {
        case .never, .exactDomain:
            return false
        case .anywhereOnWebsite:
            guard let siteDomain = registrableDomain(of: siteHost), let frameDomain = registrableDomain(of: frameHost) else { return false }
            return siteDomain == frameDomain
        }
    }

    /// The registrable domain the matcher compares a host by; nil for a host it compares exactly (an IP address, a
    /// `.local` name, a single label, a public suffix itself).
    func registrableDomain(of host: HostName) -> String? {
        guard case .domain(let name) = host, !host.isSingleLabel, !host.isLocal else { return nil }
        return suffixList.registrableDomain(ofASCII: name)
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
