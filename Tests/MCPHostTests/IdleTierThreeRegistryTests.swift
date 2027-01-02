import Foundation
import HostShell
import MCPTools
import OffstageEngine
import RelayWire
import Synchronization
import Testing
@testable import MCPHost

/// Idle tier 3, Unload Now, the restore after them and the restore after a relaunch (ofs-3jg.10, ofs-3jg.11, ofs-3jg.19) in
/// the registry, over a `RecordingEngine` with a hand-moved clock and a hand-fired wake: no test waits for a tier in real
/// time. A relaunch is a new registry over the same scratch records folder, with its own engine and ledger.
@Suite("Idle tier 3, Unload Now and the relaunch restore in the registry (ofs-3jg.10, ofs-3jg.11, ofs-3jg.19)")
struct IdleTierThreeRegistryTests {
    private final class Wake: IdleWakeScheduling {
        private let wake = Mutex<(@Sendable () -> Void)?>(nil)

        func arm(at date: Date?, _ wake: @escaping @Sendable () -> Void) {
            self.wake.withLock { $0 = date == nil ? nil : wake }
        }

        func fire() {
            let wake = wake.withLock { $0 }
            wake?()
        }
    }

    private final class Lines: Sendable {
        private let lines = Mutex<[String]>([])
        var all: [String] { lines.withLock { $0 } }
        func add(_ line: String) { lines.withLock { $0.append(line) } }
    }

    /// The state folder's records file, in a scratch folder of the test's own.
    private struct Scratch {
        let folder: URL
        var file: URL { folder.appending(path: SessionRecordsFile.fileName) }

        init() throws {
            folder = FileManager.default.temporaryDirectory.appending(path: "offstage-idle-tier-three-\(UUID().uuidString)")
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        }

        func records() -> SessionRecordsFile {
            let file = file
            return SessionRecordsFile(file: file) { data in try data.write(to: file, options: .atomic) }
        }

        /// The profiles' store map in the same folder, so a session gets a persistent store, the same one after a relaunch.
        func stores() throws -> ProfileStorage {
            let state = StateDirectory(root: folder.appending(path: "Offstage", directoryHint: .isDirectory))
            try state.prepare()
            let map = ProfileStoreMap(file: state.root.appending(path: ProfileStoreMap.fileName)) {
                try state.write($0, named: ProfileStoreMap.fileName)
            }
            return ProfileStorage(stores: map, log: { _ in })
        }

        func sessions() throws -> [[String: Any]] {
            let json = try JSONSerialization.jsonObject(with: Data(contentsOf: file)) as? [String: Any] ?? [:]
            return json["sessions"] as? [[String: Any]] ?? []
        }

        func stored(_ id: String) throws -> [String: Any]? {
            try sessions().first { $0["claude_session_id"] as? String == id }
        }

        func remove() { try? FileManager.default.removeItem(at: folder) }
    }

    /// Profile "work" starts its sessions read-only and keeps saved logins; the others start writable and keep none.
    private struct WorkStartsReadOnly: ProfilePolicyProviding {
        func policy(for profile: ResolvedProfile) -> ProfilePolicy {
            let work = profile.identity == .named("work")
            return ProfilePolicy(readOnlyByDefault: work, keepsSavedLogins: work)
        }
    }

    /// One run of the app: an engine, a clock, an idle clock and a registry keeping its records in `scratch`. A second `Rig`
    /// over the same scratch folder is the app launched again.
    private struct Rig {
        let engine = RecordingEngine()
        let time: TestClock
        let wake = Wake()
        let lines = Lines()
        let idle: SessionIdleClock
        let registry: SessionRegistry
        let scratch: Scratch

        init(scratch: Scratch? = nil, startingAfter seconds: TimeInterval = 0,
             policies: any ProfilePolicyProviding = StandardProfilePolicies()) throws {
            let time = TestClock()
            time.advance(by: seconds)
            self.time = time
            let lines = lines
            idle = SessionIdleClock(now: { time.now }, wake: wake, log: { lines.add($0) })
            let scratch = try scratch ?? Scratch()
            self.scratch = scratch
            registry = SessionRegistry(engine: engine, ledger: AttachmentLedger(now: { time.now }), storage: try scratch.stores(),
                                       policies: policies, idle: idle)
            registry.startIdleClock()
            registry.keepSessionRecords(in: scratch.records())
        }

        func attach(_ id: String, profile: String? = nil) -> CallerIdentity {
            let attachment = registry.ledger.attach(.fake(session: id, profile: profile))
            return CallerIdentity(claudeSessionID: id, projectDirectory: "/work/project", connectionID: attachment.connectionID)
        }

        /// A test harness's session (`OFFSTAGE_TEST_EPHEMERAL=1`), which keeps no logins.
        func attachTestSession(_ id: String) -> CallerIdentity {
            let hello = HelperHello(claudeSessionID: id, claudeProjectDirectory: "/work/project", currentDirectory: "/work/project",
                                    parentProcessID: 4000, helperProcessID: 5000, testEphemeral: "1")
            return CallerIdentity(claudeSessionID: id, projectDirectory: "/work/project",
                                  connectionID: registry.ledger.attach(hello).connectionID)
        }

        /// A call of the session begins and ends now, as the host's activity tells the clock.
        func call(_ id: String) {
            idle.callBegan(id)
            idle.callEnded(id)
        }

        func advance(by seconds: TimeInterval) async {
            time.advance(by: seconds)
            wake.fire()
            await idle.tierActionsFinished()
        }

        func record(_ id: String) -> AttachmentLedger.SessionRecord? { registry.ledger.record(for: id) }

        func status(_ id: String) -> SessionIdleStatus? { registry.idleStatus(ofClaudeSession: id) }

        /// Two tabs opened by calls, then the clock run to tier 3 (8 h of no call).
        func twoTabsAtTierThree(_ id: String) async throws -> (CallerIdentity, TabID, TabID, SessionID) {
            let caller = attach(id)
            let (first, second) = try await (registry.openTab(for: caller), registry.openTab(for: caller))
            let session = try #require(record(id)?.engineSessionID)
            call(id)
            await advance(by: 1800)
            await advance(by: 28_800 - 1800)
            return (caller, first, second, session)
        }
    }

    // MARK: Tier 3

    @Test("at tier 3 the session's store is released: the engine forgets the browser, the record keeps every tab with what the restore needs, status shows tier 3 reached, the record on disk says tier 3")
    func tierThreeReleasesStore() async throws {
        let rig = try Rig()
        defer { rig.scratch.remove() }
        let caller = rig.attach("claude-a")
        let (first, second) = try await (rig.registry.openTab(for: caller), rig.registry.openTab(for: caller))
        let session = try #require(rig.record("claude-a")?.engineSessionID)
        #expect(rig.registry.canUnloadNow(ofClaudeSession: "claude-a"))
        rig.call("claude-a")
        await rig.advance(by: 1800)
        #expect(await rig.engine.storeReleases.isEmpty, "tier 2 keeps the store")
        await rig.advance(by: 28_800 - 1800 - 1)
        #expect(await rig.engine.storeReleases.isEmpty, "nothing before 8 h")
        await rig.advance(by: 1)
        #expect(await rig.engine.storeReleases == [session])

        let record = try #require(rig.record("claude-a"))
        #expect(record.engineSessionID == nil && record.isStoreReleased && record.isIdleUnloaded && !record.hasLoadedPages)
        #expect(record.tabs.map(\.tab) == [first, second] && record.currentTab == second, "the ledger still lists every tab")
        #expect(record.idleUnload?.released.map(\.tab) == [first, second])
        #expect(record.idleUnload?.storeRelease?.cause == .idle)
        #expect(!rig.registry.canUnloadNow(ofClaudeSession: "claude-a"), "nothing is loaded to unload")
        #expect(record.leadingNotices.isEmpty, "the note waits for the restore")

        let status = try #require(rig.status("claude-a"))
        #expect(status.storeReleased == true && status.unloaded == true)
        #expect(status.reached?.map(\.tier) == [1, 2, 3])
        let last = try #require(status.lastTier3)
        #expect(last.cause == "idle" && last.idleSeconds == 28_800 && last.storeReleased && last.releasedNow.isEmpty)
        #expect(last.networkProcess == "ended" && last.storeShared == nil && last.problem == nil)
        let unload = rig.registry.idleUnloadStatus()
        #expect(unload.storeReleasedSessions == 1 && unload.loadedSessions == 0 && unload.sessionsRestoredAtLaunch == nil)

        let line = try #require(rig.lines.all.first { $0.hasPrefix("idle: tier 3 after 28800 s") })
        #expect(line.contains("store released") && line.contains("network process ended") && !line.contains("claude-a"), "\(line)")
        let stored = try #require(try rig.scratch.stored("claude-a"))
        #expect(stored["tier"] as? Int == 3)
        let tabs = stored["tabs"] as? [[String: Any]] ?? []
        #expect(tabs.map { $0["id"] as? String } == [first.rawValue, second.rawValue])
        #expect(tabs.allSatisfy { $0["interaction_state"] != nil }, "each tab's history state, for a restore after a relaunch")
        #expect((stored["profile_choice"] as? [String: Any]) != nil)
    }

    @Test("a session tier 2 left partly loaded has its remaining pages released by tier 3 first, then its store")
    func tierThreeReleasesRemainingPages() async throws {
        let rig = try Rig()
        defer { rig.scratch.remove() }
        let caller = rig.attach("claude-a")
        let (first, second) = try await (rig.registry.openTab(for: caller), rig.registry.openTab(for: caller))
        await rig.engine.keepAtRelease(second, because: "it is playing audio")
        rig.call("claude-a")
        await rig.advance(by: 1800)
        #expect(rig.record("claude-a")?.idleUnload?.released.map(\.tab) == [first])
        await rig.engine.stopKeeping(second)
        await rig.advance(by: 28_800 - 1800)
        let record = try #require(rig.record("claude-a"))
        #expect(record.isStoreReleased)
        #expect(record.idleUnload?.released.map(\.tab) == [first, second], "both tabs, in their places")
        let last = try #require(rig.status("claude-a")?.lastTier3)
        #expect(last.releasedNow == [second.rawValue] && last.storeReleased)
        #expect(rig.status("claude-a")?.lastTier2?.cause == "tier3")
    }

    @Test("a tab that must stay loaded keeps the store: tier 3 releases nothing more, the browser stays, and the problem is in status")
    func keptTabKeepsStore() async throws {
        let rig = try Rig()
        defer { rig.scratch.remove() }
        let caller = rig.attach("claude-a")
        let tab = try await rig.registry.openTab(for: caller)
        await rig.engine.keepAtRelease(tab, because: "it is playing audio")
        rig.call("claude-a")
        await rig.advance(by: 28_800)
        #expect(await rig.engine.storeReleases.isEmpty)
        let record = try #require(rig.record("claude-a"))
        #expect(record.engineSessionID != nil && !record.isStoreReleased)
        let last = try #require(rig.status("claude-a")?.lastTier3)
        #expect(!last.storeReleased && last.kept.map(\.tab) == [tab.rawValue] && last.problem?.contains("stay loaded") == true)
        #expect(rig.status("claude-a")?.storeReleased == nil)
    }

    @Test("a session with a browser and no tab gets the note at once, since no restore will say what was lost")
    func tablessSessionGetsNote() async throws {
        let rig = try Rig()
        defer { rig.scratch.remove() }
        let caller = rig.attach("claude-a")
        _ = try await rig.registry.engineSession(for: caller)
        rig.call("claude-a")
        await rig.advance(by: 28_800)
        #expect(await rig.engine.storeReleases.count == 1)
        let note = try #require(await rig.registry.takeLeadingNotices(for: caller).first)
        #expect(note.hasPrefix("Offstage had unloaded this session's pages after 8 h with no call"), "\(note)")
        #expect(note.contains("no tab open") && note.contains("session-only cookies did not"), "\(note)")
        // The next call makes a new browser with no restore to run.
        let next = try await rig.registry.engineSession(for: caller)
        #expect(await rig.engine.restores.isEmpty)
        #expect(next == rig.record("claude-a")?.engineSessionID)
    }

    // MARK: The restore after tier 3

    @Test("the next call after tier 3 makes a new browser on the profile's store and reopens the same tabs in it, in their places and with the same current tab; its reply starts with a note listing session-only cookies among what was lost, once")
    func restoreAfterTierThree() async throws {
        let rig = try Rig()
        defer { rig.scratch.remove() }
        let (caller, first, second, old) = try await rig.twoTabsAtTierThree("claude-a")
        let created = await rig.engine.createdOptions.count

        let session = try await rig.registry.engineSession(for: caller)
        #expect(session != old, "a new browser")
        #expect(await rig.engine.createdOptions.count == created + 1)
        let options = await rig.engine.createdOptions
        #expect(options.last?.storage == options.first?.storage, "on the same storage")
        #expect(await rig.engine.restores == [[first, second]])
        let record = try #require(rig.record("claude-a"))
        #expect(record.engineSessionID == session && !record.isStoreReleased && record.idleUnload == nil)
        #expect(record.tabs.map(\.tab) == [first, second] && record.currentTab == second)
        #expect(rig.status("claude-a")?.storeReleased == nil && rig.status("claude-a")?.lastTier3?.cause == "idle")
        #expect(rig.status("claude-a")?.lastRestore?.tabs.map(\.outcome) == ["history", "history"])

        let notes = await rig.registry.takeLeadingNotices(for: caller)
        let note = try #require(notes.first)
        #expect(note.hasPrefix("Offstage had unloaded this session's pages after 8 h with no call"), "\(note)")
        #expect(note.contains("its 2 tabs") && note.contains("same tab ids") && note.contains("with back and forward history"))
        #expect(note.contains("persistent cookies and site storage came back") && note.contains("session-only cookies did not"))
        #expect(note.contains("script state") && !note.contains("example.test"), "the note names no address")
        #expect(await rig.registry.takeLeadingNotices(for: caller).isEmpty, "the note is said once")
        #expect(try rig.scratch.stored("claude-a")?["tier"] as? Int == 0)
        #expect(rig.registry.idleUnloadStatus().restores?.count == 1)
    }

    @Test("calls that arrive together after tier 3 share one new browser and one restore")
    func concurrentCallsShareRestore() async throws {
        let rig = try Rig()
        defer { rig.scratch.remove() }
        let (caller, _, _, _) = try await rig.twoTabsAtTierThree("claude-a")
        let created = await rig.engine.createdOptions.count
        await rig.engine.setCreationDelay(.milliseconds(50))
        async let one = rig.registry.engineSession(for: caller)
        async let two = rig.registry.engineSession(for: caller)
        let (a, b) = try await (one, two)
        #expect(a == b)
        #expect(await rig.engine.createdOptions.count == created + 1)
        #expect(await rig.engine.restores.count == 1)
    }

    // MARK: Unload Now

    @Test("Unload Now takes an idle, loaded session to tier 3 at once; the restore's note says the person chose it")
    func unloadNow() async throws {
        let rig = try Rig()
        defer { rig.scratch.remove() }
        let caller = rig.attach("claude-a")
        let tab = try await rig.registry.openTab(for: caller)
        let session = try #require(rig.record("claude-a")?.engineSessionID)
        rig.call("claude-a")
        #expect(await rig.registry.unloadNow(ofClaudeSession: "claude-a", by: "a test") == .unloaded)
        #expect(await rig.engine.storeReleases == [session])
        let status = try #require(rig.status("claude-a"))
        #expect(status.storeReleased == true && status.lastTier3?.cause == "unload_now" && status.lastTier3?.releasedNow == [tab.rawValue])
        #expect(status.lastTier2?.cause == "unload_now")
        #expect(status.reached == nil, "the clock reached no tier")
        #expect(rig.lines.all.contains { $0.hasPrefix("idle: Unload Now by a test") })

        _ = try await rig.registry.engineSession(for: caller)
        let note = try #require(await rig.registry.takeLeadingNotices(for: caller).first)
        #expect(note.hasPrefix("Offstage had unloaded this session's pages because the person chose Unload Now in Offstage's menu"), "\(note)")
        #expect(note.contains("its 1 tab") && note.contains("session-only cookies did not"))
    }

    @Test("for a session that keeps no saved logins, the note says its cookies and site storage are gone")
    func noSavedLoginsNote() async throws {
        let rig = try Rig()
        defer { rig.scratch.remove() }
        let caller = rig.attachTestSession("claude-t")
        _ = try await rig.registry.openTab(for: caller)
        #expect(await rig.engine.createdOptions.last?.storage == .ephemeral)
        rig.call("claude-t")
        #expect(await rig.registry.unloadNow(ofClaudeSession: "claude-t", by: "a test") == .unloaded)
        _ = try await rig.registry.engineSession(for: caller)
        let note = try #require(await rig.registry.takeLeadingNotices(for: caller).first)
        #expect(note.contains("keeps no saved logins, so its cookies and site storage are gone"), "\(note)")
        #expect(!note.contains("session-only cookies did not"))
    }

    @Test("Unload Now that keeps the store for a tab that must stay loaded: the next call restores the released tab in the same browser, and its note gives Unload Now as the reason, with the same logins, never the loaded-session cap")
    func unloadNowKeptTabNote() async throws {
        let rig = try Rig()
        defer { rig.scratch.remove() }
        let caller = rig.attach("claude-a")
        let (first, second) = try await (rig.registry.openTab(for: caller), rig.registry.openTab(for: caller))
        let session = try #require(rig.record("claude-a")?.engineSessionID)
        await rig.engine.keepAtRelease(second, because: "it holds a dialog")
        rig.call("claude-a")
        guard case .refused(let why) = await rig.registry.unloadNow(ofClaudeSession: "claude-a", by: "a test") else {
            Issue.record("the store was released although a tab stayed loaded")
            return
        }
        #expect(why.contains("stay loaded"), "\(why)")
        #expect(rig.record("claude-a")?.idleUnload?.cause == .unloadNow && rig.record("claude-a")?.idleUnload?.storeRelease == nil)
        #expect(rig.status("claude-a")?.lastTier2?.cause == "unload_now")

        #expect(try await rig.registry.engineSession(for: caller) == session)
        #expect(await rig.engine.restores == [[first]])
        let note = try #require(await rig.registry.takeLeadingNotices(for: caller).first)
        #expect(note.hasPrefix("Offstage had unloaded this session's pages because the person chose Unload Now in Offstage's menu"),
                "\(note)")
        #expect(note.contains("same logins") && !note.contains("make room") && !note.contains("session-only"), "\(note)")
    }

    @Test("pages tier 3 released while it kept the store are said to have gone after the hours with no call; the cap's wording stays the cap's")
    func tierThreeKeptStoreNote() {
        let tab = TabID("engine-tab-1")
        let restored = [RestoredTab(tab: tab, outcome: .history, url: URL(string: "https://example.test/1"))]
        let pass = { (cause: AttachmentLedger.TierTwoPass.Cause) in
            AttachmentLedger.TierTwoPass(at: Date(), cause: cause, idleSeconds: 28_800, released: [], kept: [], elapsedMilliseconds: 1)
        }
        let tierThree = SessionRegistry.restoreNote(restored, unload: pass(.tierThree))
        #expect(tierThree.hasPrefix("Offstage had unloaded this session's pages after 8 h with no call to save memory"), "\(tierThree)")
        let cap = SessionRegistry.restoreNote(restored, unload: pass(.loadedSessionCap))
        #expect(cap.hasPrefix("Offstage had unloaded this session's pages to make room for another session"), "\(cap)")
        let idle = SessionRegistry.restoreNote(restored, unload: pass(.idle))
        #expect(idle.hasPrefix("Offstage had unloaded this session's pages after 8 h with no call"), "\(idle)")
    }

    @Test("when another session on the profile kept the store open, the note says session-only cookies may have come back, not that they did not")
    func sharedStoreNote() async throws {
        let rig = try Rig()
        defer { rig.scratch.remove() }
        let caller = rig.attach("claude-a")
        _ = try await rig.registry.openTab(for: caller)
        await rig.engine.shareStore(true)
        rig.call("claude-a")
        #expect(await rig.registry.unloadNow(ofClaudeSession: "claude-a", by: "a test") == .unloaded)
        #expect(rig.status("claude-a")?.lastTier3?.storeShared == true)
        _ = try await rig.registry.engineSession(for: caller)
        let note = try #require(await rig.registry.takeLeadingNotices(for: caller).first)
        #expect(note.contains("session-only cookies may have come back as well, since another session on the same profile kept "
            + "the store open"), "\(note)")
        #expect(!note.contains("session-only cookies did not") && !note.contains("did not come back either"), "\(note)")
    }

    @Test("Unload Now is refused while a call runs, for a session with no browser, and for an unknown one; nothing is released")
    func unloadNowRefusals() async throws {
        let rig = try Rig()
        defer { rig.scratch.remove() }
        let caller = rig.attach("claude-a")
        _ = try await rig.registry.openTab(for: caller)
        rig.idle.callBegan("claude-a")
        guard case .refused(let why) = await rig.registry.unloadNow(ofClaudeSession: "claude-a", by: "a test") else {
            Issue.record("Unload Now ran during a call")
            return
        }
        #expect(why.contains("call"))
        rig.idle.callEnded("claude-a")

        _ = rig.attach("claude-b")
        #expect(!rig.registry.canUnloadNow(ofClaudeSession: "claude-b"))
        #expect(await rig.registry.unloadNow(ofClaudeSession: "claude-b", by: "a test") != .unloaded)
        #expect(await rig.registry.unloadNow(ofClaudeSession: "claude-z", by: "a test") == .refused("the session is gone"))
        #expect(await rig.engine.storeReleases.isEmpty)
    }

    @Test("a call that begins while the cookies are written keeps the store: the pages released so far come back in the same browser")
    func callDuringFlushKeepsStore() async throws {
        let rig = try Rig()
        defer { rig.scratch.remove() }
        let caller = rig.attach("claude-a")
        let tab = try await rig.registry.openTab(for: caller)
        let session = try #require(rig.record("claude-a")?.engineSessionID)
        rig.call("claude-a")
        await rig.engine.beginCallDuringStoreFlush()
        guard case .refused(let why) = await rig.registry.unloadNow(ofClaudeSession: "claude-a", by: "a test") else {
            Issue.record("the store was released although a call began")
            return
        }
        #expect(why.contains("stopped being idle"))
        let record = try #require(rig.record("claude-a"))
        #expect(record.engineSessionID == session && !record.isStoreReleased && record.isIdleUnloaded)
        let created = await rig.engine.createdOptions.count
        #expect(try await rig.registry.engineSession(for: caller) == session)
        #expect(await rig.engine.createdOptions.count == created)
        #expect(await rig.engine.restores == [[tab]])
    }

    @Test("the dev hook's unload answers the session's idle state after the release, and a refusal as an error")
    func unloadDevHook() async throws {
        let rig = try Rig()
        defer { rig.scratch.remove() }
        let caller = rig.attach("claude-a")
        _ = try await rig.registry.openTab(for: caller)
        rig.call("claude-a")
        #expect(IdleDevRequest("unload") == .unloadNow)
        let status = try await rig.registry.applyIdleRequest(.unloadNow, ofClaudeSession: "claude-a")
        #expect(status.storeReleased == true && status.lastTier3?.cause == "unload_now")
        await #expect(throws: SessionRegistryError.self) {
            _ = try await rig.registry.applyIdleRequest(.unloadNow, ofClaudeSession: "claude-a")
        }
    }

    // MARK: Relaunch

    @Test("after a relaunch, a session recorded within its keep time comes back detached, unloaded, with its tabs and name; its reattach restores it in a new browser with its name, and the note says the app quit")
    func relaunchBringsSessionBack() async throws {
        let first = try Rig()
        defer { first.scratch.remove() }
        let caller = first.attach("claude-a")
        let (one, two) = try await (first.registry.openTab(for: caller), first.registry.openTab(for: caller))
        _ = first.registry.ledger.assignName(try #require(SessionName(sanitizing: "checkout")), to: "claude-a")
        first.call("claude-a")
        await first.advance(by: 1800)  // tier 2: the history states go into the record
        first.registry.ledger.detach(connectionID: caller.connectionID)
        let keepUntil = try #require(first.record("claude-a")?.keepUntil)
        first.registry.recordSessionsAtQuit()

        let second = try Rig(scratch: first.scratch, startingAfter: 1800 + 3600)
        let record = try #require(second.record("claude-a"))
        #expect(record.state == .detached && record.engineSessionID == nil && record.isStoreReleased)
        #expect(record.sessionName == "checkout" && record.keepUntil == keepUntil)
        #expect(record.tabs.map(\.tab) == [one, two] && record.currentTab == two)
        #expect(record.idleUnload?.released.map(\.history) == [one, two].map { Data("history-\($0.rawValue)".utf8) })
        let status = try #require(second.status("claude-a"))
        #expect(status.storeReleased == true && status.lastTier3?.cause == "relaunch")
        #expect(second.registry.idleUnloadStatus().sessionsRestoredAtLaunch == 1)
        #expect(second.lines.all.contains { $0.contains("1 session(s) brought back from their records") })
        #expect(await second.engine.createdOptions.isEmpty, "nothing is loaded at launch")

        // The same Claude session calls again: a new browser on the same store, whose disk has what was kept.
        let again = second.attach("claude-a")
        #expect(second.record("claude-a")?.state == .attached)
        let session = try await second.registry.engineSession(for: again)
        #expect(await second.engine.restores == [[one, two]])
        let storage = await first.engine.createdOptions.first?.storage
        #expect(await second.engine.createdOptions.map(\.storage) == [storage])
        if case .persistent = storage {} else { Issue.record("the session's browser was not on a persistent store: \(String(describing: storage))") }
        let restored = try #require(second.record("claude-a"))
        #expect(restored.engineSessionID == session && restored.sessionName == "checkout" && restored.tabs.map(\.tab) == [one, two])
        let note = try #require(await second.registry.takeLeadingNotices(for: again).first)
        #expect(note.hasPrefix("Offstage had unloaded this session's pages when Offstage quit"), "\(note)")
        #expect(note.contains("session-only cookies did not") && note.contains("with back and forward history"))
        // The name stays the session's: another session cannot take it.
        _ = second.attach("claude-b")
        #expect(second.registry.ledger.assignName(try #require(SessionName(sanitizing: "Checkout")), to: "claude-b") == .inUse(current: nil))
    }

    @Test("a session attached at the quit comes back kept for the detached retention from the quit; one recorded without history reopens at its addresses")
    func relaunchAttachedSession() async throws {
        let first = try Rig()
        defer { first.scratch.remove() }
        let caller = first.attach("claude-a")
        let tab = try await first.registry.openTab(for: caller)
        first.registry.recordSessionsAtQuit()
        let quitAt = first.time.now

        let second = try Rig(scratch: first.scratch, startingAfter: 60)
        let record = try #require(second.record("claude-a"))
        #expect(record.state == .detached && record.keepUntil == quitAt.addingTimeInterval(AttachmentLedger.defaultDetachedRetention))
        let again = second.attach("claude-a", profile: nil)
        _ = try await second.registry.engineSession(for: again)
        #expect(await second.engine.restores == [[tab]])
        let note = try #require(await second.registry.takeLeadingNotices(for: again).first)
        #expect(note.contains("without their back and forward history"), "\(note)")
    }

    @Test("records past their keep time are removed at launch and bring nothing back")
    func relaunchPrunesExpired() async throws {
        let first = try Rig()
        defer { first.scratch.remove() }
        let caller = first.attach("claude-a")
        _ = try await first.registry.openTab(for: caller)
        first.registry.ledger.detach(connectionID: caller.connectionID)
        first.registry.recordSessionsAtQuit()
        #expect(try first.scratch.stored("claude-a") != nil)

        let second = try Rig(scratch: first.scratch, startingAfter: AttachmentLedger.defaultDetachedRetention + 60)
        #expect(second.record("claude-a") == nil)
        #expect(try second.scratch.stored("claude-a") == nil)
        #expect(second.registry.idleUnloadStatus().sessionsRestoredAtLaunch == nil)
    }

    @Test("a session that attaches again with another profile after a relaunch drops its old profile's tabs with the profile notice, and restores nothing")
    func relaunchProfileChangeDropsTabs() async throws {
        let first = try Rig()
        defer { first.scratch.remove() }
        let caller = first.attach("claude-a")
        _ = try await first.registry.openTab(for: caller)
        first.registry.recordSessionsAtQuit()

        let second = try Rig(scratch: first.scratch, startingAfter: 60)
        let again = second.attach("claude-a", profile: "other")
        let record = try #require(second.record("claude-a"))
        #expect(record.tabs.isEmpty && record.idleUnload == nil && !record.isStoreReleased)
        #expect(record.notices.contains { $0.hasPrefix("profile:") })
        _ = try await second.registry.engineSession(for: again)
        #expect(await second.engine.restores.isEmpty)
    }

    /// The next call's browser after a profile change must start read-only: `RecordingEngine` has no read-only switch, so the
    /// registry refuses to hand one out without it (as it does for any read-only session on such an engine), and the ledger
    /// has the switch on from the new profile's default, with the reply's notice.
    private static func expectReadOnlyRequired(_ rig: Rig, _ caller: CallerIdentity,
                                               sourceLocation: SourceLocation = #_sourceLocation) async {
        do {
            let session = try await rig.registry.engineSession(for: caller)
            Issue.record("a browser was handed out without read-only: \(session)", sourceLocation: sourceLocation)
        } catch {
            #expect("\(error)".contains("this session is read-only"), "\(error)", sourceLocation: sourceLocation)
        }
        let id = caller.claudeSessionID ?? ""
        #expect(rig.record(id)?.readOnly?.source == .profile, "the new profile's default did not apply", sourceLocation: sourceLocation)
        let notices = await rig.registry.takeNotices(for: caller)
        #expect(notices.contains(AttachmentLedger.readOnlyReappliedNotice), "\(notices)", sourceLocation: sourceLocation)
        #expect(await rig.registry.takeNotices(for: caller).isEmpty, "the notices came twice", sourceLocation: sourceLocation)
    }

    @Test("a session tier 3 left with no browser that attaches again on a profile that starts read-only: the new profile's default applies to the next browser, and the reply says so once; the old profile's saved-logins setting goes")
    func tierThreeProfileChangeAppliesReadOnly() async throws {
        let rig = try Rig(policies: WorkStartsReadOnly())
        defer { rig.scratch.remove() }
        _ = try await rig.twoTabsAtTierThree("claude-a")
        let before = try #require(rig.record("claude-a"))
        #expect(before.isStoreReleased && before.readOnlyDefaultApplied && before.readOnly == nil && before.savedLoginsOff == .profile)

        let again = rig.attach("claude-a", profile: "work")
        let switched = try #require(rig.record("claude-a"))
        #expect(switched.tabs.isEmpty && !switched.isStoreReleased && !switched.readOnlyDefaultApplied && switched.savedLoginsOff == nil)
        #expect(switched.notices.contains { $0.hasPrefix("profile:") }, "\(switched.notices)")
        await Self.expectReadOnlyRequired(rig, again)
        let storage = await rig.engine.createdOptions.last?.storage
        if case .persistent = storage {} else { Issue.record("the new browser is not on the work profile's store: \(String(describing: storage))") }
        #expect(await rig.engine.restores.isEmpty)
    }

    @Test("a session brought back by a relaunch that attaches again on a profile that starts read-only: the new profile's default applies to the next browser, and the reply says so")
    func relaunchProfileChangeAppliesReadOnly() async throws {
        let first = try Rig(policies: WorkStartsReadOnly())
        defer { first.scratch.remove() }
        let caller = first.attach("claude-a")
        _ = try await first.registry.openTab(for: caller)
        #expect(first.record("claude-a")?.readOnlyDefaultApplied == true && first.record("claude-a")?.readOnly == nil)
        first.registry.recordSessionsAtQuit()

        let second = try Rig(scratch: first.scratch, startingAfter: 60, policies: WorkStartsReadOnly())
        #expect(second.record("claude-a")?.readOnlyDefaultApplied == true, "the record on disk kept the default as applied")
        let again = second.attach("claude-a", profile: "work")
        await Self.expectReadOnlyRequired(second, again)
    }

    @Test("a session tier 3 released is recorded at tier 3 and comes back the same way after a relaunch")
    func relaunchAfterTierThree() async throws {
        let first = try Rig()
        defer { first.scratch.remove() }
        let (caller, one, two, _) = try await first.twoTabsAtTierThree("claude-a")
        first.registry.recordSessionsAtQuit()
        #expect(try first.scratch.stored("claude-a")?["tier"] as? Int == 3)

        let second = try Rig(scratch: first.scratch, startingAfter: 28_800 + 60)
        let again = second.attach("claude-a")
        _ = caller
        _ = try await second.registry.engineSession(for: again)
        #expect(await second.engine.restores == [[one, two]])
    }
}
