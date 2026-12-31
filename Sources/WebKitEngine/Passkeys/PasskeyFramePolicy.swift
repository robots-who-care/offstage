import Credentials
import Foundation

/// Whether a frame that is cross-origin with one of its ancestors may use WebAuthn (ofs-0y0.18), by the Permissions Policy
/// rules browsers apply to `publickey-credentials-get` and `publickey-credentials-create`.
///
/// Both features have the default allowlist `'self'`: the top-level document has them, a child frame inherits them when
/// its origin is the same as its parent's, and a frame of another origin has them only when every container on the way
/// down delegates them with an `allow` attribute whose allowlist covers the frame (`allow="publickey-credentials-get"`,
/// which means `'src'`, or `*`, `'self'`, an origin). A link whose container cannot be found is refused.
///
/// Every origin here comes from WebKit (`WKFrameInfo.securityOrigin`); only the containers' attributes come from the
/// pages, read by Offstage's own script in each parent frame.
///
/// Not read: `Permissions-Policy` response headers, which can only take a feature away. A site that turns WebAuthn off by
/// header but delegates it to a frame by `allow` is not refused here.
struct PasskeyFramePolicy {
    static let getFeature = "publickey-credentials-get"
    static let createFeature = "publickey-credentials-create"

    /// The element in a parent frame that holds the child frame, as Offstage's script read it.
    struct Container: Equatable {
        /// `iframe`, `frame` or `object`. Only an iframe has an `allow` attribute.
        var tag: String
        var allow: String?
        /// The element's resolved `src` (an object's `data`); empty when it has none.
        var source: String
        var hasSrcdoc: Bool
        /// The `sandbox` attribute, nil when absent.
        var sandbox: String?

        /// The origin `'src'` stands for: the source's origin; the parent's for `srcdoc`, an empty or `about:` source; none
        /// for a sandbox without `allow-same-origin` (an opaque origin, which matches nothing).
        func declaredOrigin(parent: CredentialOrigin) -> CredentialOrigin? {
            if let sandbox, !sandbox.split(whereSeparator: \.isWhitespace).contains(where: { $0.lowercased() == "allow-same-origin" }) {
                return nil
            }
            if hasSrcdoc || source.isEmpty || source.lowercased().hasPrefix("about:") { return parent }
            return URL(string: source).flatMap(CredentialOrigin.init(url:))
        }
    }

    /// One step down the frame tree: a parent, the child below it, and the child's container in the parent (nil when the
    /// parent's script did not find it).
    struct Link: Equatable {
        var parentOrigin: CredentialOrigin
        var childOrigin: CredentialOrigin
        var container: Container?
    }

    /// One entry of an allowlist.
    enum Source: Equatable {
        case any
        case selfOrigin
        case src
        case none
        case origin(CredentialOrigin)
    }

    /// Whether `feature` is enabled in the frame at the bottom of `links` (top-level link first).
    static func isEnabled(_ feature: String, links: [Link]) -> Bool {
        var enabled = true
        for link in links {
            guard enabled, let container = link.container else { return false }
            if container.tag == "iframe", let allowlist = allowlist(for: feature, in: container.allow) {
                let declared = container.declaredOrigin(parent: link.parentOrigin)
                enabled = allowlist.contains { source in
                    switch source {
                    case .any: true
                    case .selfOrigin: link.childOrigin == link.parentOrigin
                    case .src: declared == link.childOrigin
                    case .none: false
                    case .origin(let origin): origin == link.childOrigin
                    }
                }
            } else {
                enabled = link.childOrigin == link.parentOrigin
            }
        }
        return enabled
    }

    /// The allowlist an `allow` attribute declares for `feature`, or nil when it does not name the feature. Directives are
    /// separated by `;`; the first that names the feature counts; a directive with no sources means `'src'`; a source that
    /// is not a keyword or a URL with an origin is skipped.
    static func allowlist(for feature: String, in attribute: String?) -> [Source]? {
        guard let attribute else { return nil }
        for directive in attribute.split(separator: ";") {
            let tokens = directive.split(whereSeparator: { $0 == " " || $0 == "\t" || $0 == "\n" || $0 == "\r" || $0 == "\u{0C}" })
            guard let name = tokens.first, name == feature else { continue }
            let sources = tokens.dropFirst()
            guard !sources.isEmpty else { return [.src] }
            return sources.compactMap { token -> Source? in
                switch token.lowercased() {
                case "*": .any
                case "'self'": .selfOrigin
                case "'src'": .src
                case "'none'": Source.none
                default: URL(string: String(token)).flatMap(CredentialOrigin.init(url:)).map(Source.origin)
                }
            }
        }
        return nil
    }
}
