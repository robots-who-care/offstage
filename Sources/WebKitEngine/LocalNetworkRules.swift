import Foundation
import OffstageEngine
import os
import WebKit

/// The local network fence of agent sessions (ofs-1r4): a public page may not reach an address on the person's local
/// network. A page's script that reaches for the router or another device on the LAN is the classic probe and the classic
/// cross-site request forgery against devices that trust their network, and on macOS it also raises the system's Local
/// Network prompt for Offstage while nobody looks. So in every web view the factory makes:
///
/// - **The rule list** (this type, identifier `offstage-local-network`, public `WKContentRuleList` API, compiled once per
///   process into a store of its own in the temporary folder, never WebKit's default store) blocks every load to a local
///   target (`localHosts`) while the top-level page is not itself local or loopback. Measured on macOS 27.3: subresources,
///   fetch, XHR, `sendBeacon`, `EventSource`, WebSockets, frames, the fetches of a page's dedicated, shared and service
///   workers, a `<link rel=preconnect>` and a `Link` header's preconnect (no connection is opened), and a `window.open`
///   (checked against the lists before any tab is made). Loopback targets are never blocked (`allowedTargets`), so the
///   person's own localhost services and the test fixtures keep working. A page whose own top-level address is local or
///   loopback (the agent navigated there) reaches local targets as before (`exemptPages`).
/// - **The navigation check** (`LocalNetworkPolicy`) covers the one load the list cannot judge: a main-frame navigation,
///   for which WebKit takes the address being loaded as the top-level address, so the list would always let it through.
///   A navigation to a local target that a public page starts (a link, a script, a form, a new window) is refused; the
///   agent's own navigations (navigate, back, forward, reload, the restores) go ahead as before.
/// - **The page guard** (`LocalNetworkPageGuard`) covers what never passes through WebKit's loader: a public page's WebRTC
///   is relay-only and keeps no ICE server on a local target, and its WebTransport to a local target is refused.
///
/// Limits:
/// - Any name a page requests that resolves to a local address (DNS rebinding, a public name with a private A record, a
///   vendor's direct-access name for a device) is not caught: the rules see the name, not the address, and WebKit's public
///   API has no check of a load's resolved address. The navigation check and the page guard see names only as well.
///   WebKit's own Local Network Access feature flag (unstable and off in macOS 27.3) is not turned on. macOS's Local Network
///   prompt is then the remaining gate, and nothing passes it unless the person allows it.
/// - A worker's WebTransport skips both the list and the page guard (measured), and whether WebKit registers a multicast DNS
///   name for the host's own address while a relay-only WebRTC connection gathers candidates is not measured
///   (`LocalNetworkPageGuard`).
/// - Other names a network keeps local (`.lan`, `.internal`, a search domain's short names beyond single-label hosts) are
///   not listed; neither are `0.0.0.0` (which reaches loopback, allowed anyway) nor NAT64 or deprecated IPv4-compatible
///   IPv6 forms.
/// - A public server's redirect of the agent's own navigation to a local address is followed (it is the agent's
///   navigation), as is a local page's own traffic.
enum LocalNetworkRules {
    static let identifier = "offstage-local-network"

    /// One kind of address: a name for tests and logs, and a regular expression that matches it as a URL's host, in the
    /// subset WebKit's content rule lists accept (no alternation, no counted repetition, `^` and `$` only at the ends, `.`
    /// as the only built-in class). WebKit canonicalizes a URL before the rules see it (the WHATWG URL parser): lowercase
    /// scheme and host, IPv4 in dotted decimal however it was written (`0xc0a80101`, `3232235777`, `192.168.257`), IPv6
    /// compressed in lowercase, an IPv4-mapped IPv6 address as two hex groups (`[::ffff:c0a8:101]`).
    struct HostPattern: Sendable, Hashable {
        let name: String
        let host: String
    }

    /// Every address that counts as the local network, in the product.
    static let localHosts: [HostPattern] = [
        // RFC 1918.
        HostPattern(name: "10.0.0.0/8", host: #"10\.[0-9]+\.[0-9]+\.[0-9]+"#),
        HostPattern(name: "172.16.0.0/12 (172.16-19)", host: #"172\.1[6-9]\.[0-9]+\.[0-9]+"#),
        HostPattern(name: "172.16.0.0/12 (172.20-29)", host: #"172\.2[0-9]\.[0-9]+\.[0-9]+"#),
        HostPattern(name: "172.16.0.0/12 (172.30-31)", host: #"172\.3[01]\.[0-9]+\.[0-9]+"#),
        HostPattern(name: "192.168.0.0/16", host: #"192\.168\.[0-9]+\.[0-9]+"#),
        // RFC 6598 shared address space (carrier-grade NAT, also Tailscale's addresses).
        HostPattern(name: "100.64.0.0/10 (100.64-69)", host: #"100\.6[4-9]\.[0-9]+\.[0-9]+"#),
        HostPattern(name: "100.64.0.0/10 (100.70-99)", host: #"100\.[7-9][0-9]\.[0-9]+\.[0-9]+"#),
        HostPattern(name: "100.64.0.0/10 (100.100-119)", host: #"100\.1[01][0-9]\.[0-9]+\.[0-9]+"#),
        HostPattern(name: "100.64.0.0/10 (100.120-127)", host: #"100\.12[0-7]\.[0-9]+\.[0-9]+"#),
        // RFC 3927 link-local.
        HostPattern(name: "169.254.0.0/16", host: #"169\.254\.[0-9]+\.[0-9]+"#),
        // IPv6 unique local (fc00::/7: fc00 to fdff) and link-local (fe80::/10: fe80 to febf). The first group of either is
        // four digits, so a shorter group (`fc::1`, which is 00fc) does not match.
        HostPattern(name: "fc00::/7", host: #"\[f[cd][0-9a-f][0-9a-f]:[0-9a-f:.]*\]"#),
        HostPattern(name: "fe80::/10", host: #"\[fe[89ab][0-9a-f]:[0-9a-f:.]*\]"#),
        // The IPv4 ranges above written as IPv4-mapped IPv6 addresses (::ffff:a.b.c.d), which reach the same hosts.
        HostPattern(name: "::ffff:10.0.0.0/104", host: #"\[::ffff:a[0-9a-f][0-9a-f]:[0-9a-f]+\]"#),
        HostPattern(name: "::ffff:172.16.0.0/108", host: #"\[::ffff:ac1[0-9a-f]:[0-9a-f]+\]"#),
        HostPattern(name: "::ffff:192.168.0.0/112", host: #"\[::ffff:c0a8:[0-9a-f]+\]"#),
        HostPattern(name: "::ffff:100.64.0.0/106", host: #"\[::ffff:64[4-7][0-9a-f]:[0-9a-f]+\]"#),
        HostPattern(name: "::ffff:169.254.0.0/112", host: #"\[::ffff:a9fe:[0-9a-f]+\]"#),
        // Multicast DNS names (RFC 6762) and the home network's special-use domain (RFC 8375), with a trailing dot or not.
        HostPattern(name: "*.local", host: #"[^/@:]*\.local\.?"#),
        HostPattern(name: "home.arpa and *.home.arpa", host: #"([^/@:]*\.)?home\.arpa\.?"#),
        // A bare single-label name (`router`, `nas`), which only a local resolver or search domain answers. A numeric one is
        // already an IPv4 address by then, and `localhost` stays allowed (`loopbackHosts`).
        HostPattern(name: "single-label names", host: #"[^/@:.]+\.?"#),
    ]

    /// Loopback: never a blocked target, and a page there may reach local targets.
    static let loopbackHosts: [HostPattern] = [
        HostPattern(name: "127.0.0.0/8", host: #"127\.[0-9]+\.[0-9]+\.[0-9]+"#),
        HostPattern(name: "::1", host: #"\[::1\]"#),
        HostPattern(name: "::ffff:127.0.0.0/104", host: #"\[::ffff:7f[0-9a-f][0-9a-f]:[0-9a-f]+\]"#),
        HostPattern(name: "localhost and *.localhost", host: #"([^/@:]*\.)?localhost\.?"#),
    ]

    /// What the fence treats as local: the product's lists, or a test's.
    struct Targets: Sendable, Hashable {
        /// Targets a public page's loads may not reach.
        let localHosts: [HostPattern]
        /// Targets that stay reachable although a local pattern matches them (`localhost` is a single-label name).
        let allowedTargets: [HostPattern]
        /// Top-level pages whose loads may reach local targets.
        let exemptPages: [HostPattern]

        static let product = Targets(localHosts: LocalNetworkRules.localHosts, allowedTargets: LocalNetworkRules.loopbackHosts,
                                     exemptPages: LocalNetworkRules.localHosts + LocalNetworkRules.loopbackHosts)

        /// For tests only, which must never reach a real local address: `extra` counts as local as well (a loopback name,
        /// such as `localhost`, so a refused request would have stayed on this Mac anyway), and loopback neither counts as
        /// an allowed target nor exempts its pages, so a fixture page on `127.0.0.1` stands in for a public page and a page
        /// on an `extra` name for a local one.
        static func testing(extra: [HostPattern]) -> Targets {
            Targets(localHosts: LocalNetworkRules.localHosts + extra, allowedTargets: [],
                    exemptPages: LocalNetworkRules.localHosts + extra)
        }
    }

    // MARK: The rules

    /// The url-filter for `pattern`: the scheme, optional user info, the host, an optional port, and the path's first slash
    /// (always there in a canonical http, https, ws or wss URL), so a host merely starting like a local one
    /// (`10.0.0.1.example.com`) and user info that looks local (`http://10.0.0.1:x@example.com/`) do not match.
    static func urlFilter(_ pattern: HostPattern) -> String {
        "^[a-z]+://([^/]*@)?" + pattern.host + "(:[0-9]*)?/"
    }

    /// The rules, in order: one block per local pattern, then `ignore-previous-rules` for allowed targets, then
    /// `ignore-previous-rules` for every load of a page whose top-level address is exempt. A main-frame navigation's own
    /// load is judged with its destination as the top-level address (WebKit's rule), so the list never refuses one: the
    /// navigation check does (`LocalNetworkPolicy`).
    static func source(for targets: Targets = .product) -> String {
        var rules: [[String: Any]] = targets.localHosts.map { pattern in
            ["trigger": ["url-filter": urlFilter(pattern)], "action": ["type": "block"]]
        }
        rules += targets.allowedTargets.map { pattern in
            ["trigger": ["url-filter": urlFilter(pattern)], "action": ["type": "ignore-previous-rules"]]
        }
        if !targets.exemptPages.isEmpty {
            rules.append(["trigger": ["url-filter": ".*", "if-top-url": targets.exemptPages.map(urlFilter)],
                          "action": ["type": "ignore-previous-rules"]])
        }
        let data = (try? JSONSerialization.data(withJSONObject: rules, options: [.sortedKeys, .withoutEscapingSlashes])) ?? Data("[]".utf8)
        return String(decoding: data, as: UTF8.self)
    }

    // MARK: The same judgment in Swift

    /// Whether `url` is a local target under `targets` (what the list blocks from a public page): a local pattern matches
    /// and no allowed one does. The same expressions as the list, with ICU's engine, case-insensitive as the list's default.
    static func isLocalTarget(_ url: URL?, in targets: Targets = .product) -> Bool {
        guard let text = url?.absoluteString else { return false }
        return targets.localHosts.contains { matches(text, $0) } && !targets.allowedTargets.contains { matches(text, $0) }
    }

    /// Whether a page at `url` may reach local targets under `targets`: its own address is local or loopback.
    static func isExemptPage(_ url: URL?, in targets: Targets = .product) -> Bool {
        guard let text = url?.absoluteString else { return false }
        return targets.exemptPages.contains { matches(text, $0) }
    }

    private static let expressions = OSAllocatedUnfairLock<[String: NSRegularExpression]>(initialState: [:])

    private static func matches(_ text: String, _ pattern: HostPattern) -> Bool {
        let filter = urlFilter(pattern)
        let expression = expressions.withLock { cache -> NSRegularExpression? in
            if let cached = cache[filter] { return cached }
            let made = try? NSRegularExpression(pattern: filter, options: [.caseInsensitive])
            cache[filter] = made
            return made
        }
        guard let expression else { return false }
        return expression.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)) != nil
    }

    // MARK: Compiling and installing

    /// Why the list did not compile.
    struct Failure: Error, Equatable, CustomStringConvertible {
        var description: String
    }

    @MainActor private static var compiled: [Targets: WKContentRuleList] = [:]

    /// The compiled list for `targets`, once compiled. A failure is not kept, so the next call tries again.
    @MainActor
    static func list(for targets: Targets = .product) async -> Result<WKContentRuleList, Failure> {
        if let list = compiled[targets] { return .success(list) }
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("offstage-local-network-rules-\(getpid())", isDirectory: true)
        do {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        } catch {
            return .failure(Failure(description: "cannot make its store folder (\(error.localizedDescription))"))
        }
        guard let store = WKContentRuleListStore(url: folder) else { return .failure(Failure(description: "WebKit made no rule list store")) }
        // One identifier per list: a test's list is compiled beside the product's in the same store.
        let name = targets == .product ? identifier : "\(identifier)-\(UInt(bitPattern: targets.hashValue))"
        do {
            guard let list = try await store.compileContentRuleList(forIdentifier: name, encodedContentRuleList: source(for: targets)) else {
                return .failure(Failure(description: "WebKit returned no list"))
            }
            // Another call may have compiled it meanwhile; the first one kept is the one every view gets.
            if let kept = compiled[targets] { return .success(kept) }
            compiled[targets] = list
            return .success(list)
        } catch {
            return .failure(Failure(description: error.localizedDescription))
        }
    }

    /// The list for `targets` if it is compiled already.
    @MainActor
    static func compiledList(for targets: Targets) -> WKContentRuleList? {
        compiled[targets]
    }

    /// The product list (and a test's, when `targets` is one), compiled before the first web view: the engine calls it as it
    /// creates a session, and no session is created without it (`refusal`).
    @MainActor
    static func prepare(_ targets: Targets = .product) async throws(EngineError) {
        for wanted in targets == .product ? [targets] : [.product, targets] {
            if case .failure(let failure) = await list(for: wanted) {
                log.error("the local network rule list did not compile: \(failure.description, privacy: .public)")
                throw refusal(failure)
            }
        }
    }

    static func refusal(_ failure: Failure) -> EngineError {
        .capabilityUnavailable("the local network rule list did not compile (\(failure.description)), so a public page could reach "
            + "devices on the person's local network; Offstage opens no pages until it does")
    }

    /// The controllers the product list went on, held weakly, for tests (WebKit has no call that lists a controller's rule
    /// lists).
    @MainActor private static let installed = NSHashTable<WKUserContentController>.weakObjects()

    /// Puts the product list on `controller`: at once when it is compiled, which the engine makes sure of before its first
    /// view (`prepare`). A view made before that (a tool or test that calls the factory directly) gets it as soon as the
    /// compile ends; a rule list added to an open view applies from then on.
    @MainActor
    static func install(on controller: WKUserContentController) {
        if let list = compiled[.product] {
            add(list, to: controller)
            return
        }
        pending.add(controller)
        guard !isCompilingForPending else { return }
        isCompilingForPending = true
        Task { @MainActor in
            let result = await list(for: .product)
            isCompilingForPending = false
            let waiting = pending.allObjects
            pending.removeAllObjects()
            switch result {
            case .success(let list): for controller in waiting { add(list, to: controller) }
            case .failure(let failure): log.error("the local network rule list did not compile: \(failure.description, privacy: .public)")
            }
        }
    }

    @MainActor private static let pending = NSHashTable<WKUserContentController>.weakObjects()
    @MainActor private static var isCompilingForPending = false

    @MainActor
    private static func add(_ list: WKContentRuleList, to controller: WKUserContentController) {
        guard !installed.contains(controller) else { return }
        controller.add(list)
        installed.add(controller)
    }

    /// Whether the product list is on `controller`, for tests.
    @MainActor
    static func isInstalled(on controller: WKUserContentController) -> Bool {
        installed.contains(controller)
    }

    private static let log = Logger(subsystem: Bundle.main.bundleIdentifier ?? "WebKitEngine", category: "local-network")
}
