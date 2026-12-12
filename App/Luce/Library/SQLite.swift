// A very thin SQLite wrapper (the system's libsqlite3). Used only on LibraryStore's serial queue.

import Foundation
import SQLite3

private let SQLITE_TRANSIENT = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

enum SQLValue {
    case int(Int64), double(Double), text(String), null
}

protocol SQLBindable { var sqlValue: SQLValue { get } }
extension Int: SQLBindable { var sqlValue: SQLValue { .int(Int64(self)) } }
extension Int64: SQLBindable { var sqlValue: SQLValue { .int(self) } }
extension Double: SQLBindable { var sqlValue: SQLValue { .double(self) } }
extension String: SQLBindable { var sqlValue: SQLValue { .text(self) } }
extension Bool: SQLBindable { var sqlValue: SQLValue { .int(self ? 1 : 0) } }
extension Optional: SQLBindable where Wrapped: SQLBindable {
    var sqlValue: SQLValue { self?.sqlValue ?? .null }
}

struct SQLError: Error, CustomStringConvertible {
    let message: String
    var description: String { message }
}

/// One row of a query result
struct SQLRow {
    fileprivate let stmt: OpaquePointer
    func int(_ i: Int32) -> Int? { sqlite3_column_type(stmt, i) == SQLITE_NULL ? nil : Int(sqlite3_column_int64(stmt, i)) }
    func double(_ i: Int32) -> Double? { sqlite3_column_type(stmt, i) == SQLITE_NULL ? nil : sqlite3_column_double(stmt, i) }
    func text(_ i: Int32) -> String? { sqlite3_column_text(stmt, i).map { String(cString: $0) } }
}

final class SQLiteDB {
    private var db: OpaquePointer?
    private var cache: [String: OpaquePointer] = [:]

    init(path: String) throws {
        guard sqlite3_open_v2(path, &db, SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_NOMUTEX, nil) == SQLITE_OK else {
            throw SQLError(message: "打不开数据库 \(path)")
        }
        try exec("PRAGMA journal_mode=WAL")
        try exec("PRAGMA foreign_keys=ON")
    }

    deinit {
        cache.values.forEach { sqlite3_finalize($0) }
        sqlite3_close(db)
    }

    private var errorMessage: String { String(cString: sqlite3_errmsg(db)) }

    func exec(_ sql: String) throws {
        guard sqlite3_exec(db, sql, nil, nil, nil) == SQLITE_OK else { throw SQLError(message: "\(errorMessage) — \(sql)") }
    }

    private func prepare(_ sql: String, _ args: [SQLBindable]) throws -> OpaquePointer {
        let stmt: OpaquePointer
        if let s = cache[sql] {
            stmt = s
            sqlite3_reset(stmt)
            sqlite3_clear_bindings(stmt)
        } else {
            var s: OpaquePointer?
            guard sqlite3_prepare_v2(db, sql, -1, &s, nil) == SQLITE_OK, let s else { throw SQLError(message: "\(errorMessage) — \(sql)") }
            cache[sql] = s
            stmt = s
        }
        for (k, a) in args.enumerated() {
            let i = Int32(k + 1)
            switch a.sqlValue {
            case .int(let v): sqlite3_bind_int64(stmt, i, v)
            case .double(let v): sqlite3_bind_double(stmt, i, v)
            case .text(let v): sqlite3_bind_text(stmt, i, v, -1, SQLITE_TRANSIENT)
            case .null: sqlite3_bind_null(stmt, i)
            }
        }
        return stmt
    }

    /// Runs a statement that returns no rows; returns the number of rows changed
    @discardableResult
    func run(_ sql: String, _ args: SQLBindable...) throws -> Int {
        let stmt = try prepare(sql, args)
        defer { sqlite3_reset(stmt) }
        let r = sqlite3_step(stmt)
        guard r == SQLITE_DONE || r == SQLITE_ROW else { throw SQLError(message: "\(errorMessage) — \(sql)") }
        return Int(sqlite3_changes(db))
    }

    func query<T>(_ sql: String, _ args: SQLBindable..., map: (SQLRow) -> T) throws -> [T] {
        let stmt = try prepare(sql, args)
        defer { sqlite3_reset(stmt) }
        var out: [T] = []
        while true {
            let r = sqlite3_step(stmt)
            if r == SQLITE_DONE { break }
            guard r == SQLITE_ROW else { throw SQLError(message: "\(errorMessage) — \(sql)") }
            out.append(map(SQLRow(stmt: stmt)))
        }
        return out
    }

    var lastInsertID: Int { Int(sqlite3_last_insert_rowid(db)) }

    func transaction(_ body: () throws -> Void) throws {
        try exec("BEGIN")
        do { try body(); try exec("COMMIT") } catch { try? exec("ROLLBACK"); throw error }
    }
}
