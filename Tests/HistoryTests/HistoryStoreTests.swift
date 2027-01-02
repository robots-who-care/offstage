import Foundation
import MCPTools
import OffstageEngine
import SQLite3
import Testing

@testable import History

@Suite("History store: opening and migrations")
struct HistoryStoreOpenTests {
    @Test("a fresh folder gets history.sqlite at the current schema version, 0600, in WAL mode")
    func fresh() async throws {
        let folder = try makeScratchFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let log = LogLines()
        let store = makeStore(in: folder, log: log)
        #expect(store.state == .notOpened)
        #expect(!FileManager.default.fileExists(atPath: store.file.path))

        #expect(await store.openAndWait() == .open(schemaVersion: HistorySchema.currentVersion))
        #expect(store.file.lastPathComponent == "history.sqlite")
        #expect(mode(of: store.file.path) == 0o600)
        let database = try inspect(store.file)
        #expect(try database.integer("PRAGMA user_version") == Int64(HistorySchema.currentVersion))
        #expect(try database.text("PRAGMA journal_mode") == "wal")
        #expect(log.count(containing: "migrated it from schema version 0 to 1") == 1)
        store.close()
    }

    @Test("an already migrated file opens as it is, keeps its rows and runs no migration")
    func alreadyMigrated() async throws {
        let folder = try makeScratchFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let first = makeStore(in: folder)
        _ = await first.openAndWait()
        first.record(toolCall("session-a"))
        #expect(first.close())

        let log = LogLines()
        let second = makeStore(in: folder, log: log)
        #expect(await second.openAndWait() == .open(schemaVersion: 1))
        #expect(log.count(containing: "migrated") == 0)
        #expect(log.count(containing: "opened history.sqlite at schema version 1") == 1)
        #expect(try inspect(second.file).count("tool_calls") == 1)
        second.close()
    }

    @Test("a file with a newer schema is left byte for byte as it was, and nothing is written")
    func newerRefused() async throws {
        let folder = try makeScratchFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appending(path: HistoryStore.fileName)
        do {
            let newer = try SQLiteConnection(path: file.path, flags: SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE)
            try newer.execute("CREATE TABLE from_the_future (x INTEGER); INSERT INTO from_the_future VALUES (42); PRAGMA user_version = 7")
            newer.close()
        }
        let before = try Data(contentsOf: file)
        let log = LogLines()
        let store = makeStore(in: folder, log: log)

        let state = await store.openAndWait()
        guard case .unavailable(let reason) = state else {
            Issue.record("expected the store to be unavailable, got \(state)")
            return
        }
        #expect(reason.contains("schema version 7"))
        #expect(log.count(containing: "not written this launch") == 1)
        store.record(toolCall("session-a"))
        await store.flush()
        #expect(store.counts.dropped == 1)
        #expect(store.counts.written == 0)
        store.close()
        #expect(try Data(contentsOf: file) == before)
        #expect(try fileNames(in: folder) == [HistoryStore.fileName])
    }

    @Test("a file that is not a database is moved aside with its WAL, under a UTC time, and a new one is made")
    func garbageMovedAside() async throws {
        let folder = try makeScratchFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appending(path: HistoryStore.fileName)
        let garbage = Data(String(repeating: "this is not a database. ", count: 400).utf8)
        try garbage.write(to: file)
        try Data("not a WAL either".utf8).write(to: folder.appending(path: HistoryStore.fileName + "-wal"))
        let log = LogLines()
        let store = makeStore(in: folder, log: log)

        #expect(await store.openAndWait() == .open(schemaVersion: 1))
        let aside = "history.corrupt-20270102T030405Z.sqlite"
        #expect(try Data(contentsOf: folder.appending(path: aside)) == garbage)
        #expect(FileManager.default.fileExists(atPath: folder.appending(path: aside + "-wal").path))
        #expect(log.count(containing: "moved it aside as \(aside) and made a new one") == 1)
        #expect(try inspect(store.file).integer("PRAGMA user_version") == 1)
        store.record(toolCall("session-a"))
        await store.flush()
        #expect(store.counts.written == 1)
        store.close()

        // A second corrupt file in the same second gets the next name; the first stays.
        try garbage.write(to: file)
        let again = makeStore(in: folder, log: log)
        #expect(await again.openAndWait() == .open(schemaVersion: 1))
        #expect(FileManager.default.fileExists(atPath: folder.appending(path: "history.corrupt-20270102T030405Z-2.sqlite").path))
        #expect(try Data(contentsOf: folder.appending(path: aside)) == garbage)
        again.close()
    }

    @Test("a database with a damaged page fails the quick check at launch and is moved aside")
    func damagedPageMovedAside() async throws {
        let folder = try makeScratchFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let first = makeStore(in: folder)
        _ = await first.openAndWait()
        for index in 0..<300 {
            first.record(.visit(HistoryVisit(session: "session-a", tab: TabID("tab-1"), url: URL(string: "https://a.test/page/\(index)")!,
                                             title: "Page \(index)", kind: .visit, at: fixedNow)))
        }
        #expect(first.close())
        // The close checkpointed the WAL into the file. Page 1 (the header and the schema) stays; the next pages go bad.
        let handle = try FileHandle(forWritingTo: first.file)
        try handle.seek(toOffset: 4096)
        try handle.write(contentsOf: Data(repeating: 0xA5, count: 4096 * 3))
        try handle.close()

        let log = LogLines()
        let second = makeStore(in: folder, log: log)
        #expect(await second.openAndWait() == .open(schemaVersion: 1))
        #expect(log.count(containing: "moved it aside as history.corrupt-20270102T030405Z.sqlite") == 1)
        #expect(try inspect(second.file).count("visits") == 0)
        second.close()
    }

    @Test("an existing file's mode, looser or stricter, becomes 0600, and the WAL and shared-memory files are 0600 too",
          arguments: [0o644, 0o444, 0o400, 0o000])
    func fileModes(existing: Int) async throws {
        let folder = try makeScratchFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appending(path: HistoryStore.fileName)
        // An empty file is a new database to SQLite.
        #expect(FileManager.default.createFile(atPath: file.path, contents: nil, attributes: [.posixPermissions: existing]))
        #expect(mode(of: file.path) == existing)
        let store = makeStore(in: folder)

        #expect(await store.openAndWait() == .open(schemaVersion: 1))
        store.record(toolCall("session-a"))
        await store.flush()
        #expect(mode(of: file.path) == 0o600)
        #expect(mode(of: file.path + "-wal") == 0o600)
        #expect(mode(of: file.path + "-shm") == 0o600)
        store.close()
    }

    @Test("a symbolic link in the file's place is refused and its target left alone")
    func symbolicLinkRefused() async throws {
        let folder = try makeScratchFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let target = folder.appending(path: "elsewhere.txt")
        try Data("keep me".utf8).write(to: target)
        try FileManager.default.createSymbolicLink(atPath: folder.appending(path: HistoryStore.fileName).path,
                                                   withDestinationPath: target.path)
        let store = makeStore(in: folder)

        guard case .unavailable = await store.openAndWait() else {
            Issue.record("a symbolic link was opened")
            return
        }
        #expect(try Data(contentsOf: target) == Data("keep me".utf8))
        store.close()
    }
}

@Suite("History store: writing")
struct HistoryStoreWriteTests {
    @Test("concurrent writes from several tasks all land, with one session row per session")
    func concurrentWrites() async throws {
        let folder = try makeScratchFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let store = makeStore(in: folder)
        _ = await store.openAndWait()

        await withTaskGroup(of: Void.self) { group in
            for task in 0..<8 {
                group.addTask {
                    for index in 0..<250 {
                        store.record(toolCall("session-\(task % 4)", description: "click link \(index) on a.test"))
                        if index % 50 == 0 {
                            store.record(.visit(HistoryVisit(session: "session-\(task % 4)", tab: TabID("tab-\(task)"),
                                                             url: URL(string: "https://a.test/\(index)")!, title: nil, kind: .visit)))
                        }
                    }
                }
            }
        }
        await store.flush()

        #expect(store.counts.written == 8 * 250 + 8 * 5)
        #expect(store.counts.failed == 0)
        #expect(store.counts.dropped == 0)
        let database = try inspect(store.file)
        #expect(try database.count("tool_calls") == 2000)
        #expect(try database.count("visits") == 40)
        #expect(try database.count("sessions") == 4)
        store.close()
    }

    @Test("records made before the open wait for it and go in one transaction")
    func batched() async throws {
        let folder = try makeScratchFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let store = makeStore(in: folder)
        for index in 0..<100 { store.record(toolCall("session-a", description: "read section \(index) on a.test")) }
        await store.flush()
        #expect(store.counts.written == 0)

        _ = await store.openAndWait()
        #expect(store.counts.written == 100)
        #expect(store.counts.transactions == 1)
        store.close()
    }

    @Test("a write error never reaches the caller: the record is skipped, the batch lands, and it is logged once")
    func writeErrors() async throws {
        let folder = try makeScratchFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let log = LogLines()
        let store = makeStore(in: folder, log: log)
        _ = await store.openAndWait()

        // A tool name that is not a word fails its column's check.
        store.record(toolCall("session-a"))
        store.record(toolCall("session-a", tool: "Not A Tool!"))
        store.record(toolCall("session-a"))
        await store.flush()
        #expect(store.counts.written == 2)
        #expect(store.counts.failed == 1)
        #expect(log.count(containing: "a write failed") == 1)

        // A table gone from under the store fails its writes; the others still land, and nothing more is logged.
        try inspect(store.file).execute("DROP TABLE visits")
        store.record(.visit(HistoryVisit(session: "session-a", tab: TabID("tab-1"), url: URL(string: "https://a.test/")!,
                                         title: nil, kind: .visit)))
        store.record(toolCall("session-a", tool: "Still Not A Tool"))
        store.record(toolCall("session-a"))
        await store.flush()
        #expect(store.counts.written == 3)
        #expect(store.counts.failed == 3)
        #expect(log.count(containing: "a write failed") == 1)
        #expect(try inspect(store.file).count("tool_calls") == 3)
        store.close()
        #expect(log.count(containing: "3 records written this launch, 3 failed") == 1)
    }

    @Test("past the backlog limit records are dropped, counted and logged once")
    func backlogLimit() async throws {
        let folder = try makeScratchFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let log = LogLines()
        let store = makeStore(in: folder, log: log)
        for _ in 0..<(HistoryStore.backlogLimit + 3) { store.record(toolCall("session-a")) }
        #expect(store.counts.dropped == 3)
        #expect(log.count(containing: "newer ones are dropped") == 1)
        _ = await store.openAndWait()
        #expect(store.counts.written == HistoryStore.backlogLimit)
        store.close()
    }

    @Test("after the close records are dropped, and the close writes what was waiting")
    func close() async throws {
        let folder = try makeScratchFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let log = LogLines()
        let store = makeStore(in: folder, log: log)
        _ = await store.openAndWait()
        store.record(toolCall("session-a"))
        #expect(store.close())
        #expect(store.state == .closed)
        store.record(toolCall("session-a"))
        await store.flush()
        #expect(store.counts.written == 1)
        #expect(store.counts.dropped == 1)
        #expect(log.count(containing: "closed history.sqlite") == 1)
        // The close checkpointed and removed the WAL.
        #expect(!FileManager.default.fileExists(atPath: store.file.path + "-wal"))
        #expect(try inspect(store.file).count("tool_calls") == 1)
    }

    @Test("a close before the open drops what waited, and a later open makes no file")
    func closeBeforeOpen() async throws {
        let folder = try makeScratchFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let store = makeStore(in: folder)
        store.record(toolCall("session-a"))
        store.record(toolCall("session-a"))
        #expect(store.close())
        #expect(store.counts.dropped == 2)
        #expect(await store.openAndWait() == .closed)
        #expect(try fileNames(in: folder).isEmpty)
    }
}

@Suite("History store: what the rows hold")
struct HistoryStoreRowTests {
    @Test("URLs, titles and descriptions go through the reply redaction; a data URL keeps only its scheme; an origin only its origin")
    func redaction() async throws {
        let folder = try makeScratchFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let secrets = RedactionSet()
        secrets.register("hunter2-fixture-password")
        secrets.register("fixture-split#secret-tail")
        let store = makeStore(in: folder, redact: { TokenRedactor.redact(secrets.redact($0)) })
        _ = await store.openAndWait()
        let session = "session-a"
        store.record(.visit(HistoryVisit(
            session: session, tab: TabID("tab-1"),
            url: URL(string: "https://a.test/callback?access_token=abcdefghijklmnop123&page=2")!,
            title: "Welcome hunter2-fixture-password", kind: .redirect(from: URL(string: "https://a.test/login?password=hunter2-fixture-password")!))))
        store.record(.visit(HistoryVisit(session: session, tab: TabID("tab-1"), url: URL(string: "data:text/html,hunter2")!,
                                         title: nil, kind: .visit)))
        // A secret in the path is redacted; one that spans the fragment's `#` is redacted whole before the cut.
        store.record(.visit(HistoryVisit(session: session, tab: TabID("tab-1"),
                                         url: URL(string: "https://a.test/reset/hunter2-fixture-password/done?step=2#top")!,
                                         title: nil, kind: .visit)))
        store.record(.visit(HistoryVisit(session: session, tab: TabID("tab-1"), url: URL(string: "https://a.test/fixture-split#secret-tail")!,
                                         title: nil, kind: .visit)))
        store.record(toolCall(session, description: "fill hunter2-fixture-password into Password on a.test"))
        store.record(.credentialEvent(HistoryCredentialEvent(
            session: session, tool: "sign_in", frame: URL(string: "https://user:pw@A.test:8443/login?next=%2F#top")!, itemID: "login-a",
            outcome: .filled)))
        #expect(store.close())

        let database = try inspect(store.file)
        let visits = try database.strings("SELECT url, title, redirected_from, kind FROM visits ORDER BY id")
        #expect(visits.count == 4)
        // Query strings and fragments are never stored.
        #expect(visits[0][0] == "https://a.test/callback")
        #expect(visits[0][1] == "Welcome [redacted]")
        #expect(visits[0][2] == "https://a.test/login")
        #expect(visits[0][3] == "redirect")
        #expect(visits[1][0] == "data:")
        #expect(visits[2][0] == "https://a.test/reset/[redacted]/done")
        #expect(visits[3][0] == "https://a.test/[redacted]")
        #expect(try database.integer("SELECT count(*) FROM visits WHERE url LIKE '%?%' OR url LIKE '%#%' OR redirected_from LIKE '%?%'") == 0)
        #expect(try database.text("SELECT description FROM tool_calls") == "fill [redacted] into Password on a.test")
        #expect(try database.strings("SELECT origin, item_id, outcome, tool FROM credential_events")
                == [["https://a.test:8443", "login-a", "filled", "sign_in"]])
        database.close()
        // Nowhere in the file.
        let bytes = try Data(contentsOf: store.file)
        #expect(bytes.range(of: Data("hunter2-fixture-password".utf8)) == nil)
        #expect(bytes.range(of: Data("abcdefghijklmnop123".utf8)) == nil)
        #expect(bytes.range(of: Data("fixture-split".utf8)) == nil)
    }

    @Test("one row per session from its first record to its end; a later record opens a new row; a relaunch keeps a Claude session's open row")
    func sessionRows() async throws {
        let folder = try makeScratchFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let start = fixedNow
        let first = makeStore(in: folder)
        _ = await first.openAndWait()
        first.record(.sessionStarted(HistorySessionStart(session: "session-a", name: "Checkout", profile: "work", at: start)))
        first.record(toolCall("session-a", at: start.addingTimeInterval(1)))
        first.record(.sessionStarted(HistorySessionStart(session: "session-a", name: "Checkout flow", at: start.addingTimeInterval(2))))
        first.record(toolCall("session-b", at: start.addingTimeInterval(3)))
        first.record(.sessionEnded(HistorySessionEnd(session: "session-a", reason: "cleared", at: start.addingTimeInterval(4))))
        first.record(toolCall("session-a", at: start.addingTimeInterval(5)))
        #expect(first.close())

        var database = try inspect(first.file)
        let rows = try database.strings("SELECT claude_session_id, name, profile, started_at, ended_at, end_reason FROM sessions ORDER BY id")
        let base = HistoryStore.milliseconds(start)
        #expect(rows == [
            ["session-a", "Checkout flow", "work", String(base), String(base + 4000), "cleared"],
            ["session-b", nil, nil, String(base + 3000), nil, nil],
            ["session-a", nil, nil, String(base + 5000), nil, nil],
        ])
        database.close()

        // After a relaunch, session-b's and the second session-a's rows are still open and take their records: a Claude
        // session id names the same session in every launch.
        let second = makeStore(in: folder)
        _ = await second.openAndWait()
        second.record(toolCall("session-b", at: start.addingTimeInterval(10)))
        second.record(toolCall("session-a", at: start.addingTimeInterval(11)))
        #expect(second.close())
        database = try inspect(second.file)
        #expect(try database.count("sessions") == 3)
        #expect(try database.strings("SELECT session_id FROM tool_calls ORDER BY id").map { $0[0] } == ["1", "2", "3", "2", "3"])
    }

    @Test("a connection key's open row ends at the next launch's open, and the new launch's same key gets a row of its own")
    func connectionKeysAcrossLaunches() async throws {
        let folder = try makeScratchFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let start = fixedNow
        let base = HistoryStore.milliseconds(start)
        let first = makeStore(in: folder)
        _ = await first.openAndWait()
        first.record(.sessionStarted(HistorySessionStart(session: "connection-1", name: "Helper one", profile: "work", at: start)))
        first.record(toolCall("connection-1", at: start.addingTimeInterval(1)))
        first.record(.visit(HistoryVisit(session: "connection-1", tab: TabID("tab-1"), url: URL(string: "https://a.test/")!, title: nil,
                                         kind: .visit, at: start.addingTimeInterval(7))))
        // A connection key with nothing but its start, and a Claude session that stays open.
        first.record(.sessionStarted(HistorySessionStart(session: "connection-2", at: start.addingTimeInterval(2))))
        first.record(toolCall("claude-session-a", at: start.addingTimeInterval(3)))
        #expect(first.close())

        let log = LogLines()
        let second = makeStore(in: folder, log: log)
        _ = await second.openAndWait()
        #expect(log.count(containing: "ended 2 sessions of helpers with no Claude session id") == 1)
        second.record(toolCall("connection-1", at: start.addingTimeInterval(20)))
        second.record(toolCall("connection-1", at: start.addingTimeInterval(21)))
        second.record(toolCall("claude-session-a", at: start.addingTimeInterval(22)))
        #expect(second.close())

        var database = try inspect(second.file)
        let rows = try database.strings("SELECT id, claude_session_id, name, started_at, ended_at, end_reason FROM sessions ORDER BY id")
        // The first helper ends at the last moment recorded for it (its visit), the second at its start.
        #expect(rows == [
            ["1", "connection-1", "Helper one", String(base), String(base + 7000), "relaunch"],
            ["2", "connection-2", nil, String(base + 2000), String(base + 2000), "relaunch"],
            ["3", "claude-session-a", nil, String(base + 3000), nil, nil],
            ["4", "connection-1", nil, String(base + 20_000), nil, nil],
        ])
        #expect(try database.strings("SELECT session_id FROM tool_calls ORDER BY id").map { $0[0] } == ["1", "3", "4", "4", "3"])
        database.close()

        // A third launch ends the second launch's helper; an ended row is never ended again.
        let third = makeStore(in: folder, log: log)
        _ = await third.openAndWait()
        #expect(log.count(containing: "ended 1 session of helpers") == 1)
        third.close()
        database = try inspect(third.file)
        #expect(try database.strings("SELECT id, ended_at, end_reason FROM sessions WHERE claude_session_id GLOB 'connection-*' ORDER BY id") == [
            ["1", String(base + 7000), "relaunch"],
            ["2", String(base + 2000), "relaunch"],
            ["4", String(base + 21_012), "relaunch"],  // the end of its last tool call, which took 12 ms
        ])
        #expect(try database.strings("SELECT ended_at FROM sessions WHERE claude_session_id = 'claude-session-a'") == [[nil]])
    }

    @Test("every kind of record lands in its table with its values")
    func everyKind() async throws {
        let folder = try makeScratchFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let store = makeStore(in: folder)
        _ = await store.openAndWait()
        store.record(.toolCall(HistoryToolCall(session: "s", tab: TabID("tab-1"), tool: "request_human", description: "ask the person on a.test",
                                               outcome: .started, phase: .start, startedAt: fixedNow, duration: .zero)))
        store.record(.toolCall(HistoryToolCall(session: "s", tab: TabID("tab-1"), tool: "request_human", description: "ask the person on a.test",
                                               outcome: .ok, phase: .end, startedAt: fixedNow, duration: .milliseconds(61_234))))
        store.record(.handoff(HistoryHandoffEvent(session: "s", handoff: 1, event: .handedBack, duration: .seconds(61), at: fixedNow)))
        store.record(.handoff(HistoryHandoffEvent(session: "s", handoff: nil, event: .pageReturned, duration: .seconds(5), refusedActions: 2,
                                                  at: fixedNow)))
        store.record(.resourceSample(HistoryResourceSample(footprintBytes: 123_456_789, cpuPercent: 3.5, processCount: 4, loadedTabs: 2,
                                                           at: fixedNow)))
        store.record(.resourceSample(HistoryResourceSample(session: "s", footprintBytes: 1_000, at: fixedNow)))
        store.record(.visit(HistoryVisit(session: "s", tab: TabID("tab-1"), url: URL(string: "https://a.test/missing")!, title: nil,
                                         kind: .failure("The server could not be found."), at: fixedNow)))
        #expect(store.close())
        #expect(store.counts.written == 7)

        let database = try inspect(store.file)
        #expect(try database.strings("SELECT tool, mode, phase, outcome, duration_ms, tab_id FROM tool_calls ORDER BY id") == [
            ["request_human", nil, "start", "started", "0", "tab-1"],
            ["request_human", nil, "end", "ok", "61234", "tab-1"],
        ])
        #expect(try database.strings("SELECT handoff_number, event, duration_ms, refused_actions FROM handoffs ORDER BY id") == [
            ["1", "handed_back", "61000", nil],
            [nil, "page_returned", "5000", "2"],
        ])
        #expect(try database.strings("SELECT session_id, footprint_bytes, cpu_percent, process_count, loaded_tabs FROM resource_samples ORDER BY id") == [
            [nil, "123456789", "3.5", "4", "2"],
            ["1", "1000", nil, nil, nil],
        ])
        #expect(try database.strings("SELECT kind, url, failure FROM visits") == [["failure", "https://a.test/missing", "The server could not be found."]])
    }

    @Test("a HistoryRecorder entry becomes a visit record")
    func visitFromEntry() throws {
        let tab = TabID("tab-1")
        let from = URL(string: "https://a.test/old")!
        let entry = HistoryEntry(tab: tab, url: URL(string: "https://a.test/new")!, title: "New", kind: .redirect(from: from))
        let visit = try #require(HistoryVisit(entry, session: "s", at: fixedNow))
        #expect(visit == HistoryVisit(session: "s", tab: tab, url: URL(string: "https://a.test/new")!, title: "New", kind: .redirect(from: from),
                                      at: fixedNow))
        #expect(HistoryVisit(HistoryEntry(tab: tab, url: nil, title: nil, kind: .visit), session: "s") == nil)
    }

    @Test("long free text is cut to its column's limit after redaction, counting Unicode scalars")
    func cuts() async throws {
        let folder = try makeScratchFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let store = makeStore(in: folder)
        _ = await store.openAndWait()
        let title = String(repeating: "e\u{301}", count: 400)  // 800 scalars, 400 characters
        store.record(.visit(HistoryVisit(session: "s", tab: TabID("tab-1"), url: URL(string: "https://a.test/" + String(repeating: "p", count: 3000))!,
                                         title: title, kind: .visit)))
        store.record(toolCall("s", description: String(repeating: "d", count: 900)))
        #expect(store.close())
        #expect(store.counts.written == 2)
        let database = try inspect(store.file)
        #expect(try database.strings("SELECT length(url), length(title) FROM visits") == [["2048", "300"]])
        #expect(try database.integer("SELECT length(description) FROM tool_calls") == 500)
    }
}
