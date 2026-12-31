import AppKit
import Foundation
import MCPTools
import OffstageEngine
import RelayWire
import SPIGuard
import Testing
import WebKit
@testable import MCPHost
@_spi(Check) @testable import WebKitEngine

/// The saved-logins opt-out on the real engine (ofs-5mq.3): a session that asked for no saved logins before its browser
/// opened gets a non-persistent store, and ending it (as `close` does) removes the store's cookies and site data and lets
/// the store go, while another page keeps the shared network process running; the profile's own store never sees any of it.
///
/// Pages come from the loopback server, in hidden product tabs, with made-up cookie names. The store map is in a scratch
/// folder under the temporary directory; the one profile store this test makes is on a fresh identifier and is deleted at
/// the end (`CookieStoreFiles.remove`, only that identifier). No test touches a `<select>`, a date, color or datalist control.
@MainActor
@Suite("Saved logins on the real engine: the opt-out (ofs-5mq.3)", .serialized, .registryIsolated, .timeLimit(.hangBackstop))
struct SavedLoginsOptOutEngineTests {
    init() {
        _ = NSApplication.shared
        AppKitPatches.suppressAlertBeeps()
    }

    /// A scratch folder for the store map, removed when the test ends.
    private final class ScratchState {
        let base: URL
        init() throws {
            base = FileManager.default.temporaryDirectory.appending(path: "offstage-optout-engine-\(UUID().uuidString)")
            try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        }
        deinit { try? FileManager.default.removeItem(at: base) }
        func map() -> ProfileStoreMap {
            let file = base.appending(path: ProfileStoreMap.fileName)
            return ProfileStoreMap(file: file) { try $0.write(to: file, options: .atomic) }
        }
    }

    @Test("an opted-out session's cookies and site data are gone when it ends, and the engine lets its store go; the profile's store never had them",
          .runLimit(.minutes(2)))
    func optedOutSessionLeavesNothing() async throws {
        let scratch = try ScratchState()
        let map = scratch.map()
        let server = try await LoopbackServer.start()
        let engine = WebKitEngine()
        let registry = SessionRegistry(engine: engine, storage: ProfileStorage(stores: map, log: { _ in }))
        let tag = UUID().uuidString.prefix(8).lowercased()
        let (sessionCookie, keptCookie, local) = ("fx_sess_\(tag)", "fx_keep_\(tag)", "fx_local_\(tag)")
        let profile = "optout-\(tag)"
        var stores: [UUID] = []
        var views: [WKWebView] = []
        defer { server.stop() }

        func attach(_ id: String) -> CallerIdentity {
            let hello = HelperHello(claudeSessionID: id, claudeProjectDirectory: "/work/project", currentDirectory: "/work/project",
                                    parentProcessID: 4000, helperProcessID: 5000, profileFlag: profile)
            let attachment = registry.ledger.attach(hello)
            return CallerIdentity(claudeSessionID: id, projectDirectory: "/work/project", connectionID: attachment.connectionID)
        }
        func page(_ script: String, in tab: TabID) async throws -> String {
            let value = try await engine.evaluate(script, arguments: [:], world: .page, in: tab, timeout: .seconds(10))
            guard case .string(let text) = value else { return "\(value)" }
            return text
        }

        // A page outside the session stays loaded throughout, so the end keeps the shared network process, as in the app
        // while any other page is open: the case where the store's data must be removed, not just let go.
        let keeperSession = try await engine.createSession(SessionOptions(storage: .ephemeral))
        let keeper = try await engine.openTab(in: keeperSession)
        _ = try await engine.navigate(keeper, to: .url(server.url("/cookie-page")), timeout: .seconds(15))
        views.append(try engine.webView(of: keeper))

        do {
            let caller = attach("optout-\(tag)")
            #expect(try await registry.turnOffSavedLogins(for: caller) == .applied)
            let session = try await registry.engineSession(for: caller)
            let tab = try await engine.openTab(in: session)
            _ = try await engine.navigate(tab, to: .url(server.url("/cookie-page")), timeout: .seconds(15))
            views.append(try engine.webView(of: tab))
            let store = try #require(engine.sessions[session]?.dataStore)
            #expect(!store.isPersistent)
            #expect(map.existingStoreID(for: ProfileIdentity.named(profile).storeKey) == nil, "the profile's store was not made")
            _ = try await page("""
                document.cookie = '\(sessionCookie)=s; Path=/; SameSite=Lax';
                document.cookie = '\(keptCookie)=k; Path=/; Max-Age=2592000; SameSite=Lax';
                localStorage.setItem('\(local)', 'stored');
                return 'written'
                """, in: tab)
            let cookiesBefore = await store.httpCookieStore.allCookies().map(\.name)
            #expect(cookiesBefore.contains(sessionCookie) && cookiesBefore.contains(keptCookie), "\(cookiesBefore)")

            try await registry.endKnownSession("optout-\(tag)")

            #expect(engine.lastHardUnloadKeptNetworkProcess == true, "the keeper's page kept the network process")
            #expect(engine.sessions[session] == nil, "the engine let the session and its store go")
            let cookiesAfter = await store.httpCookieStore.allCookies().filter { $0.name.contains(tag) }
            #expect(cookiesAfter.isEmpty, "\(cookiesAfter.map(\.name))")
            let records = await store.dataRecords(ofTypes: WKWebsiteDataStore.allWebsiteDataTypes())
            #expect(records.isEmpty, "\(records.map(\.displayName))")

            // A later session on the profile, keeping its saved logins, opens the profile's store: none of it is there.
            let later = attach("later-\(tag)")
            let laterSession = try await registry.engineSession(for: later)
            let laterTab = try await engine.openTab(in: laterSession)
            _ = try await engine.navigate(laterTab, to: .url(server.url("/cookie-page")), timeout: .seconds(15))
            views.append(try engine.webView(of: laterTab))
            stores.append(try #require(map.existingStoreID(for: ProfileIdentity.named(profile).storeKey)))
            #expect(engine.sessions[laterSession]?.dataStore.isPersistent == true)
            let seenCookies = try await page("return document.cookie", in: laterTab)
            let seenLocal = try await page("return localStorage.getItem('\(local)') ?? 'none'", in: laterTab)
            #expect(!seenCookies.contains(tag) && seenLocal == "none", "\(seenCookies) \(seenLocal)")
        } catch {
            await finish(engine: engine, registry: registry, keeper: keeperSession, stores: stores, views: views)
            throw error
        }
        await finish(engine: engine, registry: registry, keeper: keeperSession, stores: stores, views: views)
    }

    /// Ends every session, deletes this test's profile store (only its own identifier), and checks the page policy.
    private func finish(engine: WebKitEngine, registry: SessionRegistry, keeper: SessionID, stores: [UUID], views: [WKWebView]) async {
        for record in registry.ledger.snapshot().sessions { await registry.end(claudeSessionID: record.claudeSessionID) }
        try? await engine.unload(keeper, depth: .releasePages)
        for store in stores {
            await CookieStoreFiles.remove(store)
            #expect(CookieStoreFiles.storeFolder(store) == nil, "a store this test made was left on disk")
        }
        #expect(NSApp.windows.allSatisfy { !$0.isVisible }, "a window of the test process was visible")
        #expect(!NSApp.windows.contains { $0 is NSPanel }, "a panel was created")
        #expect(NSApp.modalWindow == nil, "a modal window was running")
        #expect(!NSApp.isActive)
        for view in views {
            #expect(BeepAttribution.suppressedBeepCount(for: view) == 0, "a page beeped")
        }
    }
}
