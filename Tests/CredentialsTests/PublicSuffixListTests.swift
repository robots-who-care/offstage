import CryptoKit
import Foundation
import Testing
@testable import Credentials

/// The bundled public suffix list and its algorithm (ofs-57v.4): the pinned copy against its recorded checksum, the
/// compiled rules against the file, publicsuffix.org's own test cases, and host normalization.
@Suite("Public suffix list")
struct PublicSuffixListTests {
    /// `Sources/Credentials/PublicSuffixData` in the checkout these tests were compiled from.
    static let dataFolder = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        .appending(path: "Sources/Credentials/PublicSuffixData")

    static func sha256(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    static func pin() throws -> [String: Any] {
        let data = try Data(contentsOf: dataFolder.appending(path: "pin.json"))
        return try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
    }

    // MARK: The pinned copy

    @Test("the checked-in list matches the checksum, version and commit pin.json records, and the build compiled that file")
    func checkedInListMatchesItsPin() throws {
        let pin = try Self.pin()
        let list = try Data(contentsOf: Self.dataFolder.appending(path: "public_suffix_list.dat"))
        let text = try #require(String(data: list, encoding: .utf8))
        #expect(pin["source"] as? String == "https://publicsuffix.org/list/public_suffix_list.dat")
        #expect(pin["license"] as? String == "MPL-2.0")
        #expect(Self.sha256(list) == pin["sha256"] as? String, "refresh with scripts/refresh-public-suffix-list.zsh; never edit the list")
        #expect(PublicSuffixData.sha256 == pin["sha256"] as? String, "the build compiled another file")
        let version = try #require(pin["version"] as? String)
        let commit = try #require(pin["commit"] as? String)
        #expect(text.contains("\n// VERSION: \(version)\n"))
        #expect(text.contains("\n// COMMIT: \(commit)\n"))
        #expect(PublicSuffixData.version == version)
        #expect(PublicSuffixData.commit == commit)
        #expect(PublicSuffixList.bundledVersion == version)
        #expect((pin["upstreamSHA256"] as? String)?.count == 64)
        #expect(pin["fetched"] as? String != nil)
        #expect(PublicSuffixData.icannRuleCount == pin["icannRules"] as? Int)
        #expect(PublicSuffixData.privateRuleCount == pin["privateRules"] as? Int)
        // The file keeps the list's MPL-2.0 notice, and the license text is the one recorded.
        #expect(text.hasPrefix("// This Source Code Form is subject to the terms of the Mozilla Public\n// License, v. 2.0."))
        let license = try Data(contentsOf: Self.dataFolder.appending(path: "LICENSE"))
        #expect(Self.sha256(license) == pin["licenseSHA256"] as? String)
        #expect(String(decoding: license, as: UTF8.self).hasPrefix("Mozilla Public License Version 2.0\n"))
        // Only rules and section markers below the header: the copy carries no submitter's contact.
        #expect(text.range(of: #"[A-Za-z0-9._%+-]+@[A-Za-z0-9-]+\.[A-Za-z]{2,}"#, options: .regularExpression) == nil)
    }

    @Test("the compiled rules are the file's rules, each converted as HostName converts hosts, in both sections")
    func compiledRulesEqualTheFile() throws {
        let text = try String(contentsOf: Self.dataFolder.appending(path: "public_suffix_list.dat"), encoding: .utf8)
        var expected = Set<String>()
        var sections: [String] = []
        for line in text.split(separator: "\n") {
            if line.hasPrefix("// ===BEGIN ") { sections.append(String(line)) }
            guard !line.hasPrefix("//") else { continue }
            var body = Substring(line)
            var prefix = ""
            if body.hasPrefix("!") { prefix = "!"; body = body.dropFirst() }
            if body.hasPrefix("*.") { prefix = "*."; body = body.dropFirst(2) }
            let ascii = try #require(HostName.asciiDomain(String(body)), "\(line)")
            expected.insert(prefix + ascii)
        }
        #expect(sections == ["// ===BEGIN ICANN DOMAINS===", "// ===BEGIN PRIVATE DOMAINS==="])
        let compiled = PublicSuffixList.bundled.rules
        #expect(compiled == expected)
        #expect(compiled.count == PublicSuffixData.icannRuleCount + PublicSuffixData.privateRuleCount)
        #expect(PublicSuffixData.icannRuleCount > 5_000 && PublicSuffixData.privateRuleCount > 2_000)
        // Both kinds of rule the algorithm has beyond the normal one, and Unicode rules in their punycode form.
        #expect(compiled.isSuperset(of: ["*.ck", "!www.ck", "*.kobe.jp", "!city.kobe.jp", "github.io", "co.uk", "xn--55qx5d.cn"]))
        #expect(!compiled.contains("公司.cn"))
    }

    // MARK: publicsuffix.org's test cases

    /// tests/test_psl.txt of github.com/publicsuffix/list at the pinned commit fb7b2f6c14cfb03225337305b59adbc9a0fadc1e
    /// (dedicated to the public domain, CC0), every active case: a host and its registrable domain, nil for none. The
    /// expected Unicode names are compared in their punycode form, which is what `registrableDomain(of:)` returns.
    static let officialCases: [(String?, String?)] = [
        (nil, nil),
        ("COM", nil), ("example.COM", "example.com"), ("WwW.example.COM", "example.com"),
        (".com", nil), (".example", nil), (".example.com", nil), (".example.example", nil),
        ("example", nil), ("example.example", "example.example"), ("b.example.example", "example.example"),
        ("a.b.example.example", "example.example"),
        ("biz", nil), ("domain.biz", "domain.biz"), ("b.domain.biz", "domain.biz"), ("a.b.domain.biz", "domain.biz"),
        ("com", nil), ("example.com", "example.com"), ("b.example.com", "example.com"), ("a.b.example.com", "example.com"),
        ("uk.com", nil), ("example.uk.com", "example.uk.com"), ("b.example.uk.com", "example.uk.com"),
        ("a.b.example.uk.com", "example.uk.com"), ("test.ac", "test.ac"),
        ("mm", nil), ("c.mm", nil), ("b.c.mm", "b.c.mm"), ("a.b.c.mm", "b.c.mm"),
        ("jp", nil), ("test.jp", "test.jp"), ("www.test.jp", "test.jp"), ("ac.jp", nil), ("test.ac.jp", "test.ac.jp"),
        ("www.test.ac.jp", "test.ac.jp"), ("kyoto.jp", nil), ("test.kyoto.jp", "test.kyoto.jp"), ("ide.kyoto.jp", nil),
        ("b.ide.kyoto.jp", "b.ide.kyoto.jp"), ("a.b.ide.kyoto.jp", "b.ide.kyoto.jp"), ("c.kobe.jp", nil),
        ("b.c.kobe.jp", "b.c.kobe.jp"), ("a.b.c.kobe.jp", "b.c.kobe.jp"), ("city.kobe.jp", "city.kobe.jp"),
        ("www.city.kobe.jp", "city.kobe.jp"),
        ("ck", nil), ("test.ck", nil), ("b.test.ck", "b.test.ck"), ("a.b.test.ck", "b.test.ck"), ("www.ck", "www.ck"),
        ("www.www.ck", "www.ck"),
        ("us", nil), ("test.us", "test.us"), ("www.test.us", "test.us"), ("ak.us", nil), ("test.ak.us", "test.ak.us"),
        ("www.test.ak.us", "test.ak.us"), ("k12.ak.us", nil), ("test.k12.ak.us", "test.k12.ak.us"),
        ("www.test.k12.ak.us", "test.k12.ak.us"),
        ("食狮.com.cn", "食狮.com.cn"), ("食狮.公司.cn", "食狮.公司.cn"), ("www.食狮.公司.cn", "食狮.公司.cn"),
        ("shishi.公司.cn", "shishi.公司.cn"), ("公司.cn", nil), ("食狮.中国", "食狮.中国"), ("www.食狮.中国", "食狮.中国"),
        ("shishi.中国", "shishi.中国"), ("中国", nil),
        ("xn--85x722f.com.cn", "xn--85x722f.com.cn"), ("xn--85x722f.xn--55qx5d.cn", "xn--85x722f.xn--55qx5d.cn"),
        ("www.xn--85x722f.xn--55qx5d.cn", "xn--85x722f.xn--55qx5d.cn"), ("shishi.xn--55qx5d.cn", "shishi.xn--55qx5d.cn"),
        ("xn--55qx5d.cn", nil), ("xn--85x722f.xn--fiqs8s", "xn--85x722f.xn--fiqs8s"),
        ("www.xn--85x722f.xn--fiqs8s", "xn--85x722f.xn--fiqs8s"), ("shishi.xn--fiqs8s", "shishi.xn--fiqs8s"), ("xn--fiqs8s", nil),
    ]

    @Test("every case of publicsuffix.org's test file gives its registrable domain")
    func officialTestCases() {
        let list = PublicSuffixList.bundled
        for (host, expected) in Self.officialCases {
            let found = host.flatMap { list.registrableDomain(of: $0) }
            #expect(found == expected.flatMap(HostName.asciiDomain), "\(host ?? "null")")
        }
        #expect(Self.officialCases.count == 78)
    }

    @Test("public suffixes, the private section, and hosts that have no registrable domain")
    func publicSuffixes() {
        let list = PublicSuffixList.bundled
        #expect(list.publicSuffix(of: "www.example.co.uk") == "co.uk")
        #expect(list.registrableDomain(of: "www.example.co.uk") == "example.co.uk")
        #expect(list.publicSuffix(of: "a.github.io") == "github.io", "the private section is used")
        #expect(list.registrableDomain(of: "a.github.io") == "a.github.io")
        #expect(list.registrableDomain(of: "github.io") == nil)
        #expect(list.publicSuffix(of: "example.unlistedtld") == "unlistedtld", "the implicit * rule")
        #expect(list.registrableDomain(of: "Login.Example.COM.") == "example.com")
        #expect(list.registrableDomain(of: "bücher.de") == "xn--bcher-kva.de")
        #expect(list.registrableDomain(of: "localhost") == nil)
        #expect(list.registrableDomain(of: "127.0.0.1") == nil)
        #expect(list.registrableDomain(of: "::1") == nil)
        #expect(list.registrableDomain(of: "a..example.com") == nil)
        #expect(list.registrableDomain(of: "") == nil)
    }

    @Test("the prevailing rule: an exception over everything, then the most labels, then the implicit *")
    func prevailingRule() {
        let list = PublicSuffixList(compiledRules: "// a comment\ncom\nb.com\n*.c.com\n!x.c.com\n*.d.com\nd.com\n!y.e.com\n")
        #expect(list.publicSuffix(ofASCII: "a.com") == "com")
        #expect(list.publicSuffix(ofASCII: "a.b.com") == "b.com", "the rule with more labels wins")
        #expect(list.publicSuffix(ofASCII: "a.w.c.com") == "w.c.com", "a wildcard matches one label")
        #expect(list.publicSuffix(ofASCII: "w.c.com") == "w.c.com")
        #expect(list.registrableDomain(ofASCII: "w.c.com") == nil)
        #expect(list.publicSuffix(ofASCII: "a.x.c.com") == "c.com", "an exception prevails and loses its leftmost label")
        #expect(list.registrableDomain(ofASCII: "a.x.c.com") == "x.c.com")
        #expect(list.publicSuffix(ofASCII: "d.com") == "d.com")
        #expect(list.publicSuffix(ofASCII: "q.d.com") == "q.d.com")
        #expect(list.publicSuffix(ofASCII: "y.e.com") == "e.com", "an exception without a wildcard beside it")
        #expect(list.publicSuffix(ofASCII: "a.example") == "example", "no rule: the implicit *")
        #expect(list.rules == ["com", "b.com", "*.c.com", "!x.c.com", "*.d.com", "d.com", "!y.e.com"])
    }

    // MARK: Host normalization

    @Test("hosts: punycode for Unicode, lowercase, one trailing dot dropped, addresses canonical, invalid hosts refused")
    func hostNames() {
        #expect(HostName("Example.COM.") == .domain("example.com"))
        #expect(HostName("bücher.de") == .domain("xn--bcher-kva.de"))
        #expect(HostName("BÜCHER.de") == .domain("xn--bcher-kva.de"))
        #expect(HostName("XN--BCHER-KVA.DE") == .domain("xn--bcher-kva.de"))
        #expect(HostName("аpple.com") == .domain("xn--pple-43d.com"), "a Cyrillic a is not apple.com")
        #expect(HostName("faß.de") == .domain("xn--fa-hia.de"), "nontransitional: not fass.de")
        #expect(HostName("example。com") == .domain("example.com"), "an ideographic full stop separates labels")
        #expect(HostName("日本。") == .domain("xn--wgv71a"), "and ends a name like a trailing dot")
        #expect(HostName("Ｅｘａｍｐｌｅ.com") == .domain("example.com"))
        #expect(HostName("_dmarc.example.com") == .domain("_dmarc.example.com"))
        for invalid in ["", ".", "a..b", "example.com..", ".example.com", "a b.com", "a*b.com", "a%2fb.com", "a/b", "٣.com",
                        String(repeating: "a", count: 64) + ".com", "1.2.3.4.5", "example.123", "256.0.0.1", "fe80::1%en0", "[v1.x]"] {
            #expect(HostName(invalid) == nil, "\(invalid)")
        }
        #expect(HostName("127.0.0.1") == .ipv4("127.0.0.1"))
        #expect(HostName("127.1") == .ipv4("127.0.0.1"))
        #expect(HostName("0x7f.0.0.1") == .ipv4("127.0.0.1"))
        #expect(HostName("2130706433") == .ipv4("127.0.0.1"))
        #expect(HostName("0177.0.0.1") == .ipv4("127.0.0.1"))
        #expect(HostName("１２７.0.0.1") == .ipv4("127.0.0.1"), "fullwidth digits map to ASCII first")
        #expect(HostName("192.0.2.1.") == .ipv4("192.0.2.1"))
        #expect(HostName("[::1]") == .ipv6("::1"))
        #expect(HostName("0:0:0:0:0:0:0:1") == .ipv6("::1"))
        #expect(HostName("2001:DB8::1") == .ipv6("2001:db8::1"))
        #expect(HostName("localhost")?.isLoopback == true)
        #expect(HostName("127.8.9.10")?.isLoopback == true)
        #expect(HostName("[::1]")?.isLoopback == true)
        #expect(HostName("128.0.0.1")?.isLoopback == false)
        #expect(HostName("localhost.example.com")?.isLoopback == false)
        #expect(HostName("::ffff:127.0.0.1")?.isLoopback == false, "an IPv4-mapped address is not ::1")
        #expect(HostName("printer.local")?.isLocal == true)
        #expect(HostName("intranet")?.isSingleLabel == true)
        #expect(HostName("198.51.100.7")?.isAddress == true)
    }
}
