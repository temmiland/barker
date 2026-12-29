import Foundation
import SQLite3

/// sqlite3 must not rely on the pointer that `sqlite3_bind_*` receives -
/// Swift strings/Data only live until the end of the bind call. SQLITE_TRANSIENT tells
/// sqlite3 to copy the value immediately.
private let SQLITE_TRANSIENT = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

enum SQLError: LocalizedError {
    case open(String)
    case prepare(message: String, sql: String)
    case step(message: String, sql: String)

    var errorDescription: String? {
        switch self {
        case .open(let message): return String(localized: "Datenbank konnte nicht geöffnet werden: \(message)")
        case .prepare(let message, let sql): return String(localized: "SQL-Fehler (prepare): \(message) - \(sql)")
        case .step(let message, let sql): return String(localized: "SQL-Fehler (step): \(message) - \(sql)")
        }
    }
}

/// A value that can be bound to a statement.
enum SQLValue {
    case null
    case integer(Int64)
    case real(Double)
    case text(String)
    case blob(Data)
}

protocol SQLBindable {
    var sqlValue: SQLValue { get }
}

extension Int: SQLBindable { var sqlValue: SQLValue { .integer(Int64(self)) } }
extension Int64: SQLBindable { var sqlValue: SQLValue { .integer(self) } }
extension Bool: SQLBindable { var sqlValue: SQLValue { .integer(self ? 1 : 0) } }
extension Double: SQLBindable { var sqlValue: SQLValue { .real(self) } }
extension String: SQLBindable { var sqlValue: SQLValue { .text(self) } }
extension Data: SQLBindable { var sqlValue: SQLValue { .blob(self) } }
extension Date: SQLBindable { var sqlValue: SQLValue { .real(timeIntervalSince1970) } }
extension SQLValue: SQLBindable { var sqlValue: SQLValue { self } }

extension Optional: SQLBindable where Wrapped: SQLBindable {
    var sqlValue: SQLValue { self?.sqlValue ?? .null }
}

/// A materialized result row. Deliberately a copy rather than a cursor: the callers
/// here read manageable amounts (envelope pages, never whole mailboxes at once)
/// and pass the rows out of the `MailStore` actor, where a statement still open
/// would no longer be valid.
struct SQLRow {
    private let values: [String: SQLValue]

    init(_ values: [String: SQLValue]) {
        self.values = values
    }

    func int(_ column: String) -> Int? {
        guard case .integer(let value) = values[column] ?? .null else { return nil }
        return Int(value)
    }

    func bool(_ column: String) -> Bool? {
        int(column).map { $0 != 0 }
    }

    func double(_ column: String) -> Double? {
        switch values[column] ?? .null {
        case .real(let value): return value
        case .integer(let value): return Double(value)
        default: return nil
        }
    }

    func date(_ column: String) -> Date? {
        double(column).map(Date.init(timeIntervalSince1970:))
    }

    func string(_ column: String) -> String? {
        guard case .text(let value) = values[column] ?? .null else { return nil }
        return value
    }

    func data(_ column: String) -> Data? {
        guard case .blob(let value) = values[column] ?? .null else { return nil }
        return value
    }
}

/// Thin wrapper around the system SQLite. Not thread-safe - access is serialized by
/// the enclosing `MailStore` actor.
final class SQLDatabase {
    private var handle: OpaquePointer?

    init(path: String) throws {
        let flags = SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_FULLMUTEX
        guard sqlite3_open_v2(path, &handle, flags, nil) == SQLITE_OK, handle != nil else {
            let message = handle.map { String(cString: sqlite3_errmsg($0)) } ?? "unbekannt"
            sqlite3_close_v2(handle)
            throw SQLError.open(message)
        }
        sqlite3_busy_timeout(handle, 5_000)
    }

    deinit {
        sqlite3_close_v2(handle)
    }

    private var lastMessage: String {
        handle.map { String(cString: sqlite3_errmsg($0)) } ?? "unbekannt"
    }

    /// Multiple statements at once (schema migrations, PRAGMAs).
    func executeScript(_ sql: String) throws {
        var error: UnsafeMutablePointer<CChar>?
        guard sqlite3_exec(handle, sql, nil, nil, &error) == SQLITE_OK else {
            let message = error.map { String(cString: $0) } ?? lastMessage
            sqlite3_free(error)
            throw SQLError.step(message: message, sql: sql)
        }
    }

    @discardableResult
    func execute(_ sql: String, _ args: [SQLBindable] = []) throws -> Int {
        let statement = try prepare(sql, args)
        defer { sqlite3_finalize(statement) }
        let result = sqlite3_step(statement)
        guard result == SQLITE_DONE || result == SQLITE_ROW else {
            throw SQLError.step(message: lastMessage, sql: sql)
        }
        return Int(sqlite3_changes(handle))
    }

    func query(_ sql: String, _ args: [SQLBindable] = []) throws -> [SQLRow] {
        let statement = try prepare(sql, args)
        defer { sqlite3_finalize(statement) }

        let columnCount = Int(sqlite3_column_count(statement))
        let names = (0..<columnCount).map { String(cString: sqlite3_column_name(statement, Int32($0))) }

        var rows: [SQLRow] = []
        while true {
            let result = sqlite3_step(statement)
            if result == SQLITE_DONE { break }
            guard result == SQLITE_ROW else {
                throw SQLError.step(message: lastMessage, sql: sql)
            }
            var values: [String: SQLValue] = [:]
            values.reserveCapacity(columnCount)
            for index in 0..<columnCount {
                values[names[index]] = value(of: statement, at: Int32(index))
            }
            rows.append(SQLRow(values))
        }
        return rows
    }

    /// First column of the first row - for `SELECT COUNT(*)`/`SUM(...)` queries.
    func scalar(_ sql: String, _ args: [SQLBindable] = []) throws -> Int? {
        let statement = try prepare(sql, args)
        defer { sqlite3_finalize(statement) }
        let result = sqlite3_step(statement)
        if result == SQLITE_DONE { return nil }
        // Not nil: `migrate` would take a failed read of the version for a new database.
        guard result == SQLITE_ROW else { throw SQLError.step(message: lastMessage, sql: sql) }
        guard sqlite3_column_type(statement, 0) != SQLITE_NULL else { return nil }
        return Int(sqlite3_column_int64(statement, 0))
    }

    var lastInsertRowId: Int64 {
        sqlite3_last_insert_rowid(handle)
    }

    /// All-or-nothing. An error in the block rolls back and is rethrown.
    func transaction<T>(_ body: () throws -> T) throws -> T {
        try executeScript("BEGIN IMMEDIATE;")
        do {
            let result = try body()
            try executeScript("COMMIT;")
            return result
        } catch {
            try? executeScript("ROLLBACK;")
            throw error
        }
    }

    private func prepare(_ sql: String, _ args: [SQLBindable]) throws -> OpaquePointer? {
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(handle, sql, -1, &statement, nil) == SQLITE_OK else {
            sqlite3_finalize(statement)
            throw SQLError.prepare(message: lastMessage, sql: sql)
        }
        for (offset, arg) in args.enumerated() {
            let index = Int32(offset + 1)
            switch arg.sqlValue {
            case .null:
                sqlite3_bind_null(statement, index)
            case .integer(let value):
                sqlite3_bind_int64(statement, index, value)
            case .real(let value):
                sqlite3_bind_double(statement, index, value)
            case .text(let value):
                sqlite3_bind_text(statement, index, value, -1, SQLITE_TRANSIENT)
            case .blob(let value):
                if value.isEmpty {
                    sqlite3_bind_zeroblob(statement, index, 0)
                } else {
                    _ = value.withUnsafeBytes {
                        sqlite3_bind_blob(statement, index, $0.baseAddress, Int32(value.count), SQLITE_TRANSIENT)
                    }
                }
            }
        }
        return statement
    }

    private func value(of statement: OpaquePointer?, at index: Int32) -> SQLValue {
        switch sqlite3_column_type(statement, index) {
        case SQLITE_INTEGER:
            return .integer(sqlite3_column_int64(statement, index))
        case SQLITE_FLOAT:
            return .real(sqlite3_column_double(statement, index))
        case SQLITE_TEXT:
            guard let raw = sqlite3_column_text(statement, index) else { return .null }
            return .text(String(cString: raw))
        case SQLITE_BLOB:
            guard let raw = sqlite3_column_blob(statement, index) else { return .blob(Data()) }
            return .blob(Data(bytes: raw, count: Int(sqlite3_column_bytes(statement, index))))
        default:
            return .null
        }
    }
}

/// Builds `?, ?, ?` for an `IN (...)` with a variable number of values.
func sqlPlaceholders(_ count: Int) -> String {
    Array(repeating: "?", count: count).joined(separator: ", ")
}
