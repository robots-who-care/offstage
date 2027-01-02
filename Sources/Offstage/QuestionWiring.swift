import Credentials
import Foundation
import MCPTools

/// The address a question's window shows (ofs-gft): the site the question is about, with its scheme and port, so the
/// window can show the lock or "Not Secure" as the session window's origin field does. The request carries the site's
/// host alone (for its notification), so the address is worked out here:
///
/// - A login's first fill: the question names the frame's origin (`scheme://host[:port]`), whose host is the request's
///   site; the origin is read from there. When it cannot be (the question cut a very long origin, maybe in its host or
///   its port), a fill only ever runs on https (or http on a loopback host, which is left unknown), so it is https, with
///   no port.
/// - A passkey: the relying party ID is a domain the page is served from over https; a loopback host is left unknown.
/// - Anything else: unknown.
///
/// Carrying the origin on the request would make this exact; until then the window shows what can be known.
enum QuestionWiring {
    static func address(of request: ApprovalRequest) -> URL? {
        guard let site = request.site?.trimmingCharacters(in: .whitespaces), !site.isEmpty else { return nil }
        if request.subject.hasPrefix("login:") {
            return loginAddress(prompt: request.prompt, host: site) ?? secureAddress(site)
        }
        if request.subject.hasPrefix("passkey-") { return secureAddress(site) }
        return nil
    }

    /// `scheme://host[:port]` as `prompt` names it for `host`, or nil when it names no such origin.
    static func loginAddress(prompt: String, host: String) -> URL? {
        let shownHost = host.contains(":") ? "[\(host)]" : host
        guard let range = prompt.range(of: "://" + shownHost, options: [.caseInsensitive, .backwards]) else { return nil }
        let before = prompt[..<range.lowerBound]
        let scheme = String(before.reversed().prefix { $0.isLetter || $0.isNumber || "+-.".contains($0) }.reversed())
        guard !scheme.isEmpty else { return nil }
        var rest = prompt[range.upperBound...]
        var port: Int?
        if rest.first == ":" {
            rest = rest.dropFirst()
            let digits = rest.prefix { $0.isASCII && $0.isNumber }
            guard !digits.isEmpty, let number = Int(digits) else { return nil }
            port = number
            rest = rest.dropFirst(digits.count)
        }
        // The origin ends the question's words: a question mark, a space or the end, never more of a longer host. An
        // ellipsis there is the question's cut of a long origin, which may have shortened the port or left it out.
        if let next = rest.first, next.isLetter || next.isNumber || next == "." || next == "-" || next == "\u{2026}" { return nil }
        guard let origin = CredentialOrigin(scheme: scheme, host: host, port: port) else { return nil }
        return URL(string: origin.description)
    }

    /// `https://host`, or nil for a loopback host, whose scheme cannot be known.
    private static func secureAddress(_ host: String) -> URL? {
        guard let origin = CredentialOrigin(scheme: "https", host: host, port: nil), !origin.isLoopback else { return nil }
        return URL(string: origin.description)
    }
}
