import Foundation
import SQLite3

/// An error SQLite returned, with its extended result code and message. SQLite's messages name the failing statement,
/// table, column or constraint, never a bound value, so they are safe to log.
struct SQLiteError: Error, Equatable, CustomStringConvertible {
    /// The extended result code (`sqlite3_extended_errcode`).
    let code: Int32
    let message: String

    /// The primary result code (the low byte of the extended one).
    var primaryCode: Int32 { code & 0xff }

    /// The file is not a database, or SQLite found it damaged.
    var isCorruption: Bool { primaryCode == SQLITE_CORRUPT || primaryCode == SQLITE_NOTADB }

    var description: String { "\(message) (SQLite \(code))" }
}

/// A value bound to a statement's parameter.
enum SQLiteBinding: Equatable {
    case integer(Int64)
    case real(Double)
    case text(String)
    case null
}

/// One connection to a database file, over the system SQLite. Not thread-safe: its owner confines it to one serial
/// queue (the history store's writer queue), and it is opened with `SQLITE_OPEN_NOMUTEX` for that reason.
final class SQLiteConnection {
    private var handle: OpaquePointer?
    /// Prepared statements kept for reuse, by their SQL.
    private var statements: [String: OpaquePointer] = [:]

    /// Opens `path` with `flags` (`SQLITE_OPEN_*`). Opening reads nothing: a file that is not a database fails at the
    /// first statement.
    init(path: String, flags: Int32) throws(SQLiteError) {
        var opened: OpaquePointer?
        let result = sqlite3_open_v2(path, &opened, flags, nil)
        guard result == SQLITE_OK, let opened else {
            let message = opened.map { String(cString: sqlite3_errmsg($0)) } ?? String(cString: sqlite3_errstr(result))
            sqlite3_close_v2(opened)
            throw SQLiteError(code: result, message: message)
        }
        sqlite3_extended_result_codes(opened, 1)
        handle = opened
    }

    deinit { close() }

    /// Finalizes the kept statements and closes the connection. Closing the last connection to a WAL database
    /// checkpoints it and removes the `-wal` and `-shm` files.
    func close() {
        for statement in statements.values { sqlite3_finalize(statement) }
        statements.removeAll()
        if let handle { sqlite3_close_v2(handle) }
        handle = nil
    }

    /// Whether the WAL file stays after the last connection closes. Apple's SQLite keeps it by default; off, the last
    /// close checkpoints the WAL into the database and removes the `-wal` and `-shm` files.
    func setPersistentWAL(_ persistent: Bool) throws(SQLiteError) {
        let handle = try requireOpen()
        var flag: Int32 = persistent ? 1 : 0
        let result = sqlite3_file_control(handle, "main", SQLITE_FCNTL_PERSIST_WAL, &flag)
        guard result == SQLITE_OK else { throw SQLiteError(code: result, message: "the WAL could not be set to go at close") }
    }

    /// Whether a transaction is open (SQLite is out of autocommit mode).
    var isInTransaction: Bool { handle.map { sqlite3_get_autocommit($0) == 0 } ?? false }

    /// Runs one or more statements that return no rows we read.
    func execute(_ sql: String) throws(SQLiteError) {
        let handle = try requireOpen()
        var message: UnsafeMutablePointer<CChar>?
        let result = sqlite3_exec(handle, sql, nil, nil, &message)
        defer { sqlite3_free(message) }
        guard result == SQLITE_OK else {
            throw SQLiteError(code: sqlite3_extended_errcode(handle), message: message.map { String(cString: $0) } ?? lastMessage())
        }
    }

    /// Runs one statement with `bindings` and returns the rows it gives, each column as an integer, a real, text or
    /// null. For pragmas and the few reads the store makes.
    func rows(_ sql: String, _ bindings: [SQLiteBinding] = []) throws(SQLiteError) -> [[SQLiteBinding]] {
        let statement = try prepared(sql)
        defer { sqlite3_reset(statement); sqlite3_clear_bindings(statement) }
        try bind(bindings, to: statement)
        var rows: [[SQLiteBinding]] = []
        while true {
            let result = sqlite3_step(statement)
            if result == SQLITE_DONE { return rows }
            guard result == SQLITE_ROW else { throw lastError() }
            rows.append((0..<sqlite3_column_count(statement)).map { column(statement, $0) })
        }
    }

    /// Runs one statement that returns no rows, with `bindings`; returns the last inserted row id.
    @discardableResult
    func run(_ sql: String, _ bindings: [SQLiteBinding] = []) throws(SQLiteError) -> Int64 {
        let statement = try prepared(sql)
        defer { sqlite3_reset(statement); sqlite3_clear_bindings(statement) }
        try bind(bindings, to: statement)
        var result = sqlite3_step(statement)
        while result == SQLITE_ROW { result = sqlite3_step(statement) }
        guard result == SQLITE_DONE else { throw lastError() }
        return sqlite3_last_insert_rowid(try requireOpen())
    }

    /// The first column of the first row, as an integer; nil when there is no row or the value is not an integer.
    func integer(_ sql: String) throws(SQLiteError) -> Int64? {
        guard case .integer(let value)? = try rows(sql).first?.first else { return nil }
        return value
    }

    /// The first column of the first row, as text; nil when there is no row or the value is not text.
    func text(_ sql: String) throws(SQLiteError) -> String? {
        guard case .text(let value)? = try rows(sql).first?.first else { return nil }
        return value
    }

    // MARK: Internals

    private func requireOpen() throws(SQLiteError) -> OpaquePointer {
        guard let handle else { throw SQLiteError(code: SQLITE_MISUSE, message: "the connection is closed") }
        return handle
    }

    private func prepared(_ sql: String) throws(SQLiteError) -> OpaquePointer {
        if let statement = statements[sql] { return statement }
        let handle = try requireOpen()
        var statement: OpaquePointer?
        guard sqlite3_prepare_v3(handle, sql, -1, UInt32(SQLITE_PREPARE_PERSISTENT), &statement, nil) == SQLITE_OK, let statement else {
            throw lastError()
        }
        statements[sql] = statement
        return statement
    }

    private func bind(_ bindings: [SQLiteBinding], to statement: OpaquePointer) throws(SQLiteError) {
        for (offset, binding) in bindings.enumerated() {
            let index = Int32(offset + 1)
            let result = switch binding {
            case .integer(let value): sqlite3_bind_int64(statement, index, value)
            case .real(let value): sqlite3_bind_double(statement, index, value)
            case .text(let value): sqlite3_bind_text(statement, index, value, -1, transientDestructor)
            case .null: sqlite3_bind_null(statement, index)
            }
            guard result == SQLITE_OK else { throw lastError() }
        }
    }

    private func column(_ statement: OpaquePointer, _ index: Int32) -> SQLiteBinding {
        switch sqlite3_column_type(statement, index) {
        case SQLITE_INTEGER: .integer(sqlite3_column_int64(statement, index))
        case SQLITE_FLOAT: .real(sqlite3_column_double(statement, index))
        case SQLITE_NULL: .null
        default: .text(sqlite3_column_text(statement, index).map { String(cString: $0) } ?? "")
        }
    }

    private func lastMessage() -> String {
        handle.map { String(cString: sqlite3_errmsg($0)) } ?? "the connection is closed"
    }

    private func lastError() -> SQLiteError {
        SQLiteError(code: handle.map { sqlite3_extended_errcode($0) } ?? SQLITE_MISUSE, message: lastMessage())
    }
}

/// SQLite's `SQLITE_TRANSIENT`: the text is copied when it is bound.
private let transientDestructor = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
