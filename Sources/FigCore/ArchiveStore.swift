import Foundation

public final class ArchiveStore {
    public let accountID: String
    public let accountDirectory: URL
    public let db: SQLiteDatabase
    public let media: MediaStore

    public init(accountID: String, accountDirectory: URL, password: String? = nil) throws {
        self.accountID = accountID
        self.accountDirectory = accountDirectory
        self.media = MediaStore(accountDirectory: accountDirectory)
        try FileManager.default.createDirectory(at: accountDirectory, withIntermediateDirectories: true)
        let dbURL = FigPaths.databaseURL(accountDirectory: accountDirectory)
        self.db = try SQLiteDatabase(path: dbURL, password: password)
        try db.execute("PRAGMA journal_mode = WAL")
        try db.execute("PRAGMA synchronous = NORMAL")
        try AccountSchema.migrate(db)
        try media.ensureDirectories()
    }

    deinit {
        db.close()
    }

    // MARK: - Conversations & contacts

    @discardableResult
    public func upsertConversation(
        username: String,
        kind: String,
        displayName: String,
        remark: String = "",
        nickName: String = "",
        avatarSha256: String? = nil,
        lastTimestamp: Int64 = 0,
        sortTimestamp: Int64 = 0,
        summary: String = "",
        sourceType: Int64 = 0,
        included: Bool = true,
        extraJSON: String = "{}"
    ) throws -> Int64 {
        let now = Int64(Date().timeIntervalSince1970)
        try db.execute(
            """
            INSERT INTO conversation(username, kind, display_name, remark, nick_name, avatar_sha256,
                                     last_timestamp, sort_timestamp, summary, source_type, included,
                                     extra_json, created_at, updated_at)
            VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
            ON CONFLICT(username) DO UPDATE SET
              kind = excluded.kind,
              display_name = CASE WHEN excluded.display_name <> '' THEN excluded.display_name ELSE conversation.display_name END,
              remark = excluded.remark,
              nick_name = excluded.nick_name,
              avatar_sha256 = COALESCE(excluded.avatar_sha256, conversation.avatar_sha256),
              last_timestamp = MAX(conversation.last_timestamp, excluded.last_timestamp),
              sort_timestamp = MAX(conversation.sort_timestamp, excluded.sort_timestamp),
              summary = CASE WHEN excluded.summary <> '' THEN excluded.summary ELSE conversation.summary END,
              source_type = excluded.source_type,
              included = excluded.included,
              extra_json = excluded.extra_json,
              updated_at = excluded.updated_at
            """,
            [
                .text(username), .text(kind), .text(displayName), .text(remark), .text(nickName),
                avatarSha256.map { .text($0) } ?? .null,
                .integer(lastTimestamp), .integer(sortTimestamp), .text(summary),
                .integer(sourceType), .integer(included ? 1 : 0), .text(extraJSON),
                .integer(now), .integer(now),
            ]
        )
        let row = try db.queryOne("SELECT id FROM conversation WHERE username = ?", [.text(username)])
        return row?.int64(0) ?? 0
    }

    public func setConversationIncluded(conversationID: Int64, included: Bool) throws {
        try db.execute("UPDATE conversation SET included = ?, updated_at = ? WHERE id = ?", [
            .integer(included ? 1 : 0), .integer(Int64(Date().timeIntervalSince1970)), .integer(conversationID),
        ])
    }

    public func updateConversationLast(conversationID: Int64, timestamp: Int64, summary: String) throws {
        try db.execute(
            """
            UPDATE conversation SET
              last_timestamp = CASE WHEN ? > last_timestamp THEN ? ELSE last_timestamp END,
              sort_timestamp = CASE WHEN ? > sort_timestamp THEN ? ELSE sort_timestamp END,
              summary = CASE WHEN ? > last_timestamp THEN ? ELSE summary END,
              updated_at = ?
            WHERE id = ?
            """,
            [
                .integer(timestamp), .integer(timestamp), .integer(timestamp), .integer(timestamp),
                .integer(timestamp), .text(summary), .integer(Int64(Date().timeIntervalSince1970)), .integer(conversationID),
            ]
        )
    }

    public func upsertContact(
        username: String,
        displayName: String,
        nickName: String,
        remark: String,
        kind: String,
        avatarSha256: String? = nil,
        extraJSON: String = "{}"
    ) throws {
        try db.execute(
            """
            INSERT INTO contact(username, display_name, nick_name, remark, kind, avatar_sha256, extra_json, updated_at)
            VALUES (?, ?, ?, ?, ?, ?, ?, ?)
            ON CONFLICT(username) DO UPDATE SET
              display_name = excluded.display_name,
              nick_name = excluded.nick_name,
              remark = excluded.remark,
              kind = excluded.kind,
              avatar_sha256 = COALESCE(excluded.avatar_sha256, contact.avatar_sha256),
              extra_json = excluded.extra_json,
              updated_at = excluded.updated_at
            """,
            [
                .text(username), .text(displayName), .text(nickName), .text(remark), .text(kind),
                avatarSha256.map { .text($0) } ?? .null, .text(extraJSON),
                .integer(Int64(Date().timeIntervalSince1970)),
            ]
        )
    }

    public func conversations(onlyIncluded: Bool = false) throws -> [Conversation] {
        let sql = """
            SELECT id, username, kind, display_name, remark, nick_name, avatar_sha256,
                   last_timestamp, sort_timestamp, summary, source_type, included, extra_json,
                   created_at, updated_at
            FROM conversation
            \(onlyIncluded ? "WHERE included = 1" : "")
            ORDER BY sort_timestamp DESC, last_timestamp DESC, id ASC
            """
        return try db.query(sql).map(Self.decodeConversation)
    }

    public func conversation(id: Int64) throws -> Conversation? {
        let row = try db.queryOne(
            """
            SELECT id, username, kind, display_name, remark, nick_name, avatar_sha256,
                   last_timestamp, sort_timestamp, summary, source_type, included, extra_json,
                   created_at, updated_at
            FROM conversation WHERE id = ?
            """,
            [.integer(id)]
        )
        return row.map(Self.decodeConversation)
    }

    public func conversation(username: String) throws -> Conversation? {
        let row = try db.queryOne(
            """
            SELECT id, username, kind, display_name, remark, nick_name, avatar_sha256,
                   last_timestamp, sort_timestamp, summary, source_type, included, extra_json,
                   created_at, updated_at
            FROM conversation WHERE username = ?
            """,
            [.text(username)]
        )
        return row.map(Self.decodeConversation)
    }

    public func conversationCount() throws -> Int {
        Int(try db.queryOne("SELECT COUNT(*) FROM conversation")?.int64(0) ?? 0)
    }

    private static func decodeConversation(_ row: SQLiteRow) -> Conversation {
        Conversation(
            id: row.int64(0),
            username: row.stringValue(1),
            kind: row.stringValue(2),
            displayName: row.stringValue(3),
            remark: row.stringValue(4),
            nickName: row.stringValue(5),
            avatarSha256: row.string(6),
            lastTimestamp: row.int64(7),
            sortTimestamp: row.int64(8),
            summary: row.stringValue(9),
            sourceType: row.int64(10),
            included: row.int64(11) != 0,
            extraJSON: row.stringValue(12),
            createdAt: row.int64(13),
            updatedAt: row.int64(14)
        )
    }

    // MARK: - Source messages

    @discardableResult
    public func upsertSourceMessage(conversationID: Int64, raw: RawSourceMessage) throws -> (id: Int64, changed: Bool) {
        let existing = try db.queryOne(
            "SELECT id, content_hash FROM source_message WHERE conversation_id = ? AND source_db = ? AND source_table = ? AND source_local_id = ?",
            [.integer(conversationID), .text(raw.sourceDB), .text(raw.sourceTable), .integer(raw.localID)]
        )
        let now = Int64(Date().timeIntervalSince1970)
        if let existing {
            let id = existing.int64(0)
            let oldHash = existing.stringValue(1)
            if oldHash == raw.contentHash {
                return (id, false)
            }
            try db.execute(
                """
                UPDATE source_message SET
                  server_id = ?, sort_seq = ?, create_time = ?, raw_type = ?, raw_status = ?,
                  raw_upload_status = ?, raw_download_status = ?, raw_content = ?,
                  raw_content_blob = ?, raw_compress_content = ?, raw_packed_info = ?,
                  raw_source = ?, raw_extra_json = ?, content_hash = ?, fetched_at = ?
                WHERE id = ?
                """,
                [
                    .text(raw.serverID), .integer(raw.sortSeq), .integer(raw.createTime), .integer(raw.rawType),
                    .integer(raw.rawStatus), .integer(raw.rawUploadStatus), .integer(raw.rawDownloadStatus),
                    raw.contentText.map { .text($0) } ?? .null,
                    raw.contentBlob.map { .blob($0) } ?? .null,
                    raw.compressContent.map { .blob($0) } ?? .null,
                    raw.packedInfo.map { .blob($0) } ?? .null,
                    raw.rawSource.map { .text($0) } ?? .null,
                    .text(raw.extraJSON), .text(raw.contentHash), .integer(now), .integer(id),
                ]
            )
            return (id, true)
        }
        try db.execute(
            """
            INSERT INTO source_message(conversation_id, source_db, source_table, source_local_id,
              server_id, sort_seq, create_time, raw_type, raw_status, raw_upload_status,
              raw_download_status, raw_content, raw_content_blob, raw_compress_content,
              raw_packed_info, raw_source, raw_extra_json, content_hash, fetched_at, parser_version)
            VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, 0)
            """,
            [
                .integer(conversationID), .text(raw.sourceDB), .text(raw.sourceTable), .integer(raw.localID),
                .text(raw.serverID), .integer(raw.sortSeq), .integer(raw.createTime), .integer(raw.rawType),
                .integer(raw.rawStatus), .integer(raw.rawUploadStatus), .integer(raw.rawDownloadStatus),
                raw.contentText.map { .text($0) } ?? .null,
                raw.contentBlob.map { .blob($0) } ?? .null,
                raw.compressContent.map { .blob($0) } ?? .null,
                raw.packedInfo.map { .blob($0) } ?? .null,
                raw.rawSource.map { .text($0) } ?? .null,
                .text(raw.extraJSON), .text(raw.contentHash), .integer(now),
            ]
        )
        return (db.lastInsertRowID(), true)
    }

    // MARK: - Messages

    @discardableResult
    public func upsertMessage(
        conversationID: Int64,
        sourceMessageID: Int64,
        raw: RawSourceMessage,
        decoded: DecodedMessage
    ) throws -> Int64 {
        let now = Int64(Date().timeIntervalSince1970)
        let existing = try db.queryOne("SELECT id FROM message WHERE source_message_id = ?", [.integer(sourceMessageID)])
        let messageID: Int64

        if let existing {
            messageID = existing.int64(0)
            try db.execute(
                """
                UPDATE message SET
                  conversation_id = ?, server_id = ?, sort_seq = ?, local_id = ?, create_time = ?,
                  sender_username = ?, direction = ?, type_raw = ?, type_base = ?, subtype = ?,
                  category = ?, payload_json = ?, search_text = ?, status = ?, parser_version = ?,
                  source_present = 1, updated_at = ?
                WHERE id = ?
                """,
                [
                    .integer(conversationID), .text(raw.serverID), .integer(raw.sortSeq), .integer(raw.localID),
                    .integer(raw.createTime), .text(decoded.senderUsername), .text(decoded.direction),
                    .integer(raw.rawType), .integer(decoded.typeBase), .integer(decoded.subtype),
                    .text(decoded.category), .text(decoded.payloadJSON), .text(decoded.searchText),
                    .text(decoded.status), .integer(Int64(decoded.parserVersion)), .integer(now), .integer(messageID),
                ]
            )
        } else {
            try db.execute(
                """
                INSERT INTO message(conversation_id, source_message_id, server_id, sort_seq, local_id,
                  create_time, sender_username, direction, type_raw, type_base, subtype, category,
                  payload_json, search_text, status, parser_version, source_present, created_at, updated_at)
                VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, 1, ?, ?)
                """,
                [
                    .integer(conversationID), .integer(sourceMessageID), .text(raw.serverID),
                    .integer(raw.sortSeq), .integer(raw.localID), .integer(raw.createTime),
                    .text(decoded.senderUsername), .text(decoded.direction), .integer(raw.rawType),
                    .integer(decoded.typeBase), .integer(decoded.subtype), .text(decoded.category),
                    .text(decoded.payloadJSON), .text(decoded.searchText), .text(decoded.status),
                    .integer(Int64(decoded.parserVersion)), .integer(now), .integer(now),
                ]
            )
            messageID = db.lastInsertRowID()
        }

        // Update source parser_version
        try db.execute("UPDATE source_message SET parser_version = ? WHERE id = ?", [
            .integer(Int64(decoded.parserVersion)), .integer(sourceMessageID),
        ])

        // 附件先落库再刷新搜索文档，确保保留的转写/OCR 文本（重新解析时来自旧附件）仍可被搜索到。
        try replaceAttachments(messageID: messageID, attachments: decoded.attachments, now: now)
        try refreshSearchDocumentForMessage(messageID: messageID)
        return messageID
    }

    public func updateSearchDocument(messageID: Int64, conversationID: Int64, content: String) throws {
        let old = try db.queryOne(
            "SELECT content, conversation_id FROM search_document WHERE message_id = ?",
            [.integer(messageID)]
        )
        let normalized = content.trimmingCharacters(in: .whitespacesAndNewlines)
        if normalized.isEmpty {
            if old != nil {
                try db.execute("DELETE FROM search_document WHERE message_id = ?", [.integer(messageID)])
                try db.execute("DELETE FROM message_fts WHERE rowid = ?", [.integer(messageID)])
            }
            return
        }
        // 内容未变化时跳过写库与 FTS 重建（消息重同步/重复解析场景较多）。
        if let old, old.stringValue(0) == normalized, old.int64(1) == conversationID {
            return
        }
        try db.execute(
            """
            INSERT INTO search_document(message_id, conversation_id, content) VALUES (?, ?, ?)
            ON CONFLICT(message_id) DO UPDATE SET content = excluded.content, conversation_id = excluded.conversation_id
            """,
            [.integer(messageID), .integer(conversationID), .text(normalized)]
        )
        try db.execute("DELETE FROM message_fts WHERE rowid = ?", [.integer(messageID)])
        try db.execute(
            "INSERT INTO message_fts(rowid, content, message_id, conversation_id) VALUES (?, ?, ?, ?)",
            [.integer(messageID), .text(normalized), .integer(messageID), .integer(conversationID)]
        )
    }

    public func replaceAttachments(messageID: Int64, attachments: [Attachment], now: Int64 = Int64(Date().timeIntervalSince1970)) throws {
        // 保留已有可用附件：重新解析/同步时若微信源文件已不可用（例如删除聊天记录后重新迁移），
        // 不能把已归档的 present/thumb 降级成 missing，否则之前可查看的文件/图片/视频会变成不可用。
        let existing = try self.attachments(messageID: messageID)
        func rank(_ status: String) -> Int {
            switch status {
            case "present": return 2
            case "thumb": return 1
            default: return 0
            }
        }
        func isUsable(_ a: Attachment) -> Bool {
            guard rank(a.status) > 0, let rel = a.storedRelPath, !rel.isEmpty else { return false }
            return media.exists(rel)
        }
        let existingUsable = existing.filter(isUsable)
        var merged: [Attachment] = []
        for var item in attachments {
            let oldSameSlot = existing.first { $0.role == item.role && $0.kind == item.kind && $0.sha256 != nil && $0.sha256 == item.sha256 }
                ?? existing.first { $0.role == item.role && $0.kind == item.kind }
            if let old = oldSameSlot {
                if item.transcription.isEmpty { item.transcription = old.transcription }
                if item.ocrText.isEmpty { item.ocrText = old.ocrText }
            }
            if isUsable(item), rank(item.status) >= rank(oldSameSlot?.status ?? "") {
                merged.append(item)
            } else if let old = oldSameSlot, isUsable(old) {
                var keep = old
                keep.id = nil
                keep.messageId = messageID
                merged.append(keep)
            } else {
                merged.append(item)
            }
        }
        let mergedSlots = Set(merged.map { $0.role + "|" + $0.kind })
        for old in existingUsable where !mergedSlots.contains(old.role + "|" + old.kind) {
            var keep = old
            keep.id = nil
            keep.messageId = messageID
            merged.append(keep)
        }
        // 清理旧附件及其重试状态（避免 attachment_retry 孤儿记录）
        for old in existing {
            if let id = old.id {
                try? db.execute("DELETE FROM attachment_retry WHERE attachment_id = ?", [.integer(id)])
            }
        }
        try db.execute("DELETE FROM attachment WHERE message_id = ?", [.integer(messageID)])
        for item in merged {
            try db.execute(
                """
                INSERT INTO attachment(message_id, role, kind, sha256, stored_rel_path, size, mime,
                  original_name, source_rel_path, width, height, duration_ms, status, transcription,
                  ocr_text, extra_json, created_at, updated_at)
                VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
                """,
                [
                    .integer(messageID), .text(item.role), .text(item.kind),
                    item.sha256.map { .text($0) } ?? .null,
                    item.storedRelPath.map { .text($0) } ?? .null,
                    .integer(item.size), .text(item.mime), .text(item.originalName),
                    .text(item.sourceRelPath), item.width.map { .integer(Int64($0)) } ?? .null,
                    item.height.map { .integer(Int64($0)) } ?? .null,
                    item.durationMs.map { .integer(Int64($0)) } ?? .null,
                    .text(item.status), .text(item.transcription), .text(item.ocrText),
                    .text(item.extraJSON), .integer(now), .integer(now),
                ]
            )
        }
    }

    public func setMessageSourcePresent(messageID: Int64, present: Bool) throws {
        try db.execute("UPDATE message SET source_present = ?, updated_at = ? WHERE id = ?", [
            .integer(present ? 1 : 0), .integer(Int64(Date().timeIntervalSince1970)), .integer(messageID),
        ])
    }

    public func messageCount(conversationID: Int64) throws -> Int {
        Int(try db.queryOne("SELECT COUNT(*) FROM message WHERE conversation_id = ?", [.integer(conversationID)])?.int64(0) ?? 0)
    }

    public func totalMessageCount() throws -> Int {
        Int(try db.queryOne("SELECT COUNT(*) FROM message")?.int64(0) ?? 0)
    }

    public func attachments(messageID: Int64) throws -> [Attachment] {
        let rows = try db.query(
            """
            SELECT id, message_id, role, kind, sha256, stored_rel_path, size, mime, original_name,
                   source_rel_path, width, height, duration_ms, status, transcription, ocr_text,
                   extra_json, created_at, updated_at
            FROM attachment WHERE message_id = ? ORDER BY id ASC
            """,
            [.integer(messageID)]
        )
        return rows.map(Self.decodeAttachment)
    }

    /// 按时间倒序取一页消息，返回时按时间正序（便于聊天界面渲染）。
    public func messages(conversationID: Int64, limit: Int = 100, beforeSortSeq: Int64? = nil, beforeLocalID: Int64? = nil) throws -> [StoredMessage] {
        var sql = """
            SELECT id, conversation_id, source_message_id, server_id, sort_seq, local_id, create_time,
                   sender_username, direction, type_raw, type_base, subtype, category, payload_json,
                   search_text, status, parser_version, source_present
            FROM message WHERE conversation_id = ?
            """
        var params: [SQLiteValue] = [.integer(conversationID)]
        if let beforeSortSeq, let beforeLocalID {
            sql += " AND (sort_seq < ? OR (sort_seq = ? AND local_id < ?))"
            params.append(.integer(beforeSortSeq))
            params.append(.integer(beforeSortSeq))
            params.append(.integer(beforeLocalID))
        }
        sql += " ORDER BY sort_seq DESC, local_id DESC LIMIT ?"
        params.append(.integer(Int64(limit)))
        let rows = try db.query(sql, params)
        let messages = try rows.reversed().map { try decodeMessage($0, loadAttachments: true) }
        return messages
    }

    public func allMessages(conversationID: Int64) throws -> [StoredMessage] {
        let rows = try db.query(
            """
            SELECT id, conversation_id, source_message_id, server_id, sort_seq, local_id, create_time,
                   sender_username, direction, type_raw, type_base, subtype, category, payload_json,
                   search_text, status, parser_version, source_present
            FROM message WHERE conversation_id = ?
            ORDER BY sort_seq ASC, local_id ASC
            """,
            [.integer(conversationID)]
        )
        // 一次性批量加载整段会话的附件，避免逐条消息查询（N+1）。
        let attachmentRows = try db.query(
            """
            SELECT a.id, a.message_id, a.role, a.kind, a.sha256, a.stored_rel_path, a.size, a.mime,
                   a.original_name, a.source_rel_path, a.width, a.height, a.duration_ms, a.status,
                   a.transcription, a.ocr_text, a.extra_json, a.created_at, a.updated_at
            FROM attachment a
            JOIN message m ON m.id = a.message_id
            WHERE m.conversation_id = ?
            ORDER BY a.id ASC
            """,
            [.integer(conversationID)]
        )
        var attachmentsByMessage: [Int64: [Attachment]] = [:]
        attachmentsByMessage.reserveCapacity(rows.count)
        for row in attachmentRows {
            let attachment = Self.decodeAttachment(row)
            if let messageID = attachment.messageId {
                attachmentsByMessage[messageID, default: []].append(attachment)
            }
        }
        return rows.map { row in
            decodeMessage(row, attachments: attachmentsByMessage[row.int64(0)] ?? [])
        }
    }

    /// 按 (sort_seq, local_id) 升序分页加载消息及其附件，供导出等大会话场景流式处理。
    public func messagesAscending(
        conversationID: Int64,
        afterSortSeq: Int64? = nil,
        afterLocalID: Int64 = 0,
        limit: Int = 500
    ) throws -> [StoredMessage] {
        var sql = """
            SELECT id, conversation_id, source_message_id, server_id, sort_seq, local_id, create_time,
                   sender_username, direction, type_raw, type_base, subtype, category, payload_json,
                   search_text, status, parser_version, source_present
            FROM message WHERE conversation_id = ?
            """
        var params: [SQLiteValue] = [.integer(conversationID)]
        if let afterSortSeq {
            sql += " AND (sort_seq > ? OR (sort_seq = ? AND local_id > ?))"
            params.append(.integer(afterSortSeq))
            params.append(.integer(afterSortSeq))
            params.append(.integer(afterLocalID))
        }
        sql += " ORDER BY sort_seq ASC, local_id ASC LIMIT ?"
        params.append(.integer(Int64(limit)))
        let rows = try db.query(sql, params)
        guard !rows.isEmpty else { return [] }
        let ids = rows.map { $0.int64(0) }
        let placeholders = ids.map { _ in "?" }.joined(separator: ",")
        let attachmentRows = try db.query(
            """
            SELECT id, message_id, role, kind, sha256, stored_rel_path, size, mime,
                   original_name, source_rel_path, width, height, duration_ms, status,
                   transcription, ocr_text, extra_json, created_at, updated_at
            FROM attachment WHERE message_id IN (\(placeholders))
            ORDER BY id ASC
            """,
            ids.map { .integer($0) }
        )
        var attachmentsByMessage: [Int64: [Attachment]] = [:]
        attachmentsByMessage.reserveCapacity(rows.count)
        for row in attachmentRows {
            let attachment = Self.decodeAttachment(row)
            if let messageID = attachment.messageId {
                attachmentsByMessage[messageID, default: []].append(attachment)
            }
        }
        return rows.map { row in
            decodeMessage(row, attachments: attachmentsByMessage[row.int64(0)] ?? [])
        }
    }

    public func message(id: Int64) throws -> StoredMessage? {
        let row = try db.queryOne(
            """
            SELECT id, conversation_id, source_message_id, server_id, sort_seq, local_id, create_time,
                   sender_username, direction, type_raw, type_base, subtype, category, payload_json,
                   search_text, status, parser_version, source_present
            FROM message WHERE id = ?
            """,
            [.integer(id)]
        )
        return try row.map { try decodeMessage($0, loadAttachments: true) }
    }

    public func sourceMessage(id: Int64) throws -> (rawType: Int64, contentText: String?, contentBlob: Data?, extraJSON: String)? {
        guard let row = try db.queryOne(
            "SELECT raw_type, raw_content, raw_content_blob, raw_extra_json FROM source_message WHERE id = ?",
            [.integer(id)]
        ) else { return nil }
        return (row.int64(0), row.string(1), row.blob(2), row.stringValue(3))
    }

    private func decodeMessage(_ row: SQLiteRow, loadAttachments: Bool) throws -> StoredMessage {
        let id = row.int64(0)
        return decodeMessage(row, attachments: loadAttachments ? try attachments(messageID: id) : [])
    }

    private func decodeMessage(_ row: SQLiteRow, attachments: [Attachment]) -> StoredMessage {
        StoredMessage(
            id: row.int64(0),
            conversationId: row.int64(1),
            sourceMessageId: row.int64(2),
            serverId: row.stringValue(3),
            sortSeq: row.int64(4),
            localId: row.int64(5),
            createTime: row.int64(6),
            senderUsername: row.stringValue(7),
            direction: row.stringValue(8),
            typeRaw: row.int64(9),
            typeBase: row.int64(10),
            subtype: row.int64(11),
            category: row.stringValue(12),
            payloadJSON: row.stringValue(13),
            searchText: row.stringValue(14),
            status: row.stringValue(15),
            parserVersion: Int(row.int64(16)),
            sourcePresent: row.int64(17) != 0,
            attachments: attachments
        )
    }

    private static func decodeAttachment(_ row: SQLiteRow) -> Attachment {
        Attachment(
            id: row.int64(0),
            messageId: row.int64(1),
            role: row.stringValue(2),
            kind: row.stringValue(3),
            sha256: row.string(4),
            storedRelPath: row.string(5),
            size: row.int64(6),
            mime: row.stringValue(7),
            originalName: row.stringValue(8),
            sourceRelPath: row.stringValue(9),
            width: row.int(10).map { Int($0) },
            height: row.int(11).map { Int($0) },
            durationMs: row.int(12).map { Int($0) },
            status: row.stringValue(13),
            transcription: row.stringValue(14),
            ocrText: row.stringValue(15),
            extraJSON: row.stringValue(16),
            createdAt: row.int64(17),
            updatedAt: row.int64(18)
        )
    }

    // MARK: - Search

    public struct SearchHit: Equatable, Sendable {
        public let messageID: Int64
        public let conversationID: Int64
        public let conversationUsername: String
        public let conversationName: String
        public let snippet: String
        public let createTime: Int64
        /// 匹配文字来自图片 OCR 识别结果（附件 ocr_text），界面上需要给出“来自图片”标记。
        public let matchesImageOCR: Bool
    }

    public func search(
        query: String,
        conversationID: Int64? = nil,
        category: String? = nil,
        since: Int64? = nil,
        until: Int64? = nil,
        limit: Int = 100
    ) throws -> [SearchHit] {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return [] }
        var messageIDs: [Int64] = []
        let useFTS = trimmed.count >= 3
        var needsLikeFallback = !useFTS
        if useFTS {
            let escaped = trimmed.replacingOccurrences(of: "\"", with: "\"\"")
            let match = "\"\(escaped)\""
            do {
                var sql = """
                    SELECT f.message_id FROM message_fts f
                    JOIN message m ON m.id = f.message_id
                    WHERE message_fts MATCH ?
                    """
                var params: [SQLiteValue] = [.text(match)]
                if let conversationID {
                    sql += " AND f.conversation_id = ?"
                    params.append(.integer(conversationID))
                }
                if let category, !category.isEmpty, category != "all" {
                    sql += " AND m.category = ?"
                    params.append(.text(category))
                }
                if let since {
                    sql += " AND m.create_time >= ?"
                    params.append(.integer(since))
                }
                if let until {
                    sql += " AND m.create_time <= ?"
                    params.append(.integer(until))
                }
                sql += " ORDER BY m.create_time DESC, m.id DESC LIMIT ?"
                params.append(.integer(Int64(limit)))
                messageIDs = try db.query(sql, params).map { $0.int64(0) }
                // FTS 正常返回 0 命中时不再做全表 LIKE 扫描；只有 FTS 查询异常才回退。
            } catch {
                messageIDs = []
                needsLikeFallback = true
            }
        }
        if needsLikeFallback && messageIDs.isEmpty {
            var sql = """
                SELECT m.id FROM message m
                JOIN search_document s ON s.message_id = m.id
                WHERE s.content LIKE ? ESCAPE '\\'
                """
            let pattern = "%" + trimmed.replacingOccurrences(of: "\\", with: "\\\\")
                .replacingOccurrences(of: "%", with: "\\%")
                .replacingOccurrences(of: "_", with: "\\_") + "%"
            var params: [SQLiteValue] = [.text(pattern)]
            if let conversationID {
                sql += " AND m.conversation_id = ?"
                params.append(.integer(conversationID))
            }
            if let category, !category.isEmpty, category != "all" {
                sql += " AND m.category = ?"
                params.append(.text(category))
            }
            if let since {
                sql += " AND m.create_time >= ?"
                params.append(.integer(since))
            }
            if let until {
                sql += " AND m.create_time <= ?"
                params.append(.integer(until))
            }
            sql += " ORDER BY m.create_time DESC, m.id DESC LIMIT ?"
            params.append(.integer(Int64(limit)))
            messageIDs = try db.query(sql, params).map { $0.int64(0) }
        }
        guard !messageIDs.isEmpty else { return [] }
        let placeholders = messageIDs.map { _ in "?" }.joined(separator: ",")
        let rows = try db.query(
            """
            SELECT m.id, m.conversation_id, c.username, c.display_name, c.remark, c.nick_name,
                   m.create_time, COALESCE(s.content, '')
            FROM message m
            JOIN conversation c ON c.id = m.conversation_id
            LEFT JOIN search_document s ON s.message_id = m.id
            WHERE m.id IN (\(placeholders))
            ORDER BY m.create_time DESC, m.id DESC
            """,
            messageIDs.map { .integer($0) }
        )
        let ocrRows = try db.query(
            """
            SELECT message_id, ocr_text FROM attachment
            WHERE message_id IN (\(placeholders)) AND ocr_text <> ''
            ORDER BY message_id, id
            """,
            messageIDs.map { .integer($0) }
        )
        var ocrTextsByMessage: [Int64: [String]] = [:]
        for row in ocrRows {
            ocrTextsByMessage[row.int64(0), default: []].append(row.stringValue(1))
        }
        return rows.map { row in
            let messageID = row.int64(0)
            let display = Self.displayName(remark: row.stringValue(4), nick: row.stringValue(5), fallback: row.stringValue(2))
            let content = row.stringValue(7)
            let matchedOCR = (ocrTextsByMessage[messageID] ?? []).first {
                $0.range(of: trimmed, options: .caseInsensitive) != nil
            }
            return SearchHit(
                messageID: messageID,
                conversationID: row.int64(1),
                conversationUsername: row.stringValue(2),
                conversationName: display,
                snippet: Self.snippet(content: matchedOCR ?? content, query: trimmed),
                createTime: row.int64(6),
                matchesImageOCR: matchedOCR != nil
            )
        }
    }

    private static func displayName(remark: String, nick: String, fallback: String) -> String {
        if !remark.isEmpty { return remark }
        if !nick.isEmpty { return nick }
        return fallback
    }

    private static func snippet(content: String, query: String, radius: Int = 40) -> String {
        guard let range = content.range(of: query, options: [.caseInsensitive]) else {
            return String(content.prefix(radius * 2))
        }
        let start = content.index(range.lowerBound, offsetBy: -radius, limitedBy: content.startIndex) ?? content.startIndex
        let end = content.index(range.upperBound, offsetBy: radius, limitedBy: content.endIndex) ?? content.endIndex
        var result = String(content[start..<end]).replacingOccurrences(of: "\n", with: " ")
        if start > content.startIndex { result = "…" + result }
        if end < content.endIndex { result += "…" }
        return result
    }

    public func rebuildSearchIndex() throws {
        try db.transaction {
            try db.execute("DELETE FROM message_fts")
            try db.execute("DELETE FROM search_document")
            // 与 refreshSearchDocumentForMessage 保持同一规则：消息文本 + 附件转写 + OCR 文本 + 文件名。
            let attachRows = try db.query("SELECT message_id, transcription, ocr_text, original_name FROM attachment ORDER BY message_id, id")
            var attachPartsByMessage: [Int64: [String]] = [:]
            for row in attachRows {
                let messageID = row.int64(0)
                for column in 1...3 {
                    let value = row.stringValue(column)
                    if !value.isEmpty { attachPartsByMessage[messageID, default: []].append(value) }
                }
            }
            let rows = try db.query("SELECT id, conversation_id, search_text FROM message")
            for row in rows {
                let id = row.int64(0)
                let conv = row.int64(1)
                var parts = [row.stringValue(2)]
                parts.append(contentsOf: attachPartsByMessage[id] ?? [])
                let combined = parts.filter { !$0.isEmpty }.joined(separator: " ")
                let text = combined.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !text.isEmpty else { continue }
                try db.execute("INSERT INTO search_document(message_id, conversation_id, content) VALUES (?, ?, ?)", [.integer(id), .integer(conv), .text(text)])
                try db.execute("INSERT INTO message_fts(rowid, content, message_id, conversation_id) VALUES (?, ?, ?, ?)", [.integer(id), .text(text), .integer(id), .integer(conv)])
            }
        }
    }

    // MARK: - Sync state & runs

    public func syncState(conversationID: Int64) throws -> SyncCursor {
        guard let row = try db.queryOne(
            "SELECT conversation_id, last_sort_seq, last_local_id, last_synced_at, last_source_db, backfill_done, error FROM sync_state WHERE conversation_id = ?",
            [.integer(conversationID)]
        ) else {
            return SyncCursor(conversationID: conversationID)
        }
        return SyncCursor(
            conversationID: row.int64(0),
            lastSortSeq: row.int64(1),
            lastLocalID: row.int64(2),
            lastSyncedAt: row.int64(3),
            lastSourceDB: row.stringValue(4),
            backfillDone: row.int64(5) != 0,
            error: row.stringValue(6)
        )
    }

    public func saveSyncState(_ cursor: SyncCursor) throws {
        try db.execute(
            """
            INSERT INTO sync_state(conversation_id, last_sort_seq, last_local_id, last_synced_at,
                                   last_source_db, backfill_done, error)
            VALUES (?, ?, ?, ?, ?, ?, ?)
            ON CONFLICT(conversation_id) DO UPDATE SET
              last_sort_seq = excluded.last_sort_seq,
              last_local_id = excluded.last_local_id,
              last_synced_at = excluded.last_synced_at,
              last_source_db = excluded.last_source_db,
              backfill_done = excluded.backfill_done,
              error = excluded.error
            """,
            [
                .integer(cursor.conversationID), .integer(cursor.lastSortSeq), .integer(cursor.lastLocalID),
                .integer(cursor.lastSyncedAt), .text(cursor.lastSourceDB),
                .integer(cursor.backfillDone ? 1 : 0), .text(cursor.error),
            ]
        )
    }

    public func startSyncRun(trigger: String) throws -> Int64 {
        try db.execute(
            "INSERT INTO sync_run(started_at, status, trigger, stats_json, error) VALUES (?, 'running', ?, '{}', '')",
            [.integer(Int64(Date().timeIntervalSince1970)), .text(trigger)]
        )
        return db.lastInsertRowID()
    }

    public func finishSyncRun(id: Int64, status: String, statsJSON: String = "{}", error: String = "") throws {
        try db.execute(
            "UPDATE sync_run SET finished_at = ?, status = ?, stats_json = ?, error = ? WHERE id = ?",
            [.integer(Int64(Date().timeIntervalSince1970)), .text(status), .text(statsJSON), .text(error), .integer(id)]
        )
    }

    public func metaValue(_ key: String) -> String? {
        try? db.queryOne("SELECT value FROM meta WHERE key = ?", [.text(key)])?.string(0)
    }

    public func setMetaValue(_ key: String, _ value: String) throws {
        try db.execute("INSERT INTO meta(key, value) VALUES (?, ?) ON CONFLICT(key) DO UPDATE SET value = excluded.value", [.text(key), .text(value)])
    }
}

// MARK: - UI / 附件查询扩展

public struct AttachmentWithContext: Equatable, Sendable {
    public let attachment: Attachment
    public let messageID: Int64
    public let conversationID: Int64
    public let conversationName: String
    public let conversationUsername: String
    public let messageTime: Int64
    public let senderUsername: String
    public let messageCategory: String
}

extension ArchiveStore {
    public func conversations(matching query: String) throws -> [Conversation] {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return try conversations() }
        let pattern = "%" + trimmed
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "%", with: "\\%")
            .replacingOccurrences(of: "_", with: "\\_") + "%"
        let rows = try db.query(
            """
            SELECT id, username, kind, display_name, remark, nick_name, avatar_sha256,
                   last_timestamp, sort_timestamp, summary, source_type, included, extra_json,
                   created_at, updated_at
            FROM conversation
            WHERE display_name LIKE ? ESCAPE '\\' OR remark LIKE ? ESCAPE '\\'
               OR nick_name LIKE ? ESCAPE '\\' OR summary LIKE ? ESCAPE '\\'
               OR username LIKE ? ESCAPE '\\'
            ORDER BY sort_timestamp DESC, last_timestamp DESC, id ASC
            """,
            Array(repeating: .text(pattern), count: 5)
        )
        return rows.map(Self.decodeConversationRow)
    }

    private static func decodeConversationRow(_ row: SQLiteRow) -> Conversation {
        Conversation(
            id: row.int64(0),
            username: row.stringValue(1),
            kind: row.stringValue(2),
            displayName: row.stringValue(3),
            remark: row.stringValue(4),
            nickName: row.stringValue(5),
            avatarSha256: row.string(6),
            lastTimestamp: row.int64(7),
            sortTimestamp: row.int64(8),
            summary: row.stringValue(9),
            sourceType: row.int64(10),
            included: row.int64(11) != 0,
            extraJSON: row.stringValue(12),
            createdAt: row.int64(13),
            updatedAt: row.int64(14)
        )
    }

    public func attachments(conversationID: Int64? = nil, kind: String? = nil, search: String? = nil, limit: Int = 500, offset: Int = 0, excludeRole: String? = nil) throws -> [AttachmentWithContext] {
        var sql = """
            SELECT a.id, a.message_id, a.role, a.kind, a.sha256, a.stored_rel_path, a.size, a.mime,
                   a.original_name, a.source_rel_path, a.width, a.height, a.duration_ms, a.status,
                   a.transcription, a.ocr_text, a.extra_json, a.created_at, a.updated_at,
                   m.conversation_id, c.display_name, c.remark, c.nick_name, c.username,
                   m.create_time, m.sender_username, m.category
            FROM attachment a
            JOIN message m ON m.id = a.message_id
            JOIN conversation c ON c.id = m.conversation_id
            WHERE 1 = 1
            """
        var params: [SQLiteValue] = []
        if let conversationID {
            sql += " AND m.conversation_id = ?"
            params.append(.integer(conversationID))
        }
        if let kind, !kind.isEmpty {
            sql += " AND a.kind = ?"
            params.append(.text(kind))
        }
        if let excludeRole, !excludeRole.isEmpty {
            sql += " AND a.role <> ?"
            params.append(.text(excludeRole))
        }
        if let search = search?.trimmingCharacters(in: .whitespacesAndNewlines), !search.isEmpty {
            let pattern = "%" + search
                .replacingOccurrences(of: "\\", with: "\\\\")
                .replacingOccurrences(of: "%", with: "\\%")
                .replacingOccurrences(of: "_", with: "\\_") + "%"
            sql += " AND (a.original_name LIKE ? ESCAPE '\\' OR a.transcription LIKE ? ESCAPE '\\' OR a.ocr_text LIKE ? ESCAPE '\\' OR c.display_name LIKE ? ESCAPE '\\')"
            for _ in 0..<4 { params.append(.text(pattern)) }
        }
        sql += " ORDER BY m.create_time DESC, a.id ASC LIMIT ? OFFSET ?"
        params.append(.integer(Int64(limit)))
        params.append(.integer(Int64(max(0, offset))))
        let rows = try db.query(sql, params)
        return rows.map { row in
            let attachment = Attachment(
                id: row.int64(0), messageId: row.int64(1), role: row.stringValue(2),
                kind: row.stringValue(3), sha256: row.string(4), storedRelPath: row.string(5),
                size: row.int64(6), mime: row.stringValue(7), originalName: row.stringValue(8),
                sourceRelPath: row.stringValue(9), width: row.int(10).map { Int($0) },
                height: row.int(11).map { Int($0) }, durationMs: row.int(12).map { Int($0) },
                status: row.stringValue(13), transcription: row.stringValue(14),
                ocrText: row.stringValue(15), extraJSON: row.stringValue(16),
                createdAt: row.int64(17), updatedAt: row.int64(18)
            )
            let name: String
            if !row.stringValue(21).isEmpty { name = row.stringValue(21) }
            else if !row.stringValue(22).isEmpty { name = row.stringValue(22) }
            else { name = row.stringValue(23) }
            return AttachmentWithContext(
                attachment: attachment,
                messageID: row.int64(1),
                conversationID: row.int64(19),
                conversationName: name,
                conversationUsername: row.stringValue(23),
                messageTime: row.int64(24),
                senderUsername: row.stringValue(25),
                messageCategory: row.stringValue(26)
            )
        }
    }

    public func attachmentsCount(conversationID: Int64? = nil, kind: String? = nil, search: String? = nil) throws -> Int {
        var sql = """
            SELECT COUNT(*)
            FROM attachment a
            JOIN message m ON m.id = a.message_id
            JOIN conversation c ON c.id = m.conversation_id
            WHERE 1 = 1
            """
        var params: [SQLiteValue] = []
        if let conversationID {
            sql += " AND m.conversation_id = ?"
            params.append(.integer(conversationID))
        }
        if let kind, !kind.isEmpty {
            sql += " AND a.kind = ?"
            params.append(.text(kind))
        }
        if let search = search?.trimmingCharacters(in: .whitespacesAndNewlines), !search.isEmpty {
            let pattern = "%" + search
                .replacingOccurrences(of: "\\", with: "\\\\")
                .replacingOccurrences(of: "%", with: "\\%")
                .replacingOccurrences(of: "_", with: "\\_") + "%"
            sql += " AND (a.original_name LIKE ? ESCAPE '\\' OR a.transcription LIKE ? ESCAPE '\\' OR a.ocr_text LIKE ? ESCAPE '\\' OR c.display_name LIKE ? ESCAPE '\\')"
            for _ in 0..<4 { params.append(.text(pattern)) }
        }
        return Int(try db.queryOne(sql, params)?.int64(0) ?? 0)
    }

    public func updateAttachmentText(attachmentID: Int64, transcription: String? = nil, ocrText: String? = nil) throws {
        guard let row = try db.queryOne("SELECT message_id, transcription, ocr_text FROM attachment WHERE id = ?", [.integer(attachmentID)]) else { return }
        let messageID = row.int64(0)
        let newTranscription = transcription ?? row.stringValue(1)
        let newOCR = ocrText ?? row.stringValue(2)
        try db.execute(
            "UPDATE attachment SET transcription = ?, ocr_text = ?, updated_at = ? WHERE id = ?",
            [.text(newTranscription), .text(newOCR), .integer(Int64(Date().timeIntervalSince1970)), .integer(attachmentID)]
        )
        try refreshSearchDocumentForMessage(messageID: messageID)
    }

    /// 记录一次语音转写/OCR 尝试（成功则同时写入文本并刷新搜索索引；失败也记录尝试时间用于退避）。
    public func recordPostProcessAttempt(attachmentID: Int64, isOCR: Bool, text: String?) throws {
        let now = Int64(Date().timeIntervalSince1970)
        guard let row = try db.queryOne("SELECT message_id FROM attachment WHERE id = ?", [.integer(attachmentID)]) else { return }
        let messageID = row.int64(0)
        let cleaned = text?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if isOCR {
            if cleaned.isEmpty {
                try db.execute(
                    "UPDATE attachment SET ocr_attempts = ocr_attempts + 1, ocr_attempted_at = ?, updated_at = ? WHERE id = ?",
                    [.integer(now), .integer(now), .integer(attachmentID)]
                )
            } else {
                try db.execute(
                    "UPDATE attachment SET ocr_text = ?, ocr_attempts = ocr_attempts + 1, ocr_attempted_at = ?, updated_at = ? WHERE id = ?",
                    [.text(cleaned), .integer(now), .integer(now), .integer(attachmentID)]
                )
                try refreshSearchDocumentForMessage(messageID: messageID)
            }
        } else {
            if cleaned.isEmpty {
                try db.execute(
                    "UPDATE attachment SET transcription_attempts = transcription_attempts + 1, transcription_attempted_at = ?, updated_at = ? WHERE id = ?",
                    [.integer(now), .integer(now), .integer(attachmentID)]
                )
            } else {
                try db.execute(
                    "UPDATE attachment SET transcription = ?, transcription_attempts = transcription_attempts + 1, transcription_attempted_at = ?, updated_at = ? WHERE id = ?",
                    [.text(cleaned), .integer(now), .integer(now), .integer(attachmentID)]
                )
                try refreshSearchDocumentForMessage(messageID: messageID)
            }
        }
    }

    public func refreshSearchDocumentForMessage(messageID: Int64) throws {
        guard let row = try db.queryOne("SELECT conversation_id, search_text FROM message WHERE id = ?", [.integer(messageID)]) else { return }
        let conversationID = row.int64(0)
        var parts = [row.stringValue(1)]
        let attachRows = try db.query("SELECT transcription, ocr_text, original_name FROM attachment WHERE message_id = ?", [.integer(messageID)])
        for attach in attachRows {
            let t = attach.stringValue(0)
            let o = attach.stringValue(1)
            let n = attach.stringValue(2)
            if !t.isEmpty { parts.append(t) }
            if !o.isEmpty { parts.append(o) }
            if !n.isEmpty { parts.append(n) }
        }
        let combined = parts.filter { !$0.isEmpty }.joined(separator: " ")
        try updateSearchDocument(messageID: messageID, conversationID: conversationID, content: combined)
    }

    public func updateAttachmentStatus(attachmentID: Int64, status: String, storedRelPath: String? = nil, sha256: String? = nil, size: Int64? = nil, mime: String? = nil) throws {
        var updates = ["status = ?", "updated_at = ?"]
        var params: [SQLiteValue] = [.text(status), .integer(Int64(Date().timeIntervalSince1970))]
        if let storedRelPath { updates.append("stored_rel_path = ?"); params.append(.text(storedRelPath)) }
        if let sha256 { updates.append("sha256 = ?"); params.append(.text(sha256)) }
        if let size { updates.append("size = ?"); params.append(.integer(size)) }
        if let mime { updates.append("mime = ?"); params.append(.text(mime)) }
        params.append(.integer(attachmentID))
        try db.execute("UPDATE attachment SET \(updates.joined(separator: ", ")) WHERE id = ?", params)
    }

    public func conversationIDsWithMessages() throws -> [Int64] {
        try db.query("SELECT DISTINCT conversation_id FROM message").map { $0.int64(0) }
    }
}

extension ArchiveStore {
    /// 加载指定消息附近的一段消息（用于搜索结果跳转）。
    public func messages(conversationID: Int64, aroundSortSeq: Int64, aroundLocalID: Int64, beforeCount: Int = 80, afterCount: Int = 80) throws -> [StoredMessage] {
        let beforeRows = try db.query(
            """
            SELECT id, conversation_id, source_message_id, server_id, sort_seq, local_id, create_time,
                   sender_username, direction, type_raw, type_base, subtype, category, payload_json,
                   search_text, status, parser_version, source_present
            FROM message
            WHERE conversation_id = ? AND (sort_seq < ? OR (sort_seq = ? AND local_id <= ?))
            ORDER BY sort_seq DESC, local_id DESC LIMIT ?
            """,
            [.integer(conversationID), .integer(aroundSortSeq), .integer(aroundSortSeq), .integer(aroundLocalID), .integer(Int64(beforeCount))]
        )
        let afterRows = try db.query(
            """
            SELECT id, conversation_id, source_message_id, server_id, sort_seq, local_id, create_time,
                   sender_username, direction, type_raw, type_base, subtype, category, payload_json,
                   search_text, status, parser_version, source_present
            FROM message
            WHERE conversation_id = ? AND (sort_seq > ? OR (sort_seq = ? AND local_id > ?))
            ORDER BY sort_seq ASC, local_id ASC LIMIT ?
            """,
            [.integer(conversationID), .integer(aroundSortSeq), .integer(aroundSortSeq), .integer(aroundLocalID), .integer(Int64(afterCount))]
        )
        let rows = beforeRows.reversed() + afterRows
        return try rows.map { try decodeMessagePublic($0) }
    }

    private func decodeMessagePublic(_ row: SQLiteRow) throws -> StoredMessage {
        let id = row.int64(0)
        return StoredMessage(
            id: id,
            conversationId: row.int64(1),
            sourceMessageId: row.int64(2),
            serverId: row.stringValue(3),
            sortSeq: row.int64(4),
            localId: row.int64(5),
            createTime: row.int64(6),
            senderUsername: row.stringValue(7),
            direction: row.stringValue(8),
            typeRaw: row.int64(9),
            typeBase: row.int64(10),
            subtype: row.int64(11),
            category: row.stringValue(12),
            payloadJSON: row.stringValue(13),
            searchText: row.stringValue(14),
            status: row.stringValue(15),
            parserVersion: Int(row.int64(16)),
            sourcePresent: row.int64(17) != 0,
            attachments: try attachments(messageID: id)
        )
    }
}

extension ArchiveStore {
    /// 更新会话头像（按 username），不存在则忽略。
    public func setConversationAvatar(username: String, avatarSha256: String) throws {
        try db.execute(
            "UPDATE conversation SET avatar_sha256 = ?, updated_at = ? WHERE username = ?",
            [.text(avatarSha256), .integer(Int64(Date().timeIntervalSince1970)), .text(username)]
        )
    }

    /// 确保 contact 表中有该用户并写入头像（不覆盖已有昵称/备注）。
    public func ensureContactAvatar(username: String, avatarSha256: String) throws {
        guard !username.isEmpty else { return }
        let kind: String
        if username.hasSuffix("@chatroom") { kind = "group" }
        else if username.hasPrefix("gh_") { kind = "official" }
        else if username.contains("@openim") { kind = "openim" }
        else { kind = "friend" }
        try db.execute(
            """
            INSERT INTO contact(username, display_name, nick_name, remark, kind, avatar_sha256, extra_json, updated_at)
            VALUES (?, ?, '', '', ?, ?, '{}', ?)
            ON CONFLICT(username) DO UPDATE SET
              avatar_sha256 = excluded.avatar_sha256,
              updated_at = excluded.updated_at
            """,
            [.text(username), .text(username), .text(kind), .text(avatarSha256), .integer(Int64(Date().timeIntervalSince1970))]
        )
    }

    public func avatarSha(for username: String) throws -> String? {
        guard !username.isEmpty else { return nil }
        let row = try db.queryOne("SELECT avatar_sha256 FROM contact WHERE username = ?", [.text(username)])
        if let sha = row?.string(0), !sha.isEmpty { return sha }
        let conv = try db.queryOne("SELECT avatar_sha256 FROM conversation WHERE username = ?", [.text(username)])
        if let sha = conv?.string(0), !sha.isEmpty { return sha }
        return nil
    }
}


public struct PendingAttachmentRow: Equatable, Sendable {
    public let attachment: Attachment
    public let messageID: Int64
    public let conversationID: Int64
    public let conversationUsername: String
    public let serverID: String
    public let localID: Int64
    public let createTime: Int64
}

extension ArchiveStore {
    private static func decodePendingRow(_ row: SQLiteRow) -> PendingAttachmentRow {
        let attachment = Attachment(
            id: row.int64(0), messageId: row.int64(1), role: row.stringValue(2),
            kind: row.stringValue(3), sha256: row.string(4), storedRelPath: row.string(5),
            size: row.int64(6), mime: row.stringValue(7), originalName: row.stringValue(8),
            sourceRelPath: row.stringValue(9), width: row.int(10).map { Int($0) },
            height: row.int(11).map { Int($0) }, durationMs: row.int(12).map { Int($0) },
            status: row.stringValue(13), transcription: row.stringValue(14),
            ocrText: row.stringValue(15), extraJSON: row.stringValue(16),
            createdAt: row.int64(17), updatedAt: row.int64(18)
        )
        return PendingAttachmentRow(
            attachment: attachment, messageID: row.int64(1), conversationID: row.int64(19),
            conversationUsername: row.stringValue(23), serverID: row.stringValue(20),
            localID: row.int64(21), createTime: row.int64(22)
        )
    }

    /// 查询尚未归档成功的附件（missing/error/pending/thumb）。
    /// 通过 `afterID` 做 keyset 分页，避免旧数据被 LIMIT 截断后永远得不到重试。
    /// `excludeBackoff` 为 true 时在 SQL 中排除退避窗口内的附件。
    public func pendingAttachments(
        afterID: Int64 = 0,
        limit: Int = 1000,
        excludeBackoff: Bool = false,
        backoffSeconds: Int64 = 3600,
        minAttempts: Int = 3
    ) throws -> [PendingAttachmentRow] {
        var sql = """
            SELECT a.id, a.message_id, a.role, a.kind, a.sha256, a.stored_rel_path, a.size, a.mime,
                   a.original_name, a.source_rel_path, a.width, a.height, a.duration_ms, a.status,
                   a.transcription, a.ocr_text, a.extra_json, a.created_at, a.updated_at,
                   m.conversation_id, m.server_id, m.local_id, m.create_time, c.username
            FROM attachment a
            JOIN message m ON m.id = a.message_id
            JOIN conversation c ON c.id = m.conversation_id
            WHERE a.status IN ('missing', 'error', 'pending', 'thumb')
              AND a.kind IN ('image', 'video', 'voice', 'file', 'sticker')
              AND a.id > ?
            """
        var params: [SQLiteValue] = [.integer(afterID)]
        if excludeBackoff {
            let cutoff = Int64(Date().timeIntervalSince1970) - backoffSeconds
            sql += """
             AND NOT EXISTS (
               SELECT 1 FROM attachment_retry r
               WHERE r.attachment_id = a.id AND r.attempts >= ? AND r.last_attempt_at > ?
             )
            """
            params.append(.integer(Int64(minAttempts)))
            params.append(.integer(cutoff))
        }
        sql += " ORDER BY a.id ASC LIMIT ?"
        params.append(.integer(Int64(limit)))
        return try db.query(sql, params).map(Self.decodePendingRow)
    }

    /// 按 id 分页查询已归档为 present 的指定类型附件（用于校验文件是否仍然有效）。
    public func presentAttachments(kind: String, afterID: Int64 = 0, limit: Int = 1000) throws -> [PendingAttachmentRow] {
        let rows = try db.query(
            """
            SELECT a.id, a.message_id, a.role, a.kind, a.sha256, a.stored_rel_path, a.size, a.mime,
                   a.original_name, a.source_rel_path, a.width, a.height, a.duration_ms, a.status,
                   a.transcription, a.ocr_text, a.extra_json, a.created_at, a.updated_at,
                   m.conversation_id, m.server_id, m.local_id, m.create_time, c.username
            FROM attachment a
            JOIN message m ON m.id = a.message_id
            JOIN conversation c ON c.id = m.conversation_id
            WHERE a.status = 'present' AND a.kind = ? AND a.id > ?
            ORDER BY a.id ASC
            LIMIT ?
            """,
            [.text(kind), .integer(afterID), .integer(Int64(limit))]
        )
        return rows.map(Self.decodePendingRow)
    }

    public func attachmentMaxID() throws -> Int64 {
        try db.queryOne("SELECT COALESCE(MAX(id), 0) FROM attachment")?.int64(0) ?? 0
    }

    /// 插入/更新视频缩略图等额外附件：同 role+kind 已可用时保留，否则插入或替换不可用记录。
    @discardableResult
    public func upsertExtraAttachment(messageID: Int64, extra: Attachment, now: Int64 = Int64(Date().timeIntervalSince1970)) throws -> Bool {
        let existing = try db.query(
            "SELECT id, status FROM attachment WHERE message_id = ? AND role = ? AND kind = ? ORDER BY id ASC",
            [.integer(messageID), .text(extra.role), .text(extra.kind)]
        )
        if let usable = existing.first(where: { let s = $0.stringValue(1); return s == "present" || s == "thumb" }) {
            _ = usable
            return false
        }
        if let first = existing.first {
            let id = first.int64(0)
            try db.execute(
                """
                UPDATE attachment SET sha256 = ?, stored_rel_path = ?, size = ?, mime = ?,
                  original_name = ?, source_rel_path = ?, width = ?, height = ?, duration_ms = ?,
                  status = ?, extra_json = ?, updated_at = ?
                WHERE id = ?
                """,
                [
                    extra.sha256.map { .text($0) } ?? .null,
                    extra.storedRelPath.map { .text($0) } ?? .null,
                    .integer(extra.size), .text(extra.mime), .text(extra.originalName),
                    .text(extra.sourceRelPath),
                    extra.width.map { .integer(Int64($0)) } ?? .null,
                    extra.height.map { .integer(Int64($0)) } ?? .null,
                    extra.durationMs.map { .integer(Int64($0)) } ?? .null,
                    .text(extra.status), .text(extra.extraJSON), .integer(now), .integer(id),
                ]
            )
            try? clearAttachmentRetry(attachmentID: id)
            return true
        }
        try db.execute(
            """
            INSERT INTO attachment(message_id, role, kind, sha256, stored_rel_path, size, mime,
              original_name, source_rel_path, width, height, duration_ms, status, transcription,
              ocr_text, extra_json, created_at, updated_at)
            VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
            """,
            [
                .integer(messageID), .text(extra.role), .text(extra.kind),
                extra.sha256.map { .text($0) } ?? .null,
                extra.storedRelPath.map { .text($0) } ?? .null,
                .integer(extra.size), .text(extra.mime), .text(extra.originalName),
                .text(extra.sourceRelPath),
                extra.width.map { .integer(Int64($0)) } ?? .null,
                extra.height.map { .integer(Int64($0)) } ?? .null,
                extra.durationMs.map { .integer(Int64($0)) } ?? .null,
                .text(extra.status), .text(extra.transcription), .text(extra.ocrText),
                .text(extra.extraJSON), .integer(now), .integer(now),
            ]
        )
        return true
    }

    /// 用重试解析结果更新附件（保留 transcription/ocr_text）。
    public func updateAttachmentResolution(attachmentID: Int64, resolved: Attachment) throws {
        try db.execute(
            """
            UPDATE attachment SET
              status = ?, sha256 = ?, stored_rel_path = ?, size = ?, mime = ?,
              original_name = CASE WHEN ? <> '' THEN ? ELSE original_name END,
              source_rel_path = CASE WHEN ? <> '' THEN ? ELSE source_rel_path END,
              width = ?, height = ?, duration_ms = ?, updated_at = ?
            WHERE id = ?
            """,
            [
                .text(resolved.status),
                resolved.sha256.map { .text($0) } ?? .null,
                resolved.storedRelPath.map { .text($0) } ?? .null,
                .integer(resolved.size), .text(resolved.mime),
                .text(resolved.originalName), .text(resolved.originalName),
                .text(resolved.sourceRelPath), .text(resolved.sourceRelPath),
                resolved.width.map { .integer(Int64($0)) } ?? .null,
                resolved.height.map { .integer(Int64($0)) } ?? .null,
                resolved.durationMs.map { .integer(Int64($0)) } ?? .null,
                .integer(Int64(Date().timeIntervalSince1970)), .integer(attachmentID),
            ]
        )
    }
}


extension ArchiveStore {
    /// 已多次失败且在退避窗口内的附件 ID（避免每次同步都重复尝试明显无法获取的附件）。
    public func backoffAttachmentIDs(backoffSeconds: Int64 = 3600, minAttempts: Int = 3) throws -> Set<Int64> {
        let cutoff = Int64(Date().timeIntervalSince1970) - backoffSeconds
        let rows = try db.query(
            "SELECT attachment_id FROM attachment_retry WHERE attempts >= ? AND last_attempt_at > ?",
            [.integer(Int64(minAttempts)), .integer(cutoff)]
        )
        return Set(rows.map { $0.int64(0) })
    }

    public func recordAttachmentRetryFailure(attachmentID: Int64, error: String = "") throws {
        try db.execute(
            """
            INSERT INTO attachment_retry(attachment_id, attempts, last_attempt_at, last_error)
            VALUES (?, 1, ?, ?)
            ON CONFLICT(attachment_id) DO UPDATE SET
              attempts = attempts + 1,
              last_attempt_at = excluded.last_attempt_at,
              last_error = excluded.last_error
            """,
            [.integer(attachmentID), .integer(Int64(Date().timeIntervalSince1970)), .text(error)]
        )
    }

    public func clearAttachmentRetry(attachmentID: Int64) throws {
        try db.execute("DELETE FROM attachment_retry WHERE attachment_id = ?", [.integer(attachmentID)])
    }
}

extension ArchiveStore {
    /// 删除 media 目录中未被任何附件引用的文件（例如历史损坏重解码/缩略图升级后遗留的旧文件）。
    public func cleanupOrphanMedia() throws -> (removedFiles: Int, removedBytes: Int64) {
        let rows = try db.query("SELECT stored_rel_path FROM attachment WHERE stored_rel_path IS NOT NULL AND stored_rel_path <> ''")
        var referenced = Set<String>()
        for row in rows {
            referenced.insert(media.url(for: row.stringValue(0)).standardizedFileURL.path)
        }
        let fm = FileManager.default
        let keys: [URLResourceKey] = [.isRegularFileKey, .fileSizeKey, .contentModificationDateKey]
        guard let enumerator = fm.enumerator(at: media.mediaDirectory, includingPropertiesForKeys: keys, options: []) else {
            return (0, 0)
        }
        var removedFiles = 0
        var removedBytes: Int64 = 0
        var candidates: [URL] = []
        let tempCutoff = Date().addingTimeInterval(-3600)
        for case let url as URL in enumerator {
            guard let values = try? url.resourceValues(forKeys: Set(keys)),
                  values.isRegularFile == true else { continue }
            let name = url.lastPathComponent
            let isTemp = name.hasPrefix(".") || url.path.contains("/.incoming/")
            if isTemp {
                // 正在写入的临时文件可能属于进行中的同步；仅清理超过 1 小时的残留。
                if let mtime = values.contentModificationDate, mtime < tempCutoff {
                    candidates.append(url)
                }
                continue
            }
            if !referenced.contains(url.standardizedFileURL.path) {
                candidates.append(url)
            }
        }
        for url in candidates {
            let size = Int64(((try? fm.attributesOfItem(atPath: url.path)[.size]) as? NSNumber)?.int64Value ?? 0)
            if (try? fm.removeItem(at: url)) != nil {
                removedFiles += 1
                removedBytes += size
            }
        }
        // 清理空目录（不删除媒体根目录本身）
        let mediaRoot = media.mediaDirectory.standardizedFileURL.path
        if let dirs = fm.enumerator(at: media.mediaDirectory, includingPropertiesForKeys: [.isDirectoryKey], options: []) {
            var dirList: [URL] = []
            for case let url as URL in dirs {
                if (try? url.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true {
                    dirList.append(url)
                }
            }
            for dir in dirList.sorted(by: { $0.path.count > $1.path.count }) {
                if dir.standardizedFileURL.path == mediaRoot { continue }
                if let contents = try? fm.contentsOfDirectory(atPath: dir.path), contents.isEmpty {
                    try? fm.removeItem(at: dir)
                }
            }
        }
        return (removedFiles, removedBytes)
    }
}

extension ArchiveStore {
    /// 稳定的消息去重键：优先 server_id；无 server_id 时用 sort_seq/create_time/type/sender 组合。
    public static func messageDedupKey(serverID: String, sortSeq: Int64, createTime: Int64, rawType: Int64, senderUsername: String) -> String? {
        let sid = serverID.trimmingCharacters(in: .whitespacesAndNewlines)
        if !sid.isEmpty && sid != "0" { return "sid:\(sid)" }
        if sortSeq > 0 || createTime > 0 {
            return "fb:\(sortSeq)|\(createTime)|\(rawType)|\(senderUsername)"
        }
        return nil
    }

    /// 查找同一会话中已经存在的同源消息（用于重新迁移后 local_id 变化时去重）。
    public func findExistingMessageID(
        conversationID: Int64,
        serverID: String,
        sortSeq: Int64,
        createTime: Int64,
        rawType: Int64,
        senderUsername: String
    ) throws -> Int64? {
        let sid = serverID.trimmingCharacters(in: .whitespacesAndNewlines)
        if !sid.isEmpty && sid != "0" {
            if let row = try db.queryOne(
                "SELECT id FROM message WHERE conversation_id = ? AND server_id = ? LIMIT 1",
                [.integer(conversationID), .text(sid)]
            ) { return row.int64(0) }
            return nil
        }
        guard sortSeq > 0 || createTime > 0 else { return nil }
        let row = try db.queryOne(
            """
            SELECT id FROM message
            WHERE conversation_id = ? AND sort_seq = ? AND create_time = ? AND type_raw = ? AND sender_username = ?
              AND (server_id = '' OR server_id = '0')
            LIMIT 1
            """,
            [.integer(conversationID), .integer(sortSeq), .integer(createTime), .integer(rawType), .text(senderUsername)]
        )
        return row?.int64(0)
    }

    /// 清理同一会话中 server_id（或回退键）相同的重复消息，尽量保留已有可用附件。
    @discardableResult
    public func deduplicateMessages(conversationID: Int64? = nil) throws -> Int {
        var sql = "SELECT id, conversation_id, server_id, sort_seq, create_time, type_raw, sender_username FROM message"
        var params: [SQLiteValue] = []
        if let conversationID {
            sql += " WHERE conversation_id = ?"
            params.append(.integer(conversationID))
        }
        sql += " ORDER BY id ASC"
        let rows = try db.query(sql, params)
        struct RowInfo {
            let id: Int64
            let conversationID: Int64
            let key: String
        }
        var groups: [String: [RowInfo]] = [:]
        for row in rows {
            let id = row.int64(0)
            guard let key = Self.messageDedupKey(
                serverID: row.stringValue(2), sortSeq: row.int64(3), createTime: row.int64(4),
                rawType: row.int64(5), senderUsername: row.stringValue(6)
            ) else { continue }
            let composite = "\(row.int64(1))|\(key)"
            groups[composite, default: []].append(RowInfo(id: id, conversationID: row.int64(1), key: key))
        }
        var removed = 0
        try db.transaction {
            for (_, group) in groups where group.count > 1 {
                let keeper = try pickKeeper(from: group.map(\.id))
                for dropped in group.map(\.id) where dropped != keeper {
                    try mergeMessageAttachments(from: dropped, to: keeper)
                    try db.execute("DELETE FROM message_fts WHERE rowid = ?", [.integer(dropped)])
                    try db.execute("DELETE FROM search_document WHERE message_id = ?", [.integer(dropped)])
                    let sourceRow = try db.queryOne("SELECT source_message_id FROM message WHERE id = ?", [.integer(dropped)])
                    try db.execute("DELETE FROM message WHERE id = ?", [.integer(dropped)])
                    if let sid = sourceRow?.int64(0) {
                        try db.execute("DELETE FROM source_message WHERE id = ?", [.integer(sid)])
                    }
                    removed += 1
                }
            }
        }
        return removed
    }

    private func pickKeeper(from ids: [Int64]) throws -> Int64 {
        var bestID = ids[0]
        var bestScore = -1
        for id in ids {
            let usable = try db.queryOne(
                "SELECT COUNT(*) FROM attachment WHERE message_id = ? AND status IN ('present','thumb')",
                [.integer(id)]
            )?.int64(0) ?? 0
            let score = Int(usable)
            if score > bestScore {
                bestScore = score
                bestID = id
            }
        }
        return bestID
    }

    private func mergeMessageAttachments(from droppedID: Int64, to keeperID: Int64) throws {
        let dropped = try db.query("SELECT id, role, kind, status, stored_rel_path FROM attachment WHERE message_id = ?", [.integer(droppedID)])
        for row in dropped {
            let attID = row.int64(0)
            let role = row.stringValue(1)
            let kind = row.stringValue(2)
            let status = row.stringValue(3)
            let usable = status == "present" || status == "thumb"
            let keeperExisting = try db.query(
                "SELECT id, status FROM attachment WHERE message_id = ? AND role = ? AND kind = ?",
                [.integer(keeperID), .text(role), .text(kind)]
            )
            let keeperHasUsable = keeperExisting.contains { ($0.stringValue(1) == "present" || $0.stringValue(1) == "thumb") }
            if usable && !keeperHasUsable {
                // 删除 keeper 上同类型但不可用的旧附件，再移入可用附件
                for existing in keeperExisting {
                    try? db.execute("DELETE FROM attachment_retry WHERE attachment_id = ?", [.integer(existing.int64(0))])
                    try db.execute("DELETE FROM attachment WHERE id = ?", [.integer(existing.int64(0))])
                }
                try db.execute("UPDATE attachment SET message_id = ? WHERE id = ?", [.integer(keeperID), .integer(attID)])
            } else {
                try? db.execute("DELETE FROM attachment_retry WHERE attachment_id = ?", [.integer(attID)])
                try db.execute("DELETE FROM attachment WHERE id = ?", [.integer(attID)])
            }
        }
    }
}
