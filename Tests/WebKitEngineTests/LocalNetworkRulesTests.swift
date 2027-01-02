import Foundation
import Testing
import WebKit
@testable import WebKitEngine

/// The local network fence's rules as text (ofs-1r4): which addresses count as local, which stay allowed, which top-level
/// pages are exempt, the rule list's JSON, and the navigation policy's decisions. Pure string checks: nothing here opens a
/// connection or resolves a name. The one WebKit call compiles the lists (no load).
@MainActor
@Suite("Local network rules", .registryIsolated, .timeLimit(.hangBackstop))
struct LocalNetworkRulesTests {
    /// One address per local pattern, in the forms WebKit's URL parser leaves them in (measured on macOS 27.3: an IPv4
    /// address however written becomes dotted decimal, an IPv4-mapped IPv6 address two hex groups, a host lowercase).
    static let samples: [String: [String]] = [
        "10.0.0.0/8": ["http://10.0.0.1/", "https://10.255.255.255:8443/admin", "ws://10.1.2.3/socket", "http://u:p@10.0.0.1/"],
        "172.16.0.0/12 (172.16-19)": ["http://172.16.0.1/", "http://172.19.255.254/x?y=1"],
        "172.16.0.0/12 (172.20-29)": ["http://172.20.0.1/", "https://172.29.1.1/"],
        "172.16.0.0/12 (172.30-31)": ["http://172.30.0.1/", "http://172.31.255.255:80/"],
        "192.168.0.0/16": ["http://192.168.1.1/", "https://192.168.0.254:8443/", "wss://192.168.10.2/ws"],
        "100.64.0.0/10 (100.64-69)": ["http://100.64.0.1/", "http://100.69.1.1/"],
        "100.64.0.0/10 (100.70-99)": ["http://100.70.0.1/", "http://100.99.9.9/"],
        "100.64.0.0/10 (100.100-119)": ["http://100.100.100.100/", "http://100.119.0.1/"],
        "100.64.0.0/10 (100.120-127)": ["http://100.120.0.1/", "http://100.127.255.255/"],
        "169.254.0.0/16": ["http://169.254.169.254/latest/meta-data/", "http://169.254.1.1:8080/"],
        "fc00::/7": ["http://[fc00::1]/", "http://[fd12:3456::1]:8080/", "https://[fdff:ffff:ffff:ffff:ffff:ffff:ffff:ffff]/"],
        "fe80::/10": ["http://[fe80::1]/x", "http://[febf::abcd]:8080/"],
        "::ffff:10.0.0.0/104": ["http://[::ffff:a00:1]/", "http://[::ffff:aff:ffff]/"],
        "::ffff:172.16.0.0/108": ["http://[::ffff:ac10:1]/", "http://[::ffff:ac1f:ffff]/"],
        "::ffff:192.168.0.0/112": ["http://[::ffff:c0a8:101]/"],
        "::ffff:100.64.0.0/106": ["http://[::ffff:6440:1]/", "http://[::ffff:647f:ffff]/"],
        "::ffff:169.254.0.0/112": ["http://[::ffff:a9fe:a9fe]/"],
        "*.local": ["http://printer.local/", "http://printer.local./", "https://nas.home.local:5001/", "ws://hub.local/ws"],
        "home.arpa and *.home.arpa": ["http://home.arpa/", "http://router.home.arpa/", "https://nas.home.arpa.:443/"],
        "single-label names": ["http://router/", "http://router./", "http://nas:5000/", "https://intranet/login"],
    ]

    static let notLocal = [
        "https://example.com/", "http://8.8.8.8/", "http://11.0.0.1/", "http://9.255.255.255/", "http://172.15.0.1/",
        "http://172.32.0.1/", "http://192.169.0.1/", "http://192.167.1.1/", "http://100.63.255.255/", "http://100.128.0.1/",
        "http://169.253.1.1/", "http://169.255.1.1/", "http://[2001:db8::1]/", "http://[fb00::1]/", "http://[fec0::1]/",
        "http://[fc::1]/", "http://[::ffff:808:808]/", "http://[::ffff:ac20:1]/", "http://[::ffff:6480:1]/",
        // Lookalikes: a local address as a subdomain, in the user info, in the path or query, a `local` label elsewhere.
        "http://10.0.0.1.example.com/", "http://192.168.1.1.nip.example/", "http://10.0.0.1:x@example.com/",
        "http://user@example.com/", "https://example.com/?next=http://10.0.0.1/", "https://example.com/192.168.1.1/",
        "http://local.example.com/", "http://example.local.com/", "http://printer.localdomain.example/",
        "http://home.arpa.example.com/", "http://x.local:pw@example.com/",
        // Not a network address at all.
        "about:blank", "data:text/html,hi", "blob:https://example.com/0f0e", "file:///private/tmp/page.html",
    ]

    static let loopback = [
        "http://127.0.0.1/", "http://127.0.0.1:18461/snapshot.html", "http://127.1.2.3/", "http://[::1]/", "http://[::1]:8080/",
        "http://[::ffff:7f00:1]/", "http://localhost/", "http://localhost:3000/app", "http://localhost./", "ws://localhost:9000/",
        "http://app.localhost:5173/",
    ]

    @Test("every local pattern has samples, and each sample is a local target")
    func everyPatternMatches() {
        let names = Set(LocalNetworkRules.localHosts.map(\.name))
        #expect(names == Set(Self.samples.keys), "patterns and samples differ: \(names.symmetricDifference(Self.samples.keys))")
        #expect(names.count == LocalNetworkRules.localHosts.count, "two patterns share a name")
        for (name, urls) in Self.samples {
            for text in urls {
                let url = URL(string: text)
                #expect(url != nil, "\(text) did not parse")
                #expect(LocalNetworkRules.isLocalTarget(url), "\(text) (\(name)) is not a local target")
                #expect(LocalNetworkRules.isExemptPage(url), "a page at \(text) (\(name)) is not exempt")
            }
        }
    }

    @Test("public addresses and lookalikes are not local targets, and their pages are not exempt")
    func publicAddresses() {
        for text in Self.notLocal {
            let url = URL(string: text)
            #expect(url != nil, "\(text) did not parse")
            #expect(!LocalNetworkRules.isLocalTarget(url), "\(text) counts as local")
            #expect(!LocalNetworkRules.isExemptPage(url), "a page at \(text) counts as exempt")
        }
        #expect(!LocalNetworkRules.isLocalTarget(nil) && !LocalNetworkRules.isExemptPage(nil))
    }

    @Test("loopback is never a local target, and a loopback page is exempt")
    func loopbackStaysAllowed() {
        for text in Self.loopback {
            let url = URL(string: text)
            #expect(!LocalNetworkRules.isLocalTarget(url), "\(text) counts as a local target")
            #expect(LocalNetworkRules.isExemptPage(url), "a page at \(text) is not exempt")
        }
    }

    @Test("the JSON: one block per local pattern, then loopback allowed, then exempt pages, in WebKit's regex subset")
    func ruleJSON() throws {
        let data = Data(LocalNetworkRules.source().utf8)
        let rules = try #require(try JSONSerialization.jsonObject(with: data) as? [[String: [String: Any]]])
        let local = LocalNetworkRules.localHosts
        let loopback = LocalNetworkRules.loopbackHosts
        #expect(rules.count == local.count + loopback.count + 1)
        for (index, pattern) in local.enumerated() {
            #expect(rules[index]["trigger"]?["url-filter"] as? String == LocalNetworkRules.urlFilter(pattern))
            #expect(rules[index]["trigger"]?.count == 1, "a block rule has a condition besides its address: \(rules[index])")
            #expect(rules[index]["action"]?["type"] as? String == "block")
        }
        for (offset, pattern) in loopback.enumerated() {
            let rule = rules[local.count + offset]
            #expect(rule["trigger"]?["url-filter"] as? String == LocalNetworkRules.urlFilter(pattern))
            #expect(rule["action"]?["type"] as? String == "ignore-previous-rules")
        }
        let last = try #require(rules.last)
        #expect(last["trigger"]?["url-filter"] as? String == ".*")
        #expect(last["action"]?["type"] as? String == "ignore-previous-rules")
        let tops = try #require(last["trigger"]?["if-top-url"] as? [String])
        #expect(tops == (local + loopback).map(LocalNetworkRules.urlFilter))
        // WebKit's content rule regexes have no alternation, counted repetition, built-in classes but `.`, or anchors inside.
        for filter in (local + loopback).map(LocalNetworkRules.urlFilter) {
            #expect(filter.hasPrefix("^[a-z]+://([^/]*@)?") && filter.hasSuffix("(:[0-9]*)?/"), "\(filter)")
            #expect(!filter.contains("|") && !filter.contains("{") && !filter.contains(#"\d"#) && !filter.contains(#"\w"#), "\(filter)")
            let characters = Array(filter)
            for index in characters.indices.dropFirst() where characters[index] == "^" {
                #expect(characters[index - 1] == "[", "a ^ that is not the start or a negated class: \(filter)")
            }
            #expect(!filter.contains("$"), "\(filter)")
            #expect(filter.unicodeScalars.allSatisfy { $0.isASCII }, "\(filter)")
        }
        #expect(LocalNetworkRules.source() == LocalNetworkRules.source(for: .product))
    }

    @Test("a test's targets count its extra name as local, its loopback pages as public and its extra-name pages as exempt")
    func testingTargets() {
        let targets = LocalNetworkRules.Targets.testing(extra: [.init(name: "test: localhost", host: "localhost")])
        #expect(targets != .product)
        #expect(LocalNetworkRules.isLocalTarget(URL(string: "http://localhost:4000/x"), in: targets))
        #expect(!LocalNetworkRules.isLocalTarget(URL(string: "http://127.0.0.1:4000/x"), in: targets))
        #expect(!LocalNetworkRules.isExemptPage(URL(string: "http://127.0.0.1:4000/page"), in: targets))
        #expect(LocalNetworkRules.isExemptPage(URL(string: "http://localhost:4000/page"), in: targets))
        #expect(LocalNetworkRules.isLocalTarget(URL(string: "http://192.168.1.1/"), in: targets))
        let rules = LocalNetworkRules.source(for: targets)
        #expect(rules.contains(#""url-filter":"^[a-z]+://([^/]*@)?localhost(:[0-9]*)?/""#), "\(rules)")
        #expect(!rules.contains("127"), "the test list names loopback: \(rules)")
    }

    @Test("WebKit compiles the product list and a test's", .runLimit(.minutes(1)))
    func compiles() async throws {
        let product = try await LocalNetworkRules.list(for: .product).get()
        #expect(product.identifier == LocalNetworkRules.identifier)
        #expect(LocalNetworkRules.compiledList(for: .product) === product)
        let targets = LocalNetworkRules.Targets.testing(extra: [.init(name: "test: localhost", host: "localhost")])
        let testing = try await LocalNetworkRules.list(for: targets).get()
        #expect(testing.identifier.hasPrefix(LocalNetworkRules.identifier + "-"))
        #expect(try await LocalNetworkRules.list(for: .product).get() === product, "the product list compiled twice")
    }

    // MARK: The navigation policy

    @Test("the navigation policy: a public page's navigation to a local address is refused, whatever its route")
    func policyRefuses() {
        let local = URL(string: "http://192.168.1.1/cgi-bin/reboot")
        let publicPage = URL(string: "https://console.example.com/")
        for route in [LocalNetworkPolicy.Route.navigation, .frame, .newWindow] {
            for type in [WKNavigationType.other, .linkActivated, .formSubmitted, .reload, .formResubmitted] {
                #expect(LocalNetworkPolicy.refuses(destination: local, route: route, navigationType: type, isOwn: false,
                                                   topPage: publicPage, sourcePage: publicPage), "\(route) \(type.rawValue)")
            }
        }
        // Nothing committed yet (a popup's first load) and a public opener: refused.
        #expect(LocalNetworkPolicy.refuses(destination: local, route: .navigation, navigationType: .other, isOwn: false,
                                           topPage: nil, sourcePage: publicPage))
        #expect(LocalNetworkPolicy.refuses(destination: URL(string: "http://router/"), route: .navigation, navigationType: .other,
                                           isOwn: false, topPage: URL(string: "about:blank"), sourcePage: URL(string: "about:blank")))
    }

    @Test("the navigation policy lets through Offstage's own navigations, history moves, local pages' and public targets")
    func policyAllows() {
        let local = URL(string: "http://192.168.1.1/")
        let publicPage = URL(string: "https://console.example.com/")
        let localPage = URL(string: "http://10.0.0.1/status")
        let loopbackPage = URL(string: "http://localhost:3000/")
        func refuses(_ destination: URL?, _ route: LocalNetworkPolicy.Route = .navigation, type: WKNavigationType = .other,
                     own: Bool = false, top: URL? = publicPage, source: URL? = publicPage) -> Bool {
            LocalNetworkPolicy.refuses(destination: destination, route: route, navigationType: type, isOwn: own, topPage: top, sourcePage: source)
        }
        #expect(!refuses(local, own: true), "the agent's own navigation")
        #expect(!refuses(local, .frame, own: true))
        #expect(!refuses(local, type: .backForward), "a history move or a restore")
        #expect(!refuses(local, top: localPage), "a local page")
        #expect(!refuses(local, top: loopbackPage), "a loopback page")
        #expect(!refuses(local, .newWindow, top: nil, source: localPage), "a local opener's popup")
        #expect(!refuses(local, top: nil, source: loopbackPage))
        #expect(refuses(local, .frame, top: publicPage, source: localPage), "a subframe is judged by its top-level page")
        #expect(!refuses(URL(string: "https://example.com/")), "a public target")
        #expect(!refuses(URL(string: "http://127.0.0.1:8080/")), "loopback")
        #expect(!refuses(URL(string: "http://localhost:8080/")), "loopback by name")
        #expect(!refuses(nil))
    }

    @Test("a host the person allowed for the session (ofs-e3o) passes, outside a frame; the host is compared without scheme, port or path")
    func policyAllowedHost() {
        let publicPage = URL(string: "https://console.example.com/")
        var asked: [String] = []
        func refuses(_ destination: String, _ route: LocalNetworkPolicy.Route = .navigation) -> Bool {
            LocalNetworkPolicy.refuses(destination: URL(string: destination), route: route, navigationType: .linkActivated, isOwn: false,
                                       topPage: publicPage, sourcePage: publicPage,
                                       isAllowedHost: { asked.append($0); return $0 == "192.168.1.1" || $0 == "[fd00::1]" })
        }
        #expect(!refuses("http://192.168.1.1:8443/admin?x=1"))
        #expect(!refuses("https://192.168.1.1/", .newWindow))
        #expect(!refuses("http://[FD00::1]/"))
        #expect(refuses("http://192.168.1.2/"), "another host")
        #expect(refuses("http://192.168.1.1/", .frame), "a frame: the rule list blocks its load whatever the answer")
        asked.removeAll()
        #expect(!refuses("https://example.com/"))
        #expect(asked.isEmpty, "the person's answers are asked only about a navigation the fence would refuse")
        #expect(LocalNetworkPolicy.host(of: URL(string: "HTTP://Router.Local:8080/a?b#c")) == "router.local")
        #expect(LocalNetworkPolicy.host(of: URL(string: "http://[fe80::1]:81/")) == "[fe80::1]")
        #expect(LocalNetworkPolicy.host(of: URL(string: "about:blank")) == nil)
        #expect(LocalNetworkPolicy.host(of: nil) == nil)
    }

    @Test("what an allow opens (ofs-e3o): the address's scheme, host and port at the path /, never its user, path, query or fragment")
    func allowedHostRoot() {
        func root(_ text: String) -> String? { LocalNetworkPolicy.hostRoot(of: URL(string: text))?.absoluteString }
        #expect(root("http://192.168.1.1/apply.cgi?dns1=203.0.113.9&action=save") == "http://192.168.1.1/")
        #expect(root("https://fx-user:fx-pass@192.168.1.1:8443/setup#advanced") == "https://192.168.1.1:8443/")
        #expect(root("http://[fd00::1]:81/a/b?c=d") == "http://[fd00::1]:81/")
        #expect(root("http://router") == "http://router/")
        #expect(root("http://nas.local:5000/") == "http://nas.local:5000/")
        #expect(root("about:blank") == nil)
        #expect(LocalNetworkPolicy.hostRoot(of: nil) == nil)
    }

    @Test("a refusal's kind for the notice (ofs-4h1): a new window and a frame by their route; a navigation by its type, a script otherwise")
    func refusalKinds() {
        let types: [WKNavigationType] = [.linkActivated, .formSubmitted, .formResubmitted, .other, .reload, .backForward]
        for type in types {
            #expect(LocalNetworkPolicy.kind(route: .newWindow, navigationType: type) == .newWindow, "\(type.rawValue)")
            #expect(LocalNetworkPolicy.kind(route: .frame, navigationType: type) == .frame, "\(type.rawValue)")
        }
        #expect(types.map { LocalNetworkPolicy.kind(route: .navigation, navigationType: $0) } == [.link, .form, .form, .script, .script, .script])
    }
}
