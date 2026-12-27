import AppKit
import OffstageEngine
import Testing
import WebKit
@testable import WebKitEngine

@MainActor
@Suite("Web view factory settings", .registryIsolated, .timeLimit(.hangBackstop))
struct WebViewFactoryTests {
    init() { _ = NSApplication.shared }

    @Test("the configuration carries every setting the task names")
    func configuration() {
        let store = WKWebsiteDataStore.nonPersistent()
        let configuration = WebViewFactory.makeConfiguration(dataStore: store, startsMuted: true)
        #expect(configuration.websiteDataStore === store)
        #expect(!configuration.websiteDataStore.isPersistent)
        #expect(configuration.preferences.inactiveSchedulingPolicy == .suspend)
        #expect(configuration.applicationNameForUserAgent == SafariIdentity.applicationName)
    }

    @Test("each tab gets its own user content controller, with the reader script in the shared private world")
    func controllersAndWorld() {
        let store = WKWebsiteDataStore.nonPersistent()
        let first = WebViewFactory.makeConfiguration(dataStore: store, startsMuted: true)
        let second = WebViewFactory.makeConfiguration(dataStore: store, startsMuted: true)
        #expect(first.userContentController !== second.userContentController)
        #expect(WebViewFactory.agentWorld === WebViewFactory.agentWorld)
        #expect(WebViewFactory.agentWorld != WKContentWorld.page && WebViewFactory.agentWorld != WKContentWorld.defaultClient)
        #expect(WebViewFactory.agentWorld.name == nil, "a configured world has no name")
        for configuration in [first, second] {
            let readers = configuration.userContentController.userScripts.filter { $0.source == ReaderScript.source }
            #expect(readers.count == 1)
            #expect(readers.first?.injectionTime == .atDocumentStart && readers.first?.isForMainFrameOnly == false)
        }
    }

    @Test("a popup's configuration gets a fresh controller with exactly one reader script")
    func popupConfiguration() throws {
        let opener = try WebViewFactory.makeWebView(dataStore: .nonPersistent(), startsMuted: true)
        // WebKit hands createWebViewWith a copy of the opener's configuration, controller and scripts included.
        let handed = try #require(opener.configuration.copy() as? WKWebViewConfiguration)
        #expect(handed.userContentController === opener.configuration.userContentController)
        let popup = try WebViewFactory.makePopupWebView(configuration: handed, startsMuted: true)
        let controller = popup.configuration.userContentController
        #expect(controller !== opener.configuration.userContentController)
        #expect(controller.userScripts.filter { $0.source == ReaderScript.source }.count == 1)
        #expect(controller.userScripts.count == opener.configuration.userContentController.userScripts.count,
                "the popup has the opener's scripts once each: \(controller.userScripts.count)")
        #expect(popup.configuration.websiteDataStore === opener.configuration.websiteDataStore)
        #expect(popup.window == nil)
    }

    @Test("a made web view is windowless, popup-guarded and the viewport size")
    func webView() throws {
        let webView = try WebViewFactory.makeWebView(dataStore: .nonPersistent(), startsMuted: true)
        #expect(webView.window == nil)
        #expect(webView.frame.size == WebViewFactory.viewportSize)
        #expect(!webView.configuration.userContentController.userScripts.isEmpty)
        #expect(webView.configuration.preferences.inactiveSchedulingPolicy == .suspend)
    }

    @Test("live hosting puts the view in a borderless window ordered in far off every display")
    func liveWindow() throws {
        let webView = try WebViewFactory.makeWebView(dataStore: .nonPersistent(), startsMuted: true)
        let host = TabHost()
        host.apply(.live, to: webView)
        let window = try #require(host.window)
        #expect(webView.window === window)
        #expect(window.frame.origin == TabHost.liveWindowOrigin)
        #expect(window.styleMask == [.borderless])
        #expect(window.collectionBehavior.isSuperset(of: [.transient, .ignoresCycle]))
        #expect(window.sharingType == .none)
        #expect(NSScreen.screens.allSatisfy { !$0.frame.intersects(window.frame) })
        host.apply(.hidden, to: webView)
        #expect(webView.window == nil && host.window == nil)
        #expect(webView.frame.size == WebViewFactory.viewportSize)
    }

    @Test("the window policy sets transient, ignoresCycle and no sharing")
    func windowPolicy() {
        let window = NSWindow(contentRect: .zero, styleMask: [.titled], backing: .buffered, defer: true)
        HostWindowPolicy.apply(to: window)
        #expect(window.collectionBehavior.contains(.transient))
        #expect(window.collectionBehavior.contains(.ignoresCycle))
        #expect(window.sharingType == .none)
        #expect(window.animationBehavior == .none)
    }
}

@Suite("Safari identity", .registryIsolated, .timeLimit(.hangBackstop))
struct SafariIdentityTests {
    @Test("a version becomes major.minor with WebKit's frozen build token")
    func versions() {
        #expect(SafariIdentity.applicationName(forVersion: "27.0.1") == "Version/27.0 Safari/605.1.15")
        #expect(SafariIdentity.applicationName(forVersion: "28.2") == "Version/28.2 Safari/605.1.15")
        #expect(SafariIdentity.applicationName(forVersion: "29") == "Version/29.0 Safari/605.1.15")
        #expect(SafariIdentity.applicationName(forVersion: "beta") == nil)
    }

    @Test("an unreadable Safari falls back to the constant")
    func fallback() {
        #expect(SafariIdentity.applicationName(bundlePaths: ["/nonexistent/Safari.app"]) == SafariIdentity.fallbackApplicationName)
    }

    @Test("the installed Safari is read when present")
    func installed() throws {
        let present = SafariIdentity.bundlePaths.contains { Bundle(path: $0) != nil }
        try #require(present, "no Safari on this Mac")
        #expect(SafariIdentity.applicationName.hasPrefix("Version/"))
    }
}
