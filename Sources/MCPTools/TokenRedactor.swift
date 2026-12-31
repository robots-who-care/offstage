import Foundation

/// Redacts token values that a page, a URL or a response body carries (ofs-5uz.8), in every reply and every spill file:
/// `ResponseContract` passes each outgoing string through it after the exact-value `RedactionSet`. It works on text, so
/// it covers a URL in a link target, a navigate reply or a console line, and a JSON body whether a tool printed it or
/// the evaluate tool encoded a script's result (keys intact) into text.
///
/// What it changes, and nothing else:
/// - **URL parameters.** In `?name=value`, `&name=value` (also `&amp;`) and `#name=value`, the value of a name in
///   `urlParameterNames` becomes the placeholder. The name, the other parameters and the rest of the URL stay, so the
///   agent can still read the address and navigate to it.
/// - **JSON fields.** The string (or number) value of a key in `jsonKeys` becomes the placeholder, in plain JSON and in JSON
///   inside a JSON string (`\"key\":\"value\"`).
/// - **Credentials in addresses and headers.** `user:password@host`, `Bearer <token>`, and the value of an
///   `Authorization:` line.
///
/// It never changes what the engine loads or what a ref clicks: only the text of a reply. A link the agent follows by
/// ref goes to its real target; one the agent types in again from a reply carries the placeholder, so the agent
/// follows links by ref and keeps the real address out of its own hands.
public enum TokenRedactor {
    /// URL query and fragment parameter names whose values are redacted, compared case-insensitively. The one list.
    public static let urlParameterNames: Set<String> = [
        "code", "state", "access_token", "id_token", "id_token_hint", "refresh_token", "token", "auth_token", "oauth_token",
        "oauth_verifier", "oauth_signature", "code_verifier", "session", "sessionid", "session_id", "session_token",
        "sig", "signature", "x-amz-signature", "x-amz-credential", "x-amz-security-token", "x-goog-signature",
        "x-goog-credential", "client_secret", "secret", "password", "passwd", "api_key", "api-key", "apikey", "access_key",
        "authorization", "assertion", "samlresponse",
    ]

    /// Names in `urlParameterNames` that are also common non-secret parameters: redacted only when the value is
    /// `weakValueLength` characters or longer, or when an OAuth parameter sits in the same URL.
    static let weakUrlParameterNames: Set<String> = ["code", "state", "session"]
    static let weakValueLength = 16
    private static let oauthSiblingNames: Set<String> = [
        "access_token", "id_token", "refresh_token", "code_challenge", "code_challenge_method", "code_verifier",
        "client_id", "redirect_uri", "response_type", "token_type", "oauth_token", "oauth_verifier",
    ]
    private static let parameterName = regex(#"(?:[?&#]|&amp;)([A-Za-z0-9_.\-]+)="#)

    /// Whether the URL around `range` (the run of non-space characters) has an OAuth parameter.
    private static func carriesOAuthSibling(_ range: NSRange, in source: NSString) -> Bool {
        let stops = CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: "\"'<>()[]"))
        var start = range.location, end = range.location + range.length
        while start > 0, !isStop(source.character(at: start - 1), stops) { start -= 1 }
        while end < source.length, !isStop(source.character(at: end), stops) { end += 1 }
        let run = NSRange(location: start, length: end - start)
        for match in parameterName.matches(in: source as String, range: run)
        where oauthSiblingNames.contains(source.substring(match.range(at: 1)).lowercased()) { return true }
        return false
    }

    private static func isStop(_ unit: unichar, _ stops: CharacterSet) -> Bool {
        Unicode.Scalar(unit).map(stops.contains) ?? false
    }

    /// JSON keys whose values are redacted, compared case-insensitively with `_` and `-` ignored, so `access_token`,
    /// `accessToken` and `Access-Token` are one entry. `code` and `state` are left out here: in a body they are mostly
    /// status codes and page state.
    public static let jsonKeys: Set<String> = [
        "accesstoken", "refreshtoken", "idtoken", "token", "authtoken", "sessiontoken", "clientsecret", "secret",
        "password", "passwd", "apikey", "xapikey", "authorization", "csrftoken", "xsrftoken", "bearer",
    ]

    private static let placeholder = RedactionSet.replacement

    private static func regex(_ pattern: String) -> NSRegularExpression {
        // The patterns are constants; a mistake in one fails the corpus test at once.
        try! NSRegularExpression(pattern: pattern, options: [.caseInsensitive])
    }

    // `[?&#]` or `&amp;`, a name, `=`, and a value up to a delimiter a URL's value cannot hold.
    private static let urlParameter = regex(#"((?:[?&#]|&amp;)([A-Za-z0-9_.\-]+)=)(\[redacted\]|[^&#\s"'<>\\)\]]+)"#)
    // `"key" : "value"` and, inside a JSON string, `\"key\" : \"value\"`.
    private static let jsonPlain = regex(#"("([A-Za-z0-9_\-]+)"\s*:\s*)(?:"((?:[^"\\]|\\.)*)"|(-?[0-9][0-9.eE+\-]*))"#)
    private static let jsonEscaped = regex(#"(\\"([A-Za-z0-9_\-]+)\\"\s*:\s*)(?:\\"((?:[^"\\]|\\[^"])*)\\"|(-?[0-9][0-9.eE+\-]*))"#)
    private static let userInfo = regex(#"(://[^/\s:@"'<>]+:)([^@/\s"'<>]+)(@)"#)
    private static let bearer = regex(#"(\bBearer\s+)([A-Za-z0-9._~+/=\-]{8,})"#)
    /// A value that could be a credential: 20 or more characters, or a mix of digits and letters, or punctuation.
    private static func looksLikeToken(_ value: String) -> Bool {
        if value.count >= 20 { return true }
        let hasDigit = value.contains { $0.isNumber }, hasLetter = value.contains { $0.isLetter }
        return (hasDigit && hasLetter) || value.contains { !$0.isLetter && !$0.isNumber }
    }
    private static let authorizationLine = regex(#"(\bauthorization\s*:\s*(?:(?:bearer|basic|token)\s+)?)([^\s"',}]+)"#)

    /// `text` with the token values replaced.
    public static func redact(_ text: String) -> String {
        guard !text.isEmpty else { return text }
        var out = text
        if out.contains("=") {
            out = replacing(urlParameter, in: out) { match, source in
                let name = source.substring(match.range(at: 2)).lowercased()
                guard urlParameterNames.contains(name) else { return nil }
                if weakUrlParameterNames.contains(name) {
                    // `?state=open` and `?code=US` are ordinary page links; redact only a long value or an OAuth query.
                    let value = source.substring(match.range(at: 3))
                    guard value.count >= weakValueLength || carriesOAuthSibling(match.range, in: source) else { return nil }
                }
                return [(match.range(at: 3), placeholder)]
            }
        }
        if out.contains(":") {
            for pattern in [jsonPlain, jsonEscaped] {
                out = replacing(pattern, in: out) { match, source in
                    let key = source.substring(match.range(at: 2)).lowercased().filter { $0 != "_" && $0 != "-" }
                    guard jsonKeys.contains(key) else { return nil }
                    if match.range(at: 3).location != NSNotFound {
                        // An empty string holds no token.
                        return match.range(at: 3).length == 0 ? nil : [(match.range(at: 3), placeholder)]
                    }
                    // A number is quoted, so the body stays valid JSON.
                    return [(match.range(at: 4), "\"\(placeholder)\"")]
                }
            }
            out = replacing(authorizationLine, in: out) { match, source in
                // `Authorization: required` is prose; a scheme word before the value (`Bearer x`) marks a credential.
                let value = source.substring(match.range(at: 2))
                let hasScheme = source.substring(match.range(at: 1)).range(of: #"(?i)(bearer|basic|token)\s+$"#, options: .regularExpression) != nil
                return hasScheme || looksLikeToken(value) ? [(match.range(at: 2), placeholder)] : nil
            }
            out = replacing(userInfo, in: out) { match, _ in [(match.range(at: 2), placeholder)] }
        }
        if out.localizedCaseInsensitiveContains("bearer") {
            out = replacing(bearer, in: out) { match, source in
                looksLikeToken(source.substring(match.range(at: 2))) ? [(match.range(at: 2), placeholder)] : nil
            }
        }
        return out
    }

    /// Applies the edits `edits` returns for each match (nil: leave the match), from the end so the ranges stay valid.
    /// A value that is already the placeholder is left alone, so redacting twice changes nothing more.
    private static func replacing(_ pattern: NSRegularExpression, in text: String,
                                  edits: (NSTextCheckingResult, NSString) -> [(NSRange, String)]?) -> String {
        let source = text as NSString
        var all: [(NSRange, String)] = []
        for match in pattern.matches(in: text, range: NSRange(location: 0, length: source.length)) {
            for (range, replacement) in edits(match, source) ?? [] where range.location != NSNotFound {
                let current = source.substring(with: range)
                if current != placeholder && current != "\"\(placeholder)\"" { all.append((range, replacement)) }
            }
        }
        guard !all.isEmpty else { return text }
        let result = NSMutableString(string: text)
        for (range, replacement) in all.sorted(by: { $0.0.location > $1.0.location }) {
            result.replaceCharacters(in: range, with: replacement)
        }
        return result as String
    }
}

private extension NSString {
    func substring(_ range: NSRange) -> String { range.location == NSNotFound ? "" : substring(with: range) }
}
