import Foundation

public enum AccountSchema {
    public static let currentVersion = 3

    public static let v1 = """
    CREATE TABLE IF NOT EXISTS schema_migrations (
      version     INTEGER PRIMARY KEY,
      applied_at  INTEGER NOT NULL,
      description TEXT NOT NULL
    );

    CREATE TABLE IF NOT EXISTS meta (
      key   TEXT PRIMARY KEY,
      value TEXT NOT NULL
    );

    CREATE TABLE IF NOT EXISTS conversation (
      id              INTEGER PRIMARY KEY,
      username        TEXT NOT NULL UNIQUE,
      kind            TEXT NOT NULL,
      display_name    TEXT NOT NULL DEFAULT '',
      remark          TEXT NOT NULL DEFAULT '',
      nick_name       TEXT NOT NULL DEFAULT '',
      avatar_sha256   TEXT,
      last_timestamp  INTEGER NOT NULL DEFAULT 0,
      sort_timestamp  INTEGER NOT NULL DEFAULT 0,
      summary         TEXT NOT NULL DEFAULT '',
      source_type     INTEGER NOT NULL DEFAULT 0,
      included        INTEGER NOT NULL DEFAULT 1,
      extra_json      TEXT NOT NULL DEFAULT '{}',
      created_at      INTEGER NOT NULL,
      updated_at      INTEGER NOT NULL
    );
    CREATE INDEX IF NOT EXISTS idx_conversation_sort ON conversation(sort_timestamp DESC);

    CREATE TABLE IF NOT EXISTS contact (
      username       TEXT PRIMARY KEY,
      display_name   TEXT NOT NULL DEFAULT '',
      nick_name      TEXT NOT NULL DEFAULT '',
      remark         TEXT NOT NULL DEFAULT '',
      kind           TEXT NOT NULL DEFAULT 'unknown',
      avatar_sha256  TEXT,
      extra_json     TEXT NOT NULL DEFAULT '{}',
      updated_at     INTEGER NOT NULL
    );

    CREATE TABLE IF NOT EXISTS conversation_member (
      conversation_id INTEGER NOT NULL REFERENCES conversation(id),
      username        TEXT NOT NULL,
      display_name    TEXT NOT NULL DEFAULT '',
      extra_json      TEXT NOT NULL DEFAULT '{}',
      updated_at      INTEGER NOT NULL,
      PRIMARY KEY (conversation_id, username)
    );

    CREATE TABLE IF NOT EXISTS source_message (
      id                     INTEGER PRIMARY KEY,
      conversation_id        INTEGER NOT NULL REFERENCES conversation(id),
      source_db              TEXT NOT NULL,
      source_table           TEXT NOT NULL,
      source_local_id        INTEGER NOT NULL,
      server_id              TEXT NOT NULL DEFAULT '',
      sort_seq               INTEGER NOT NULL DEFAULT 0,
      create_time            INTEGER NOT NULL DEFAULT 0,
      raw_type               INTEGER NOT NULL DEFAULT 0,
      raw_status             INTEGER NOT NULL DEFAULT 0,
      raw_upload_status      INTEGER NOT NULL DEFAULT 0,
      raw_download_status    INTEGER NOT NULL DEFAULT 0,
      raw_content            TEXT,
      raw_content_blob       BLOB,
      raw_compress_content   BLOB,
      raw_packed_info        BLOB,
      raw_source             TEXT,
      raw_extra_json         TEXT NOT NULL DEFAULT '{}',
      content_hash           TEXT NOT NULL,
      fetched_at             INTEGER NOT NULL,
      parser_version         INTEGER NOT NULL DEFAULT 0,
      UNIQUE (conversation_id, source_db, source_table, source_local_id)
    );
    CREATE INDEX IF NOT EXISTS idx_source_message_conv_seq ON source_message(conversation_id, sort_seq, source_local_id);
    CREATE INDEX IF NOT EXISTS idx_source_message_server ON source_message(server_id);

    CREATE TABLE IF NOT EXISTS message (
      id                INTEGER PRIMARY KEY,
      conversation_id   INTEGER NOT NULL REFERENCES conversation(id),
      source_message_id INTEGER NOT NULL UNIQUE REFERENCES source_message(id),
      server_id         TEXT NOT NULL DEFAULT '',
      sort_seq          INTEGER NOT NULL,
      local_id          INTEGER NOT NULL,
      create_time       INTEGER NOT NULL,
      sender_username   TEXT NOT NULL DEFAULT '',
      direction         TEXT NOT NULL DEFAULT 'unknown',
      type_raw          INTEGER NOT NULL,
      type_base         INTEGER NOT NULL,
      subtype           INTEGER NOT NULL DEFAULT 0,
      category          TEXT NOT NULL DEFAULT 'unknown',
      payload_json      TEXT NOT NULL DEFAULT '{}',
      search_text       TEXT NOT NULL DEFAULT '',
      status            TEXT NOT NULL DEFAULT 'ok',
      parser_version    INTEGER NOT NULL,
      source_present    INTEGER NOT NULL DEFAULT 1,
      created_at        INTEGER NOT NULL,
      updated_at        INTEGER NOT NULL
    );
    CREATE UNIQUE INDEX IF NOT EXISTS idx_message_source ON message(source_message_id);
    CREATE INDEX IF NOT EXISTS idx_message_conv_time ON message(conversation_id, sort_seq, local_id);
    CREATE INDEX IF NOT EXISTS idx_message_time ON message(create_time);
    CREATE INDEX IF NOT EXISTS idx_message_category ON message(conversation_id, category, create_time);
    CREATE INDEX IF NOT EXISTS idx_message_server ON message(server_id);

    CREATE TABLE IF NOT EXISTS attachment (
      id              INTEGER PRIMARY KEY,
      message_id      INTEGER NOT NULL REFERENCES message(id),
      role            TEXT NOT NULL DEFAULT 'main',
      kind            TEXT NOT NULL,
      sha256          TEXT,
      stored_rel_path TEXT,
      size            INTEGER NOT NULL DEFAULT 0,
      mime            TEXT NOT NULL DEFAULT '',
      original_name   TEXT NOT NULL DEFAULT '',
      source_rel_path TEXT NOT NULL DEFAULT '',
      width           INTEGER,
      height          INTEGER,
      duration_ms     INTEGER,
      status          TEXT NOT NULL DEFAULT 'pending',
      transcription   TEXT NOT NULL DEFAULT '',
      ocr_text        TEXT NOT NULL DEFAULT '',
      extra_json      TEXT NOT NULL DEFAULT '{}',
      created_at      INTEGER NOT NULL,
      updated_at      INTEGER NOT NULL
    );
    CREATE INDEX IF NOT EXISTS idx_attachment_message ON attachment(message_id);
    CREATE INDEX IF NOT EXISTS idx_attachment_sha ON attachment(sha256);
    CREATE INDEX IF NOT EXISTS idx_attachment_kind ON attachment(kind, status);

    CREATE TABLE IF NOT EXISTS sync_state (
      conversation_id      INTEGER PRIMARY KEY REFERENCES conversation(id),
      last_sort_seq        INTEGER NOT NULL DEFAULT 0,
      last_local_id        INTEGER NOT NULL DEFAULT 0,
      last_synced_at       INTEGER NOT NULL DEFAULT 0,
      last_source_db       TEXT NOT NULL DEFAULT '',
      backfill_done        INTEGER NOT NULL DEFAULT 0,
      error                TEXT NOT NULL DEFAULT ''
    );

    CREATE TABLE IF NOT EXISTS sync_run (
      id           INTEGER PRIMARY KEY,
      started_at   INTEGER NOT NULL,
      finished_at  INTEGER,
      status       TEXT NOT NULL,
      trigger      TEXT NOT NULL,
      stats_json   TEXT NOT NULL DEFAULT '{}',
      error        TEXT NOT NULL DEFAULT ''
    );

    CREATE TABLE IF NOT EXISTS search_document (
      message_id      INTEGER PRIMARY KEY REFERENCES message(id),
      conversation_id INTEGER NOT NULL,
      content         TEXT NOT NULL DEFAULT ''
    );

    CREATE VIRTUAL TABLE IF NOT EXISTS message_fts USING fts5(
      content,
      message_id UNINDEXED,
      conversation_id UNINDEXED,
      tokenize='trigram'
    );
    """

    public static let v2 = """
    CREATE TABLE IF NOT EXISTS attachment_retry (
      attachment_id   INTEGER PRIMARY KEY,
      attempts        INTEGER NOT NULL DEFAULT 0,
      last_attempt_at INTEGER NOT NULL DEFAULT 0,
      last_error      TEXT NOT NULL DEFAULT ''
    );
    """

    public static let v3 = """
    CREATE TABLE IF NOT EXISTS media_hash_cache (
      relative_path TEXT PRIMARY KEY,
      size          INTEGER NOT NULL,
      mtime_us      INTEGER NOT NULL,
      md5           TEXT NOT NULL,
      sha256        TEXT NOT NULL
    );

    CREATE INDEX IF NOT EXISTS idx_attachment_status_id ON attachment(status, id);
    CREATE INDEX IF NOT EXISTS idx_attachment_message_role_kind ON attachment(message_id, role, kind);

    -- 重建 FTS 映射，使 rowid == message_id，便于 O(log n) 删除/更新
    DELETE FROM message_fts;
    INSERT INTO message_fts(rowid, content, message_id, conversation_id)
      SELECT message_id, content, message_id, conversation_id FROM search_document;
    """

    public static func migrate(_ db: SQLiteDatabase) throws {
        let current = try db.userVersion()
        guard current < currentVersion else { return }
        try db.transaction {
            if current < 1 {
                try db.executeScript(v1)
                try db.execute(
                    "INSERT OR IGNORE INTO schema_migrations(version, applied_at, description) VALUES (1, ?, ?)",
                    [.integer(Int64(Date().timeIntervalSince1970)), .text("initial schema")]
                )
                try db.execute(
                    "INSERT OR REPLACE INTO meta(key, value) VALUES ('schema_version', '1')"
                )
                try db.setUserVersion(1)
            }
            if current < 2 {
                try db.executeScript(v2)
                try db.execute(
                    "INSERT OR IGNORE INTO schema_migrations(version, applied_at, description) VALUES (2, ?, ?)",
                    [.integer(Int64(Date().timeIntervalSince1970)), .text("attachment retry tracking")]
                )
                try db.execute(
                    "INSERT OR REPLACE INTO meta(key, value) VALUES ('schema_version', '2')"
                )
                try db.setUserVersion(2)
            }
            if current < 3 {
                // ALTER TABLE ADD COLUMN 不幂等（sqlcipher_export 等导出可能重置 user_version），先检查列是否存在
                let existingColumns = Set(try db.columnNames(table: "attachment"))
                let requiredColumns: [(String, String)] = [
                    ("transcription_attempts", "INTEGER NOT NULL DEFAULT 0"),
                    ("transcription_attempted_at", "INTEGER NOT NULL DEFAULT 0"),
                    ("ocr_attempts", "INTEGER NOT NULL DEFAULT 0"),
                    ("ocr_attempted_at", "INTEGER NOT NULL DEFAULT 0"),
                ]
                for (name, definition) in requiredColumns where !existingColumns.contains(name) {
                    try db.execute("ALTER TABLE attachment ADD COLUMN \(name) \(definition)")
                }
                try db.executeScript(v3)
                try db.execute(
                    "INSERT OR IGNORE INTO schema_migrations(version, applied_at, description) VALUES (3, ?, ?)",
                    [.integer(Int64(Date().timeIntervalSince1970)), .text("post-process attempts, CAS hash cache, FTS rowid mapping")]
                )
                try db.execute(
                    "INSERT OR REPLACE INTO meta(key, value) VALUES ('schema_version', '3')"
                )
                try db.setUserVersion(3)
            }
        }
    }
}
