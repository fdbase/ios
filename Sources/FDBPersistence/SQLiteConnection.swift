import Foundation
import SQLite3

public enum SQLiteStoreError: Error, Sendable, Equatable, Hashable {
    case invalidServerID
    case openFailed(code: Int32, message: String)
    case prepareFailed(code: Int32, message: String)
    case stepFailed(code: Int32, message: String)
    case executeFailed(code: Int32, message: String)
    case bindFailed(code: Int32, index: Int32)
    case migrationFailed(String)
}

enum SQLiteBindValue: Sendable {
    case null
    case int64(Int64)
    case text(String)
}

/// Zero-dependency native SQLite3 connection configured for WAL journal mode,
/// foreign keys, busy timeout, and iOS `completeUntilFirstUserAuthentication` file protection.
/// Owned exclusively inside ``SQLiteOfflineCacheStore`` actor isolation.
final class SQLiteConnection {
    private static let transientDestructor = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

    let fileURL: URL
    private var db: OpaquePointer?

    init(fileURL: URL) throws {
        self.fileURL = fileURL
        let parentDir = fileURL.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: parentDir, withIntermediateDirectories: true)
        Self.applyFileProtection(to: parentDir)

        var handle: OpaquePointer?
        let flags = SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_FULLMUTEX
        let rc = sqlite3_open_v2(fileURL.path, &handle, flags, nil)
        guard rc == SQLITE_OK, let opened = handle else {
            let msg = handle.flatMap { sqlite3_errmsg($0) }.map { String(cString: $0) } ?? "sqlite3_open_v2 failed"
            if let handle {
                sqlite3_close(handle)
            }
            throw SQLiteStoreError.openFailed(code: rc, message: msg)
        }
        self.db = opened

        try execute("PRAGMA busy_timeout = 5000;")
        try execute("PRAGMA journal_mode = WAL;")
        try execute("PRAGMA foreign_keys = ON;")
        try execute("PRAGMA synchronous = NORMAL;")

        Self.applyFileProtection(to: fileURL)
        Self.applyFileProtection(to: URL(fileURLWithPath: fileURL.path + "-wal"))
        Self.applyFileProtection(to: URL(fileURLWithPath: fileURL.path + "-shm"))
    }

    deinit {
        close()
    }

    func close() {
        guard let handle = db else { return }
        sqlite3_close_v2(handle)
        db = nil
    }

    func execute(_ sql: String) throws {
        guard let handle = db else {
            throw SQLiteStoreError.executeFailed(code: SQLITE_MISUSE, message: "Database closed")
        }
        var errMsg: UnsafeMutablePointer<CChar>?
        let rc = sqlite3_exec(handle, sql, nil, nil, &errMsg)
        if rc != SQLITE_OK {
            let message = errMsg.map { String(cString: $0) } ?? errorMessage(handle)
            if let errMsg {
                sqlite3_free(errMsg)
            }
            throw SQLiteStoreError.executeFailed(code: rc, message: message)
        }
    }

    func execute(_ sql: String, bindings: [SQLiteBindValue]) throws {
        let stmt = try prepare(sql)
        defer { sqlite3_finalize(stmt) }
        try bind(bindings, to: stmt)
        let rc = sqlite3_step(stmt)
        guard rc == SQLITE_DONE || rc == SQLITE_ROW else {
            throw SQLiteStoreError.stepFailed(code: rc, message: currentErrorMessage())
        }
    }

    func query<T>(
        _ sql: String,
        bindings: [SQLiteBindValue] = [],
        rowMapper: (SQLiteRow) throws -> T
    ) throws -> [T] {
        let stmt = try prepare(sql)
        defer { sqlite3_finalize(stmt) }
        try bind(bindings, to: stmt)

        var rows: [T] = []
        while true {
            let rc = sqlite3_step(stmt)
            if rc == SQLITE_ROW {
                rows.append(try rowMapper(SQLiteRow(statement: stmt)))
            } else if rc == SQLITE_DONE {
                break
            } else {
                throw SQLiteStoreError.stepFailed(code: rc, message: currentErrorMessage())
            }
        }
        return rows
    }

    func scalarString(_ sql: String) throws -> String? {
        let rows = try query(sql) { row in
            row.optionalText(at: 0)
        }
        return rows.first ?? nil
    }

    func scalarInt64(_ sql: String) throws -> Int64? {
        let rows = try query(sql) { row in
            row.optionalInt64(at: 0)
        }
        return rows.first ?? nil
    }

    func inTransaction<T>(_ body: () throws -> T) throws -> T {
        try execute("BEGIN IMMEDIATE;")
        do {
            let result = try body()
            try execute("COMMIT;")
            return result
        } catch {
            try? execute("ROLLBACK;")
            throw error
        }
    }

    // MARK: - Private Helpers

    private func prepare(_ sql: String) throws -> OpaquePointer {
        guard let handle = db else {
            throw SQLiteStoreError.prepareFailed(code: SQLITE_MISUSE, message: "Database closed")
        }
        var stmt: OpaquePointer?
        let rc = sqlite3_prepare_v2(handle, sql, -1, &stmt, nil)
        guard rc == SQLITE_OK, let prepared = stmt else {
            throw SQLiteStoreError.prepareFailed(code: rc, message: errorMessage(handle))
        }
        return prepared
    }

    private func bind(_ values: [SQLiteBindValue], to stmt: OpaquePointer) throws {
        for (idx, value) in values.enumerated() {
            let paramIndex = Int32(idx + 1)
            let rc: Int32
            switch value {
            case .null:
                rc = sqlite3_bind_null(stmt, paramIndex)
            case let .int64(intVal):
                rc = sqlite3_bind_int64(stmt, paramIndex, intVal)
            case let .text(strVal):
                rc = strVal.withCString { cStr in
                    sqlite3_bind_text(stmt, paramIndex, cStr, -1, Self.transientDestructor)
                }
            }
            guard rc == SQLITE_OK else {
                throw SQLiteStoreError.bindFailed(code: rc, index: paramIndex)
            }
        }
    }

    private func currentErrorMessage() -> String {
        guard let handle = db else { return "Database closed" }
        return errorMessage(handle)
    }

    private func errorMessage(_ handle: OpaquePointer) -> String {
        guard let cStr = sqlite3_errmsg(handle) else { return "SQLite error" }
        return String(cString: cStr)
    }

    static func applyFileProtection(to url: URL) {
        #if os(iOS)
        guard FileManager.default.fileExists(atPath: url.path) else { return }
        try? FileManager.default.setAttributes(
            [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication],
            ofItemAtPath: url.path
        )
        #else
        _ = url
        #endif
    }
}

struct SQLiteRow {
    let statement: OpaquePointer

    func text(at column: Int32) -> String {
        optionalText(at: column) ?? ""
    }

    func optionalText(at column: Int32) -> String? {
        guard sqlite3_column_type(statement, column) != SQLITE_NULL,
              let cText = sqlite3_column_text(statement, column) else {
            return nil
        }
        return String(cString: cText)
    }

    func int64(at column: Int32) -> Int64 {
        sqlite3_column_int64(statement, column)
    }

    func optionalInt64(at column: Int32) -> Int64? {
        guard sqlite3_column_type(statement, column) != SQLITE_NULL else {
            return nil
        }
        return sqlite3_column_int64(statement, column)
    }
}
