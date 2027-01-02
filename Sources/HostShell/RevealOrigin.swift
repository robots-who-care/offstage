import Credentials
import Foundation

/// What the session window's origin field shows for the page in front (ofs-0rs): a lock for https, a warning and the words
/// "Not Secure" otherwise, words for a page with no host ("Empty Page", "Data Page"), a "Popup" capsule for a page another
/// page opened, and the host with its registrable domain (from the public suffix list the credentials code ships) set
/// apart: that part is never elided, and the labels before it give way from the left, a whole label at a time. A host
/// that mixes alphabets (a Cyrillic "а" among Latin letters) is shown encoded (punycode), so a lookalike never reads as the
/// site it imitates; so is a label written wholly in another alphabet with letters that all look Latin ("аррӏе.com" in
/// Cyrillic), unless the top-level domain is in that alphabet. Pure, so it is tested without a display.
struct RevealOrigin: Equatable, Sendable {
    /// The connection, as the field's glyph and words say it.
    enum Security: Equatable, Sendable {
        /// https: a lock.
        case secure
        /// Anything else with a host: a warning glyph and "Not Secure".
        case notSecure
        /// A page with no host: words instead of a host, no glyph.
        case hostless
    }

    /// The words that stand in for a page with no host.
    enum Words: Equatable, Sendable {
        /// about:blank, or no address yet.
        case emptyPage
        /// A data: URL.
        case dataPage
    }

    var security: Security
    /// The words of a hostless page; nil for a page with a host.
    var words: Words?
    /// The host's labels before the registrable domain, leftmost first, as shown (Unicode unless encoded).
    var subdomainLabels: [String]
    /// The registrable domain as shown; for a host without one (an address, `localhost`) the whole host. Nil when hostless.
    var site: String?
    /// ":8080" for a port other than the scheme's own; nil otherwise.
    var port: String?
    /// True when the host mixes alphabets and is shown encoded.
    var isEncoded: Bool
    /// True when another page opened this one.
    var isPopup: Bool
    /// The host of the page that opened this popup, as shown; nil when it is not a popup or the opener has no host.
    var openerHost: String?
    /// The full address, with the host as shown.
    var fullAddress: String

    /// The host as shown: the subdomain labels and the site, with no port.
    var host: String {
        (subdomainLabels + [site].compactMap { $0 }).joined(separator: ".")
    }

    init(url: URL?, isPopup: Bool = false, openerURL: URL? = nil, suffixes: PublicSuffixList = .bundled) {
        let openerHost = openerURL.flatMap { Self.hostParts(of: $0, suffixes: suffixes) }.map { parts in
            (parts.labels + [parts.site]).joined(separator: ".")
        }
        guard let url else {
            self = RevealOrigin(hostless: .emptyPage, address: "about:blank", isPopup: isPopup, openerHost: openerHost) // l10n-ok: an address
            return
        }
        let scheme = url.scheme?.lowercased() ?? ""
        var hosted = url
        // A blob: URL names the origin that made it: https://example.com/… inside blob:https://example.com/….
        if scheme == "blob", let inner = URL(string: String(url.absoluteString.dropFirst("blob:".count))) { hosted = inner }
        guard let parts = Self.hostParts(of: hosted, suffixes: suffixes) else {
            let words: Words = scheme == "data" ? .dataPage : .emptyPage
            // A data: URL can be long; the words say what it is and This Page shows it all.
            self = RevealOrigin(hostless: words, address: url.absoluteString, isPopup: isPopup, openerHost: openerHost)
            return
        }
        self.isPopup = isPopup
        self.openerHost = openerHost
        let innerScheme = hosted.scheme?.lowercased() ?? scheme
        security = innerScheme == "https" ? .secure : .notSecure
        words = nil
        subdomainLabels = parts.labels
        site = parts.site
        isEncoded = parts.isEncoded
        port = hosted.port.map { ":\($0)" }
        fullAddress = Self.address(of: url, showingHost: parts.isEncoded ? nil : (parts.labels + [parts.site]).joined(separator: "."))
    }

    private init(hostless words: Words, address: String, isPopup: Bool, openerHost: String?) {
        security = .hostless
        self.words = words
        subdomainLabels = []
        site = nil
        port = nil
        isEncoded = false
        self.isPopup = isPopup
        self.openerHost = openerHost
        fullAddress = address
    }

    // MARK: The host

    /// The host of `url` split for showing: the labels before the registrable domain, the registrable domain (or the whole
    /// host when it has none), and whether it is shown encoded. Nil for a URL with no host.
    static func hostParts(of url: URL, suffixes: PublicSuffixList) -> (labels: [String], site: String, isEncoded: Bool)? {
        guard var host = rawHost(of: url) else { return nil }
        if host.hasSuffix(".") { host.removeLast() }
        // An address is its own site: nothing of it is elided. An IPv6 address is shown in its brackets.
        if host.contains(":") { return ([], "[\(host)]", false) }
        if host.allSatisfy({ $0.isNumber || $0 == "." }) { return ([], host, false) }
        let ascii = asciiHost(host)
        let decodedLabels = ascii.split(separator: ".").map { label in
            label.hasPrefix("xn--") ? (Punycode.decode(String(label.dropFirst(4))) ?? String(label)) : String(label)
        }
        let encoded = decodedLabels.contains { MixedScript.isMixed($0) } || MixedScript.hasWholeScriptLookalike(decodedLabels)
        let shownLabels = encoded ? ascii.split(separator: ".").map(String.init) : decodedLabels
        guard let registrable = suffixes.registrableDomain(of: ascii) else { return ([], shownLabels.joined(separator: "."), encoded) }
        let siteCount = registrable.split(separator: ".").count
        let total = shownLabels.count
        guard siteCount <= total else { return ([], shownLabels.joined(separator: "."), encoded) }
        return (Array(shownLabels.prefix(total - siteCount)), shownLabels.suffix(siteCount).joined(separator: "."), encoded)
    }

    /// The host of `url`, lowercased, as Foundation gives it: the ASCII (punycode) form of a Unicode host, an IPv6 address
    /// without its brackets. Nil for none.
    static func rawHost(of url: URL) -> String? {
        guard var host = url.host(percentEncoded: false), !host.isEmpty else { return nil }
        if host.contains("%"), let decoded = host.removingPercentEncoding { host = decoded }
        if host.hasPrefix("["), host.hasSuffix("]") { host = String(host.dropFirst().dropLast()) }
        return host.lowercased()
    }

    /// The ASCII (punycode) form of a host that may hold Unicode; the host itself when it cannot be converted.
    static func asciiHost(_ host: String) -> String {
        guard host.unicodeScalars.contains(where: { !$0.isASCII }) else { return host }
        var components = URLComponents()
        components.host = host
        return components.encodedHost?.lowercased() ?? host
    }

    /// `url`'s address without its user name and password, as Safari shows it (a password never shows, and
    /// "https://accounts.example.com@evil.example/" never reads as the first host), and with its host replaced by `host`
    /// (the Unicode form), or as it is when `host` is nil.
    private static func address(of url: URL, showingHost host: String?) -> String {
        let text = withoutCredentials(url).absoluteString
        guard let host, let raw = rawHost(of: url) else { return text }
        let asciiHost = Self.asciiHost(raw)
        guard asciiHost != host, let range = text.range(of: asciiHost, options: .caseInsensitive) else { return text }
        return text.replacingCharacters(in: range, with: host)
    }

    /// `url` without the user name and password before its host (a blob's inside it too); `url` itself when it has neither.
    static func withoutCredentials(_ url: URL) -> URL {
        if url.scheme?.lowercased() == "blob", let inner = URL(string: String(url.absoluteString.dropFirst("blob:".count))) {
            let stripped = withoutCredentials(inner)
            return stripped == inner ? url : (URL(string: "blob:" + stripped.absoluteString) ?? url)
        }
        guard url.user(percentEncoded: true) != nil || url.password(percentEncoded: true) != nil,
              var components = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return url }
        components.percentEncodedUser = nil
        components.percentEncodedPassword = nil
        return components.url ?? url
    }

    // MARK: Elision

    /// The subdomain labels that fit `width` when each candidate is measured by `measure` (the labels shown and whether
    /// an ellipsis leads them): all of them when they fit, else the fewest dropped from the left, with the ellipsis. The
    /// site and the port are never dropped, so a host whose site alone is wider than `width` keeps just the site.
    static func fittingLabels(_ labels: [String], width: CGFloat, measure: ([String], Bool) -> CGFloat)
        -> (labels: [String], elided: Bool) {
        if measure(labels, false) <= width { return (labels, false) }
        var shown = labels
        while !shown.isEmpty {
            shown.removeFirst()
            if measure(shown, true) <= width { return (shown, true) }
        }
        return ([], !labels.isEmpty)
    }
}

/// Punycode (RFC 3492), the decoding half: an `xn--` label's ASCII back to Unicode, for showing a host that does not mix
/// alphabets in its own script.
enum Punycode {
    private static let base = 36, tMin = 1, tMax = 26, skew = 38, damp = 700, initialBias = 72, initialN = 128

    /// The Unicode label for `input` (the part after `xn--`); nil when it is not valid punycode.
    static func decode(_ input: String) -> String? {
        let scalars = Array(input.unicodeScalars)
        guard scalars.allSatisfy(\.isASCII) else { return nil }
        var output: [UInt32] = []
        var position = 0
        if let delimiter = scalars.lastIndex(of: "-") {
            output = scalars[..<delimiter].map(\.value)
            position = delimiter + 1
        }
        var n = initialN, i = 0, bias = initialBias
        while position < scalars.count {
            let oldI = i
            var weight = 1
            var k = base
            while true {
                guard position < scalars.count, let digit = digitValue(scalars[position]) else { return nil }
                position += 1
                let (product, overflow) = digit.multipliedReportingOverflow(by: weight)
                guard !overflow, i <= Int.max - product else { return nil }
                i += product
                let t = k <= bias ? tMin : (k >= bias + tMax ? tMax : k - bias)
                if digit < t { break }
                let (next, overflowWeight) = weight.multipliedReportingOverflow(by: base - t)
                guard !overflowWeight else { return nil }
                weight = next
                k += base
            }
            let count = output.count + 1
            bias = adapt(i - oldI, count: count, first: oldI == 0)
            n += i / count
            i %= count
            guard n <= 0x10FFFF, Unicode.Scalar(UInt32(n)) != nil else { return nil }
            output.insert(UInt32(n), at: i)
            i += 1
        }
        var text = String.UnicodeScalarView()
        for value in output {
            guard let scalar = Unicode.Scalar(value) else { return nil }
            text.append(scalar)
        }
        return String(text)
    }

    private static func digitValue(_ scalar: Unicode.Scalar) -> Int? {
        switch scalar.value {
        case 0x30...0x39: Int(scalar.value) - 0x30 + 26
        case 0x41...0x5A: Int(scalar.value) - 0x41
        case 0x61...0x7A: Int(scalar.value) - 0x61
        default: nil
        }
    }

    private static func adapt(_ delta: Int, count: Int, first: Bool) -> Int {
        var delta = first ? delta / damp : delta / 2
        delta += delta / count
        var k = 0
        while delta > ((base - tMin) * tMax) / 2 {
            delta /= base - tMin
            k += base
        }
        return k + ((base - tMin + 1) * delta) / (delta + skew)
    }
}

/// Whether a host label mixes alphabets (ofs-0rs): Latin with Cyrillic or Greek, or any two scripts outside the
/// combinations a language writes together (Japanese: Han, Hiragana, Katakana; Chinese: Han, Bopomofo; Korean: Han,
/// Hangul; each with Latin). Digits, the hyphen and combining marks belong to every script. The scripts come from the
/// Unicode blocks of the letters, which is enough to tell the alphabets lookalikes borrow from.
enum MixedScript {
    enum Script: Hashable {
        case latin, greek, cyrillic, armenian, hebrew, arabic, georgian, han, hiragana, katakana, bopomofo, hangul, thai
        case block(UInt32)
    }

    private static let allowed: [Set<Script>] = [
        [.latin, .han, .hiragana, .katakana],
        [.latin, .han, .bopomofo],
        [.latin, .han, .hangul],
    ]

    static func isMixed(_ label: String) -> Bool {
        let scripts = Set(label.unicodeScalars.compactMap(script(of:)))
        guard scripts.count > 1 else { return false }
        return !allowed.contains { scripts.isSubset(of: $0) }
    }

    /// The letters of an alphabet that read as Latin ones in a host (Cyrillic "а" as "a", Greek "ο" as "o"), as the browsers'
    /// whole-script lookalike checks list them.
    private static let latinLookalikes: [Script: Set<Unicode.Scalar>] = [
        .cyrillic: Set("аысԁеԍһіюјӏорԗԛѕԝхуъьҽпгѵѡ".unicodeScalars),
        .greek: Set("αγεικνορτυχω".unicodeScalars),
        .armenian: Set("ագզհյոռսւցքօ".unicodeScalars),
    ]

    /// Whether a label of the host (`labels`, Unicode, the top-level domain last) is a whole-script lookalike: every letter
    /// of it in one non-Latin alphabet and each with a Latin lookalike ("аррӏе", all Cyrillic, reads as "apple"), while the
    /// top-level domain is not in that alphabet (the label is at home under ".рф", not under ".com"). A host of one label
    /// is checked as if its top-level domain were Latin.
    static func hasWholeScriptLookalike(_ labels: [String]) -> Bool {
        guard let topLevel = labels.last else { return false }
        let homeScripts = labels.count > 1 ? Set(topLevel.unicodeScalars.compactMap(script(of:))) : []
        let checked = labels.count > 1 ? labels.dropLast() : labels[...]
        return checked.contains { label in
            let letters = label.unicodeScalars.filter { script(of: $0) != nil }
            guard let first = letters.first, let alphabet = script(of: first), let lookalikes = latinLookalikes[alphabet],
                  !homeScripts.contains(alphabet) else { return false }
            return letters.allSatisfy { script(of: $0) == alphabet && lookalikes.contains($0) }
        }
    }

    /// The script of a letter; nil for what every script shares (ASCII digits and punctuation, combining marks).
    static func script(of scalar: Unicode.Scalar) -> Script? {
        let value = scalar.value
        switch value {
        case 0x41...0x5A, 0x61...0x7A: return .latin
        case 0x00...0x7F: return nil
        case 0xC0...0x24F where value != 0xD7 && value != 0xF7: return .latin
        case 0x1E00...0x1EFF, 0x2C60...0x2C7F, 0xA720...0xA7FF, 0xAB30...0xAB6F, 0xFF21...0xFF3A, 0xFF41...0xFF5A: return .latin
        case 0x300...0x36F, 0x1AB0...0x1AFF, 0x1DC0...0x1DFF, 0x20D0...0x20FF, 0xFE20...0xFE2F: return nil
        case 0x370...0x3FF, 0x1F00...0x1FFF: return .greek
        case 0x400...0x52F, 0x1C80...0x1C8F, 0x2DE0...0x2DFF, 0xA640...0xA69F: return .cyrillic
        case 0x530...0x58F: return .armenian
        case 0x590...0x5FF: return .hebrew
        case 0x600...0x6FF, 0x750...0x77F, 0x8A0...0x8FF, 0xFB50...0xFDFF, 0xFE70...0xFEFF: return .arabic
        case 0xE00...0xE7F: return .thai
        case 0x10A0...0x10FF, 0x2D00...0x2D2F: return .georgian
        case 0x1100...0x11FF, 0x3130...0x318F, 0xAC00...0xD7AF: return .hangul
        case 0x3040...0x309F: return .hiragana
        case 0x30A0...0x30FF, 0x31F0...0x31FF: return .katakana
        case 0x3100...0x312F, 0x31A0...0x31BF: return .bopomofo
        case 0x3400...0x4DBF, 0x4E00...0x9FFF, 0xF900...0xFAFF, 0x20000...0x2FFFF: return .han
        default: return .block(value >> 7)
        }
    }
}
