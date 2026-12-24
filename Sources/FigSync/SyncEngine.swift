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
        // 本轮同步开始前已存在的最大附件 id；用于区分本轮新写入的附件，避免同一轮重复解析。
        let existingAttachmentMaxID = (try? store.attachmentMaxID()) ?? 0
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
                let retry = try retryPendingAttachments(
                    isCancelled: isCancelled, log: log, progress: progress,
                    force: options.forceAttachmentRetry,
                    newAttachmentCutoff: existingAttachmentMaxID
                )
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
        let chunkSize = 100
        var count = 0
        while count < rows.count {
            if isCancelled() { throw FigError.cancelled }
            let end = min(count + chunkSize, rows.count)
            var prepared: [(conversationID: Int64, sourceMessageID: Int64, raw: RawSourceMessage, decoded: DecodedMessage)] = []
            prepared.reserveCapacity(end - count)
            for idx in count..<end {
                let row = rows[idx]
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
                prepared.append((conversationID, sourceMessageID, raw, decoded))
            }
            // 批量事务提交，避免逐条 autocommit 的 fsync 开销
            try store.db.transaction {
                for item in prepared {
                    _ = try store.upsertMessage(
                        conversationID: item.conversationID,
                        sourceMessageID: item.sourceMessageID,
                        raw: item.raw,
                        decoded: item.decoded
                    )
                }
            }
            count = end
            progress(SyncProgress(
                phase: "reparse", message: "正在重新解析旧消息（\(count)/\(rows.count) 条）…",
                itemIndex: count, itemTotal: rows.count
            ))
        }
        log("已重新解析 \(count) 条消息")
        return count
    }

    private func retryPendingAttachments(
        isCancelled: () -> Bool,
        log: (String) -> Void,
        progress: (SyncProgress) -> Void,
        force: Bool,
        newAttachmentCutoff: Int64
    ) throws -> (retried: Int, recovered: Int) {
        let backoffSeconds: Int64 = 3600
        let pageSize = 500
        struct WorkItem {
            let item: PendingAttachmentRow
            let wasIncompleteVideo: Bool
            let wasCorruptPresent: Bool
            let isVideoThumbRepair: Bool
        }
        var work: [WorkItem] = []
        var seenIDs = Set<Int64>()
        var corruptAttachmentIDs = Set<Int64>()

        func appendWork(_ row: PendingAttachmentRow, incompleteVideo: Bool = false, corruptPresent: Bool = false, thumbRepair: Bool = false) {
            guard let id = row.attachment.id, seenIDs.insert(id).inserted else { return }
            work.append(WorkItem(
                item: row, wasIncompleteVideo: incompleteVideo,
                wasCorruptPresent: corruptPresent, isVideoThumbRepair: thumbRepair
            ))
        }

        // 1) 待重试附件（keyset 分页；退避在 SQL 中过滤），并处理本轮新插入的附件
        try store.db.transaction {
            var afterID: Int64 = 0
            while true {
                let page = try store.pendingAttachments(
                    afterID: afterID, limit: pageSize,
                    excludeBackoff: !force, backoffSeconds: backoffSeconds, minAttempts: 3
                )
                if page.isEmpty { break }
                afterID = page.last?.attachment.id ?? afterID
                for row in page {
                    guard let id = row.attachment.id else { continue }
                    if id > newAttachmentCutoff {
                        // 本轮 processBatch/reparse 刚解析过：不再重复解析，只记一次失败尝试用于后续退避
                        try store.recordAttachmentRetryFailure(attachmentID: id, error: row.attachment.status)
                        continue
                    }
                    let isThumbRow = row.attachment.role == "thumb" && row.attachment.kind == "image"
                    appendWork(row, thumbRepair: isThumbRow)
                }
                if page.count < pageSize { break }
            }
        }

        // 2) 校验此前已 present 的附件：文件丢失/损坏/视频不完整则重新解析
        func collectPresent(kind: String, handler: (PendingAttachmentRow) throws -> Void) throws {
            var afterID: Int64 = 0
            while true {
                let page = try store.presentAttachments(kind: kind, afterID: afterID, limit: pageSize)
                if page.isEmpty { break }
                afterID = page.last?.attachment.id ?? afterID
                for row in page where (row.attachment.id ?? 0) <= newAttachmentCutoff {
                    try handler(row)
                }
                if page.count < pageSize { break }
            }
        }

        try collectPresent(kind: "image") { row in
            guard let id = row.attachment.id else { return }
            let rel = row.attachment.storedRelPath ?? ""
            let url = rel.isEmpty ? nil : store.media.url(for: rel)
            let valid = url.map { FileManager.default.fileExists(atPath: $0.path) && Self.isValidImageFile($0) } ?? false
            if !valid {
                corruptAttachmentIDs.insert(id)
                if let url, FileManager.default.fileExists(atPath: url.path) {
                    try? FileManager.default.removeItem(at: url)
                }
                let isThumb = row.attachment.role == "thumb"
                if !isThumb { appendWork(row, corruptPresent: true) }
                else { appendWork(row, corruptPresent: true, thumbRepair: true) }
            }
        }
        try collectPresent(kind: "video") { row in
            guard let id = row.attachment.id else { return }
            let rel = row.attachment.storedRelPath ?? ""
            let url = rel.isEmpty ? nil : store.media.url(for: rel)
            let exists = url.map { FileManager.default.fileExists(atPath: $0.path) } ?? false
            if !exists || !MediaResolver.isDecodableVideoFile(url!) {
                corruptAttachmentIDs.insert(id)
                if let url, exists { try? FileManager.default.removeItem(at: url) }
                appendWork(row, corruptPresent: true)
                return
            }
            let expected = Self.expectedVideoLength(from: row.attachment)
            if let expected, expected > 0, row.attachment.size < expected {
                appendWork(row, incompleteVideo: true)
            }
        }
        for kind in ["file", "voice", "sticker"] {
            try collectPresent(kind: kind) { row in
                guard let id = row.attachment.id else { return }
                let rel = row.attachment.storedRelPath ?? ""
                if rel.isEmpty || !store.media.exists(rel) {
                    corruptAttachmentIDs.insert(id)
                    appendWork(row, corruptPresent: true)
                }
            }
        }

        guard !work.isEmpty else { return (0, 0) }
        log("发现 \(work.count) 个待重试/修复附件，正在处理…")
        progress(SyncProgress(phase: "retry", message: "正在重试缺失/损坏附件（0/\(work.count) 个）…", itemIndex: 0, itemTotal: work.count))
        var retried = 0
        var recovered = 0
        for (pendingIndex, workItem) in work.enumerated() {
            if isCancelled() { throw FigError.cancelled }
            if (pendingIndex + 1) % 5 == 0 || pendingIndex + 1 == work.count {
                progress(SyncProgress(
                    phase: "retry", message: "正在重试缺失/损坏附件（\(pendingIndex + 1)/\(work.count) 个）…",
                    itemIndex: pendingIndex + 1, itemTotal: work.count
                ))
            }
            let item = workItem.item
            guard let attachmentID = item.attachment.id else { continue }
            let stub = SourceMessageRow.makeStub(
                localID: item.localID, serverID: item.serverID,
                createTime: item.createTime, conversationUsername: item.conversationUsername
            )

            if workItem.isVideoThumbRepair {
                // 视频缩略图依赖父视频重新解析；不能按普通图片（无 md5）处理
                let siblings = (try? store.attachments(messageID: item.messageID)) ?? []
                guard let parent = siblings.first(where: { $0.kind == "video" && $0.role != "thumb" }) else {
                    try store.db.transaction {
                        try store.recordAttachmentRetryFailure(attachmentID: attachmentID, error: "thumb_no_parent")
                    }
                    continue
                }
                let resolvedList = mediaResolver.resolve(attachments: [parent], message: stub)
                let thumbExtra = resolvedList.first(where: { $0.role == "thumb" && $0.kind == "image" && $0.status == "present" })
                retried += 1
                try store.db.transaction {
                    if var thumbExtra {
                        // 直接修复这条现有缩略图记录（文件可能丢失但元数据未变，不能只看 unchanged）
                        thumbExtra.id = attachmentID
                        thumbExtra.messageId = item.messageID
                        try store.updateAttachmentResolution(attachmentID: attachmentID, resolved: thumbExtra)
                        try? store.clearAttachmentRetry(attachmentID: attachmentID)
                        recovered += 1
                    } else {
                        try store.recordAttachmentRetryFailure(attachmentID: attachmentID, error: "thumb_missing")
                    }
                }
                continue
            }

            let original = item.attachment
            let isCorruptPresent = workItem.wasCorruptPresent || corruptAttachmentIDs.contains(attachmentID)
            let resolvedList = mediaResolver.resolve(attachments: [original], message: stub)
            guard var resolved = resolvedList.first else { continue }
            let extras = Array(resolvedList.dropFirst())
            retried += 1

            // 对有效但未完成的视频：保留已有 present，不因源文件不可用而丢失
            if original.status == "present", !isCorruptPresent,
               resolved.status != "present", resolved.status != "thumb" {
                resolved = original
            }
            let expectedLength = Self.expectedVideoLength(from: original)
            let stillIncompleteVideo: Bool = {
                guard workItem.wasIncompleteVideo, resolved.status == "present" else { return false }
                if let expected = expectedLength, expected > 0, resolved.size < expected { return true }
                return false
            }()
            let unchanged = resolved.status == original.status
                && resolved.storedRelPath == original.storedRelPath
                && resolved.sha256 == original.sha256
                && resolved.size == original.size
                && resolved.mime == original.mime
            // 注意：损坏 present 文件的元数据可能未变（sha/路径相同），修复后 unchanged 为 true 仍应计入恢复
            if resolved.status == "present", original.status != "present" || isCorruptPresent {
                recovered += 1
            } else if resolved.status == "thumb", original.status != "thumb",
                      original.status != "present" || isCorruptPresent {
                recovered += 1
            }
            let shouldRecordFailure: Bool
            if resolved.status == "missing" || resolved.status == "error" || resolved.status == "pending" {
                shouldRecordFailure = true
            } else if resolved.status == "thumb" && original.status == "thumb" && unchanged {
                // 只有缩略图且没有找到完整图：记录失败用于退避，避免每次同步重扫
                shouldRecordFailure = true
            } else if resolved.status == "present" && stillIncompleteVideo {
                shouldRecordFailure = true
            } else {
                shouldRecordFailure = false
            }
            try store.db.transaction {
                if !unchanged {
                    try store.updateAttachmentResolution(attachmentID: attachmentID, resolved: resolved)
                }
                for extra in extras {
                    _ = try store.upsertExtraAttachment(messageID: item.messageID, extra: extra)
                }
                if shouldRecordFailure {
                    try store.recordAttachmentRetryFailure(attachmentID: attachmentID, error: resolved.status)
                } else {
                    try? store.clearAttachmentRetry(attachmentID: attachmentID)
                }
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
