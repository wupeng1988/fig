import Foundation
import SQLite3

public enum SQLiteValue: Equatable, Sendable {
    case null
    case integer(Int64)
    case real(Double)
    case text(String)
    case blob(Data)
}

public struct SQLiteRow: Sendable {
    public let values: [SQLiteValue]

    public func int(_ index: Int) -> Int64? {
        guard index < values.count else { return nil }
        switch values[index] {
        case .integer(let v): return v
        case .real(let v): return Int64(v)
        case .text(let v): return Int64(v)
        default: return nil
        }
    }

    public func int64(_ index: Int) -> Int64 { int(index) ?? 0 }
    public func intValue(_ index: Int) -> Int { Int(int64(index)) }

    public func string(_ index: Int) -> String? {
        guard index < values.count else { return nil }
        switch values[index] {
        case .text(let v): return v
        case .integer(let v): return String(v)
        case .real(let v): return String(v)
        case .blob(let d): return String(data: d, encoding: .utf8)
        case .null: return nil
        }
    }

    public func stringValue(_ index: Int) -> String { string(index) ?? "" }

    public func blob(_ index: Int) -> Data? {
        guard index < values.count else { return nil }
        switch values[index] {
        case .blob(let d): return d
        case .text(let s): return Data(s.utf8)
        default: return nil
        }
    }

    public func double(_ index: Int) -> Double? {
        guard index < values.count else { return nil }
        switch values[index] {
        case .real(let v): return v
        case .integer(let v): return Double(v)
        default: return nil
        }
    }
}

@_silgen_name("sqlite3_key")
private func sqlite3_key(_ db: OpaquePointer?, _ pKey: UnsafeRawPointer?, _ nKey: Int32) -> Int32

private let sqliteTransient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

public final class SQLiteDatabase: @unchecked Sendable {
    public private(set) var handle: OpaquePointer?
    public let path: String

    public init(path: URL, readOnly: Bool = false, create: Bool = true, password: String? = nil) throws {
        self.path = path.path
        var flags = readOnly ? SQLITE_OPEN_READONLY : SQLITE_OPEN_READWRITE
        if create && !readOnly { flags |= SQLITE_OPEN_CREATE }
        flags |= SQLITE_OPEN_FULLMUTEX
        if !readOnly && create {
            try FileManager.default.createDirectory(at: path.deletingLastPathComponent(), withIntermediateDirectories: true)
        }
        var db: OpaquePointer?
        let rc = sqlite3_open_v2(path.path, &db, flags, nil)
        guard rc == SQLITE_OK, let opened = db else {
            let message = db.map { String(cString: sqlite3_errmsg($0)) } ?? "无法打开数据库 (\(rc))"
            if let db { sqlite3_close(db) }
            throw FigError.database("\(message): \(path.path)")
        }
        self.handle = opened
        sqlite3_busy_timeout(opened, 5000)
        if let password, !password.isEmpty {
            let keyBytes = Array(password.utf8)
            let keyResult = keyBytes.withUnsafeBytes { raw in
                sqlite3_key(opened, raw.baseAddress, Int32(keyBytes.count))
            }
            guard keyResult == SQLITE_OK else {
                sqlite3_close(opened)
                self.handle = nil
                throw FigError.database("设置数据库密码失败（\(keyResult)）")
            }
            do {
                try execute("PRAGMA cipher_compatibility = 4")
                // 触发一次读取以验证密码是否正确
                _ = try queryOne("SELECT count(*) FROM sqlite_master")
            } catch {
                sqlite3_close(opened)
                self.handle = nil
                throw FigError.crypto("数据库密码错误或数据库无法解密")
            }
        }
        if !readOnly {
            // WAL + NORMAL：大幅降低同步/后处理逐条提交时的 fsync 开销，且保持崩溃一致性。
            _ = try? execute("PRAGMA journal_mode = WAL")
            _ = try? execute("PRAGMA synchronous = NORMAL")
            _ = try? execute("PRAGMA temp_store = MEMORY")
            _ = try? execute("PRAGMA cache_size = -20000")
            _ = try? execute("PRAGMA wal_autocheckpoint = 1000")
            try execute("PRAGMA foreign_keys = ON")
        }
    }

    public convenience init(path: String, readOnly: Bool = false, create: Bool = true, password: String? = nil) throws {
        try self.init(path: URL(fileURLWithPath: path), readOnly: readOnly, create: create, password: password)
    }

    deinit {
        if let handle { sqlite3_close_v2(handle) }
    }

    public func close() {
        if let handle {
            sqlite3_close_v2(handle)
            self.handle = nil
        }
    }

    private func errorMessage() -> String {
        guard let handle else { return "数据库连接已关闭" }
        return String(cString: sqlite3_errmsg(handle))
    }

    public func execute(_ sql: String, _ params: [SQLiteValue] = []) throws {
        guard let handle else { throw FigError.database("数据库连接已关闭") }
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(handle, sql, -1, &stmt, nil) == SQLITE_OK else {
            throw FigError.database("\(errorMessage()) [SQL: \(sql.prefix(160))]")
        }
        defer { sqlite3_finalize(stmt) }
        try bind(params, to: stmt)
        let rc = sqlite3_step(stmt)
        guard rc == SQLITE_DONE || rc == SQLITE_ROW else {
            throw FigError.database("\(errorMessage()) [SQL: \(sql.prefix(160))]")
        }
    }

    public func query(_ sql: String, _ params: [SQLiteValue] = []) throws -> [SQLiteRow] {
        guard let handle else { throw FigError.database("数据库连接已关闭") }
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(handle, sql, -1, &stmt, nil) == SQLITE_OK else {
            throw FigError.database("\(errorMessage()) [SQL: \(sql.prefix(160))]")
        }
        defer { sqlite3_finalize(stmt) }
        try bind(params, to: stmt)
        var rows: [SQLiteRow] = []
        while true {
            let rc = sqlite3_step(stmt)
            if rc == SQLITE_ROW {
                rows.append(readRow(stmt!))
            } else if rc == SQLITE_DONE {
                break
            } else {
                throw FigError.database("\(errorMessage()) [SQL: \(sql.prefix(160))]")
            }
        }
        return rows
    }

    public func queryOne(_ sql: String, _ params: [SQLiteValue] = []) throws -> SQLiteRow? {
        try query(sql, params).first
    }

    public func executeScript(_ sql: String) throws {
        guard let handle else { throw FigError.database("数据库连接已关闭") }
        var err: UnsafeMutablePointer<CChar>?
        if sqlite3_exec(handle, sql, nil, nil, &err) != SQLITE_OK {
            let message = err.map { String(cString: $0) } ?? errorMessage()
            if let err { sqlite3_free(err) }
            throw FigError.database("\(message) [SQL: \(sql.prefix(160))]")
        }
    }

    public func lastInsertRowID() -> Int64 {
        guard let handle else { return 0 }
        return sqlite3_last_insert_rowid(handle)
    }

    public var changes: Int {
        guard let handle else { return 0 }
        return Int(sqlite3_changes(handle))
    }

    public func transaction<T>(_ body: () throws -> T) throws -> T {
        try execute("BEGIN IMMEDIATE")
        do {
            let result = try body()
            try execute("COMMIT")
            return result
        } catch {
            _ = try? execute("ROLLBACK")
            throw error
        }
    }


    /// 使用 SQLite Backup API 生成一致性快照。
    public func backup(to destination: URL) throws {
        guard let sourceHandle = handle else { throw FigError.database("数据库连接已关闭") }
        try FileManager.default.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
        if FileManager.default.fileExists(atPath: destination.path) {
            try FileManager.default.removeItem(at: destination)
        }
        var dest: OpaquePointer?
        guard sqlite3_open_v2(destination.path, &dest, SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE, nil) == SQLITE_OK,
              let destHandle = dest else {
            throw FigError.database("无法创建备份数据库: \(destination.path)")
        }
        defer { sqlite3_close_v2(destHandle) }
        guard let backup = sqlite3_backup_init(destHandle, "main", sourceHandle, "main") else {
            throw FigError.database("初始化备份失败: \(String(cString: sqlite3_errmsg(destHandle)))")
        }
        let stepResult = sqlite3_backup_step(backup, -1)
        _ = sqlite3_backup_finish(backup)
        guard stepResult == SQLITE_DONE else {
            throw FigError.database("备份数据库失败: \(String(cString: sqlite3_errmsg(destHandle)))")
        }
    }

    public func setUserVersion(_ version: Int) throws {
        try execute("PRAGMA user_version = \(version)")
    }

    public func userVersion() throws -> Int {
        let row = try queryOne("PRAGMA user_version")
        return Int(row?.int64(0) ?? 0)
    }

    public func tableExists(_ name: String) throws -> Bool {
        let row = try queryOne("SELECT name FROM sqlite_master WHERE type IN ('table','view') AND name = ?", [.text(name)])
        return row != nil
    }

    public func columnNames(table: String) throws -> [String] {
        try query("PRAGMA table_info(\(table))").compactMap { $0.string(1) }
    }

    private func bind(_ params: [SQLiteValue], to stmt: OpaquePointer?) throws {
        let expected = Int(sqlite3_bind_parameter_count(stmt))
        guard params.count == expected else {
            throw FigError.database("绑定参数数量不匹配：期望 \(expected)，实际 \(params.count)")
        }
        for (index, value) in params.enumerated() {
            let idx = Int32(index + 1)
            let rc: Int32
            switch value {
            case .null:
                rc = sqlite3_bind_null(stmt, idx)
            case .integer(let v):
                rc = sqlite3_bind_int64(stmt, idx, v)
            case .real(let v):
                rc = sqlite3_bind_double(stmt, idx, v)
            case .text(let s):
                rc = sqlite3_bind_text(stmt, idx, s, -1, sqliteTransient)
            case .blob(let d):
                rc = d.withUnsafeBytes { raw in
                    sqlite3_bind_blob(stmt, idx, raw.baseAddress, Int32(d.count), sqliteTransient)
                }
            }
            if rc != SQLITE_OK {
                throw FigError.database("参数绑定失败：\(errorMessage())")
            }
        }
    }

    private func readRow(_ stmt: OpaquePointer) -> SQLiteRow {
        let count = Int(sqlite3_column_count(stmt))
        var values: [SQLiteValue] = []
        values.reserveCapacity(count)
        for i in 0..<count {
            switch sqlite3_column_type(stmt, Int32(i)) {
            case SQLITE_INTEGER:
                values.append(.integer(sqlite3_column_int64(stmt, Int32(i))))
            case SQLITE_FLOAT:
                values.append(.real(sqlite3_column_double(stmt, Int32(i))))
            case SQLITE_TEXT:
                if let c = sqlite3_column_text(stmt, Int32(i)) {
                    values.append(.text(String(cString: c)))
                } else {
                    values.append(.null)
                }
            case SQLITE_BLOB:
                let len = Int(sqlite3_column_bytes(stmt, Int32(i)))
                if let bytes = sqlite3_column_blob(stmt, Int32(i)), len > 0 {
                    values.append(.blob(Data(bytes: bytes, count: len)))
                } else {
                    values.append(.blob(Data()))
                }
            default:
                values.append(.null)
            }
        }
        return SQLiteRow(values: values)
    }
}
