import Foundation
import SQLite3
import Testing

@testable import History

/// The tables and columns the first schema makes, with each column's declared type, in order.
private let expectedTables: [String: [String]] = [
    "sessions": [
        "id INTEGER", "claude_session_id TEXT", "name TEXT", "profile TEXT", "started_at INTEGER", "ended_at INTEGER",
        "end_reason TEXT",
    ],
    "tool_calls": [
        "id INTEGER", "session_id INTEGER", "tab_id TEXT", "tool TEXT", "mode TEXT", "phase TEXT", "description TEXT",
        "outcome TEXT", "started_at INTEGER", "duration_ms INTEGER",
    ],
    "visits": [
        "id INTEGER", "session_id INTEGER", "tab_id TEXT", "visited_at INTEGER", "kind TEXT", "url TEXT", "title TEXT",
        "redirected_from TEXT", "failure TEXT",
    ],
    "credential_events": [
        "id INTEGER", "session_id INTEGER", "occurred_at INTEGER", "tool TEXT", "origin TEXT", "item_id TEXT", "outcome TEXT",
    ],
    "handoffs": [
        "id INTEGER", "session_id INTEGER", "handoff_number INTEGER", "event TEXT", "occurred_at INTEGER", "duration_ms INTEGER",
        "refused_actions INTEGER",
    ],
    "resource_samples": [
        "id INTEGER", "session_id INTEGER", "sampled_at INTEGER", "footprint_bytes INTEGER", "cpu_percent REAL",
        "process_count INTEGER", "loaded_tabs INTEGER",
    ],
]

/// No column's name may say it holds any of these (compared ignoring case, anywhere in the name).
private let forbiddenColumnPatterns = ["value", "text", "password", "secret", "token", "code", "cookie", "header", "body", "query",
                                       "typed"]

@Suite("History schema")
struct HistorySchemaTests {
    @Test("the six tables exist with their columns and declared types, every table STRICT, and nothing else")
    func tablesAndColumns() async throws {
        let folder = try makeScratchFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let store = makeStore(in: folder)
        #expect(await store.openAndWait() == .open(schemaVersion: 1))
        let database = try inspect(store.file)

        let tables = try database.strings(
            "SELECT name, strict FROM pragma_table_list WHERE schema = 'main' AND type = 'table' AND name NOT LIKE 'sqlite_%'")
        #expect(Set(tables.compactMap { $0[0] }) == Set(expectedTables.keys))
        for table in tables {
            #expect(table[1] == "1", "\(table[0] ?? "?") is not STRICT")
        }
        for (table, columns) in expectedTables {
            let actual = try database.strings("SELECT name, type FROM pragma_table_info(?) ORDER BY cid", [.text(table)])
            #expect(actual.map { "\($0[0] ?? "") \($0[1] ?? "")" } == columns, "columns of \(table)")
        }
        store.close()
    }

    @Test("no column's name matches a forbidden pattern, in the tables the schema makes or any other in the file")
    func noValueColumns() async throws {
        let folder = try makeScratchFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let store = makeStore(in: folder)
        _ = await store.openAndWait()
        let database = try inspect(store.file)
        let columns = try database.strings("""
            SELECT t.name, c.name FROM pragma_table_list AS t, pragma_table_info(t.name) AS c
            WHERE t.schema = 'main' AND t.name NOT LIKE 'sqlite_%'
            """)
        #expect(columns.count == expectedTables.values.map(\.count).reduce(0, +))
        for column in columns {
            let name = (column[1] ?? "").lowercased()
            for pattern in forbiddenColumnPatterns {
                #expect(!name.contains(pattern), "\(column[0] ?? "?").\(name) matches '\(pattern)'")
            }
        }
        store.close()
    }

    @Test("the columns' checks keep out what is not their kind of value, whoever writes")
    func checksRefuseValues() async throws {
        let folder = try makeScratchFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let store = makeStore(in: folder)
        _ = await store.openAndWait()
        store.record(.sessionStarted(HistorySessionStart(session: "session-a", at: fixedNow)))
        await store.flush()
        let database = try inspect(store.file)
        let session = try #require(try database.integer("SELECT id FROM sessions"))

        func refused(_ sql: String, _ bindings: [SQLiteBinding]) -> Bool {
            do {
                try database.run(sql, bindings)
                return false
            } catch {
                return error.primaryCode == SQLITE_CONSTRAINT
            }
        }
        let call = "INSERT INTO tool_calls (session_id, tool, mode, phase, description, outcome, started_at, duration_ms) "
            + "VALUES (?, ?, ?, ?, ?, ?, ?, ?)"
        func callRow(tool: String = "read", mode: String? = "text", phase: String = "call", outcome: String = "ok",
                     duration: SQLiteBinding = .integer(5)) -> [SQLiteBinding] {
            [.integer(session), .text(tool), mode.map { .text($0) } ?? .null, .text(phase), .text("read the page on a.test"),
             .text(outcome), .integer(1), duration]
        }
        #expect(!refused(call, callRow()))
        // A tool, mode or outcome is one lowercase word: no typed phrase, password or one-time code fits.
        #expect(refused(call, callRow(tool: "Hunter2!")))
        #expect(refused(call, callRow(mode: "correct horse battery staple")))
        #expect(refused(call, callRow(outcome: "123456")))
        #expect(refused(call, callRow(phase: "middle")))
        #expect(refused(call, callRow(tool: String(repeating: "a", count: 33))))
        // STRICT: an integer column takes no text.
        #expect(refused(call, callRow(duration: .text("hunter2"))))
        #expect(refused("INSERT INTO tool_calls (session_id, tool, phase, description, outcome, started_at, duration_ms) "
                        + "VALUES (?, 'read', 'call', ?, 'ok', 1, 1)",
                        [.integer(session), .text(String(repeating: "x", count: 501))]))

        // An origin is scheme://host[:port]: no path, query, fragment or user.
        let event = "INSERT INTO credential_events (session_id, occurred_at, tool, origin, item_id, outcome) VALUES (?, 1, 'sign_in', ?, ?, 'filled')"
        #expect(!refused(event, [.integer(session), .text("https://a.test:8443"), .text("login-a")]))
        #expect(!refused(event, [.integer(session), .text("null"), .null]))
        #expect(refused(event, [.integer(session), .text("https://a.test/login"), .null]))
        #expect(refused(event, [.integer(session), .text("https://a.test?password=x"), .null]))
        #expect(refused(event, [.integer(session), .text("https://user:pw@a.test"), .null]))
        #expect(refused(event, [.integer(session), .text("hunter2"), .null]))
        // An item id is an id: no spaces or punctuation beyond . _ : -.
        #expect(refused(event, [.integer(session), .text("https://a.test"), .text("my password is x")]))

        // A session id holds no spaces; a tab id likewise.
        #expect(refused("INSERT INTO sessions (claude_session_id, started_at) VALUES (?, 1)", [.text("a typed sentence")]))
        #expect(refused("INSERT INTO visits (session_id, tab_id, visited_at, kind, url) VALUES (?, ?, 1, 'visit', 'https://a.test/')",
                        [.integer(session), .text("tab one")]))
        store.close()
    }

    @Test("the migrations end at the current version, one step each")
    func migrationsInOrder() {
        #expect(HistorySchema.migrations.map(\.version) == Array(1...HistorySchema.currentVersion))
    }
}
