import AppKit
import Foundation
import SPIGuard
import WebKit
@testable import WebKitEngine

/// A hidden product web view (`WebViewFactory`: windowless, beep suppression, native popup suppression) fenced to
/// loopback, for the reader script's tests. A content rule list blocks every load that is not loopback and the
/// navigation delegate refuses every navigation that is not; both are counted.
@MainActor
final class ReaderPage: NSObject, WKNavigationDelegate {
    /// The reader's world: the product's agent world (ofs-vhe.2), where the factory's user script installs the reader
    /// in every frame at document start.
    static var world: WKContentWorld { WebViewFactory.agentWorld }

    /// A world that can create JS handles but cannot read closed shadow roots, to show what the join loses there.
    static let openRootsWorld: WKContentWorld = {
        let configuration = WKContentWorld.Configuration()
        configuration.jsHandleCreationEnabled = true
        return WKContentWorld(configuration: configuration)
    }()

    /// The probes' network fence (spikes/06-reader/native/confirm/Setup.swift): block everything, then allow loopback.
    private static let rules = #"""
    [
      {"trigger": {"url-filter": ".*"}, "action": {"type": "block"}},
      {"trigger": {"url-filter": "^https?://[^/]*\\.localhost[:/]"}, "action": {"type": "ignore-previous-rules"}},
      {"trigger": {"url-filter": "^https?://localhost[:/]"}, "action": {"type": "ignore-previous-rules"}},
      {"trigger": {"url-filter": "^https?://127\\.0\\.0\\.1[:/]"}, "action": {"type": "ignore-previous-rules"}},
      {"trigger": {"url-filter": "^data:"}, "action": {"type": "ignore-previous-rules"}},
      {"trigger": {"url-filter": "^blob:"}, "action": {"type": "ignore-previous-rules"}},
      {"trigger": {"url-filter": "^about:"}, "action": {"type": "ignore-previous-rules"}}
    ]
    """#
    private static var compiledFence: WKContentRuleList?

    let webView: WKWebView
    private(set) var refusedNavigations = 0
    private var finish: (@Sendable (Bool) -> Void)?

    private init(webView: WKWebView) {
        self.webView = webView
        super.init()
        webView.navigationDelegate = self
    }

    static func make() async throws -> ReaderPage {
        AppKitPatches.suppressAlertBeeps()
        let page = ReaderPage(webView: try WebViewFactory.makeWebView(dataStore: .nonPersistent(), startsMuted: true))
        page.webView.configuration.userContentController.add(try await fence())
        return page
    }

    /// The loopback fence as a content rule list, for other hidden views (the reader bridge's engine tabs).
    static func fence() async throws -> WKContentRuleList {
        if let compiledFence { return compiledFence }
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("offstage-reader-tests-fence", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        guard let store = WKContentRuleListStore(url: directory),
              let list = try await store.compileContentRuleList(forIdentifier: "loopback-only", encodedContentRuleList: rules) else {
            throw URLError(.cannotLoadFromNetwork)
        }
        compiledFence = list
        return list
    }

    static func isLoopback(_ url: URL?) -> Bool {
        guard let url, let scheme = url.scheme?.lowercased() else { return true }
        if ["about", "data", "blob"].contains(scheme) { return true }
        let host = url.host?.lowercased() ?? ""
        return host == "localhost" || host.hasSuffix(".localhost") || host == "127.0.0.1"
    }

    // MARK: Navigation

    func load(_ url: URL, timeout: Duration = .seconds(30)) async throws -> Bool {
        try await navigate(timeout: timeout) { webView.load(URLRequest(url: url)) }
    }

    func goBack(timeout: Duration = .seconds(30)) async throws -> Bool {
        try await navigate(timeout: timeout) { _ = webView.goBack() }
    }

    func goForward(timeout: Duration = .seconds(30)) async throws -> Bool {
        try await navigate(timeout: timeout) { _ = webView.goForward() }
    }

    /// Waits until the main document's title is `title` (`webView.title`, read without running any script).
    func waitForTitle(_ title: String, timeout: Duration = .seconds(20)) async throws -> Bool {
        let deadline = ContinuousClock.now + timeout
        while ContinuousClock.now < deadline {
            if webView.title == title { return true }
            try await Task.sleep(for: .milliseconds(50))
        }
        return webView.title == title
    }

    private func navigate(timeout: Duration, _ start: () -> Void) async throws -> Bool {
        defer { finish = nil }
        return try await awaitCallback("page load", timeout: timeout) { (done: @escaping @Sendable (Bool) -> Void) in
            finish = done
            start()
        }
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) { finish?(true) }
    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: any Error) { finish?(false) }
    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: any Error) { finish?(false) }

    func webView(_ webView: WKWebView, decidePolicyFor navigationAction: WKNavigationAction,
                 decisionHandler: @escaping @MainActor (WKNavigationActionPolicy) -> Void) {
        if Self.isLoopback(navigationAction.request.url) { return decisionHandler(.allow) }
        refusedNavigations += 1
        decisionHandler(.cancel)
    }

    // MARK: Scripts

    /// `expression` in the reader's world (or `world`), with the reader script installed first when missing.
    func reader(_ expression: String, _ arguments: [String: Any] = [:], frame: WKFrameInfo? = nil,
                world: WKContentWorld = ReaderPage.world) async throws -> Any? {
        try await ReaderScript.call(expression, arguments: arguments, in: webView, frame: frame, world: world, timeout: .seconds(30))
    }

    /// A function body in the page's own world of `frame` (nil: main): what page script can see.
    func pageScript(_ body: String, _ arguments: [String: Any] = [:], frame: WKFrameInfo? = nil) async throws -> Any? {
        try await webView.callAsyncJavaScript(body, arguments: arguments, in: frame, contentWorld: .page)
    }

    /// The product's extraction settings for the reader (JSON, interactive uids, rects), with client attributes.
    func extract(_ attributes: [ExtractionClientAttribute] = []) async throws -> TextExtraction {
        try await SPIWebView(webView).extractText(ExtractionRequest(format: .json, nodeIdentifiers: .interactive, includesRects: true),
                                                  clientAttributes: attributes, timeout: .seconds(30))
    }

    /// True when no window of this process is visible.
    static var noWindowVisible: Bool { NSApp.windows.allSatisfy { !$0.isVisible } }
}

/// The extraction JSON as a flat list of nodes, depth first.
struct ExtractionTree {
    struct Node {
        let fields: [String: Any]
        let children: [[String: Any]]

        var uid: String? { fields["uid"] as? String }
        var nodeName: String { (fields["nodeName"] as? String ?? "").lowercased() }
        var role: String? { (fields["role"] as? String).flatMap { $0.split(separator: " ").first.map(String.init) } }
        var url: String? { fields["url"] as? String }
        var rect: [String: Double]? {
            guard let rect = fields["rect"] as? [String: Any] else { return nil }
            return rect.compactMapValues { ($0 as? NSNumber)?.doubleValue }
        }
        func string(_ key: String) -> String { (fields[key] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines) }

        /// The text of every descendant text node, joined with spaces and whitespace collapsed.
        var text: String {
            var parts: [String] = []
            var stack = children.reversed() as [[String: Any]]
            while let node = stack.popLast() {
                if node["type"] as? String == "text", let content = node["content"] as? String { parts.append(content) }
                stack.append(contentsOf: (node["children"] as? [[String: Any]] ?? []).reversed())
            }
            return parts.joined(separator: " ").split(whereSeparator: \.isWhitespace).joined(separator: " ")
        }
    }

    let nodes: [Node]

    init(_ json: String) {
        var nodes: [Node] = []
        if let data = json.data(using: .utf8), let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            var stack: [[String: Any]] = [root]
            while let node = stack.popLast() {
                let children = node["children"] as? [[String: Any]] ?? []
                nodes.append(Node(fields: node, children: children))
                stack.append(contentsOf: children.reversed())
            }
        }
        self.nodes = nodes
    }
}
