import Foundation
import HostShell
import MCPTools
import OffstageEngine
import RelayWire
import Synchronization
import Testing
@testable import MCPHost

/// Scratch folders for one test, under the temporary directory and removed when it ends: a state folder, a stand-in for
/// WebKit's data root, and project folders a test creates and moves. Never the person's folders or stores.
private final class CarryOverScratch {
    let base: URL
    let state: StateDirectory
    let dataRoot: URL
    let projects: URL
    let lines = CarryOverLog()
    let released = Mutex<[UUID]>([])

    init() throws {
        base = FileManager.default.temporaryDirectory.appending(path: "offstage-carry-over-\(UUID().uuidString)")
        state = StateDirectory(root: base.appending(path: "Offstage", directoryHint: .isDirectory))
        dataRoot = base.appending(path: "WebsiteDataStore", directoryHint: .isDirectory)
        projects = base.appending(path: "projects", directoryHint: .isDirectory)
        for folder in [base, dataRoot, projects] { try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true) }
        try state.prepare()
    }

    deinit { try? FileManager.default.removeItem(at: base) }

    func map() -> ProfileStoreMap {
        let state = state
        return ProfileStoreMap(file: state.root.appending(path: ProfileStoreMap.fileName)) { try state.write($0, named: ProfileStoreMap.fileName) }
    }

    var declinesFile: URL { state.root.appending(path: SavedLoginsCarryOver.declinesFileName) }

    /// A carry-over over this folder's map, declines file and data root.
    func carryOver(pathPresence: (@Sendable (String) -> SavedLoginsCarryOver.PathPresence)? = nil) -> SavedLoginsCarryOver {
        let state = state
        let lines = lines
        return SavedLoginsCarryOver(
            stores: map(), contents: StoreFolderContents(dataRoot: dataRoot), declinesFile: declinesFile,
            writeDeclines: { try state.write($0, named: SavedLoginsCarryOver.declinesFileName) },
            pathPresence: pathPresence ?? SavedLoginsCarryOver.lstatPresence,
            home: CanonicalFolder.canonical(projects.path)?.path ?? projects.path, log: { lines.record($0) })
    }

    /// A project folder, created.
    @discardableResult
    func folder(_ relative: String) throws -> URL {
        let url = projects.appending(path: relative, directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    func move(_ from: String, to: String) throws {
        let target = projects.appending(path: to, directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.moveItem(at: projects.appending(path: from), to: target)
    }

    /// The folder identity's store key, as the registry keys it.
    func storeKey(_ folder: URL) throws -> String {
        try #require(CanonicalFolder.canonical(folder.path)).key.withPrefix("folder:")
    }

    /// Gives the folder's profile a store, with a fixture cookie jar in its data folder when `withData`.
    @discardableResult
    func savedStore(for folder: URL, withData: Bool = true) throws -> UUID {
        let store = try map().storeID(for: try storeKey(folder))
        if withData { try writeCookie(in: store) }
        return store
    }

    func writeCookie(in store: UUID) throws {
        let jar = storeFolder(store).appending(path: "Cookies", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: jar, withIntermediateDirectories: true)
        try Data(Self.fixtureCookie.utf8).write(to: jar.appending(path: "Cookies.binarycookies"))
    }

    func storeFolder(_ store: UUID) -> URL { dataRoot.appending(path: store.uuidString.lowercased(), directoryHint: .isDirectory) }

    /// The fixture cookie a store's folder holds, when the identity's store is one with data.
    func cookie(of storeKey: String) -> String? {
        guard let store = map().existingStoreID(for: storeKey) else { return nil }
        let jar = storeFolder(store).appending(path: "Cookies/Cookies.binarycookies")
        return (try? Data(contentsOf: jar)).map { String(decoding: $0, as: UTF8.self) }
    }

    static let fixtureCookie = "fx_persist=signed-in; fixture cookie jar"
}

private final class CarryOverLog: Sendable {
    private let lines = Mutex<[String]>([])
    func record(_ line: String) { lines.withLock { $0.append(line) } }
    var all: [String] { lines.withLock { $0 } }
}

private final class ReleasedStores: DataStoreRecording, Sendable {
    let released = Mutex<[UUID]>([])
    func willOpen(_ store: UUID, purpose: DataStorePurpose) throws {}
    func released(_ store: UUID) throws { released.withLock { $0.append(store) } }
}

private extension String {
    func withPrefix(_ prefix: String) -> String { prefix + self }
}

/// A stand-in for `lstat` over a volume that is not there: the volume answers `answer`, anything on it is missing, and
/// every other path is asked of `lstat`.
private final class VolumePresence: Sendable {
    let volume: String
    let answer = Mutex(SavedLoginsCarryOver.PathPresence.unknown)

    init(volume: String) { self.volume = volume }

    func presence(of path: String) -> SavedLoginsCarryOver.PathPresence {
        if path.lowercased() == volume { return answer.withLock { $0 } }
        if path.lowercased().hasPrefix(volume + "/") { return .absent }
        return SavedLoginsCarryOver.lstatPresence(path)
    }
}

/// A registry over the recording engine whose ledger makes offers from the scratch folders.
private struct CarryOverRig {
    let scratch: CarryOverScratch
    let carryOver: SavedLoginsCarryOver
    let engine = RecordingEngine()
    let record = ReleasedStores()
    let registry: SessionRegistry

    init(_ scratch: CarryOverScratch, carryOver: SavedLoginsCarryOver? = nil) {
        self.scratch = scratch
        let carryOver = carryOver ?? scratch.carryOver()
        self.carryOver = carryOver
        registry = SessionRegistry(
            engine: engine, ledger: AttachmentLedger(carryOver: carryOver),
            storage: ProfileStorage(stores: scratch.map(), record: record, log: { _ in }))
    }

    @discardableResult
    func attach(_ id: String, in folder: URL, profile: String? = nil, testEphemeral: String? = nil) -> CallerIdentity {
        let hello = HelperHello(claudeSessionID: id, claudeProjectDirectory: folder.path, currentDirectory: folder.path,
                                parentProcessID: 4000, helperProcessID: 5000, profileFlag: profile, testEphemeral: testEphemeral)
        let attachment = registry.ledger.attach(hello)
        return CallerIdentity(claudeSessionID: id, projectDirectory: folder.path, connectionID: attachment.connectionID)
    }

    func offer(_ id: String) -> SavedLoginsOffer? { registry.savedLoginsOffer(ofClaudeSession: id) }

    func status(_ id: String) async -> SessionStatus? {
        await StatusReporter(ledger: registry.ledger, registry: nil, commands: nil).report(includeWindows: false)
            .sessions.first { $0.claudeSessionId == id }
    }

    func statusJSON() async throws -> String {
        let report = await StatusReporter(ledger: registry.ledger, registry: nil, commands: nil).report(includeWindows: false)
        return String(decoding: try JSONEncoder().encode(report), as: UTF8.self)
    }

    func createdStores() async -> [UUID?] {
        await engine.createdOptions.map { if case .persistent(let store) = $0.storage { store } else { nil } }
    }
}

@Suite("Saved logins: the offer to carry a moved folder's logins over (ofs-bkw)")
struct SavedLoginsCarryOverTests {
    @Test("a folder moved on disk: its first session is offered the old folder's logins, in the pending offers, the facts and status")
    func movedFolderIsOffered() async throws {
        let scratch = try CarryOverScratch()
        let old = try scratch.folder("old/site")
        let oldKey = try scratch.storeKey(old)
        try scratch.savedStore(for: old)
        try scratch.move("old/site", to: "new/site")
        let rig = CarryOverRig(scratch)
        let moved = scratch.projects.appending(path: "new/site")
        rig.attach("claude-moved", in: moved)

        let offer = try #require(rig.offer("claude-moved"))
        #expect(offer.storeKey == (try scratch.storeKey(moved)))
        #expect(offer.candidates.count == 1)
        let candidate = try #require(offer.candidates.first)
        #expect(candidate.folderName == "site")
        #expect(candidate.profile == FolderProfileName.name(forKey: String(oldKey.dropFirst("folder:".count))))
        #expect(candidate.location.hasPrefix("~/") && candidate.location.hasSuffix("/old/site"), "home is shown as ~: \(candidate.location)")
        #expect(offer.location?.hasPrefix("~/") == true && offer.location?.hasSuffix("/new/site") == true,
                "the new folder, which titles its row in Settings (ofs-l9d, ofs-507): \(offer.location ?? "")")
        #expect(rig.scratch.lines.all.count == 1 && !rig.scratch.lines.all[0].contains("/"),
                "one log line, with profile names only: \(rig.scratch.lines.all)")

        // Every pending offer, as the notification and Settings read them (ofs-507); the facts and status --json.
        #expect(rig.registry.savedLoginsOffers() == [offer])
        let summary = try #require(MCPHostService.summaries(
            of: rig.registry.ledger.snapshot().sessions, calls: [:], offers: rig.carryOver.offers()).first)
        #expect(summary.savedLoginsOffer == offer)
        let status = await rig.status("claude-moved")
        #expect(status?.savedLoginsOffers == [SavedLoginsOfferStatus(folder: "site", profile: candidate.profile)])
        let json = try await rig.statusJSON()
        #expect(json.contains("\"saved_logins_offers\""))
        #expect(!json.contains("old/site") && !json.contains("old\\/site"), "status names no path beyond the last component")
    }

    @Test("Carry Over remaps the old store to the new identity: the fixture cookie is reachable from it, the old identity maps to nothing")
    func carryOverKeepsTheCookie() async throws {
        let scratch = try CarryOverScratch()
        let old = try scratch.folder("old/site")
        let oldKey = try scratch.storeKey(old)
        let store = try scratch.savedStore(for: old)
        try scratch.move("old/site", to: "new/site")
        let rig = CarryOverRig(scratch)
        let moved = scratch.projects.appending(path: "new/site")
        let newKey = try scratch.storeKey(moved)
        let caller = rig.attach("claude-moved", in: moved)
        let candidate = try #require(rig.offer("claude-moved")?.candidates.first)

        let outcome = await rig.registry.answerSavedLoginsOffer(.carryOver, storeKey: newKey, candidate: candidate.profile)
        #expect(outcome == SavedLoginsOfferOutcome(kind: .carried, closedBrowsers: 0))
        #expect(scratch.map().existingStoreID(for: newKey) == store, "the new identity maps to the old store")
        #expect(scratch.map().existingStoreID(for: oldKey) == nil, "the old identity no longer maps to it")
        #expect(scratch.map().entries().count == 1)
        #expect(scratch.cookie(of: newKey) == CarryOverScratch.fixtureCookie, "the fixture cookie is reachable from the new identity")
        #expect(rig.offer("claude-moved") == nil, "the offer is answered")
        #expect(await rig.status("claude-moved")?.savedLoginsOffers == nil)

        // The session's browser opens on the carried store; nothing was copied.
        _ = try await rig.registry.engineSession(for: caller)
        #expect(await rig.createdStores() == [store])
        #expect(rig.record.released.withLock { $0 }.isEmpty, "no store was replaced")

        // A later session in the folder is not offered anything again.
        rig.attach("claude-later", in: moved)
        #expect(rig.offer("claude-later") == nil)
    }

    @Test("Not Now keeps the new profile signed out (a fresh store), keeps the old entry, and is never offered again for that pair")
    func notNowLeavesItFresh() async throws {
        let scratch = try CarryOverScratch()
        let old = try scratch.folder("old/site")
        let oldKey = try scratch.storeKey(old)
        let store = try scratch.savedStore(for: old)
        try scratch.move("old/site", to: "new/site")
        let rig = CarryOverRig(scratch)
        let moved = scratch.projects.appending(path: "new/site")
        let newKey = try scratch.storeKey(moved)
        let caller = rig.attach("claude-moved", in: moved)
        let candidate = try #require(rig.offer("claude-moved")?.candidates.first)

        let outcome = await rig.registry.answerSavedLoginsOffer(.notNow, storeKey: newKey, candidate: candidate.profile)
        #expect(outcome == SavedLoginsOfferOutcome(kind: .declined))
        #expect(rig.offer("claude-moved") == nil)
        #expect(scratch.map().existingStoreID(for: oldKey) == store, "the old folder's entry is left alone")
        _ = try await rig.registry.engineSession(for: caller)
        let fresh = try #require(await rig.createdStores().first ?? nil)
        #expect(fresh != store, "the new profile's browser is on a new, empty store")
        #expect(scratch.cookie(of: newKey) == nil, "the new identity's store has no fixture cookie")

        // The declines file: 0600, one digest, no path.
        let text = try String(contentsOf: scratch.declinesFile, encoding: .utf8)
        #expect(!text.contains("site") && !text.contains("/"), "the declines file holds digests only: \(text)")
        let mode = try FileManager.default.attributesOfItem(atPath: scratch.declinesFile.path)[.posixPermissions] as? Int
        #expect(mode == 0o600)

        // A relaunch (a new carry-over over the same state folder) never offers that pair again, even with the new
        // profile's store still empty (the recording engine writes no store folder).
        #expect(!FileManager.default.fileExists(atPath: scratch.storeFolder(fresh).path))
        let relaunched = CarryOverRig(scratch, carryOver: scratch.carryOver())
        relaunched.attach("claude-relaunched", in: moved)
        #expect(relaunched.offer("claude-relaunched") == nil)
    }

    @Test("no offer while the old folder's path still exists, for a different name, or for a store with no data")
    func noFalseMatches() async throws {
        let scratch = try CarryOverScratch()
        let stays = try scratch.folder("a/site")
        try scratch.savedStore(for: stays)
        let renamed = try scratch.folder("b/other")
        try scratch.savedStore(for: renamed)
        let empty = try scratch.folder("c/site")
        let emptyStore = try scratch.savedStore(for: empty, withData: false)
        // An empty file in the store's folder is no data either.
        try FileManager.default.createDirectory(at: scratch.storeFolder(emptyStore), withIntermediateDirectories: true)
        try Data().write(to: scratch.storeFolder(emptyStore).appending(path: "observations.db"))
        try FileManager.default.removeItem(at: renamed)
        try FileManager.default.removeItem(at: empty)
        let rig = CarryOverRig(scratch)
        rig.attach("claude-new", in: try scratch.folder("d/site"))
        #expect(rig.offer("claude-new") == nil, "a/site exists, b/other has another name, c/site's store holds nothing")
        #expect(rig.scratch.lines.all.isEmpty)
    }

    @Test("several candidates are all listed, in order; declining one leaves the other; carrying one takes the offer away")
    func severalCandidates() async throws {
        let scratch = try CarryOverScratch()
        let first = try scratch.folder("a/site")
        let second = try scratch.folder("b/Site")
        let firstStore = try scratch.savedStore(for: first)
        let secondStore = try scratch.savedStore(for: second)
        try FileManager.default.removeItem(at: first)
        try FileManager.default.removeItem(at: second)
        let rig = CarryOverRig(scratch)
        let moved = try scratch.folder("c/site")
        let newKey = try scratch.storeKey(moved)
        rig.attach("claude-new", in: moved)

        let offer = try #require(rig.offer("claude-new"))
        #expect(offer.candidates.map(\.location).map { String($0.suffix(6)) } == ["a/site", "b/site"], "ordered by location")
        #expect(Set(offer.candidates.map(\.store)) == [firstStore, secondStore])
        let status = await rig.status("claude-new")
        #expect(status?.savedLoginsOffers?.map(\.folder) == ["site", "site"])
        #expect(Set(status?.savedLoginsOffers?.map(\.profile) ?? []) == Set(offer.candidates.map(\.profile)))

        #expect(await rig.registry.answerSavedLoginsOffer(.notNow, storeKey: newKey, candidate: offer.candidates[0].profile).kind == .declined)
        #expect(rig.offer("claude-new")?.candidates.map(\.store) == [offer.candidates[1].store], "the other candidate stays")
        #expect(await rig.registry.answerSavedLoginsOffer(.carryOver, storeKey: newKey, candidate: offer.candidates[1].profile).kind == .carried)
        #expect(rig.offer("claude-new") == nil)
        #expect(scratch.map().existingStoreID(for: newKey) == offer.candidates[1].store)
        #expect(scratch.map().existingStoreID(for: offer.candidates[0].storeKey) == offer.candidates[0].store,
                "the declined folder keeps its entry")
    }

    @Test("no offer for a test session, a named profile, a profile with saved data of its own, or a folder on a volume that is not mounted")
    func noOfferCases() async throws {
        let scratch = try CarryOverScratch()
        let old = try scratch.folder("old/site")
        try scratch.savedStore(for: old)
        try FileManager.default.removeItem(at: old)
        let rig = CarryOverRig(scratch)
        let here = try scratch.folder("new/site")
        rig.attach("e2e-test", in: here, testEphemeral: "1")
        #expect(rig.offer("e2e-test") == nil, "a test session makes no offer")
        rig.attach("claude-named", in: here, profile: "site")
        #expect(rig.offer("claude-named") == nil, "a named profile has no folder to have moved")

        let owned = try scratch.folder("owned/site")
        try scratch.savedStore(for: owned)
        rig.attach("claude-owned", in: owned)
        #expect(rig.offer("claude-owned") == nil, "a folder whose profile has saved data of its own is not offered another's")

        // A key under a volume that is not mounted: its folder is not gone, its disk is.
        let volumeKey = "folder:/volumes/offstage-absent-\(UUID().uuidString.lowercased())/site"
        let volumeStore = try scratch.map().storeID(for: volumeKey)
        try scratch.writeCookie(in: volumeStore)
        let other = CarryOverRig(scratch)
        other.attach("claude-volume", in: try scratch.folder("elsewhere/site"))
        let offered = other.offer("claude-volume")?.candidates.map(\.store) ?? []
        #expect(!offered.contains(volumeStore), "a folder on an unmounted volume is not a moved one")
    }

    @Test("the agent hears once, per session, that an offer waits in Offstage's Settings, with no folder or path; a test session hears nothing")
    func agentNotice() async throws {
        let scratch = try CarryOverScratch()
        let old = try scratch.folder("old/site")
        try scratch.savedStore(for: old)
        try scratch.move("old/site", to: "new/site")
        let rig = CarryOverRig(scratch)
        let moved = scratch.projects.appending(path: "new/site")
        let first = rig.attach("claude-a", in: moved)
        let second = rig.attach("claude-b", in: moved)
        let test = rig.attach("e2e-c", in: moved, testEphemeral: "1")

        // The first reply also carries the sharing notice (the two sessions share the profile).
        let notices = await rig.registry.takeNotices(for: first)
        #expect(notices.filter { $0 == SessionRegistry.savedLoginsOfferNotice }.count == 1, "\(notices)")
        #expect(await rig.registry.takeNotices(for: first).isEmpty, "said once")
        #expect(await rig.registry.takeNotices(for: second).contains(SessionRegistry.savedLoginsOfferNotice), "each session once")
        #expect(!(await rig.registry.takeNotices(for: test)).contains(SessionRegistry.savedLoginsOfferNotice))
        let notice = SessionRegistry.savedLoginsOfferNotice
        #expect(!notice.contains("site") && !notice.contains("/"), "no folder name or path: \(notice)")
        #expect(notice.contains("Offstage's Settings") && !notice.contains("menu"), "\(notice)")
    }

    @Test("Carry Over closes a browser already open on the new profile's empty store; the next opens on the carried one")
    func carryOverClosesOpenBrowsers() async throws {
        let scratch = try CarryOverScratch()
        let old = try scratch.folder("old/site")
        let store = try scratch.savedStore(for: old)
        try scratch.move("old/site", to: "new/site")
        let rig = CarryOverRig(scratch)
        let moved = scratch.projects.appending(path: "new/site")
        let newKey = try scratch.storeKey(moved)
        let caller = rig.attach("claude-moved", in: moved)
        let testCaller = rig.attach("e2e-moved", in: moved, testEphemeral: "1")
        let browser = try await rig.registry.engineSession(for: caller)
        _ = try await rig.registry.engineSession(for: testCaller)
        let made = try #require(scratch.map().existingStoreID(for: newKey), "the first browser made an empty store")
        _ = await rig.registry.takeNotices(for: caller)
        let candidate = try #require(rig.offer("claude-moved")?.candidates.first)

        let outcome = await rig.registry.answerSavedLoginsOffer(.carryOver, storeKey: newKey, candidate: candidate.profile)
        #expect(outcome == SavedLoginsOfferOutcome(kind: .carried, closedBrowsers: 1), "the test session's non-persistent browser stays")
        #expect(rig.registry.ledger.record(for: "claude-moved")?.engineSessionID == nil)
        #expect(await rig.engine.unloaded.contains(browser), "the old browser was unloaded")
        #expect(rig.record.released.withLock { $0 } == [made], "the empty store the first browser made is marked released")
        let notices = await rig.registry.takeNotices(for: caller)
        #expect(notices.contains(AttachmentLedger.SessionRecord.carryOverNotice(tabCount: 0)), "\(notices)")
        _ = try await rig.registry.engineSession(for: caller)
        #expect(await rig.createdStores().last == store, "the next browser opens on the carried store")
    }

    @Test("an answer after the old folder came back withdraws the candidate and changes nothing")
    func folderBackWithdraws() async throws {
        let scratch = try CarryOverScratch()
        let old = try scratch.folder("old/site")
        let oldKey = try scratch.storeKey(old)
        let store = try scratch.savedStore(for: old)
        try FileManager.default.removeItem(at: old)
        let rig = CarryOverRig(scratch)
        let moved = try scratch.folder("new/site")
        let newKey = try scratch.storeKey(moved)
        rig.attach("claude-moved", in: moved)
        let candidate = try #require(rig.offer("claude-moved")?.candidates.first)
        try scratch.folder("old/site")

        let outcome = await rig.registry.answerSavedLoginsOffer(.carryOver, storeKey: newKey, candidate: candidate.profile)
        #expect(outcome.kind == .gone)
        #expect(rig.offer("claude-moved") == nil)
        #expect(scratch.map().existingStoreID(for: oldKey) == store && scratch.map().existingStoreID(for: newKey) == nil)
        let unknown = await rig.registry.answerSavedLoginsOffer(.notNow, storeKey: newKey, candidate: candidate.profile)
        #expect(unknown.kind == .gone)
    }

    @Test("lstat's answers: only ENOENT and ENOTDIR mean nothing is there; a path behind a folder that cannot be searched cannot be told")
    func lstatPresenceAnswers() throws {
        #expect(SavedLoginsCarryOver.presence(afterLstatFailure: ENOENT) == .absent)
        #expect(SavedLoginsCarryOver.presence(afterLstatFailure: ENOTDIR) == .absent)
        for code in [EACCES, EPERM, EIO, ELOOP, ENAMETOOLONG] {
            #expect(SavedLoginsCarryOver.presence(afterLstatFailure: code) == .unknown, "errno \(code)")
        }

        let scratch = try CarryOverScratch()
        let here = try scratch.folder("here/site")
        #expect(SavedLoginsCarryOver.lstatPresence(here.path) == .present)
        #expect(SavedLoginsCarryOver.lstatPresence(scratch.projects.appending(path: "missing/site").path) == .absent)
        let file = scratch.projects.appending(path: "file")
        try Data("x".utf8).write(to: file)
        #expect(SavedLoginsCarryOver.lstatPresence(file.appending(path: "site").path) == .absent, "ENOTDIR: a file on the way")

        let locked = try scratch.folder("locked")
        try scratch.folder("locked/site")
        #expect(chmod(locked.path, 0) == 0)
        defer { chmod(locked.path, 0o755); _ = scratch }
        try #require(getuid() != 0, "root searches any folder")
        #expect(SavedLoginsCarryOver.lstatPresence(locked.appending(path: "site").path) == .unknown, "EACCES")
    }

    @Test("an old folder that cannot be examined is not gone: no offer, and Carry Over after it became so withdraws the candidate")
    func unexaminableFolderIsNotGone() async throws {
        try #require(getuid() != 0, "root searches any folder")
        let scratch = try CarryOverScratch()
        let parent = try scratch.folder("locked")
        let old = try scratch.folder("locked/site")
        let oldKey = try scratch.storeKey(old)
        let store = try scratch.savedStore(for: old)
        try FileManager.default.removeItem(at: old)
        // The old path is gone, but its parent cannot be searched, so lstat fails with EACCES, not ENOENT.
        #expect(chmod(parent.path, 0) == 0)
        defer { chmod(parent.path, 0o755); _ = scratch }
        let rig = CarryOverRig(scratch)
        let moved = try scratch.folder("new/site")
        let newKey = try scratch.storeKey(moved)
        rig.attach("claude-a", in: moved)
        #expect(rig.offer("claude-a") == nil, "a folder that cannot be examined may still be there")
        #expect(rig.scratch.lines.all.isEmpty)

        // Searchable again, the path reads as gone and the next session is offered it.
        #expect(chmod(parent.path, 0o755) == 0)
        rig.attach("claude-b", in: moved)
        let candidate = try #require(rig.offer("claude-b")?.candidates.first)

        // Unsearchable before the answer: the re-check at Carry Over withdraws the candidate and changes nothing.
        #expect(chmod(parent.path, 0) == 0)
        let outcome = await rig.registry.answerSavedLoginsOffer(.carryOver, storeKey: newKey, candidate: candidate.profile)
        #expect(outcome.kind == .gone)
        #expect(rig.offer("claude-b") == nil)
        #expect(scratch.map().existingStoreID(for: oldKey) == store && scratch.map().existingStoreID(for: newKey) == nil)
    }

    @Test("a volume that cannot be examined is not a mounted one: a folder on it is not offered")
    func unexaminableVolumeIsNotMounted() async throws {
        let scratch = try CarryOverScratch()
        let volume = "/volumes/offstage-fixture-\(UUID().uuidString.lowercased())"
        let volumeStore = try scratch.map().storeID(for: "folder:\(volume)/site")
        try scratch.writeCookie(in: volumeStore)
        let answers = VolumePresence(volume: volume)
        let rig = CarryOverRig(scratch, carryOver: scratch.carryOver(pathPresence: { answers.presence(of: $0) }))
        let moved = try scratch.folder("new/site")
        rig.attach("claude-a", in: moved)
        #expect(rig.offer("claude-a") == nil, "the folder is missing, but its volume cannot be told to be there")

        answers.answer.withLock { $0 = .present }
        rig.attach("claude-b", in: moved)
        #expect(rig.offer("claude-b")?.candidates.map(\.store) == [volumeStore], "on a volume that is there, it is offered")
    }

    @Test("a declines file that cannot be used is never written over; the decline holds until the app quits")
    func unusableDeclinesFile() async throws {
        let scratch = try CarryOverScratch()
        let old = try scratch.folder("old/site")
        try scratch.savedStore(for: old)
        try FileManager.default.removeItem(at: old)
        try scratch.state.write(Data("not json".utf8), named: SavedLoginsCarryOver.declinesFileName)
        let rig = CarryOverRig(scratch)
        let moved = try scratch.folder("new/site")
        let newKey = try scratch.storeKey(moved)
        rig.attach("claude-a", in: moved)
        let candidate = try #require(rig.offer("claude-a")?.candidates.first)

        let outcome = await rig.registry.answerSavedLoginsOffer(.notNow, storeKey: newKey, candidate: candidate.profile)
        #expect(outcome.kind == .declined)
        #expect(outcome.reason?.contains("cannot be used") == true && outcome.reason?.contains("/") == false, "\(outcome)")
        #expect(try String(contentsOf: scratch.declinesFile, encoding: .utf8) == "not json", "left byte for byte")
        rig.attach("claude-b", in: moved)
        #expect(rig.offer("claude-b") == nil, "this run remembers the decline")
    }

    @Test("a store folder reached through a link, or one that is a file, holds nothing")
    func storeContentsFollowNoLinks() throws {
        let scratch = try CarryOverScratch()
        let contents = StoreFolderContents(dataRoot: scratch.dataRoot)
        let linked = UUID()
        let outside = scratch.base.appending(path: "outside", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: outside, withIntermediateDirectories: true)
        try Data("data".utf8).write(to: outside.appending(path: "Cookies.binarycookies"))
        try FileManager.default.createSymbolicLink(at: scratch.storeFolder(linked), withDestinationURL: outside)
        #expect(!contents.holdsData(linked))
        let file = UUID()
        try Data("data".utf8).write(to: scratch.storeFolder(file))
        #expect(!contents.holdsData(file))
        let real = UUID()
        try scratch.writeCookie(in: real)
        #expect(contents.holdsData(real))
        #expect(!StoreFolderContents(dataRoot: nil).holdsData(real), "no root: nothing holds data")
    }
}
