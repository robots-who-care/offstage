import Darwin
import Foundation
import OffstageIdentity
import Synchronization
import Testing
@testable import HostShell

/// A scratch home, state folder and pair of store roots under the temporary directory, removed when the test ends. Every
/// sweep in these tests runs on these roots, passed in: never the person's WebKit or state folders.
private final class SweepScratch {
    let base: URL
    let state: StateDirectory
    let roots: StoreSweep.Roots
    /// Outside every root: a link may point here, and nothing here may change.
    let outside: URL
    /// About when the files were made: their modification and status-change times, which a test cannot move back. The
    /// sweeps' clocks are set relative to it instead.
    let made = Date()

    init() throws {
        base = FileManager.default.temporaryDirectory.appending(path: "offstage-sweep-\(UUID().uuidString)", directoryHint: .isDirectory)
        let home = base.appending(path: "home", directoryHint: .isDirectory)
        state = StateDirectory(root: base.appending(path: "state/Offstage", directoryHint: .isDirectory))
        try FileManager.default.createDirectory(at: state.root.deletingLastPathComponent(), withIntermediateDirectories: true)
        try state.prepare()
        roots = try #require(StoreSweep.Roots.app(home: home, bundleIdentifier: OffstageIdentity.bundleIdentifier))
        outside = base.appending(path: "outside", directoryHint: .isDirectory)
        for folder in [roots.data, roots.caches, outside] {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        }
        try Data("not a store".utf8).write(to: outside.appending(path: "keep.txt"))
    }

    deinit { try? FileManager.default.removeItem(at: base) }

    /// A store folder as WebKit names one, with a cookie file of `bytes` bytes, and its caches folder when asked.
    @discardableResult
    func makeStore(_ id: UUID = UUID(), bytes: Int = 100, caches: Bool = false) throws -> UUID {
        let folder = roots.data.appending(path: id.uuidString.lowercased(), directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: folder.appending(path: "Cookies"), withIntermediateDirectories: true)
        try Data(repeating: 0x2A, count: bytes).write(to: folder.appending(path: "Cookies/Cookies.binarycookies"))
        if caches {
            let cache = roots.caches.appending(path: id.uuidString.lowercased(), directoryHint: .isDirectory)
            try FileManager.default.createDirectory(at: cache, withIntermediateDirectories: true)
            try Data("cache".utf8).write(to: cache.appending(path: "entry"))
        }
        return id
    }

    func dataFolder(_ id: UUID) -> URL { roots.data.appending(path: id.uuidString.lowercased(), directoryHint: .isDirectory) }
    func cacheFolder(_ id: UUID) -> URL { roots.caches.appending(path: id.uuidString.lowercased(), directoryHint: .isDirectory) }
    func exists(_ url: URL) -> Bool { FileManager.default.fileExists(atPath: url.path) }

    /// A record over the state folder's file whose clock reads `now`: a new instance stands for a new launch, with no
    /// store in use.
    func record(at now: Date) -> DataStoreRecord {
        DataStoreRecord(stateDirectory: state, now: { now })
    }

    /// Records stores as opened `daysAgo` before the files were made, through a record of an earlier launch.
    func recordOpened(_ stores: [UUID], purpose: DataStoreRecord.Purpose = .dev, daysAgo: Double = 3) throws {
        let earlier = record(at: made.addingTimeInterval(-daysAgo * 86_400))
        for store in stores { try earlier.willOpen(store, purpose: purpose) }
    }

    /// The holding folder's entries.
    var held: [String] { ((try? FileManager.default.contentsOfDirectory(atPath: state.storeHoldingRoot.path)) ?? []).sorted() }

    /// One sweep at `daysAfter` days after the files were made, with the lines it logged.
    func sweep(daysAfter: Double, record: DataStoreRecord? = nil, profileStores: @escaping @Sendable () throws -> Set<UUID> = { [] },
               roots: StoreSweep.Roots? = nil, limits: StoreSweep.Limits = .standard) -> (StoreSweep.Report, [String]) {
        let now = made.addingTimeInterval(daysAfter * 86_400)
        let lines = Mutex<[String]>([])
        let sweep = StoreSweep(roots: roots ?? self.roots, state: state, record: record ?? self.record(at: now), profileStores: profileStores,
                               limits: limits, now: { now }, log: { line in lines.withLock { $0.append(line) } })
        let report = sweep.run()
        return (report, lines.withLock { $0 })
    }
}

@Suite("Store sweep (ofs-5mq.3)")
struct StoreSweepTests {
    @Test("an orphan is moved with its caches into the holding folder, logged by name and size, then deleted after 7 days")
    func orphanMovedThenPurged() throws {
        let scratch = try SweepScratch()
        let id = try scratch.makeStore(bytes: 2048, caches: true)
        try scratch.recordOpened([id])

        let (moved, lines) = scratch.sweep(daysAfter: 2)

        let name = id.uuidString.lowercased()
        #expect(moved.moved.map(\.name) == [name] && moved.moved.first?.bytes == 2053 && moved.moved.first?.files == 2, "\(moved)")
        #expect(!scratch.exists(scratch.dataFolder(id)) && !scratch.exists(scratch.cacheFolder(id)))
        let holding = try #require(scratch.held.first)
        #expect(scratch.held.count == 1 && holding.hasPrefix(name + "-"))
        let folder = scratch.state.storeHoldingRoot.appending(path: holding)
        #expect(scratch.exists(folder.appending(path: "data/Cookies/Cookies.binarycookies")))
        #expect(scratch.exists(folder.appending(path: "caches/entry")))
        let note = try #require(try JSONSerialization.jsonObject(with: Data(contentsOf: folder.appending(path: "held.json"))) as? [String: Any])
        #expect(note["store"] as? String == name && note["bytes"] as? Int == 2053)
        #expect((note["from"] as? [String: String])?["data"] == scratch.dataFolder(id).path, "held.json says where to move it back")
        #expect(try FileManager.default.attributesOfItem(atPath: folder.appending(path: "held.json").path)[.posixPermissions] as? Int == 0o600)
        #expect(lines.contains { $0.hasPrefix("store sweep: moved orphaned store \(name) (2.0 KB, 2 files, unchanged for 2 days)") }, "\(lines)")
        #expect(try scratch.record(at: Date()).entries()[id]?.held != nil, "the record says it is held")

        let (kept, _) = scratch.sweep(daysAfter: 2 + 6.9)
        #expect(kept.purged.isEmpty && kept.stillHeld == 1)
        #expect(scratch.held.count == 1)

        let (purged, purgeLines) = scratch.sweep(daysAfter: 2 + 7.1)
        #expect(purged.purged.map(\.name) == [name] && purged.stillHeld == 0)
        #expect(scratch.held.isEmpty)
        #expect(purgeLines.contains { $0.hasPrefix("store sweep: deleted store \(name) (2.0 KB, 2 files), held since") }, "\(purgeLines)")
        #expect(try scratch.record(at: Date()).entries()[id] == nil, "the record forgot it with its holding copy")
    }

    @Test("a profile's store, an unreleased profile store, a recent store, unrecognized entries and a store in use are left alone")
    func leftAlone() throws {
        let scratch = try SweepScratch()
        let named = try scratch.makeStore()
        let unreleased = try scratch.makeStore()
        let released = try scratch.makeStore()
        let inUse = try scratch.makeStore()
        let unrecorded = try scratch.makeStore()
        try scratch.recordOpened([named, unreleased, released], purpose: .profile)
        try scratch.recordOpened([inUse])
        try scratch.record(at: scratch.made.addingTimeInterval(-3 * 86_400)).released(released)
        // Unrecognized: a folder of another name, an identifier in capitals (not WebKit's naming), a file, and a link named
        // as a store that points outside the roots.
        let manager = FileManager.default
        let upper = UUID().uuidString
        try manager.createDirectory(at: scratch.roots.data.appending(path: "Default"), withIntermediateDirectories: true)
        try manager.createDirectory(at: scratch.roots.data.appending(path: upper), withIntermediateDirectories: true)
        try Data("x".utf8).write(to: scratch.roots.data.appending(path: "notes.txt"))
        let linkName = UUID().uuidString.lowercased()
        try manager.createSymbolicLink(at: scratch.roots.data.appending(path: linkName), withDestinationURL: scratch.outside)
        try scratch.recordOpened([UUID(uuidString: linkName)!])

        // This launch has opened one store: it is in use.
        let now = scratch.made.addingTimeInterval(2 * 86_400)
        let record = scratch.record(at: now)
        try record.willOpen(inUse, purpose: .dev)
        let (report, lines) = scratch.sweep(daysAfter: 2, record: record, profileStores: { [named] })

        #expect(report.moved.map(\.name) == [released.uuidString.lowercased()], "only the released profile store moves: \(report)")
        for kept in [named, unreleased, inUse, unrecorded] { #expect(scratch.exists(scratch.dataFolder(kept)), "\(kept)") }
        #expect(report.profileStores == 1 && report.unreleasedProfileStores == 1 && report.inUse == 1)
        #expect(Set(report.unrecognized) == Set(["Default", upper, "notes.txt", linkName, unrecorded.uuidString.lowercased()]), "\(report.unrecognized)")
        #expect(manager.fileExists(atPath: scratch.outside.appending(path: "keep.txt").path), "the link was never followed")
        #expect((try? manager.destinationOfSymbolicLink(atPath: scratch.roots.data.appending(path: linkName).path)) != nil, "the link is still there")
        #expect(lines.contains { $0.contains("left alone 5 entries Offstage did not record making") && $0.contains("\"Default\"") }, "\(lines)")
        #expect(!lines.joined().contains(named.uuidString.lowercased()), "a profile's store is counted, never named")
    }

    @Test("a store changed in the last day is left alone, and moved once a day has passed")
    func recentStore() throws {
        let scratch = try SweepScratch()
        let id = try scratch.makeStore()
        try scratch.recordOpened([id])

        let (early, _) = scratch.sweep(daysAfter: 0.5)
        #expect(early.moved.isEmpty && early.recent == 1)
        #expect(scratch.exists(scratch.dataFolder(id)))

        // Opened recently by the record's account, though its files are old: still left alone.
        let reopened = try scratch.makeStore()
        try scratch.record(at: scratch.made.addingTimeInterval(1.5 * 86_400)).willOpen(reopened, purpose: .dev)
        let (later, _) = scratch.sweep(daysAfter: 2)
        #expect(later.moved.map(\.name) == [id.uuidString.lowercased()] && later.recent == 1)
        #expect(scratch.exists(scratch.dataFolder(reopened)))
    }

    @Test("at most 10 stores move in one launch; the rest are logged and move at the next")
    func cap() throws {
        let scratch = try SweepScratch()
        let stores = try (0..<12).map { _ in try scratch.makeStore() }
        try scratch.recordOpened(stores)

        let (first, lines) = scratch.sweep(daysAfter: 2)
        #expect(first.moved.count == 10 && first.deferred.count == 2)
        #expect(scratch.held.count == 10)
        #expect(lines.contains { $0.hasPrefix("store sweep: 2 more orphaned stores wait for a later launch (at most 10 are moved per launch)") })
        for name in first.deferred { #expect(scratch.exists(scratch.roots.data.appending(path: name))) }

        let (second, _) = scratch.sweep(daysAfter: 2.1)
        #expect(Set(second.moved.map(\.name)) == Set(first.deferred) && second.deferred.isEmpty)
        #expect(scratch.held.count == 12)
    }

    @Test("while profile-stores.json or the record cannot be used nothing moves, and what was held still ages out")
    func unusableSourcesMoveNothing() throws {
        struct Unusable: Error, CustomStringConvertible { var description: String { "it is not a JSON object" } }
        let scratch = try SweepScratch()
        let early = try scratch.makeStore()
        try scratch.recordOpened([early])
        #expect(scratch.sweep(daysAfter: 2).0.moved.count == 1)
        let id = try scratch.makeStore()
        try scratch.recordOpened([id])

        let (noMap, lines) = scratch.sweep(daysAfter: 10, profileStores: { throw Unusable() })
        #expect(noMap.moved.isEmpty && noMap.skipped == "profile-stores.json cannot be used (it is not a JSON object)")
        #expect(noMap.purged.count == 1, "the held store from before still went")
        #expect(scratch.exists(scratch.dataFolder(id)))
        #expect(lines.contains("store sweep: moved nothing: profile-stores.json cannot be used (it is not a JSON object)"))

        try scratch.state.write(Data("not json".utf8), named: DataStoreRecord.fileName)
        let (noRecord, _) = scratch.sweep(daysAfter: 10)
        #expect(noRecord.moved.isEmpty && noRecord.skipped == "data-stores.json cannot be used: it is not a JSON object")
        #expect(scratch.exists(scratch.dataFolder(id)))
        #expect(try Data(contentsOf: scratch.state.root.appending(path: DataStoreRecord.fileName)) == Data("not json".utf8), "never written over")
    }

    @Test("roots that are not plain WebsiteDataStore folders, and another copy's sweep, stop the sweep")
    func rootsAndLock() throws {
        let scratch = try SweepScratch()
        let id = try scratch.makeStore()
        try scratch.recordOpened([id])

        let wrongName = StoreSweep.Roots(data: scratch.outside, caches: scratch.roots.caches)
        #expect(scratch.sweep(daysAfter: 2, roots: wrongName).0.skipped == "a store root is not a WebsiteDataStore folder")
        #expect(scratch.exists(scratch.outside.appending(path: "keep.txt")))

        let linked = scratch.base.appending(path: "linked/WebsiteDataStore")
        try FileManager.default.createDirectory(at: linked.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: linked, withDestinationURL: scratch.roots.data)
        let viaLink = StoreSweep.Roots(data: linked, caches: scratch.roots.caches)
        #expect(scratch.sweep(daysAfter: 2, roots: viaLink).0.skipped == "a store root is not a plain folder")

        let inState = StoreSweep.Roots(data: scratch.state.root.appending(path: "WebsiteDataStore"), caches: scratch.roots.caches)
        #expect(scratch.sweep(daysAfter: 2, roots: inState).0.skipped == "a store root is inside the state folder")

        let lock = open(scratch.state.root.appending(path: StateDirectory.storeSweepLockName).path, O_RDWR | O_CREAT, 0o600)
        #expect(lock >= 0 && flock(lock, LOCK_EX | LOCK_NB) == 0)
        #expect(scratch.sweep(daysAfter: 2).0.skipped == "another copy of Offstage is sweeping")
        close(lock)
        #expect(scratch.exists(scratch.dataFolder(id)), "nothing moved while any of these held")
        #expect(scratch.sweep(daysAfter: 2).0.moved.count == 1)
    }

    @Test("a store the sweep moved that someone moved back is left alone")
    func movedBack() throws {
        let scratch = try SweepScratch()
        let id = try scratch.makeStore()
        try scratch.recordOpened([id])
        _ = scratch.sweep(daysAfter: 2)
        let holding = try #require(scratch.held.first)
        try FileManager.default.moveItem(at: scratch.state.storeHoldingRoot.appending(path: "\(holding)/data"), to: scratch.dataFolder(id))

        let (report, _) = scratch.sweep(daysAfter: 5)
        #expect(report.moved.isEmpty && report.movedBackBefore == 1)
        #expect(scratch.exists(scratch.dataFolder(id)))
    }

    @Test("records of stores long gone are forgotten; recent ones and ones a profile names are kept")
    func prune() throws {
        let scratch = try SweepScratch()
        let longGone = UUID()
        let recentlyGone = UUID()
        let namedGone = UUID()
        try scratch.recordOpened([longGone, namedGone], daysAgo: 10)
        try scratch.recordOpened([recentlyGone], daysAgo: 1)

        let (report, _) = scratch.sweep(daysAfter: 0, profileStores: { [namedGone] })
        #expect(report.pruned == 1)
        let entries = try scratch.record(at: Date()).entries()
        #expect(entries[longGone] == nil && entries[recentlyGone] != nil && entries[namedGone] != nil)
    }

    @Test("the app's roots are only ever Offstage's own, under the home passed in")
    func appRoots() throws {
        let home = URL(filePath: "/private/tmp/offstage-home-placeholder", directoryHint: .isDirectory)
        #expect(StoreSweep.Roots.app(home: home, bundleIdentifier: nil) == nil)
        #expect(StoreSweep.Roots.app(home: home, bundleIdentifier: "com.apple.Safari") == nil)
        #expect(StoreSweep.Roots.app(home: home, bundleIdentifier: "offstage-probe") == nil)
        let roots = try #require(StoreSweep.Roots.app(home: home, bundleIdentifier: OffstageIdentity.bundleIdentifier))
        #expect(roots.data.path == "/private/tmp/offstage-home-placeholder/Library/WebKit/\(OffstageIdentity.bundleIdentifier)/WebsiteDataStore")
        #expect(roots.caches.path == "/private/tmp/offstage-home-placeholder/Library/Caches/\(OffstageIdentity.bundleIdentifier)/WebKit/WebsiteDataStore")
    }
}

@Suite("Record of Offstage's own data stores (ofs-5mq.3)")
struct DataStoreRecordTests {
    private func scratchState() throws -> (URL, StateDirectory) {
        let base = FileManager.default.temporaryDirectory.appending(path: "offstage-record-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        let state = StateDirectory(root: base.appending(path: "Offstage", directoryHint: .isDirectory))
        try state.prepare()
        return (base, state)
    }

    @Test("a store is noted before it opens, 0600, and in use for the process; released and reopened as the record says")
    func noteAndRelease() throws {
        let (base, state) = try scratchState()
        defer { try? FileManager.default.removeItem(at: base) }
        let start = Date(timeIntervalSince1970: 1_800_000_000)
        let clock = Mutex(start)
        let record = DataStoreRecord(stateDirectory: state, now: { clock.withLock { $0 } })
        let store = UUID()
        #expect(!record.isInUse(store))
        try record.willOpen(store, purpose: .profile)
        #expect(record.isInUse(store))
        let file = state.root.appending(path: DataStoreRecord.fileName)
        #expect(try FileManager.default.attributesOfItem(atPath: file.path)[.posixPermissions] as? Int == 0o600)
        #expect(try record.entries() == [store: DataStoreRecord.Entry(purpose: .profile, opened: start)])

        let written = try Data(contentsOf: file)
        clock.withLock { $0 = start.addingTimeInterval(60) }
        try record.willOpen(store, purpose: .profile)
        #expect(try Data(contentsOf: file) == written, "an open within the hour writes nothing")

        clock.withLock { $0 = start.addingTimeInterval(7200) }
        try record.released(store)
        #expect(try record.entries()[store]?.released == start.addingTimeInterval(7200))
        try record.willOpen(store, purpose: .profile)
        #expect(try record.entries()[store] == DataStoreRecord.Entry(purpose: .profile, opened: start.addingTimeInterval(7200)),
                "opened again: no longer released")
        #expect(!DataStoreRecord(stateDirectory: state).isInUse(store), "a new launch has opened nothing")
    }

    @Test("entries this version cannot read and other keys are kept; an unusable file is never written over")
    func keepsAndRefuses() throws {
        let (base, state) = try scratchState()
        defer { try? FileManager.default.removeItem(at: base) }
        try state.write(Data(#"{"version": 1, "later": true, "stores": {"not-an-id": {"x": 1}, "\#(UUID().uuidString)": {"purpose": "other", "opened": "2026-12-01T00:00:00Z"}}}"#.utf8),
                        named: DataStoreRecord.fileName)
        let record = DataStoreRecord(stateDirectory: state)
        #expect(try record.entries().isEmpty)
        try record.willOpen(UUID(), purpose: .dev)
        let top = try #require(try JSONSerialization.jsonObject(with: Data(contentsOf: state.root.appending(path: DataStoreRecord.fileName))) as? [String: Any])
        #expect(top["later"] as? Bool == true && (top["stores"] as? [String: Any])?.count == 3)

        let store = UUID()
        for text in ["nope", "[]", #"{"version": 2, "stores": {}}"#, #"{"version": 1}"#] {
            try state.write(Data(text.utf8), named: DataStoreRecord.fileName)
            #expect(throws: DataStoreRecord.Failure.self, "\(text)") { try record.willOpen(store, purpose: .dev) }
            #expect(try Data(contentsOf: state.root.appending(path: DataStoreRecord.fileName)) == Data(text.utf8))
            do {
                try record.willOpen(store, purpose: .dev)
            } catch {
                #expect(!error.description.contains(store.uuidString) && !error.description.contains(state.root.path), "\(error)")
            }
        }
    }
}
