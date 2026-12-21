import Foundation
import FigCore
import FigWeChatSource

public struct SyncOptions: Sendable {
    public var includeOfficialAccounts: Bool
    /// 是否同步企业微信联系人（username 含 @openim）的会话，默认开启。
    public var includeWeComUsers: Bool
    public var rescanOverlapSeconds: Int64
    public var resolveMedia: Bool
    public var batchSize: Int
    public var forceAttachmentRetry: Bool

    public init(
        includeOfficialAccounts: Bool = false,
        includeWeComUsers: Bool = true,
        rescanOverlapSeconds: Int64 = 24 * 3600,
        resolveMedia: Bool = true,
        batchSize: Int = 200,
        forceAttachmentRetry: Bool = false
    ) {
        self.includeOfficialAccounts = includeOfficialAccounts
        self.includeWeComUsers = includeWeComUsers
        self.rescanOverlapSeconds = rescanOverlapSeconds
        self.resolveMedia = resolveMedia
        self.batchSize = batchSize
        self.forceAttachmentRetry = forceAttachmentRetry
    }
}

public struct SyncProgress: Sendable {
    public var phase: String
    public var message: String
    /// 当前正在处理的会话序号（从 1 开始）
    public var conversationIndex: Int
    public var conversationTotal: Int
    public var messagesProcessed: Int
    public var attachmentsStored: Int
    public var attachmentsMissing: Int
    /// 当前会话/当前阶段内的完成比例（0...1）
    public var phaseFraction: Double
    /// 当前会话/当前阶段已处理条目数与总数（用于显示消息进度）
    public var itemIndex: Int
    public var itemTotal: Int

    public init(
        phase: String, message: String,
        conversationIndex: Int = 0, conversationTotal: Int = 0,
        messagesProcessed: Int = 0, attachmentsStored: Int = 0, attachmentsMissing: Int = 0,
        phaseFraction: Double = 0, itemIndex: Int = 0, itemTotal: Int = 0
    ) {
        self.phase = phase
        self.message = message
        self.conversationIndex = conversationIndex
        self.conversationTotal = conversationTotal
        self.messagesProcessed = messagesProcessed
        self.attachmentsStored = attachmentsStored
        self.attachmentsMissing = attachmentsMissing
        self.phaseFraction = phaseFraction
        self.itemIndex = itemIndex
        self.itemTotal = itemTotal
    }

    /// 0...1 的总体进度；无法估算（如准备密钥阶段）时返回 nil，由界面显示不确定进度。
    public var overallProgress: Double? {
        if conversationTotal > 0, phase == "sync" || phase == "done" {
            if phase == "done" { return 1 }
            let completed = Double(max(0, conversationIndex - 1)) + min(1, max(0, phaseFraction))
            return min(1, max(0, completed / Double(conversationTotal)))
        }
        if itemTotal > 0 {
            return min(1, max(0, Double(itemIndex) / Double(itemTotal)))
        }
        return nil
    }
}

public struct SyncReport: Sendable {
    public var conversationsTotal: Int = 0
    public var conversationsSynced: Int = 0
    public var messagesSeen: Int = 0
    public var messagesInserted: Int = 0
    public var messagesUpdated: Int = 0
    public var attachmentsStored: Int = 0
    public var attachmentsMissing: Int = 0
    public var attachmentsRetried: Int = 0
    public var attachmentsRecovered: Int = 0
    public var messagesReparsed: Int = 0
    public var errors: [String] = []
    public var cancelled: Bool = false

    public var statsJSON: String {
        let obj: [String: Any] = [
            "conversations_total": conversationsTotal,
            "conversations_synced": conversationsSynced,
            "messages_seen": messagesSeen,
            "messages_inserted": messagesInserted,
            "messages_updated": messagesUpdated,
            "attachments_stored": attachmentsStored,
            "attachments_missing": attachmentsMissing,
            "attachments_retried": attachmentsRetried,
            "attachments_recovered": attachmentsRecovered,
            "messages_reparsed": messagesReparsed,
            "errors": errors,
        ]
        if let data = try? JSONSerialization.data(withJSONObject: obj, options: [.sortedKeys]),
           let s = String(data: data, encoding: .utf8) { return s }
        return "{}"
    }
}

public final class SyncEngine {
    public let account: WeChatAccount
    public let archiveDirectory: URL
    public let sourceRoot: URL
    public let store: ArchiveStore
    public let selfUsername: String
    private let reader: SourceReader
    private let mediaResolver: MediaResolver

    public init(
        account: WeChatAccount,
        archiveDirectory: URL,
        sourceRoot: URL,
        wxCli: WxCliTool? = WxCliTool(),
        password: String? = nil
    ) throws {
        self.account = account
        self.archiveDirectory = archiveDirectory
        self.sourceRoot = sourceRoot
        self.selfUsername = WeChatAccountLocator.selfUsername(accountID: account.accountID)
        self.store = try ArchiveStore(accountID: account.accountID, accountDirectory: archiveDirectory, password: password)
        self.reader = SourceReader(dbRoot: sourceRoot)
        self.mediaResolver = MediaResolver(account: account, sourceRoot: sourceRoot, mediaStore: store.media, wxCli: wxCli)
    }

    public func sync(
        options: SyncOptions = SyncOptions(),
        log: @escaping (String) -> Void = { _ in },
        progress: @escaping (SyncProgress) -> Void = { _ in },
        isCancelled: () -> Bool = { false }
    ) throws -> SyncReport {
        var report = SyncReport()
        let runID = try store.startSyncRun(trigger: "manual")
        var cancelled = false
        do {
            progress(SyncProgress(phase: "discover", message: "正在读取会话与联系人…"))
            log("读取头像…")
            let avatars = (try? reader.readAvatars()) ?? []
            var avatarMap: [String: String] = [:]
            for avatar in avatars {
                if let stored = try? store.media.storeData(avatar.data, ext: "jpg") {
                    avatarMap[avatar.username] = stored.sha256
                }
            }
            if !avatarMap.isEmpty {
                log("已归档 \(avatarMap.count) 个头像")
            }

            log("读取联系人…")
            let contacts = try reader.readContacts()
            let contactMap = Dictionary(uniqueKeysWithValues: contacts.map { ($0.username, $0) })
            try store.db.transaction {
                for contact in contacts {
                    try store.upsertContact(
                        username: contact.username,
                        displayName: contact.displayName,
                        nickName: contact.nickName,
                        remark: contact.remark,
                        kind: contact.kind,
                        avatarSha256: avatarMap[contact.username],
                        extraJSON: contact.extraJSON
                    )
                }
                for (username, sha) in avatarMap {
                    try store.ensureContactAvatar(username: username, avatarSha256: sha)
                    try store.setConversationAvatar(username: username, avatarSha256: sha)
                }
            }

            let deduped = (try? store.deduplicateMessages()) ?? 0
            if deduped > 0 { log("已清理重复消息 \(deduped) 条") }

            log("读取会话列表…")
            let sessions = try reader.readSessions()
            let tableIndex = try reader.messageTableIndex()
            var syncable: [(session: SourceSession, conversation: Conversation)] = []
            for session in sessions {
                if session.username == "@placeholder_foldgroup" { continue }
                let kind = Self.kind(for: session.username)
                let included: Bool
                switch kind {
                case "official": included = options.includeOfficialAccounts
                case "openim": included = options.includeWeComUsers
                default: included = true
                }
                let contact = contactMap[session.username]
                let display = contact?.displayName ?? (session.lastSenderDisplayName.isEmpty ? session.username : session.lastSenderDisplayName)
                let convID = try store.upsertConversation(
                    username: session.username,
                    kind: kind,
                    displayName: display.isEmpty ? session.username : display,
                    remark: contact?.remark ?? "",
                    nickName: contact?.nickName ?? "",
                    avatarSha256: avatarMap[session.username],
                    lastTimestamp: session.lastTimestamp,
                    sortTimestamp: session.sortTimestamp,
                    summary: session.summary,
                    sourceType: session.type,
                    included: included,
                    extraJSON: Self.sessionExtraJSON(session)
                )
                if !included {
                    log("跳过未开启同步的会话：\(display)（\(kind)）")
                    continue
                }
                let table = SourceReader.tableName(for: session.username)
                guard tableIndex[table]?.isEmpty == false else { continue }
                if let conv = try store.conversation(id: convID) {
                    syncable.append((session, conv))
                }
            }
            report.conversationsTotal = syncable.count
            log("共 \(syncable.count) 个会话需要同步")
            if syncable.isEmpty {
                progress(SyncProgress(phase: "sync", message: "没有需要同步的会话", conversationIndex: 0, conversationTotal: 0, phaseFraction: 1))
            } else {
                progress(SyncProgress(
                    phase: "sync", message: "准备同步 \(syncable.count) 个会话…",
                    conversationIndex: 0, conversationTotal: syncable.count,
                    messagesProcessed: report.messagesSeen,
                    attachmentsStored: report.attachmentsStored,
                    attachmentsMissing: report.attachmentsMissing,
                    phaseFraction: 0
                ))
            }

            for (index, item) in syncable.enumerated() {
                if isCancelled() {
                    cancelled = true
                    throw FigError.cancelled
                }
                let session = item.session
                let conversation = item.conversation
                let conversationID = conversation.id
                var cursor = try store.syncState(conversationID: conversationID)
                let overlapMs = max(0, options.rescanOverlapSeconds * 1000)
                let readCursor: (sortSeq: Int64, localID: Int64)?
                if cursor.lastSortSeq > 0 {
                    let startSeq = max(0, cursor.lastSortSeq - overlapMs)
                    readCursor = (startSeq, startSeq == cursor.lastSortSeq ? cursor.lastLocalID : 0)
                } else {
                    readCursor = nil
                }
                progress(SyncProgress(
                    phase: "sync", message: "正在同步：\(conversation.displayName)",
                    conversationIndex: index + 1, conversationTotal: syncable.count,
                    messagesProcessed: report.messagesSeen,
                    attachmentsStored: report.attachmentsStored,
                    attachmentsMissing: report.attachmentsMissing,
                    phaseFraction: 0
                ))
                func emitConversationProgress(processed: Int, total: Int) {
                    let fraction = total > 0 ? min(1, max(0, Double(processed) / Double(total))) : 1
                    let suffix = total > 0 ? "（\(processed)/\(total)）" : ""
                    progress(SyncProgress(
                        phase: "sync", message: "正在同步：\(conversation.displayName)\(suffix)",
                        conversationIndex: index + 1, conversationTotal: syncable.count,
                        messagesProcessed: report.messagesSeen,
                        attachmentsStored: report.attachmentsStored,
                        attachmentsMissing: report.attachmentsMissing,
                        phaseFraction: fraction, itemIndex: processed, itemTotal: total
                    ))
                }
                do {
                    let rows = try reader.readMessages(for: session.username, after: readCursor)
                    log("会话 \(conversation.displayName)：读取到 \(rows.count) 条消息")
                    let totalRows = rows.count
                    var processedRows = 0
                    var batch: [SourceMessageRow] = []
                    batch.reserveCapacity(options.batchSize)
                    for row in rows {
                        batch.append(row)
                        if batch.count >= options.batchSize {
                            let batchCount = batch.count
                            let stats = try processBatch(
                                batch, conversationID: conversationID, options: options,
                                cursor: &cursor
                            )
                            report.messagesSeen += stats.seen
                            report.messagesInserted += stats.inserted
                            report.messagesUpdated += stats.updated
                            report.attachmentsStored += stats.attachmentsStored
                            report.attachmentsMissing += stats.attachmentsMissing
                            processedRows += batchCount
                            batch.removeAll(keepingCapacity: true)
                            emitConversationProgress(processed: processedRows, total: totalRows)
                            if isCancelled() {
                                cancelled = true
                                throw FigError.cancelled
                            }
                        }
                    }
                    if !batch.isEmpty {
                        let batchCount = batch.count
                        let stats = try processBatch(
                            batch, conversationID: conversationID, options: options,
                            cursor: &cursor
                        )
                        report.messagesSeen += stats.seen
                        report.messagesInserted += stats.inserted
                        report.messagesUpdated += stats.updated
                        report.attachmentsStored += stats.attachmentsStored
                        report.attachmentsMissing += stats.attachmentsMissing
                        processedRows += batchCount
                    }
                    if totalRows == 0 {
                        emitConversationProgress(processed: 0, total: 0)
                    } else {
                        emitConversationProgress(processed: processedRows, total: totalRows)
                    }
                    cursor.lastSyncedAt = Int64(Date().timeIntervalSince1970)
                    cursor.backfillDone = true
                    cursor.error = ""
                    try store.saveSyncState(cursor)
                    if let last = rows.last {
                        try store.updateConversationLast(conversationID: conversationID, timestamp: last.createTime, summary: latestSummary(from: rows.last, decoder: MessageDecoder(selfUsername: selfUsername)))
                    }
                    report.conversationsSynced += 1
                } catch let error as FigError where error == .cancelled {
                    throw error
                } catch {
                    let message = error.localizedDescription
                    cursor.error = message
                    cursor.lastSyncedAt = Int64(Date().timeIntervalSince1970)
                    try? store.saveSyncState(cursor)
                    report.errors.append("\(conversation.displayName): \(message)")
                    log("会话同步失败：\(conversation.displayName)：\(message)")
                }
            }

            // 媒体索引在本轮重新解析/重试前统一刷新一次
            if options.resolveMedia { mediaResolver.refreshIndexes() }
            // 解析器升级后，按当前规则从 source_message 原始内容重新解析旧消息
            let reparsed = try reparseOutdatedMessages(options: options, log: log, progress: progress, isCancelled: isCancelled)
            report.messagesReparsed = reparsed

            // 重试此前缺失/失败的附件：微信可能在其后重新下载了文件/图片
            if options.resolveMedia {
                // 先从 fig 本地媒体库恢复：微信删除记录后重新迁移时媒体源已不存在，但之前归档的文件/视频仍在 CAS 中
                let casRecovered = (try? store.recoverFileAndVideoAttachmentsFromCAS(log: log)) ?? 0
                let retry = try retryPendingAttachments(isCancelled: isCancelled, log: log, progress: progress, force: options.forceAttachmentRetry)
                report.attachmentsRetried = retry.retried
                report.attachmentsRecovered = retry.recovered + casRecovered
            }

            try store.finishSyncRun(id: runID, status: "success", statsJSON: report.statsJSON)
        } catch let error as FigError where error == .cancelled {
            cancelled = true
            report.cancelled = true
            try? store.finishSyncRun(id: runID, status: "cancelled", statsJSON: report.statsJSON, error: "cancelled")
        } catch {
            try? store.finishSyncRun(id: runID, status: "failed", statsJSON: report.statsJSON, error: error.localizedDescription)
            throw error
        }
        if cancelled { report.cancelled = true }
        log("同步完成：消息 \(report.messagesSeen)，新增 \(report.messagesInserted)，更新 \(report.messagesUpdated)，附件归档 \(report.attachmentsStored)，缺失 \(report.attachmentsMissing)，重试恢复 \(report.attachmentsRecovered)")
        progress(SyncProgress(
            phase: "done", message: "同步完成",
            conversationIndex: report.conversationsSynced, conversationTotal: report.conversationsTotal,
            messagesProcessed: report.messagesSeen,
            attachmentsStored: report.attachmentsStored,
            attachmentsMissing: report.attachmentsMissing,
            phaseFraction: 1
        ))
        return report
    }

    private func reparseOutdatedMessages(
        options: SyncOptions,
        log: (String) -> Void,
        progress: (SyncProgress) -> Void,
        isCancelled: () -> Bool
    ) throws -> Int {
        let rows = try store.db.query(
            """
            SELECT m.conversation_id, m.source_message_id, m.sender_username, c.username,
                   s.source_db, s.source_table, s.source_local_id, s.server_id, s.sort_seq,
                   s.create_time, s.raw_type, s.raw_content, s.raw_content_blob,
                   s.raw_compress_content, s.raw_packed_info, s.raw_source, s.raw_extra_json
            FROM message m
            JOIN source_message s ON s.id = m.source_message_id
            JOIN conversation c ON c.id = m.conversation_id
            WHERE m.parser_version < ?
            ORDER BY m.create_time ASC
            """,
            [.integer(Int64(ParserVersion.current))]
        )
        guard !rows.isEmpty else { return 0 }
        log("发现 \(rows.count) 条旧版本解析的消息，正在按当前规则重新解析…")
        progress(SyncProgress(phase: "reparse", message: "正在重新解析旧消息（0/\(rows.count) 条）…", itemIndex: 0, itemTotal: rows.count))
        let decoder = MessageDecoder(selfUsername: selfUsername)
        var count = 0
        for row in rows {
            if isCancelled() { throw FigError.cancelled }
            let conversationID = row.int64(0)
            let sourceMessageID = row.int64(1)
            let senderUsername = row.stringValue(2)
            let conversationUsername = row.stringValue(3)
            let raw = RawSourceMessage(
                sourceDB: row.stringValue(4), sourceTable: row.stringValue(5),
                localID: row.int64(6), serverID: row.stringValue(7),
                sortSeq: row.int64(8), createTime: row.int64(9),
                rawType: row.int64(10), contentText: row.string(11),
                contentBlob: row.blob(12), compressContent: row.blob(13),
                packedInfo: row.blob(14), rawSource: row.string(15),
                extraJSON: row.stringValue(16), contentHash: "reparse"
            )
            let sourceRow = SourceMessageRow.makeForReparse(
                conversationUsername: conversationUsername, senderUsername: senderUsername,
                sourceDB: raw.sourceDB, sourceTable: raw.sourceTable,
                localID: raw.localID, serverID: raw.serverID,
                sortSeq: raw.sortSeq, createTime: raw.createTime,
                rawType: raw.rawType, contentText: raw.contentText,
                contentBlob: raw.contentBlob, compressContent: raw.compressContent,
                packedInfo: raw.packedInfo, rawSource: raw.rawSource,
                extraJSON: raw.extraJSON
            )
            var decoded = decoder.decode(sourceRow)
            if options.resolveMedia && !decoded.attachments.isEmpty {
                decoded.attachments = mediaResolver.resolve(attachments: decoded.attachments, message: sourceRow)
            }
            _ = try store.upsertMessage(conversationID: conversationID, sourceMessageID: sourceMessageID, raw: raw, decoded: decoded)
            count += 1
            if count % 25 == 0 || count == rows.count {
                progress(SyncProgress(
                    phase: "reparse", message: "正在重新解析旧消息（\(count)/\(rows.count) 条）…",
                    itemIndex: count, itemTotal: rows.count
                ))
            }
        }
        log("已重新解析 \(count) 条消息")
        return count
    }

    private func retryPendingAttachments(
        isCancelled: () -> Bool,
        log: (String) -> Void,
        progress: (SyncProgress) -> Void,
        force: Bool
    ) throws -> (retried: Int, recovered: Int) {
        let missing = try store.pendingAttachments()
        // 校验已标记 present 的图片：文件不存在或不是有效图片（如历史错误写入的非图片数据）则重新解析
        let presentImages = try store.presentAttachments(kind: "image")
        var invalidPresent: [PendingAttachmentRow] = []
        var corruptAttachmentIDs = Set<Int64>()
        for item in presentImages {
            guard let rel = item.attachment.storedRelPath else {
                invalidPresent.append(item)
                continue
            }
            let url = store.media.url(for: rel)
            if !Self.isValidImageFile(url) {
                invalidPresent.append(item)
                if let id = item.attachment.id { corruptAttachmentIDs.insert(id) }
            }
        }
        let backoffIDs = force ? [] : ((try? store.backoffAttachmentIDs()) ?? [])
        let filteredMissing = missing.filter { item in
            guard let id = item.attachment.id else { return false }
            // 已有缩略图的记录继续尝试寻找完整图（MediaResolver 会跳过重复解码缩略图）
            if item.attachment.status == "thumb" { return true }
            return !backoffIDs.contains(id)
        }
        // 已 present 但文件仍不完整的视频（例如微信只下载了部分分片）也进入重试；完整后会更新
        let presentVideos = try store.presentAttachments(kind: "video")
        var incompleteVideos: [PendingAttachmentRow] = []
        for item in presentVideos {
            guard let rel = item.attachment.storedRelPath, !rel.isEmpty, store.media.exists(rel) else {
                invalidPresent.append(item)
                continue
            }
            if !MediaResolver.isDecodableVideoFile(store.media.url(for: rel)) {
                invalidPresent.append(item)
                if let id = item.attachment.id { corruptAttachmentIDs.insert(id) }
                continue
            }
            let expected = Self.expectedVideoLength(from: item.attachment)
            if let expected, expected > 0, item.attachment.size < expected {
                incompleteVideos.append(item)
            }
        }
        // 其他已 present 但本地文件丢失/被清掉的附件也重新尝试解析
        for kind in ["file", "voice", "sticker"] {
            let presentItems = try store.presentAttachments(kind: kind)
            for item in presentItems {
                guard let rel = item.attachment.storedRelPath, !rel.isEmpty, store.media.exists(rel) else {
                    invalidPresent.append(item)
                    continue
                }
            }
        }
        let pending = filteredMissing + invalidPresent + incompleteVideos
        guard !pending.isEmpty else { return (0, 0) }
        log("发现 \(missing.count) 个缺失/失败附件、\(invalidPresent.count) 个损坏图片，正在重试解析…")
        progress(SyncProgress(phase: "retry", message: "正在重试缺失/损坏附件（0/\(pending.count) 个）…", itemIndex: 0, itemTotal: pending.count))
        var retried = 0
        var recovered = 0
        for (pendingIndex, item) in pending.enumerated() {
            if isCancelled() { throw FigError.cancelled }
            if (pendingIndex + 1) % 5 == 0 || pendingIndex + 1 == pending.count {
                progress(SyncProgress(
                    phase: "retry", message: "正在重试缺失/损坏附件（\(pendingIndex + 1)/\(pending.count) 个）…",
                    itemIndex: pendingIndex + 1, itemTotal: pending.count
                ))
            }
            guard let attachmentID = item.attachment.id else { continue }
            if corruptAttachmentIDs.contains(attachmentID), let rel = item.attachment.storedRelPath {
                // 删除损坏的 CAS 文件，避免内容寻址写入时因同名文件存在而跳过
                try? FileManager.default.removeItem(at: store.media.url(for: rel))
            }
            let stub = SourceMessageRow.makeStub(
                localID: item.localID, serverID: item.serverID,
                createTime: item.createTime, conversationUsername: item.conversationUsername
            )
            let resolvedList = mediaResolver.resolve(attachments: [item.attachment], message: stub)
            guard var first = resolvedList.first else { continue }
            retried += 1
            if first.status == "present" && (item.attachment.status != "present" || corruptAttachmentIDs.contains(attachmentID)) { recovered += 1 }
            if first.status == "thumb" && ((item.attachment.status != "thumb" && item.attachment.status != "present") || corruptAttachmentIDs.contains(attachmentID)) { recovered += 1 }
            // 对于损坏的 present 附件：若能回退缩略图则采用缩略图，否则回退为 missing 以便 UI 显示占位
            if first.status != "present" && first.status != "thumb" && item.attachment.status == "present" {
                first.status = "missing"
            }
            // 保持已有有效缩略图（status/path 未变化）不覆盖更新
            let unchanged = (first.status == item.attachment.status && first.storedRelPath == item.attachment.storedRelPath && first.sha256 == item.attachment.sha256)
            if !unchanged {
                try store.updateAttachmentResolution(attachmentID: attachmentID, resolved: first)
            }
            if first.status == "present" || first.status == "thumb" {
                try? store.clearAttachmentRetry(attachmentID: attachmentID)
            } else {
                try? store.recordAttachmentRetryFailure(attachmentID: attachmentID, error: first.status)
            }
        }
        log("附件重试完成：恢复 \(recovered) / 重试 \(retried)")
        return (retried, recovered)
    }

    static func expectedVideoLength(from attachment: Attachment) -> Int64? {
        guard let data = attachment.extraJSON.data(using: .utf8),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return attachment.size > 0 ? attachment.size : nil }
        let attrs = (obj["attrs"] as? [String: Any]) ?? [:]
        func positive(_ v: Any?) -> Int64? {
            if let s = v as? String, let n = Int64(s), n > 0 { return n }
            if let n = v as? NSNumber, n.int64Value > 0 { return n.int64Value }
            return nil
        }
        if let v = positive(attrs["length"]) ?? positive(obj["length"]) { return v }
        if let v = positive(attrs["rawlength"]) ?? positive(obj["rawlength"]) { return v }
        return attachment.size > 0 ? attachment.size : nil
    }

    static func isValidImageFile(_ url: URL) -> Bool {
        MediaResolver.isDecodableImageFile(url)
    }

    private struct BatchStats {
        var seen = 0
        var inserted = 0
        var updated = 0
        var attachmentsStored = 0
        var attachmentsMissing = 0
    }

    private func processBatch(
        _ batch: [SourceMessageRow],
        conversationID: Int64,
        options: SyncOptions,
        cursor: inout SyncCursor
    ) throws -> BatchStats {
        var stats = BatchStats()
        let decoder = MessageDecoder(selfUsername: selfUsername)
        var prepared: [(row: SourceMessageRow, decoded: DecodedMessage)] = []
        prepared.reserveCapacity(batch.count)
        var batchKeys = Set<String>()
        for row in batch {
            if let dedupKey = ArchiveStore.messageDedupKey(
                serverID: row.serverID, sortSeq: row.sortSeq, createTime: row.createTime,
                rawType: row.rawType, senderUsername: row.senderUsername
            ) {
                if !batchKeys.insert(dedupKey).inserted {
                    stats.seen += 1
                    continue
                }
                if (try? store.findExistingMessageID(
                    conversationID: conversationID, serverID: row.serverID,
                    sortSeq: row.sortSeq, createTime: row.createTime,
                    rawType: row.rawType, senderUsername: row.senderUsername
                )) != nil {
                    // 微信删除后重新迁移会分配新的 local_id，但 server_id/时间不变；跳过重复插入
                    stats.seen += 1
                    continue
                }
            }
            var decoded = decoder.decode(row)
            if options.resolveMedia && !decoded.attachments.isEmpty {
                decoded.attachments = mediaResolver.resolve(attachments: decoded.attachments, message: row)
            }
            prepared.append((row, decoded))
            for att in decoded.attachments {
                if att.status == "present" || att.status == "thumb" { stats.attachmentsStored += 1 }
                else if att.status == "missing" { stats.attachmentsMissing += 1 }
            }
        }
        try store.db.transaction {
            for item in prepared {
                let raw = item.row.toRawSourceMessage()
                let (sourceID, _) = try store.upsertSourceMessage(conversationID: conversationID, raw: raw)
                let existing = try store.db.queryOne("SELECT id FROM message WHERE source_message_id = ?", [.integer(sourceID)])
                _ = try store.upsertMessage(conversationID: conversationID, sourceMessageID: sourceID, raw: raw, decoded: item.decoded)
                if existing == nil { stats.inserted += 1 } else { stats.updated += 1 }
                stats.seen += 1
            }
            if let last = batch.last {
                cursor.lastSortSeq = last.sortSeq
                cursor.lastLocalID = last.localID
                cursor.lastSourceDB = last.sourceDB
                try store.saveSyncState(cursor)
            }
        }
        return stats
    }

    private func latestSummary(from row: SourceMessageRow?, decoder: MessageDecoder) -> String {
        guard let row else { return "" }
        let decoded = decoder.decode(row)
        switch decoded.category {
        case MessageCategory.text: return String(decoded.searchText.prefix(120))
        case MessageCategory.image: return "[图片]"
        case MessageCategory.voice: return "[语音]"
        case MessageCategory.video: return "[视频]"
        case MessageCategory.file: return "[文件]"
        case MessageCategory.sticker: return "[动画表情]"
        case MessageCategory.link: return "[链接]"
        case MessageCategory.card: return "[卡片]"
        case MessageCategory.call: return "[通话]"
        case MessageCategory.revoke: return "[撤回消息]"
        case MessageCategory.system: return String(decoded.searchText.prefix(120))
        default: return "[消息]"
        }
    }

    private static func kind(for username: String) -> String {
        if username.hasSuffix("@chatroom") { return "group" }
        if username.hasPrefix("gh_") { return "official" }
        if username.contains("@openim") { return "openim" }
        return "friend"
    }

    private static func sessionExtraJSON(_ session: SourceSession) -> String {
        let obj: [String: Any] = [
            "last_msg_type": session.lastMsgType,
            "last_msg_sub_type": session.lastMsgSubType,
            "last_msg_sender": session.lastMsgSender,
            "unread_count": session.unreadCount,
            "is_hidden": session.isHidden ? 1 : 0,
            "draft": session.draft,
        ]
        guard let data = try? JSONSerialization.data(withJSONObject: obj, options: [.sortedKeys]),
              let s = String(data: data, encoding: .utf8) else { return "{}" }
        return s
    }
}
