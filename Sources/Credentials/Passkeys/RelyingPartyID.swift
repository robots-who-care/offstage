/// The relying party ID rules of WebAuthn (ofs-0y0.18): which ID a page at an origin may name for its passkeys.
///
/// The origin is always the calling frame's security origin (`WKFrameInfo.securityOrigin`), never anything the page
/// sends. The rules, as browsers apply them:
/// - **Secure origin.** The origin must be https, or http on a loopback host (`localhost`, 127.0.0.0/8, `::1`), the
///   potentially trustworthy origins a page can run WebAuthn in.
/// - **A domain.** The origin's host must be a domain name: an IP address has no relying party ID (`SecurityError`, as
///   in browsers), so a loopback page uses `localhost`, not `127.0.0.1`.
/// - **The default** is the origin's host.
/// - **A named ID** must equal the host or be a registrable domain suffix of it (HTML's "is a registrable domain suffix
///   of or is equal to"): `login.example.co.uk` may name `example.co.uk` but never `co.uk`, and `a.github.io` never
///   `github.io`, under the public suffix list the origin matcher uses (`PublicSuffixList`, both of its sections).
///
/// IDs are compared, and returned, in `HostName`'s spelling: ASCII (punycode), lowercase, no trailing dot. The returned
/// ID is what the authenticator hashes into `rpIdHash`.
public enum RelyingPartyID {
    /// The relying party ID for a request at `origin` that named `requested` (nil when the page named none).
    public static func resolve(_ requested: String?, for origin: CredentialOrigin,
                               suffixList: PublicSuffixList = .bundled) throws(PasskeyError) -> String {
        guard let host = HostName(origin.host) else {
            throw .security("The origin \(origin) has no valid host.")
        }
        guard origin.scheme == "https" || (origin.scheme == "http" && host.isLoopback) else {
            throw .security("The origin \(origin) is not secure: passkeys need https, or http on a loopback host.")
        }
        guard case .domain(let effectiveDomain) = host else {
            throw .security("The origin \(origin) is an IP address, which has no relying party ID; use a domain name.")
        }
        guard let requested else { return effectiveDomain }
        guard !requested.isEmpty, let suffix = HostName(requested) else {
            throw .security("The relying party ID \"\(requested)\" is not a valid domain.")
        }
        guard case .domain(let suffixName) = suffix else {
            throw .security("The relying party ID \"\(requested)\" is an IP address, which is not allowed.")
        }
        if suffixName == effectiveDomain { return effectiveDomain }
        guard effectiveDomain.hasSuffix("." + suffixName) else {
            throw .security("The relying party ID \"\(suffixName)\" is not a registrable domain suffix of \(effectiveDomain).")
        }
        let hostSuffix = suffixList.publicSuffix(ofASCII: effectiveDomain)
        guard suffixList.publicSuffix(ofASCII: suffixName) != suffixName, !("." + hostSuffix).hasSuffix("." + suffixName) else {
            throw .security("The relying party ID \"\(suffixName)\" is a public suffix, which no site may claim.")
        }
        return suffixName
    }
}
