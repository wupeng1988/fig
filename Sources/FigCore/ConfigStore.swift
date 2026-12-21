import Foundation

public struct AccountInfo: Equatable, Sendable {
    public let accountID: String
    public var displayName: String
    public var dataRootOverride: String?
    public var addedAt: Int64
    public var lastSyncAt: Int64

    public init(accountID: String, displayName: String, dataRootOverride: String? = nil, addedAt: Int64 = 0, lastSyncAt: Int64 = 0) {
        self.accountID = accountID
        self.displayName = displayName
        self.dataRootOverride = dataRootOverride
        self.addedAt = addedAt
        self.lastSyncAt = lastSyncAt
    }
}

public final class ConfigStore {
    public let db: SQLiteDatabase
    public let paths: FigPaths

    public static let defaultRemoteRoot = "/fig-backups"

    public init(paths: FigPaths = FigPaths()) throws {
        self.paths = paths
        try paths.ensureAppSupport()
        self.db = try SQLiteDatabase(path: paths.configDB)
        try migrate()
    }

    deinit {
        db.close()
    }

    private func migrate() throws {
        try db.executeScript("""
        CREATE TABLE IF NOT EXISTS settings (
          key   TEXT PRIMARY KEY,
          value TEXT NOT NULL
        );
        CREATE TABLE IF NOT EXISTS account (
          account_id         TEXT PRIMARY KEY,
          display_name       TEXT NOT NULL DEFAULT '',
          data_root_override TEXT,
          added_at           INTEGER NOT NULL DEFAULT 0,
          last_sync_at       INTEGER NOT NULL DEFAULT 0
        );
        CREATE TABLE IF NOT EXISTS cloud_backup_record (
          id           INTEGER PRIMARY KEY,
          account_id   TEXT NOT NULL,
          file_name    TEXT NOT NULL,
          mode         TEXT NOT NULL,
          size         INTEGER NOT NULL DEFAULT 0,
          sha256       TEXT NOT NULL DEFAULT '',
          status       TEXT NOT NULL DEFAULT 'uploaded',
          remote_path  TEXT NOT NULL DEFAULT '',
          remote_file_id TEXT NOT NULL DEFAULT '',
          created_at   INTEGER NOT NULL,
          uploaded_at  INTEGER NOT NULL DEFAULT 0,
          error        TEXT NOT NULL DEFAULT ''
        );
        CREATE TABLE IF NOT EXISTS cloud_delete_queue (
          id           INTEGER PRIMARY KEY,
          account_id   TEXT NOT NULL,
          remote_path  TEXT NOT NULL,
          remote_file_id TEXT NOT NULL DEFAULT '',
          file_name    TEXT NOT NULL DEFAULT '',
          attempts     INTEGER NOT NULL DEFAULT 0,
          last_error   TEXT NOT NULL DEFAULT '',
          created_at   INTEGER NOT NULL
        );
        """)
    }

    // MARK: - Settings

    public func string(for key: String) -> String? {
        (try? db.queryOne("SELECT value FROM settings WHERE key = ?", [.text(key)]))?.string(0)
    }

    public func setString(_ value: String?, for key: String) throws {
        if let value {
            try db.execute("INSERT INTO settings(key, value) VALUES (?, ?) ON CONFLICT(key) DO UPDATE SET value = excluded.value", [.text(key), .text(value)])
        } else {
            try db.execute("DELETE FROM settings WHERE key = ?", [.text(key)])
        }
    }

    public func bool(for key: String, default defaultValue: Bool = false) -> Bool {
        guard let raw = string(for: key) else { return defaultValue }
        return raw == "1" || raw.lowercased() == "true" || raw.lowercased() == "yes"
    }

    public func setBool(_ value: Bool, for key: String) throws {
        try setString(value ? "1" : "0", for: key)
    }

    public func int(for key: String, default defaultValue: Int = 0) -> Int {
        guard let raw = string(for: key), let value = Int(raw) else { return defaultValue }
        return value
    }

    public func setInt(_ value: Int, for key: String) throws {
        try setString(String(value), for: key)
    }

    // MARK: - Storage root

    public var storageRoot: URL {
        get {
            if let raw = string(for: SettingsKey.storageRoot), !raw.isEmpty {
                return URL(fileURLWithPath: raw, isDirectory: true)
            }
            return paths.defaultDataRoot
        }
        set {
            try? setString(newValue.path, for: SettingsKey.storageRoot)
        }
    }

    public func storageRoot(for accountID: String) -> URL {
        if let account = account(accountID), let override = account.dataRootOverride, !override.isEmpty {
            return URL(fileURLWithPath: override, isDirectory: true)
        }
        return storageRoot
    }

    // MARK: - Accounts

    public func account(_ accountID: String) -> AccountInfo? {
        guard let row = try? db.queryOne(
            "SELECT account_id, display_name, data_root_override, added_at, last_sync_at FROM account WHERE account_id = ?",
            [.text(accountID)]
        ) else { return nil }
        return AccountInfo(
            accountID: row.stringValue(0),
            displayName: row.stringValue(1),
            dataRootOverride: row.string(2),
            addedAt: row.int64(3),
            lastSyncAt: row.int64(4)
        )
    }

    public func accounts() -> [AccountInfo] {
        let rows = (try? db.query("SELECT account_id, display_name, data_root_override, added_at, last_sync_at FROM account ORDER BY account_id")) ?? []
        return rows.map {
            AccountInfo(
                accountID: $0.stringValue(0),
                displayName: $0.stringValue(1),
                dataRootOverride: $0.string(2),
                addedAt: $0.int64(3),
                lastSyncAt: $0.int64(4)
            )
        }
    }

    public func upsertAccount(_ account: AccountInfo) throws {
        try db.execute(
            """
            INSERT INTO account(account_id, display_name, data_root_override, added_at, last_sync_at)
            VALUES (?, ?, ?, ?, ?)
            ON CONFLICT(account_id) DO UPDATE SET
              display_name = excluded.display_name,
              data_root_override = excluded.data_root_override,
              last_sync_at = MAX(account.last_sync_at, excluded.last_sync_at)
            """,
            [
                .text(account.accountID),
                .text(account.displayName),
                account.dataRootOverride.map { .text($0) } ?? .null,
                .integer(account.addedAt == 0 ? Int64(Date().timeIntervalSince1970) : account.addedAt),
                .integer(account.lastSyncAt),
            ]
        )
    }

    public func updateAccountDisplayName(accountID: String, displayName: String) throws {
        try db.execute("UPDATE account SET display_name = ? WHERE account_id = ?", [.text(displayName), .text(accountID)])
    }

    public func touchAccountSync(_ accountID: String, at timestamp: Int64 = Int64(Date().timeIntervalSince1970)) throws {
        try db.execute("UPDATE account SET last_sync_at = ? WHERE account_id = ?", [.integer(timestamp), .text(accountID)])
    }
}

public enum SettingsKey {
    public static let storageRoot = "storage_root"
    public static let syncOfficialAccounts = "sync_official_accounts"
    public static let syncWeComUsers = "sync_wecom_users"
    public static let autoBackupAfterSync = "auto_backup_after_sync"
    public static let aliyunBackupEnabled = "aliyun_backup_enabled"
    public static let cloudRemoteRoot = "cloud_remote_root"
    public static let cloudBackupMode = "cloud_backup_mode"        // full | db
    public static let cloudRetentionCount = "cloud_retention_count" // default 7
    public static let cloudTempDir = "cloud_temp_dir"
    public static let exportPageSizeMB = "export_page_size_mb"      // legacy
    public static let exportMessagesPerPage = "export_messages_per_page" // default 100
    public static let dataProtectionEnabled = "data_protection_enabled"
    public static let voiceTranscriptionEnabled = "voice_transcription_enabled"
    public static let imageOCREnabled = "image_ocr_enabled"
    public static let lastSelectedAccount = "last_selected_account"
    public static let onboardingCompleted = "onboarding_completed"
    public static let attachmentShowThumbnails = "attachment_show_thumbnails"
}

// MARK: - 云盘备份记录与删除队列

public struct CloudBackupRecord: Equatable, Sendable {
    public var id: Int64
    public var accountID: String
    public var fileName: String
    public var mode: String
    public var size: Int64
    public var sha256: String
    public var status: String
    public var remotePath: String
    public var remoteFileID: String
    public var createdAt: Int64
    public var uploadedAt: Int64
    public var error: String

    public init(id: Int64 = 0, accountID: String, fileName: String, mode: String, size: Int64, sha256: String, status: String = "uploaded", remotePath: String = "", remoteFileID: String = "", createdAt: Int64 = 0, uploadedAt: Int64 = 0, error: String = "") {
        self.id = id
        self.accountID = accountID
        self.fileName = fileName
        self.mode = mode
        self.size = size
        self.sha256 = sha256
        self.status = status
        self.remotePath = remotePath
        self.remoteFileID = remoteFileID
        self.createdAt = createdAt
        self.uploadedAt = uploadedAt
        self.error = error
    }
}

public struct PendingCloudDelete: Equatable, Sendable {
    public var id: Int64
    public var accountID: String
    public var remotePath: String
    public var remoteFileID: String
    public var fileName: String
    public var attempts: Int
    public var lastError: String
    public var createdAt: Int64
}

extension ConfigStore {
    public func addCloudBackupRecord(_ record: CloudBackupRecord) throws -> Int64 {
        try db.execute(
            """
            INSERT INTO cloud_backup_record(account_id, file_name, mode, size, sha256, status,
              remote_path, remote_file_id, created_at, uploaded_at, error)
            VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
            """,
            [
                .text(record.accountID), .text(record.fileName), .text(record.mode), .integer(record.size),
                .text(record.sha256), .text(record.status), .text(record.remotePath),
                .text(record.remoteFileID), .integer(record.createdAt), .integer(record.uploadedAt),
                .text(record.error),
            ]
        )
        return db.lastInsertRowID()
    }

    public func cloudBackupRecords(accountID: String? = nil) -> [CloudBackupRecord] {
        let sql = """
            SELECT id, account_id, file_name, mode, size, sha256, status, remote_path, remote_file_id,
                   created_at, uploaded_at, error
            FROM cloud_backup_record
            \(accountID != nil ? "WHERE account_id = ?" : "")
            ORDER BY created_at DESC, id DESC
            """
        let rows = (try? db.query(sql, accountID.map { [.text($0)] } ?? [])) ?? []
        return rows.map {
            CloudBackupRecord(
                id: $0.int64(0), accountID: $0.stringValue(1), fileName: $0.stringValue(2),
                mode: $0.stringValue(3), size: $0.int64(4), sha256: $0.stringValue(5),
                status: $0.stringValue(6), remotePath: $0.stringValue(7),
                remoteFileID: $0.stringValue(8), createdAt: $0.int64(9),
                uploadedAt: $0.int64(10), error: $0.stringValue(11)
            )
        }
    }

    public func addPendingCloudDelete(accountID: String, remotePath: String, remoteFileID: String = "", fileName: String = "", error: String = "") throws {
        try db.execute(
            "INSERT INTO cloud_delete_queue(account_id, remote_path, remote_file_id, file_name, attempts, last_error, created_at) VALUES (?, ?, ?, ?, 0, ?, ?)",
            [.text(accountID), .text(remotePath), .text(remoteFileID), .text(fileName), .text(error), .integer(Int64(Date().timeIntervalSince1970))]
        )
    }

    public func pendingCloudDeletes(accountID: String? = nil) -> [PendingCloudDelete] {
        let sql = "SELECT id, account_id, remote_path, remote_file_id, file_name, attempts, last_error, created_at FROM cloud_delete_queue \(accountID != nil ? "WHERE account_id = ?" : "") ORDER BY id ASC"
        let rows = (try? db.query(sql, accountID.map { [.text($0)] } ?? [])) ?? []
        return rows.map {
            PendingCloudDelete(
                id: $0.int64(0), accountID: $0.stringValue(1), remotePath: $0.stringValue(2),
                remoteFileID: $0.stringValue(3), fileName: $0.stringValue(4),
                attempts: Int($0.int64(5)), lastError: $0.stringValue(6), createdAt: $0.int64(7)
            )
        }
    }

    public func removePendingCloudDelete(id: Int64) throws {
        try db.execute("DELETE FROM cloud_delete_queue WHERE id = ?", [.integer(id)])
    }

    public func markPendingCloudDeleteFailed(id: Int64, error: String) throws {
        try db.execute("UPDATE cloud_delete_queue SET attempts = attempts + 1, last_error = ? WHERE id = ?", [.text(error), .integer(id)])
    }
}
