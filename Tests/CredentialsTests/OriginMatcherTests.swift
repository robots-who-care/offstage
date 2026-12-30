import Foundation
import Testing
@testable import Credentials

/// The origin matcher both providers use (ofs-57v.4): registrable domains under the bundled public suffix list, the
/// item's autofill rule, https off loopback, ports, and hosts in every spelling. The matrix is the bead's acceptance.
@Suite("Origin matcher")
struct OriginMatcherTests {
    /// One cell of the matrix: an item's website, its autofill rule, the frame's origin and whether the item is offered.
    struct Row: CustomTestStringConvertible, Sendable {
        var name: String
        var website: String
        var autofill: CredentialWebsite.Autofill
        var frame: String
        var matches: Bool

        init(_ name: String, _ website: String, _ autofill: CredentialWebsite.Autofill = .anywhereOnWebsite, frame: String, _ matches: Bool) {
            self.name = name
            self.website = website
            self.autofill = autofill
            self.frame = frame
            self.matches = matches
        }

        var testDescription: String { "\(name): \(website) [\(autofill.rawValue)] in \(frame) -> \(matches ? "match" : "no match")" }
    }

    static let matrix: [Row] = [
        // Subdomains of one registrable domain.
        Row("subdomain", "https://example.com", frame: "https://login.example.com", true),
        Row("subdomain, item for the subdomain", "https://login.example.com/signin", frame: "https://example.com", true),
        Row("sibling subdomains", "https://login.example.com", frame: "https://www.example.com", true),
        Row("deep subdomain", "https://example.com", frame: "https://a.b.c.example.com", true),
        // Multi-part public suffixes.
        Row("multi-part TLD, another site", "https://example.co.uk", frame: "https://other.co.uk", false),
        Row("multi-part TLD, subdomain", "https://example.co.uk", frame: "https://a.example.co.uk", true),
        Row("multi-part TLD, item for the subdomain", "https://a.example.co.uk", frame: "https://example.co.uk", true),
        Row("a public suffix as the item's host", "https://co.uk", frame: "https://example.co.uk", false),
        Row("a public suffix as both hosts", "https://co.uk", frame: "https://co.uk", true),
        // Lookalikes.
        Row("lookalike: the item's name as a subdomain", "https://example.com", frame: "https://example.com.evil.net", false),
        Row("lookalike: digit for a letter", "https://example.com", frame: "https://examp1e.com", false),
        Row("lookalike: a longer name", "https://example.com", frame: "https://notexample.com", false),
        Row("lookalike: Cyrillic a in the frame", "https://apple.com", frame: "https://xn--pple-43d.com", false),
        Row("lookalike: Cyrillic a in the item", "https://аpple.com", frame: "https://apple.com", false),
        Row("lookalike: Cyrillic a under a subdomain", "https://apple.com", frame: "https://login.xn--pple-43d.com", false),
        Row("lookalike: the item's name in a path", "https://evil.net/example.com", frame: "https://example.com", false),
        Row("lookalike: the item's name in the user part", "https://example.com@evil.test", frame: "https://example.com", false),
        // The private section, as browsers use it.
        Row("private suffix: two sites on github.io", "https://a.github.io", frame: "https://b.github.io", false),
        Row("private suffix: a subdomain of one site", "https://a.github.io", frame: "https://login.a.github.io", true),
        Row("private suffix as the item's host", "https://github.io", frame: "https://a.github.io", false),
        // Wildcard and exception rules (*.ck and !www.ck, *.kobe.jp and !city.kobe.jp).
        Row("wildcard: a subdomain of the registrable domain", "https://b.test.ck", frame: "https://a.b.test.ck", true),
        Row("wildcard: two sites under one wildcard suffix", "https://b.test.ck", frame: "https://c.test.ck", false),
        Row("wildcard: the suffix itself", "https://test.ck", frame: "https://b.test.ck", false),
        Row("exception: www.ck is registrable", "https://www.ck", frame: "https://login.www.ck", true),
        Row("exception: another .ck name is a suffix", "https://www.ck", frame: "https://other.ck", false),
        Row("exception: city.kobe.jp is registrable", "https://city.kobe.jp", frame: "https://www.city.kobe.jp", true),
        Row("wildcard: two sites under c.kobe.jp", "https://a.c.kobe.jp", frame: "https://b.c.kobe.jp", false),
        // https only, except loopback.
        Row("http refused off loopback", "http://example.com", frame: "http://example.com", false),
        Row("http frame refused for an https item", "https://example.com", frame: "http://example.com", false),
        Row("an http item in an https frame", "http://example.com", frame: "https://www.example.com", true),
        Row("http on 127.0.0.1", "http://127.0.0.1:8080", frame: "http://127.0.0.1:8080", true),
        Row("http on 127.0.0.0/8", "http://127.0.0.2", frame: "http://127.0.0.2", true),
        Row("http on localhost", "http://localhost:3000/login", frame: "http://localhost:3000", true),
        Row("http on ::1", "http://[::1]:8080", frame: "http://[::1]:8080", true),
        Row("http on an address off this Mac", "http://192.0.2.10", frame: "http://192.0.2.10", false),
        Row("http on a .local host", "http://printer.local", frame: "http://printer.local", false),
        Row("another scheme in the item", "ftp://example.com", frame: "https://example.com", false),
        Row("an app link in the item", "androidapp://example.com", frame: "https://example.com", false),
        // Autofill rules.
        Row("ExactDomain: a subdomain", "https://example.com", .exactDomain, frame: "https://login.example.com", false),
        Row("ExactDomain: the parent", "https://login.example.com", .exactDomain, frame: "https://example.com", false),
        Row("ExactDomain: the same host", "https://login.example.com", .exactDomain, frame: "https://login.example.com", true),
        Row("ExactDomain: the same host spelled differently", "https://LOGIN.Example.com.", .exactDomain, frame: "https://login.example.com", true),
        Row("Never: the same host", "https://example.com", .never, frame: "https://example.com", false),
        Row("Never: a subdomain", "https://example.com", .never, frame: "https://login.example.com", false),
        // IP literals match by exact address.
        Row("IPv4: the same address", "https://192.0.2.10/login", frame: "https://192.0.2.10", true),
        Row("IPv4: another address", "https://192.0.2.10", frame: "https://192.0.2.11", false),
        Row("IPv4: no matching by the last labels", "https://192.0.2.10", frame: "https://198.51.2.10", false),
        Row("IPv4: another spelling of the address", "https://3221225994", frame: "https://192.0.2.10", true),
        Row("IPv6: the same address", "https://[2001:db8::1]", frame: "https://[2001:db8::1]", true),
        Row("IPv6: another address", "https://[2001:db8::1]", frame: "https://[2001:db8::2]", false),
        Row("IPv6: another spelling of the address", "https://[2001:DB8:0:0:0:0:0:1]", frame: "https://[2001:db8::1]", true),
        // .local and single-label hosts match by exact host.
        Row(".local: the same host", "https://printer.local", frame: "https://printer.local", true),
        Row(".local: another host", "https://printer.local", frame: "https://scanner.local", false),
        Row(".local: siblings under one name", "https://a.printer.local", frame: "https://b.printer.local", false),
        Row(".local: a subdomain", "https://printer.local", frame: "https://admin.printer.local", false),
        Row("single label: the same host", "https://intranet", frame: "https://intranet", true),
        Row("single label: a subdomain", "https://intranet", frame: "https://a.intranet", false),
        Row("localhost and 127.0.0.1 are different hosts", "http://localhost:8080", frame: "http://127.0.0.1:8080", false),
        // Ports.
        Row("port: the item's port", "https://example.com:8443", frame: "https://login.example.com:8443", true),
        Row("port: the item names one, the frame is on the default", "https://example.com:8443", frame: "https://example.com", false),
        Row("port: the item names none, the frame is on another", "https://example.com", frame: "https://example.com:8443", false),
        Row("port: the item names the default", "https://example.com:443", frame: "https://example.com", true),
        Row("port: 443 named on an http item", "http://example.com:443", frame: "https://example.com", true),
        Row("port: another loopback port", "http://localhost:18999", frame: "http://localhost:18998", false),
        Row("port: no port on loopback, the frame on one", "http://localhost", frame: "http://localhost:8080", false),
        // Spelling.
        Row("trailing dot and uppercase", "https://EXAMPLE.com./login", frame: "https://Login.Example.COM.", true),
        Row("an item stored without a scheme", "example.com/login", frame: "https://www.example.com", true),
        Row("an item with white space around it", "  https://example.com \n", frame: "https://example.com", true),
        // Unicode hosts.
        Row("Unicode item, punycode frame", "https://bücher.de", frame: "https://www.xn--bcher-kva.de", true),
        Row("punycode item, Unicode frame", "https://xn--bcher-kva.de", frame: "https://shop.bücher.de", true),
        Row("Unicode item, uppercase", "https://BÜCHER.de", .exactDomain, frame: "https://xn--bcher-kva.de", true),
        Row("an accent dropped is another site", "https://bucher.de", frame: "https://xn--bcher-kva.de", false),
        Row("Unicode suffix, a subdomain", "https://食狮.公司.cn", frame: "https://www.xn--85x722f.xn--55qx5d.cn", true),
        Row("Unicode suffix, two sites", "https://a.公司.cn", frame: "https://b.公司.cn", false),
        // Websites that are not URLs.
        Row("not a URL", "not a url at all", frame: "https://example.com", false),
        Row("empty", "", frame: "https://example.com", false),
        Row("an invalid host", "https://exa..mple.com", frame: "https://exa..mple.com", false),
    ]

    static func origin(_ text: String) -> CredentialOrigin {
        CredentialOrigin(url: URL(string: text)!)!
    }

    @Test("the matrix: subdomains, multi-part and private suffixes, lookalikes, wildcards and exceptions, schemes, rules, addresses, ports, spellings", arguments: matrix)
    func matrixCell(_ row: Row) {
        let matcher = RegistrableDomainMatcher()
        let website = CredentialWebsite(url: row.website, autofill: row.autofill)
        #expect(matcher.matches([website], origin: Self.origin(row.frame)) == row.matches)
    }

    @Test("an item matches when any of its websites does, and an item with none never does")
    func severalWebsites() {
        let matcher = RegistrableDomainMatcher()
        let frame = Self.origin("https://login.example.com")
        let websites = [
            CredentialWebsite(url: "https://other.test", autofill: .anywhereOnWebsite),
            CredentialWebsite(url: "https://example.com", autofill: .never),
            CredentialWebsite(url: "https://example.com", autofill: .anywhereOnWebsite),
        ]
        #expect(matcher.matches(websites, origin: frame))
        #expect(!matcher.matches(Array(websites.prefix(2)), origin: frame))
        #expect(!matcher.matches([], origin: frame))
    }

    @Test("the frame's origin decides, not the top page's: a cross-site frame gets the frame site's items only")
    func frameOriginDecides() {
        let matcher = RegistrableDomainMatcher()
        let topItem = [CredentialWebsite(url: "https://news.example.com", autofill: .anywhereOnWebsite)]
        let frameItem = [CredentialWebsite(url: "https://accounts.identity.test", autofill: .anywhereOnWebsite)]
        // A page on example.com that embeds a sign-in frame from identity.test.
        let top = Self.origin("https://www.example.com")
        let frame = Self.origin("https://login.identity.test")
        #expect(matcher.matches(topItem, origin: top), "the top page's own item, for a field in the top page")
        #expect(!matcher.matches(topItem, origin: frame), "the top page's item is not offered in the other site's frame")
        #expect(matcher.matches(frameItem, origin: frame), "the frame site's item is offered in its frame")
        #expect(!matcher.matches(frameItem, origin: top), "and not in the top page that embeds it")
        // An evil page framing the real site: the frame's origin is the real site, so its item is offered in the frame only.
        let evilTop = Self.origin("https://example.com.evil.net")
        let realFrame = Self.origin("https://login.example.com")
        #expect(!matcher.matches(topItem, origin: evilTop))
        #expect(matcher.matches(topItem, origin: realFrame))
    }

    @Test("which frames can be filled at all: https, or http on loopback; never another scheme or an invalid host")
    func canMatch() {
        let matcher = RegistrableDomainMatcher()
        for fillable in ["https://example.com", "https://192.0.2.10:8443", "https://[2001:db8::1]", "https://printer.local",
                         "http://localhost:8080", "http://127.0.0.1", "http://127.1.2.3:9000", "http://[::1]"] {
            #expect(matcher.canMatch(Self.origin(fillable)), "\(fillable)")
        }
        for refused in ["http://example.com", "http://192.0.2.10", "http://printer.local", "http://localhost.example.com",
                        "ftp://example.com", "wss://example.com", "https://exa..mple.com", "https://a*b.example.com"] {
            #expect(!matcher.canMatch(Self.origin(refused)), "\(refused)")
        }
    }

    @Test("the list decides what a site is: a suffix added to the list separates its subdomains")
    func listDecides() {
        let websites = [CredentialWebsite(url: "https://a.shared.test", autofill: .anywhereOnWebsite)]
        let frame = Self.origin("https://b.shared.test")
        #expect(RegistrableDomainMatcher().matches(websites, origin: frame), "test is unlisted: shared.test is one site")
        let custom = RegistrableDomainMatcher(suffixList: PublicSuffixList(compiledRules: "test\nshared.test\n"))
        #expect(!custom.matches(websites, origin: frame), "with shared.test a suffix, a.shared.test and b.shared.test are two sites")
        #expect(custom.matches(websites, origin: Self.origin("https://login.a.shared.test")))
    }

    @Test("a website's origin: read as https without a scheme, nil when it is not a URL with a host")
    func storedWebsiteOrigins() {
        #expect(RegistrableDomainMatcher.origin(of: "example.com")?.description == "https://example.com")
        #expect(RegistrableDomainMatcher.origin(of: "localhost:8080")?.description == "https://localhost:8080")
        #expect(RegistrableDomainMatcher.origin(of: "http://Example.com:80/x")?.description == "http://example.com")
        #expect(RegistrableDomainMatcher.origin(of: "  ") == nil)
        #expect(RegistrableDomainMatcher.origin(of: "https://") == nil)
    }
}
