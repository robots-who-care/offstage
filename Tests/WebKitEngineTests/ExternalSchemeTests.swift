import AppKit
import Foundation
import OffstageEngine
import Synchronization
import Testing
import WebKit
@_spi(Check) @testable import WebKitEngine

/// Stands in for Launch Services in this test process: `-[NSWorkspace openURL:]` and
/// `-[NSWorkspace openURL:configuration:completionHandler:]` record the address and open nothing, so an address a page
/// manages to hand over is caught here and never reaches another app (or the installed Offstage's link handler). Installed
/// once and never removed; nothing else in the engine tests opens a URL.
enum WorkspaceOpenNet {
    private static let caughtURLs = Mutex<[URL]>([])
    private static let installation = Mutex<Bool?>(nil)

    /// Every address caught so far, oldest first.
    static var caught: [URL] { caughtURLs.withLock { $0 } }

    /// Installs the net; true when both methods now run it (checked by their implementations, without calling either).
    @MainActor
    static func install() -> Bool {
        installation.withLock { installed in
            if let installed { return installed }
            let result = replace()
            installed = result
            return result
        }
    }

    @MainActor
    private static func replace() -> Bool {
        guard let workspaceClass = object_getClass(NSWorkspace.shared) else { return false }
        let open: @convention(block) (NSWorkspace, URL) -> Bool = { _, url in
            caughtURLs.withLock { $0.append(url) }
            return false
        }
        typealias Completion = @convention(block) (NSRunningApplication?, NSError?) -> Void
        let openWithConfiguration: @convention(block) (NSWorkspace, URL, NSWorkspace.OpenConfiguration, Completion?) -> Void = {
            _, url, _, completion in
            caughtURLs.withLock { $0.append(url) }
            completion?(nil, NSError(domain: "WorkspaceOpenNet", code: 1))
        }
        let replacements: [(Selector, AnyObject)] = [
            (NSSelectorFromString("openURL:"), open as AnyObject),
            (NSSelectorFromString("openURL:configuration:completionHandler:"), openWithConfiguration as AnyObject),
        ]
        for (selector, block) in replacements {
            guard let method = class_getInstanceMethod(workspaceClass, selector) else { return false }
            let implementation = imp_implementationWithBlock(block)
            method_setImplementation(method, implementation)
            guard let installed = class_getInstanceMethod(workspaceClass, selector),
                  method_getImplementation(installed) == implementation else { return false }
        }
        return true
    }
}

/// No page hands an address to Launch Services (ofs-ml8.28): WebKit's default navigation policy would pass every address it
/// cannot load to `NSWorkspace`, so a page could open another app or send Offstage its own `offstage://` links; the tab's
/// navigation delegate answers the policy instead (`NavigationSchemePolicy`). Hidden tabs only, no window, loopback pages;
/// `WorkspaceOpenNet` catches any address that would have left the process.
@MainActor
@Suite("Pages never hand an address to another app (ofs-ml8.28)", .serialized, .registryIsolated, .timeLimit(.hangBackstop))
struct ExternalSchemeTests {
    init() { _ = NSApplication.shared }

    private static let policySelector = NSSelectorFromString("webView:decidePolicyForNavigationAction:decisionHandler:")

    @Test("WebKit's own loads go ahead, a download stays one; any other address is refused; an empty new window opens")
    func decisions() {
        func decide(_ text: String?, newWindow: Bool = false, download: Bool = false, handler: Bool = false)
            -> NavigationSchemePolicy.Decision {
            NavigationSchemePolicy.decide(url: text.flatMap(URL.init(string:)), isNewWindow: newWindow,
                                          shouldPerformDownload: download, hasSchemeHandler: handler)
        }
        for loaded in ["https://example.com/", "http://127.0.0.1:8080/a", "about:blank", "about:srcdoc", "data:text/html,hi",
                       "blob:https://example.com/0b2d", "file:///tmp/page.html", "HTTPS://EXAMPLE.COM/"] {
            #expect(decide(loaded) == .allow, "\(loaded)")
            #expect(decide(loaded, newWindow: true) == .allow, "\(loaded) in a new window")
            #expect(decide(loaded, download: true) == .download, "\(loaded) as a download")
        }
        for external in ["offstage://resume", "offstage://reveal?session=docs", "OFFSTAGE:pause", "mailto:someone@example.com",
                         "zoommtg://zoom.us/join", "x-apple-reminderkit://", "javascript:void(0)", "facetime:someone"] {
            #expect(decide(external) == .refuse, "\(external)")
            #expect(decide(external, newWindow: true) == .refuse, "\(external) in a new window")
            #expect(decide(external, download: true) == .refuse, "\(external) as a download")
        }
        #expect(decide("x-offstage-handled://page", handler: true) == .allow, "a scheme the view has a handler for loads")
        #expect(decide(nil, newWindow: true) == .allow, "window.open('') opens an empty window")
        #expect(decide(nil) == .refuse)
        #expect(NavigationSchemePolicy.policy(.allow) == .allow)
        #expect(NavigationSchemePolicy.policy(.download) == .download)
        #expect(NavigationSchemePolicy.policy(.refuse) == .cancel)
    }

    @Test("every product navigation delegate answers the navigation policy, so WebKit's default never runs")
    func delegatesAnswer() async throws {
        #expect(NavigationTracker.instancesRespond(to: Self.policySelector))
        #expect(ClosedTabNavigationDelegate.shared.responds(to: Self.policySelector))
        let scan = try await Self.navigationDelegates()
        #expect(scan.files > 200, "found \(scan.files) files")
        for (name, file) in scan.leavingPolicy {
            Issue.record("\(name) in \(file) leaves the navigation policy to WebKit's default")
        }
        #expect(scan.conformers == ["NavigationTracker": "NavigationTracker.swift", "ClosedTabNavigationDelegate": "NavigationTracker.swift",
                                    "ProbeSession": "LaunchProbe.swift", "ContentRuleListReportingDelegate": "WriteBlocking.swift"],
                "\(scan.conformers)")
    }

    /// Every WKNavigationDelegate in the product's sources, by declaration: directly, through the SPI protocol that extends it
    /// (OffstageNavigationDelegate), or as a subclass of the read-only switch's reporting base class; with the ones that do
    /// not answer the policy. The base class itself only adds a private report and is never a web view's delegate on its own;
    /// its subclasses answer the policy. The launch probe's page is a fixed string with no link, form or navigating script,
    /// loaded once with nothing reaching it but the probe's own click and key.
    ///
    /// Off the main actor (`@concurrent`): it reads and searches every source file, which held the main thread for 1.67 s
    /// in a full run (the opt-in stall recorder, `MainThreadStalls.swift`), and every page test in the process needs it.
    @concurrent nonisolated static func navigationDelegates() async throws
        -> (files: Int, conformers: [String: String], leavingPolicy: [(name: String, file: String)]) {
        let markers = ["WKNavigationDelegate", "OffstageNavigationDelegate", ": ContentRuleListReportingDelegate"]
        let exempt: Set<String> = ["ProbeSession", "ContentRuleListReportingDelegate"]
        let sources = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().appending(path: "Sources")
        let files = (FileManager.default.enumerator(at: sources, includingPropertiesForKeys: nil)?.allObjects as? [URL] ?? [])
            .filter { $0.pathExtension == "swift" }
        var conformers: [String: String] = [:]
        var leavingPolicy: [(name: String, file: String)] = []
        for file in files {
            let text = try String(contentsOf: file, encoding: .utf8)
            for line in text.split(separator: "\n") where line.contains("class ") && markers.contains(where: { line.contains($0) }) {
                let name = line.split(separator: "class ").last?.split(separator: ":").first.map(String.init) ?? "?"
                conformers[name] = file.lastPathComponent
                if !exempt.contains(name), !text.contains("@objc(webView:decidePolicyForNavigationAction:decisionHandler:)") {
                    leavingPolicy.append((name, file.lastPathComponent))
                }
            }
        }
        return (files.count, conformers, leavingPolicy)
    }

    @Test("control: a web view left to WebKit's default policy hands an address it cannot load to NSWorkspace",
          .runLimit(.minutes(1)))
    func defaultPolicyHandsOver() async throws {
        try #require(WorkspaceOpenNet.install(), "the net must be in place before any page navigates")
        let before = WorkspaceOpenNet.caught.count
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .nonPersistent()
        let view = WKWebView(frame: CGRect(x: 0, y: 0, width: 200, height: 100), configuration: configuration)
        #expect(view.navigationDelegate == nil)
        view.loadHTMLString("<!doctype html><script>location.href = 'x-offstage-unregistered-control:handed-over';</script>",
                            baseURL: URL(string: "http://127.0.0.1/"))
        let deadline = ContinuousClock.now + .seconds(10)
        while WorkspaceOpenNet.caught.count == before, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(50))
        }
        let caught = WorkspaceOpenNet.caught.dropFirst(before)
        #expect(caught.map(\.absoluteString) == ["x-offstage-unregistered-control:handed-over"],
                "WebKit's default opened the address in another app: \(caught)")
        #expect(view.window == nil)
    }

    @Test("a hidden tab's page cannot send Offstage's links or any other app's: script, frame, link, form, new window, refresh, redirect",
          .runLimit(.minutes(1)))
    func tabRefusesEveryRoute() async throws {
        try #require(WorkspaceOpenNet.install(), "the net must be in place before any page navigates")
        let before = WorkspaceOpenNet.caught.count
        let engine = WebKitEngine()
        let session = try await engine.createSession(SessionOptions(storage: .ephemeral))
        let tab = try await engine.openTab(in: session)
        let server = try await LoopbackServer.start()
        defer { server.stop() }
        let page = server.url("/opener")
        _ = try await engine.navigate(tab, to: .url(page), timeout: .seconds(15))
        let view = try engine.webView(of: tab)
        let tracker = try #require(view.navigationDelegate as? NavigationTracker)

        let routes = [
            "location.href = 'offstage://resume'",
            "document.body.append(Object.assign(document.createElement('iframe'), { src: 'offstage://settings' }))",
            "const a = Object.assign(document.createElement('a'), { href: 'offstage://reveal?session=docs' }); document.body.append(a); a.click()",
            "const b = Object.assign(document.createElement('a'), { href: 'mailto:someone@example.com' }); document.body.append(b); b.click()",
            "const f = Object.assign(document.createElement('form'), { action: 'offstage://pause', method: 'get' }); document.body.append(f); f.submit()",
            "const c = Object.assign(document.createElement('a'), { href: 'offstage://settings?pane=about', target: '_blank' }); document.body.append(c); c.click()",
            "window.open('offstage://pause')",
            "const m = document.createElement('meta'); m.httpEquiv = 'refresh'; m.content = '0;url=offstage://resume'; document.head.append(m)",
        ]
        for route in routes {
            _ = try await engine.evaluate("\(route); return null", arguments: [:], in: tab, timeout: .seconds(10))
        }
        // The page's own navigations are refused when WebKit asks; at least the script, frame, the two links and the form.
        let deadline = ContinuousClock.now + .seconds(5)
        while tracker.refusedSchemes.count < 5, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(50))
        }
        try await Task.sleep(for: .milliseconds(500))
        #expect(tracker.refusedSchemes.count >= 5, "\(tracker.refusedSchemes)")
        #expect(Set(tracker.refusedSchemes).isSubset(of: ["offstage", "mailto"]), "\(tracker.refusedSchemes)")
        #expect(tracker.refusedSchemes.contains("mailto"))

        // A server redirect to a link: the agent's own navigation ends without the address leaving the process.
        _ = try? await engine.navigate(tab, to: .url(server.url("/redirect-to-link")), timeout: .seconds(15))

        #expect(Array(WorkspaceOpenNet.caught.dropFirst(before)).isEmpty, "handed to another app: \(WorkspaceOpenNet.caught.dropFirst(before))")
        #expect(try await engine.tabs(in: session).map(\.tab) == [tab], "no new window opened for a link")
        let address = try await engine.evaluate("return location.href", arguments: [:], in: tab, timeout: .seconds(5))
        #expect(address == .string(page.absoluteString) || address == .string(server.url("/redirect-to-link").absoluteString),
                "the page stayed where it was: \(address)")
        #expect(view.window == nil || view.window?.isVisible == false)
    }
}
