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

/// Saved logins on the real engine (ofs-5mq.2): the session registry over a `WebKitEngine`, with a store map in a scratch
/// state folder under the temporary directory, gives every session on one profile the profile's one persistent store, so a
/// cookie (session-only or persistent) and localStorage written in one session are there in another session on the same
/// profile and in a new session after the first ended; a second profile never sees them; a test session
/// (`OFFSTAGE_TEST_EPHEMERAL=1`) stays non-persistent.
///
/// Pages come from the loopback server, in hidden product tabs. The stores are the map's, made on fresh identifiers for this
/// test, and are deleted at the end (`CookieStoreFiles.remove`, only those identifiers); the cookie names are made up. No
/// test touches a `<select>`, a date, color or datalist control.
@MainActor
@Suite("Saved logins on the real engine: one store per profile (ofs-5mq.2)", .serialized, .registryIsolated, .timeLimit(.hangBackstop))
struct ProfileStoreSharingTests {
    init() {
        _ = NSApplication.shared
        AppKitPatches.suppressAlertBeeps()
    }

    /// A scratch state folder for the store map, removed when the test ends.
    private final class ScratchState {
        let base: URL
        init() throws {
            base = FileManager.default.temporaryDirectory.appending(path: "offstage-store-sharing-\(UUID().uuidString)")
            try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        }
        deinit { try? FileManager.default.removeItem(at: base) }
        var file: URL { base.appending(path: ProfileStoreMap.fileName) }
        func map() -> ProfileStoreMap {
            let file = file
            return ProfileStoreMap(file: file) { try $0.write(to: file, options: .atomic) }
        }
    }

    @MainActor
    private struct Rig {
        let engine: WebKitEngine
        let registry: SessionRegistry
        let server: LoopbackServer
        let map: ProfileStoreMap

        func attach(_ id: String, profile: String, testEphemeral: String? = nil) -> CallerIdentity {
            let hello = HelperHello(claudeSessionID: id, claudeProjectDirectory: "/work/project", currentDirectory: "/work/project",
                                    parentProcessID: 4000, helperProcessID: 5000, profileFlag: profile, testEphemeral: testEphemeral)
            let attachment = registry.ledger.attach(hello)
            return CallerIdentity(claudeSessionID: id, projectDirectory: "/work/project", connectionID: attachment.connectionID)
        }

        /// The caller's browser with `/cookie-page` loaded in a new tab.
        func openPage(for caller: CallerIdentity) async throws -> (session: SessionID, tab: TabID) {
            let session = try await registry.engineSession(for: caller)
            let tab = try await engine.openTab(in: session)
            _ = try await engine.navigate(tab, to: .url(server.url("/cookie-page")), timeout: .seconds(15))
            return (session, tab)
        }

        func page(_ script: String, in tab: TabID) async throws -> String {
            let value = try await engine.evaluate(script, arguments: [:], world: .page, in: tab, timeout: .seconds(10))
            guard case .string(let text) = value else { return "\(value)" }
            return text
        }

        /// What the page sees: its cookies, and its localStorage entry (or "none").
        func seen(in tab: TabID, local: String) async throws -> (cookies: String, local: String) {
            let cookies = try await page("return document.cookie", in: tab)
            let stored = try await page("return localStorage.getItem('\(local)') ?? 'none'", in: tab)
            return (cookies, stored)
        }

        /// Polls briefly: another web content process's localStorage write reaches the store's process on its own schedule.
        func eventuallySees(_ expected: [String], local: String, value: String, in tab: TabID) async throws -> Bool {
            let deadline = ContinuousClock.now + .seconds(3)
            while true {
                let seen = try await seen(in: tab, local: local)
                if expected.allSatisfy(seen.cookies.contains) && seen.local == value { return true }
                if ContinuousClock.now > deadline { return false }
                try await Task.sleep(for: .milliseconds(20))
            }
        }
    }

    @Test("cookies and localStorage are shared by every session on a profile, also after the first ended; another profile never sees them; a test session stays non-persistent",
          .runLimit(.minutes(2)))
    func sharedWithinProfile() async throws {
        let scratch = try ScratchState()
        let map = scratch.map()
        let server = try await LoopbackServer.start()
        let engine = WebKitEngine()
        let rig = Rig(engine: engine, registry: SessionRegistry(engine: engine, storage: ProfileStorage(stores: map, log: { _ in })),
                      server: server, map: map)
        let tag = UUID().uuidString.prefix(8).lowercased()
        let (sessionCookie, keptCookie, local) = ("fx_sess_\(tag)", "fx_keep_\(tag)", "fx_local_\(tag)")
        let profileA = "store-a-\(tag)", profileB = "store-b-\(tag)"
        var stores: [UUID] = []
        var views: [WKWebView] = []
        defer { server.stop() }

        do {
            // Profile B's page stays loaded throughout, so ending A's sessions keeps the shared network process (and the
            // session-only cookie it holds) as the app does while any page is loaded.
            let keeper = try await rig.openPage(for: rig.attach("keeper-\(tag)", profile: profileB))
            let storeB = try #require(map.existingStoreID(for: ProfileIdentity.named(profileB).storeKey))
            stores.append(storeB)

            let first = try await rig.openPage(for: rig.attach("first-\(tag)", profile: profileA))
            let storeA = try #require(map.existingStoreID(for: ProfileIdentity.named(profileA).storeKey))
            stores.append(storeA)
            #expect(storeA != storeB)
            _ = try await rig.page("""
                document.cookie = '\(sessionCookie)=s; Path=/; SameSite=Lax';
                document.cookie = '\(keptCookie)=k; Path=/; Max-Age=2592000; SameSite=Lax';
                localStorage.setItem('\(local)', 'stored');
                return 'written'
                """, in: first.tab)

            // A second session on the same profile (named in another case) at the same time.
            let second = try await rig.openPage(for: rig.attach("second-\(tag)", profile: profileA.uppercased()))
            let secondSees = try await rig.eventuallySees(["\(sessionCookie)=s", "\(keptCookie)=k"], local: local, value: "stored", in: second.tab)
            let secondSaw = try await rig.seen(in: second.tab, local: local)
            #expect(secondSees, "\(secondSaw)")
            let kept = try #require(engine.keptStore(for: storeA))
            #expect(engine.sessions[first.session]?.dataStore === kept && engine.sessions[second.session]?.dataStore === kept,
                    "both sessions use the engine's one store object for the profile")
            views += [try engine.webView(of: keeper.tab), try engine.webView(of: first.tab), try engine.webView(of: second.tab)]

            // Both end as close ends them; a new session on the profile still finds everything.
            try await rig.registry.endKnownSession("first-\(tag)")
            try await rig.registry.endKnownSession("second-\(tag)")
            #expect(engine.lastHardUnloadKeptNetworkProcess == true, "the keeper's page kept the network process")
            #expect(engine.keptStore(for: storeA) === kept, "ending the sessions did not drop the profile's store")
            let third = try await rig.openPage(for: rig.attach("third-\(tag)", profile: profileA))
            #expect(engine.sessions[third.session]?.dataStore === kept)
            let thirdSees = try await rig.eventuallySees(["\(sessionCookie)=s", "\(keptCookie)=k"], local: local, value: "stored", in: third.tab)
            let thirdSaw = try await rig.seen(in: third.tab, local: local)
            #expect(thirdSees, "\(thirdSaw)")
            views.append(try engine.webView(of: third.tab))

            // Profile B saw none of it.
            let other = try await rig.seen(in: keeper.tab, local: local)
            #expect(!other.cookies.contains(tag) && other.local == "none", "\(other)")

            // A test session on profile A gets a store of its own that keeps nothing, and sees nothing of A's.
            let test = try await rig.openPage(for: rig.attach("test-\(tag)", profile: profileA, testEphemeral: "1"))
            #expect(engine.sessions[test.session]?.dataStore.isPersistent == false)
            #expect(rig.registry.ledger.record(for: "test-\(tag)")?.isPersistent == false)
            let seenByTest = try await rig.seen(in: test.tab, local: local)
            #expect(!seenByTest.cookies.contains(tag) && seenByTest.local == "none", "\(seenByTest)")
            views.append(try engine.webView(of: test.tab))
            #expect(try FileManager.default.attributesOfItem(atPath: scratch.file.path)[.size] as? Int ?? 0 > 0)
        } catch {
            await finish(rig, stores: stores, views: views)
            throw error
        }
        await finish(rig, stores: stores, views: views)
    }

    /// Ends every session, deletes this test's stores (only its own identifiers), and checks the page policy.
    private func finish(_ rig: Rig, stores: [UUID], views: [WKWebView]) async {
        for record in rig.registry.ledger.snapshot().sessions { await rig.registry.end(claudeSessionID: record.claudeSessionID) }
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
