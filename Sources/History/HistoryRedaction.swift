import Foundation

/// What every URL and every piece of free text passes through before the history store binds it: the same redaction
/// as every tool reply (the app passes the resolved-secret set, then the token redactor), then a length cap per column.
/// The store has no path to a column that skips it.
///
/// A `data:` or `javascript:` URL keeps only its scheme, since the rest is page content, not an address. Every other URL
/// loses its query string and fragment, which carry one-time codes, reset links' keys and search terms under names no
/// redactor can list.
public struct HistoryRedaction: Sendable {
    /// The longest URL the store keeps, after redaction; longer ones are cut.
    public static let urlLimit = 2048
    /// The longest title, failure message and origin.
    public static let shortTextLimit = 300
    /// The longest tool call description.
    public static let descriptionLimit = 500
    /// The longest session or profile name.
    public static let nameLimit = 200

    private let redact: @Sendable (String) -> String

    /// `redact` replaces every secret and token value in a string; the app's is the one every reply goes through.
    public init(_ redact: @escaping @Sendable (String) -> String) {
        self.redact = redact
    }

    /// The form of `url` the store keeps: redacted, then cut at its query string or fragment, then cut to `urlLimit`.
    /// Redaction comes first so that the cut cannot split a secret that spans the `?` or `#` and keep its first part.
    func url(_ url: URL) -> String {
        let scheme = url.scheme?.lowercased()
        if scheme == "data" || scheme == "javascript" { return "\(scheme ?? ""):" }
        return Self.cut(Self.withoutQueryOrFragment(redact(url.absoluteString)), to: Self.urlLimit)
    }

    /// `text` redacted and cut to `limit` characters.
    func text(_ text: String, limit: Int) -> String {
        Self.cut(redact(text), to: limit)
    }

    /// `scheme://host[:port]` of `url`, lowercased, or `null` for a URL with no host (an opaque origin).
    func origin(of url: URL) -> String {
        guard let scheme = url.scheme?.lowercased(), let host = url.host(percentEncoded: true)?.lowercased(), !host.isEmpty,
              !host.contains(where: { "/?#@ ".contains($0) }) else { return "null" }
        let port = url.port.map { ":\($0)" } ?? ""
        let origin = "\(scheme)://\(host.contains(":") ? "[\(host)]" : host)\(port)"
        return origin.unicodeScalars.count <= Self.shortTextLimit ? origin : "null"
    }

    /// `address` up to its first `?` or `#`. In a URL's string neither appears unescaped before the query or the
    /// fragment, so this drops both and keeps the scheme, authority and path.
    static func withoutQueryOrFragment(_ address: String) -> String {
        guard let end = address.firstIndex(where: { $0 == "?" || $0 == "#" }) else { return address }
        return String(address[..<end])
    }

    /// Cuts after redaction, so a cut can only remove text, never uncover part of a secret. Counts Unicode scalars, as
    /// SQLite's `length()` in the columns' checks does.
    private static func cut(_ text: String, to limit: Int) -> String {
        text.unicodeScalars.count <= limit ? text : String(String.UnicodeScalarView(text.unicodeScalars.prefix(limit)))
    }
}
