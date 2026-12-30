/// The public suffix list (publicsuffix.org) and its algorithm (ofs-57v.4): which part of a domain name a registry
/// hands out, so the origin matcher can tell `login.example.co.uk` and `example.co.uk` apart from `other.co.uk`.
///
/// The list is compiled into the build: `Sources/Credentials/PublicSuffixData/public_suffix_list.dat`, a pinned copy
/// that `scripts/refresh-public-suffix-list.zsh` refreshes, is turned into `PublicSuffixData` by the
/// `public-suffix-compile` build tool, which converts every rule to its ASCII (punycode) form and refuses a copy that
/// does not match the checksum in `pin.json`. Nothing is downloaded at build time or at run time. The list is
/// MPL-2.0; its license text is in `PublicSuffixData/LICENSE` and in the app's Acknowledgements.
///
/// The algorithm is publicsuffix.org's, on ASCII names: a rule matches a name when its labels equal the name's
/// rightmost labels, a `*` label matching any one label; an exception rule (`!`) that matches prevails, and its public
/// suffix is the rule without its leftmost label; otherwise the matching rule with the most labels prevails, and the
/// implicit rule `*` when none matches. Both of the list's sections are used, ICANN's and the private one, as browsers
/// use them, so `a.github.io` and `b.github.io` are different sites.
public struct PublicSuffixList: Sendable {
    /// The list compiled into this build. Parsed once, on first use.
    public static let bundled = PublicSuffixList(compiledRules: PublicSuffixData.rules)

    /// The bundled list's VERSION line, as publicsuffix.org published it.
    public static var bundledVersion: String { PublicSuffixData.version }

    /// Normal rules, as written.
    private let normal: Set<String>
    /// Wildcard rules without their leading `*.`.
    private let wildcard: Set<String>
    /// Exception rules without their leading `!`.
    private let exception: Set<String>

    /// A list from rules in the compiled form: one ASCII rule per line, lowercase, `*.` only as the leftmost label,
    /// `!` only first. Lines that are empty or start with `//` are skipped.
    init(compiledRules: String) {
        var normal = Set<String>(), wildcard = Set<String>(), exception = Set<String>()
        for line in compiledRules.split(separator: "\n", omittingEmptySubsequences: true) where !line.hasPrefix("//") {
            if line.hasPrefix("!") {
                exception.insert(String(line.dropFirst()))
            } else if line.hasPrefix("*.") {
                wildcard.insert(String(line.dropFirst(2)))
            } else {
                normal.insert(String(line))
            }
        }
        self.normal = normal
        self.wildcard = wildcard
        self.exception = exception
    }

    /// Every rule as the compiled form writes it (`*.ck`, `!www.ck`, `co.uk`), for tests.
    var rules: Set<String> {
        normal.union(wildcard.map { "*." + $0 }).union(exception.map { "!" + $0 })
    }

    /// The public suffix of `host` in ASCII, such as `co.uk` for `www.example.co.uk`; nil when `host` is not a domain
    /// name (an IP address, an empty label, a character no host has). The name is normalized first (`HostName`):
    /// Unicode to punycode, lowercase, no trailing dot.
    public func publicSuffix(of host: String) -> String? {
        guard case .domain(let name)? = HostName(host) else { return nil }
        return publicSuffix(ofASCII: name)
    }

    /// The registrable domain of `host` in ASCII: its public suffix and one more label, such as `example.co.uk` for
    /// `www.example.co.uk`. Nil when `host` is a public suffix itself (`co.uk`, `github.io`, an unlisted single label
    /// such as `localhost`) or not a domain name.
    public func registrableDomain(of host: String) -> String? {
        guard case .domain(let name)? = HostName(host) else { return nil }
        return registrableDomain(ofASCII: name)
    }

    /// The public suffix of a name already normalized by `HostName`.
    func publicSuffix(ofASCII name: String) -> String {
        let labels = Self.labelStarts(of: name)
        return String(name[labels[labels.count - suffixLabelCount(name, labels: labels)]...])
    }

    /// The registrable domain of a name already normalized by `HostName`.
    func registrableDomain(ofASCII name: String) -> String? {
        let labels = Self.labelStarts(of: name)
        let suffixCount = suffixLabelCount(name, labels: labels)
        guard labels.count > suffixCount else { return nil }
        return String(name[labels[labels.count - suffixCount - 1]...])
    }

    /// How many labels the prevailing rule gives the public suffix of `name`, whose labels start at `labels`.
    private func suffixLabelCount(_ name: String, labels: [String.Index]) -> Int {
        var longest = 1
        var longestException = 0
        for (index, start) in labels.enumerated() {
            let count = labels.count - index
            let suffix = String(name[start...])
            if exception.contains(suffix) { longestException = max(longestException, count) }
            if normal.contains(suffix) { longest = max(longest, count) }
            if index + 1 < labels.count, wildcard.contains(String(name[labels[index + 1]...])) { longest = max(longest, count) }
        }
        // The compiler refuses an exception rule of one label, so the public suffix keeps at least one.
        return longestException > 0 ? max(longestException - 1, 1) : longest
    }

    /// Where each label of `name` starts, leftmost first.
    private static func labelStarts(of name: String) -> [String.Index] {
        var starts = [name.startIndex]
        var index = name.startIndex
        while let dot = name[index...].firstIndex(of: ".") {
            index = name.index(after: dot)
            starts.append(index)
        }
        return starts
    }
}
