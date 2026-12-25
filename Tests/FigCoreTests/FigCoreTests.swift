import CryptoKit
import Foundation
import Testing
@testable import FigCore

private func makeTempDir(_ name: String = "fig-test") throws -> URL {
    let url = FileManager.default.temporaryDirectory.appendingPathComponent("\(name)-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    return url
}

@Test func sqliteBasicCRUDAndTransaction() throws {
    let dir = try makeTempDir()
    defer { try? FileManager.default.removeItem(at: dir) }
    let db = try SQLiteDatabase(path: dir.appendingPathComponent("t.db"))
    try db.execute("CREATE TABLE t(id INTEGER PRIMARY KEY, name TEXT, data BLOB)")
    try db.transaction {
        try db.execute("INSERT INTO t(name, data) VALUES (?, ?)", [.text("a"), .blob(Data([1, 2, 3]))])
        try db.execute("INSERT INTO t(name, data) VALUES (?, ?)", [.text("b"), .blob(Data())])
    }
    let rows = try db.query("SELECT id, name, data FROM t ORDER BY id")
    #expect(rows.count == 2)
    #expect(rows[0].stringValue(1) == "a")
    #expect(rows[0].blob(2) == Data([1, 2, 3]))
    #expect(rows[1].stringValue(1) == "b")

    #expect(throws: Error.self) {
        try db.transaction {
            try db.execute("INSERT INTO t(name) VALUES ('rolled-back')")
            throw FigError.io("boom")
        }
    }
    #expect(try db.queryOne("SELECT COUNT(*) FROM t")?.int64(0) == 2)
    db.close()
}

@Test func sqliteUserVersionAndTables() throws {
    let dir = try makeTempDir()
    defer { try? FileManager.default.removeItem(at: dir) }
    let db = try SQLiteDatabase(path: dir.appendingPathComponent("v.db"))
    #expect(try db.userVersion() == 0)
    try db.setUserVersion(3)
    #expect(try db.userVersion() == 3)
    try db.execute("CREATE TABLE foo(x INTEGER)")
    #expect(try db.tableExists("foo"))
    #expect(try !db.tableExists("bar"))
    #expect(try db.columnNames(table: "foo") == ["x"])
    db.close()
}

@Test func configStoreStorageRootAndAccounts() throws {
    let dir = try makeTempDir()
    defer { try? FileManager.default.removeItem(at: dir) }
    let paths = FigPaths(appSupport: dir.appendingPathComponent("support"))
    let store = try ConfigStore(paths: paths)
    #expect(store.storageRoot.standardizedFileURL.path == paths.defaultDataRoot.standardizedFileURL.path)
    let custom = dir.appendingPathComponent("external")
    try store.setString(custom.path, for: SettingsKey.storageRoot)
    #expect(store.storageRoot.standardizedFileURL.path == custom.standardizedFileURL.path)

    try store.setBool(true, for: SettingsKey.autoBackupAfterSync)
    #expect(store.bool(for: SettingsKey.autoBackupAfterSync))
    try store.setInt(7, for: SettingsKey.cloudRetentionCount)
    #expect(store.int(for: SettingsKey.cloudRetentionCount) == 7)

    try store.upsertAccount(AccountInfo(accountID: "wxid_abc_1234", displayName: "A"))
    #expect(store.accounts().count == 1)
    #expect(store.storageRoot(for: "wxid_abc_1234").path == custom.path)
    let override = dir.appendingPathComponent("override")
    try store.upsertAccount(AccountInfo(accountID: "wxid_abc_1234", displayName: "A2", dataRootOverride: override.path))
    #expect(store.storageRoot(for: "wxid_abc_1234").path == override.path)
    #expect(store.accounts().first?.displayName == "A2")
}

@Test func mediaStoreContentAddressingAndDedup() throws {
    let dir = try makeTempDir()
    defer { try? FileManager.default.removeItem(at: dir) }
    let store = MediaStore(accountDirectory: dir.appendingPathComponent("acct"))
    let a = try store.storeData(Data("hello".utf8), ext: ".TXT")
    let b = try store.storeData(Data("hello".utf8), ext: "txt")
    #expect(a.sha256 == b.sha256)
    #expect(a.relativePath == b.relativePath)
    #expect(a.relativePath.hasPrefix("media/"))
    #expect(a.relativePath.hasSuffix(".txt"))
    #expect(store.exists(a.relativePath))

    let source = dir.appendingPathComponent("big.bin")
    try Data(repeating: 0x41, count: 2_500_000).write(to: source)
    let fromFile = try store.storeFile(at: source)
    #expect(fromFile.size == 2_500_000)
    #expect(store.exists(fromFile.relativePath))
    #expect(try Data(contentsOf: store.url(for: fromFile.relativePath)).count == 2_500_000)
}

@Test func accountSchemaMigrateAndConversationMessageRoundTrip() throws {
    let dir = try makeTempDir()
    defer { try? FileManager.default.removeItem(at: dir) }
    let store = try ArchiveStore(accountID: "acct", accountDirectory: dir.appendingPathComponent("acct"))
    #expect(try store.db.userVersion() == AccountSchema.currentVersion)
    #expect(try store.db.tableExists("message_fts"))

    let convID = try store.upsertConversation(
        username: "wxid_friend", kind: "friend", displayName: "好友",
        lastTimestamp: 100, sortTimestamp: 100, summary: "你好"
    )
    #expect(convID > 0)
    let again = try store.upsertConversation(
        username: "wxid_friend", kind: "friend", displayName: "好友改名",
        lastTimestamp: 200, sortTimestamp: 200, summary: "更新"
    )
    #expect(convID == again)
    #expect(try store.conversations().count == 1)
    #expect(try store.conversation(id: convID)?.summary == "更新")

    let raw = RawSourceMessage(
        sourceDB: "message_0.db", sourceTable: "Msg_test", localID: 1,
        serverID: "123", sortSeq: 1000, createTime: 100, rawType: 1,
        contentText: "你好，世界", contentHash: "hash1"
    )
    let (sourceID, changed) = try store.upsertSourceMessage(conversationID: convID, raw: raw)
    #expect(changed)
    let (sourceID2, changed2) = try store.upsertSourceMessage(conversationID: convID, raw: raw)
    #expect(sourceID == sourceID2)
    #expect(!changed2)

    let decoded = DecodedMessage(
        category: "text", typeBase: 1, senderUsername: "wxid_friend", direction: "incoming",
        payloadJSON: #"{"Text":"你好，世界"}"#, searchText: "你好，世界"
    )
    let msgID = try store.upsertMessage(conversationID: convID, sourceMessageID: sourceID, raw: raw, decoded: decoded)
    #expect(msgID > 0)
    let msgs = try store.messages(conversationID: convID)
    #expect(msgs.count == 1)
    #expect(msgs[0].category == "text")
    #expect(msgs[0].searchText == "你好，世界")

    let hits = try store.search(query: "世界")
    #expect(hits.count == 1)
    #expect(hits.first?.messageID == msgID)
    let hits3 = try store.search(query: "好，世")
    #expect(hits3.count == 1)
    #expect(try store.search(query: "不存在").isEmpty)

    let att = Attachment(kind: "image", sha256: "abc", storedRelPath: "media/ab/abc.jpg", size: 10, mime: "image/jpeg", status: "present")
    try store.replaceAttachments(messageID: msgID, attachments: [att])
    #expect(try store.attachments(messageID: msgID).count == 1)
    var att2 = att
    att2.transcription = "x"
    try store.replaceAttachments(messageID: msgID, attachments: [att2])
    #expect(try store.attachments(messageID: msgID).last?.transcription == "x")

    var cursor = try store.syncState(conversationID: convID)
    #expect(cursor.lastSortSeq == 0)
    cursor.lastSortSeq = 1000
    cursor.lastLocalID = 1
    try store.saveSyncState(cursor)
    #expect(try store.syncState(conversationID: convID).lastLocalID == 1)

    try store.rebuildSearchIndex()
    #expect(try store.search(query: "世界").count == 1)
    #expect(try store.totalMessageCount() == 1)
    #expect(try store.messageCount(conversationID: convID) == 1)
}

@Test func encryptedAccountDatabaseRequiresPassword() throws {
    let dir = try makeTempDir()
    defer { try? FileManager.default.removeItem(at: dir) }
    let accountDir = dir.appendingPathComponent("account")
    let store = try ArchiveStore(accountID: "acct", accountDirectory: accountDir, password: "pw123")
    let convID = try store.upsertConversation(username: "wxid_friend", kind: "friend", displayName: "好友")
    #expect(convID > 0)
    store.db.close()
    let dbURL = accountDir.appendingPathComponent("fig.db")
    #expect(AccountEncryption.isEncrypted(databaseURL: dbURL))

    // 无密码打开失败
    #expect(throws: Error.self) {
        _ = try ArchiveStore(accountID: "acct", accountDirectory: accountDir)
    }
    // 错误密码失败
    #expect(throws: Error.self) {
        _ = try ArchiveStore(accountID: "acct", accountDirectory: accountDir, password: "wrong")
    }
    // 正确密码可以读取
    let reopened = try ArchiveStore(accountID: "acct", accountDirectory: accountDir, password: "pw123")
    #expect(try reopened.conversations().count == 1)
    #expect(try reopened.conversations().first?.displayName == "好友")
    reopened.db.close()
}

@Test func accountEncryptionMigratePlaintextToEncryptedAndBack() throws {
    let dir = try makeTempDir()
    defer { try? FileManager.default.removeItem(at: dir) }
    let accountDir = dir.appendingPathComponent("account")
    let store = try ArchiveStore(accountID: "acct", accountDirectory: accountDir)
    _ = try store.upsertConversation(username: "wxid_x", kind: "friend", displayName: "X")
    try store.db.execute("PRAGMA wal_checkpoint(TRUNCATE)")
    store.db.close()
    let dbURL = accountDir.appendingPathComponent("fig.db")
    #expect(!AccountEncryption.isEncrypted(databaseURL: dbURL))

    try AccountEncryption.encryptDatabase(at: dbURL, password: "secret")
    #expect(AccountEncryption.isEncrypted(databaseURL: dbURL))
    #expect(throws: Error.self) { _ = try ArchiveStore(accountID: "acct", accountDirectory: accountDir) }
    let enc = try ArchiveStore(accountID: "acct", accountDirectory: accountDir, password: "secret")
    #expect(try enc.conversations().count == 1)
    enc.db.close()

    try AccountEncryption.decryptDatabase(at: dbURL, password: "secret")
    #expect(!AccountEncryption.isEncrypted(databaseURL: dbURL))
    let plain = try ArchiveStore(accountID: "acct", accountDirectory: accountDir)
    #expect(try plain.conversations().count == 1)
    plain.db.close()
}

@Test func processRunnerAugmentsPathAndLocatesFFmpeg() {
    let env = ProcessRunner.augmentedEnvironment(base: ["PATH": "/usr/bin:/bin"])
    #expect(env["PATH"]?.contains("/opt/homebrew/bin") == true)
    #expect(env["PATH"]?.contains("/.local/bin") == true)
    let homeFfmpeg = NSHomeDirectory() + "/.local/bin/ffmpeg"
    if FileManager.default.isExecutableFile(atPath: homeFfmpeg) {
        #expect(env["FFMPEG_PATH"] == homeFfmpeg)
    }
    // 不应覆盖已有的 FFMPEG_PATH
    let custom = ProcessRunner.augmentedEnvironment(base: ["PATH": "/usr/bin:/bin", "FFMPEG_PATH": "/custom/ffmpeg"])
    #expect(custom["FFMPEG_PATH"] == "/custom/ffmpeg")
}

@Test func attachmentPaginationAndCount() throws {
    let dir = try makeTempDir()
    defer { try? FileManager.default.removeItem(at: dir) }
    let store = try ArchiveStore(accountID: "acct", accountDirectory: dir.appendingPathComponent("acct"))
    let convID = try store.upsertConversation(username: "wxid_friend", kind: "friend", displayName: "好友", lastTimestamp: 100, sortTimestamp: 100)
    for i in 1...5 {
        let raw = RawSourceMessage(sourceDB: "message_0.db", sourceTable: "Msg_x", localID: Int64(i), serverID: String(i), sortSeq: Int64(i) * 1000, createTime: Int64(i * 100), rawType: 3, contentHash: "h\(i)")
        let (sid, _) = try store.upsertSourceMessage(conversationID: convID, raw: raw)
        let att = Attachment(kind: "image", sha256: "sha\(i)", storedRelPath: "media/sha\(i)", size: Int64(i), status: "present")
        _ = try store.upsertMessage(conversationID: convID, sourceMessageID: sid, raw: raw, decoded: DecodedMessage(category: "image", typeBase: 3, senderUsername: "wxid_friend", direction: "incoming", payloadJSON: "{}", searchText: "", attachments: [att]))
        // 额外加一个文件附件
        let fileRaw = RawSourceMessage(sourceDB: "message_0.db", sourceTable: "Msg_x", localID: Int64(100 + i), serverID: String(100 + i), sortSeq: Int64(100000 + i), createTime: Int64(1000 + i), rawType: 49, contentHash: "f\(i)")
        let (fsid, _) = try store.upsertSourceMessage(conversationID: convID, raw: fileRaw)
        let fatt = Attachment(kind: "file", size: 10, originalName: "f\(i).txt", status: "present")
        _ = try store.upsertMessage(conversationID: convID, sourceMessageID: fsid, raw: fileRaw, decoded: DecodedMessage(category: "file", typeBase: 49, senderUsername: "wxid_friend", direction: "incoming", payloadJSON: "{}", searchText: "", attachments: [fatt]))
    }
    #expect(try store.attachmentsCount(conversationID: convID) == 10)
    #expect(try store.attachmentsCount(conversationID: convID, kind: "image") == 5)
    let page1 = try store.attachments(conversationID: convID, kind: "image", limit: 2, offset: 0)
    let page2 = try store.attachments(conversationID: convID, kind: "image", limit: 2, offset: 2)
    let page3 = try store.attachments(conversationID: convID, kind: "image", limit: 2, offset: 4)
    #expect(page1.count == 2)
    #expect(page2.count == 2)
    #expect(page3.count == 1)
    let ids = (page1 + page2 + page3).map { $0.attachment.id }
    #expect(Set(ids).count == 5)
    #expect(try store.attachments(conversationID: convID, kind: "file", limit: 10, offset: 0).count == 5)
}

@Test func attachmentSearchAndOrphanCleanup() throws {
    let dir = try makeTempDir()
    defer { try? FileManager.default.removeItem(at: dir) }
    let store = try ArchiveStore(accountID: "acct", accountDirectory: dir.appendingPathComponent("acct"))
    let convID = try store.upsertConversation(username: "wxid_friend", kind: "friend", displayName: "好友")
    let validData = Data("valid".utf8)
    let stored = try store.media.storeData(validData, ext: "txt")
    let raw = RawSourceMessage(sourceDB: "message_0.db", sourceTable: "Msg_x", localID: 1, serverID: "1", sortSeq: 1000, createTime: 1000, rawType: 49, contentHash: "h1")
    let (sid, _) = try store.upsertSourceMessage(conversationID: convID, raw: raw)
    let att = Attachment(kind: "file", sha256: stored.sha256, storedRelPath: stored.relativePath, size: stored.size, originalName: "季度报告.pdf", status: "present", transcription: "", extraJSON: "{}")
    _ = try store.upsertMessage(conversationID: convID, sourceMessageID: sid, raw: raw, decoded: DecodedMessage(category: "file", typeBase: 49, senderUsername: "wxid_friend", direction: "incoming", payloadJSON: "{}", searchText: "季度报告", attachments: [att]))
    #expect(try store.attachments(conversationID: convID, search: "季度").count == 1)
    #expect(try store.attachmentsCount(conversationID: convID, search: "季度") == 1)
    #expect(try store.attachments(conversationID: convID, search: "不存在").isEmpty)

    // 创建一个孤儿媒体文件，清理时仅删除它
    let orphanDir = store.media.mediaDirectory.appendingPathComponent("zz")
    try FileManager.default.createDirectory(at: orphanDir, withIntermediateDirectories: true)
    let orphan = orphanDir.appendingPathComponent("orphan.bin")
    try Data(repeating: 0x55, count: 123).write(to: orphan)
    let result = try store.cleanupOrphanMedia()
    #expect(result.removedFiles == 1)
    #expect(result.removedBytes == 123)
    #expect(!FileManager.default.fileExists(atPath: orphan.path))
    #expect(FileManager.default.fileExists(atPath: store.media.url(for: stored.relativePath).path))
}

@Test func searchCategoryFilterAndEncryptedRekey() throws {
    let dir = try makeTempDir()
    defer { try? FileManager.default.removeItem(at: dir) }
    let accountDir = dir.appendingPathComponent("acct")
    let store = try ArchiveStore(accountID: "acct", accountDirectory: accountDir, password: "oldpass")
    let convID = try store.upsertConversation(username: "wxid_friend", kind: "friend", displayName: "好友")
    for (i, cat) in ["text", "image"].enumerated() {
        let raw = RawSourceMessage(sourceDB: "message_0.db", sourceTable: "Msg_x", localID: Int64(i + 1), serverID: String(i + 1), sortSeq: Int64((i + 1) * 1000), createTime: Int64(1000 + i), rawType: 1, contentHash: "h\(i)")
        let (sid, _) = try store.upsertSourceMessage(conversationID: convID, raw: raw)
        _ = try store.upsertMessage(conversationID: convID, sourceMessageID: sid, raw: raw, decoded: DecodedMessage(category: cat, typeBase: 1, senderUsername: "wxid_friend", direction: "incoming", payloadJSON: "{}", searchText: "共同关键词"))
    }
    #expect(try store.search(query: "共同关键词").count == 2)
    #expect(try store.search(query: "共同关键词", category: "image").count == 1)
    #expect(try store.search(query: "共同关键词", category: "text").count == 1)
    store.db.close()

    let dbURL = FigPaths.databaseURL(accountDirectory: accountDir)
    try AccountEncryption.rekeyDatabase(at: dbURL, oldPassword: "oldpass", newPassword: "newpass")
    #expect(throws: Error.self) { _ = try ArchiveStore(accountID: "acct", accountDirectory: accountDir, password: "oldpass") }
    let reopened = try ArchiveStore(accountID: "acct", accountDirectory: accountDir, password: "newpass")
    #expect(try reopened.totalMessageCount() == 2)
    reopened.db.close()
}

@Test func deduplicateMessagesByServerIDKeepsUsableAttachments() throws {
    let dir = try makeTempDir()
    defer { try? FileManager.default.removeItem(at: dir) }
    let store = try ArchiveStore(accountID: "acct", accountDirectory: dir.appendingPathComponent("acct"))
    let convID = try store.upsertConversation(username: "wxid_friend", kind: "friend", displayName: "好友")
    func addMessage(localID: Int64, serverID: String, hash: String, attachmentStatus: String?) throws {
        let raw = RawSourceMessage(sourceDB: "message_0.db", sourceTable: "Msg_x", localID: localID, serverID: serverID, sortSeq: 1000, createTime: 1000, rawType: 3, contentHash: hash)
        let (sid, _) = try store.upsertSourceMessage(conversationID: convID, raw: raw)
        let att = attachmentStatus.map { Attachment(kind: "image", sha256: "sha-old", storedRelPath: "media/xx/sha-old.jpg", size: 10, mime: "image/jpeg", status: $0) }
        _ = try store.upsertMessage(conversationID: convID, sourceMessageID: sid, raw: raw, decoded: DecodedMessage(category: "image", typeBase: 3, senderUsername: "wxid_friend", direction: "incoming", payloadJSON: "{}", searchText: "重复消息测试", attachments: att.map { [$0] } ?? []))
    }
    try addMessage(localID: 1, serverID: "777888", hash: "h1", attachmentStatus: "present")
    try addMessage(localID: 2, serverID: "777888", hash: "h2", attachmentStatus: "missing")
    #expect(try store.totalMessageCount() == 2)
    let removed = try store.deduplicateMessages()
    #expect(removed == 1)
    #expect(try store.totalMessageCount() == 1)
    #expect(try store.db.queryOne("SELECT COUNT(*) FROM source_message")?.int64(0) == 1)
    let msg = try #require(try store.allMessages(conversationID: convID).first)
    #expect(msg.attachments.first?.status == "present")
    #expect(try store.search(query: "重复消息测试").count == 1)
}


@Test func replaceAttachmentsPreservesUsableAttachmentsWhenSourceUnavailable() throws {
    let dir = try makeTempDir()
    defer { try? FileManager.default.removeItem(at: dir) }
    let store = try ArchiveStore(accountID: "acct", accountDirectory: dir.appendingPathComponent("acct"))
    let convID = try store.upsertConversation(username: "wxid_friend", kind: "friend", displayName: "好友")
    let raw = RawSourceMessage(sourceDB: "message_0.db", sourceTable: "Msg_x", localID: 1, serverID: "1", sortSeq: 1000, createTime: 1000, rawType: 3, contentHash: "h1")
    let (sid, _) = try store.upsertSourceMessage(conversationID: convID, raw: raw)
    let stored = try store.media.storeData(Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A]), ext: "png")
    let present = Attachment(kind: "image", sha256: stored.sha256, storedRelPath: stored.relativePath, size: stored.size, mime: "image/png", status: "present", transcription: "保留转写", ocrText: "保留OCR")
    let msgID = try store.upsertMessage(conversationID: convID, sourceMessageID: sid, raw: raw, decoded: DecodedMessage(category: "image", typeBase: 3, senderUsername: "wxid_friend", direction: "incoming", payloadJSON: "{}", searchText: "", attachments: [present]))
    // 重新解析时源文件已不可用（微信端删除后重新迁移）：new 为 missing
    let unavailable = Attachment(kind: "image", size: 10, mime: "image/png", status: "missing")
    try store.replaceAttachments(messageID: msgID, attachments: [unavailable])
    let kept = try #require(try store.attachments(messageID: msgID).first)
    #expect(kept.status == "present")
    #expect(kept.sha256 == stored.sha256)
    #expect(kept.storedRelPath == stored.relativePath)
    #expect(kept.transcription == "保留转写")
    #expect(kept.ocrText == "保留OCR")
    // 新解析仅找到缩略图时不能把 present 降级为 thumb
    let thumbStored = try store.media.storeData(Data([0xFF, 0xD8, 0xFF, 0xE0, 0x00, 0x10]), ext: "jpg")
    let thumb = Attachment(kind: "image", sha256: thumbStored.sha256, storedRelPath: thumbStored.relativePath, size: thumbStored.size, mime: "image/jpeg", status: "thumb")
    try store.replaceAttachments(messageID: msgID, attachments: [thumb])
    #expect(try store.attachments(messageID: msgID).first?.status == "present")
    // 新的可用附件（更优）仍可正常升级替换
    let better = try store.media.storeData(Data([0xFF, 0xD8, 0xFF, 0xE0, 0x00, 0x11, 0x22]), ext: "jpg")
    let betterAtt = Attachment(kind: "image", sha256: better.sha256, storedRelPath: better.relativePath, size: better.size, mime: "image/jpeg", status: "present")
    try store.replaceAttachments(messageID: msgID, attachments: [betterAtt])
    let updated = try #require(try store.attachments(messageID: msgID).first)
    #expect(updated.status == "present")
    #expect(updated.sha256 == better.sha256)
}

@Test func casRecoveryRestoresMissingFileAndVideoByMD5() throws {
    let dir = try makeTempDir()
    defer { try? FileManager.default.removeItem(at: dir) }
    let store = try ArchiveStore(accountID: "acct", accountDirectory: dir.appendingPathComponent("acct"))
    let convID = try store.upsertConversation(username: "wxid_friend", kind: "friend", displayName: "好友")
    let raw = RawSourceMessage(sourceDB: "message_0.db", sourceTable: "Msg_x", localID: 1, serverID: "1", sortSeq: 1000, createTime: 1000, rawType: 49, contentHash: "h1")
    let (sid, _) = try store.upsertSourceMessage(conversationID: convID, raw: raw)
    func md5Hex(_ data: Data) -> String {
        Insecure.MD5.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }
    let fileData = Data(repeating: 0x41, count: 1024)
    let fileStored = try store.media.storeData(fileData, ext: "txt")
    let videoData = Data(repeating: 0x42, count: 2048)
    let videoStored = try store.media.storeFile(at: { () throws -> URL in
        let u = dir.appendingPathComponent("tmp-video.mp4")
        try videoData.write(to: u)
        return u
    }(), ext: "mp4")
    let sizeOnlyData = Data(repeating: 0x43, count: 3000)
    let sizeOnlyStored = try store.media.storeData(sizeOnlyData, ext: "bin")
    let fileAtt = Attachment(kind: "file", size: Int64(fileData.count), mime: "text/plain", originalName: "a.txt", status: "missing", extraJSON: "{\"md5\":\"\(md5Hex(fileData))\",\"totallen\":\(fileData.count)}")
    let videoAtt = Attachment(kind: "video", size: Int64(videoData.count), mime: "video/mp4", status: "missing", extraJSON: "{\"attrs\":{\"newmd5\":\"\(md5Hex(videoData))\",\"length\":\"\(videoData.count)\"}}")
    let sizeOnlyAtt = Attachment(kind: "file", size: Int64(sizeOnlyData.count), mime: "application/octet-stream", originalName: "b.bin", status: "missing", extraJSON: "{}")
    _ = try store.upsertMessage(conversationID: convID, sourceMessageID: sid, raw: raw, decoded: DecodedMessage(category: "file", typeBase: 49, senderUsername: "wxid_friend", direction: "incoming", payloadJSON: "{}", searchText: "", attachments: [fileAtt, videoAtt, sizeOnlyAtt]))
    let recovered = try store.recoverFileAndVideoAttachmentsFromCAS()
    #expect(recovered == 3)
    let rows = try store.attachments(messageID: 1).sorted { $0.kind < $1.kind || ($0.kind == $1.kind && $0.originalName < $1.originalName) }
    let byKind = Dictionary(grouping: rows, by: { $0.kind })
    #expect(byKind["file"]?.count == 2)
    #expect(byKind["file"]?.allSatisfy { $0.status == "present" } == true)
    let recoveredFile = try #require(byKind["file"]?.first(where: { $0.originalName == "a.txt" }))
    #expect(recoveredFile.sha256 == fileStored.sha256)
    #expect(recoveredFile.storedRelPath == fileStored.relativePath)
    let recoveredVideo = try #require(byKind["video"]?.first)
    #expect(recoveredVideo.status == "present")
    #expect(recoveredVideo.sha256 == videoStored.sha256)
    #expect(recoveredVideo.storedRelPath == videoStored.relativePath)
    let sizeOnly = try #require(byKind["file"]?.first(where: { $0.originalName == "b.bin" }))
    #expect(sizeOnly.status == "present")
    #expect(sizeOnly.sha256 == sizeOnlyStored.sha256)
    // 再次调用不应重复恢复
    #expect(try store.recoverFileAndVideoAttachmentsFromCAS() == 0)
}


@Test func clearAllDataRemovesArchivesAndRecordsButKeepsPreferences() throws {
    let base = try makeTempDir()
    defer { try? FileManager.default.removeItem(at: base) }
    let paths = FigPaths(appSupport: base.appendingPathComponent("support", isDirectory: true))
    try paths.ensureAppSupport()
    let config = try ConfigStore(paths: paths)
    let customRoot = base.appendingPathComponent("custom-root", isDirectory: true)
    try FileManager.default.createDirectory(at: customRoot, withIntermediateDirectories: true)
    try config.setString(customRoot.path, for: SettingsKey.storageRoot)
    try config.setBool(true, for: SettingsKey.syncOfficialAccounts)
    try config.setBool(false, for: SettingsKey.syncWeComUsers)
    try config.setBool(true, for: SettingsKey.dataProtectionEnabled)
    try config.setBool(true, for: SettingsKey.onboardingCompleted)
    try config.setString("acct-other", for: SettingsKey.lastSelectedAccount)
    try config.upsertAccount(AccountInfo(accountID: "acct-default", displayName: "默认账号"))
    try config.upsertAccount(AccountInfo(accountID: "acct-custom", displayName: "自定义账号"))
    _ = try config.addCloudBackupRecord(CloudBackupRecord(accountID: "acct-default", fileName: "fig-a.zip", mode: "full", size: 10, sha256: "abc"))
    try config.addPendingCloudDelete(accountID: "acct-default", remotePath: "/fig-backups/fig-a.zip")

    // 默认根目录与其他存储根目录下的归档文件
    let defaultAccountDir = FigPaths.accountDirectory(root: paths.defaultDataRoot, accountID: "acct-default")
    let customAccountDir = FigPaths.accountDirectory(root: customRoot, accountID: "acct-custom")
    let defaultMedia = defaultAccountDir.appendingPathComponent("media/aa/test.jpg")
    let customMedia = customAccountDir.appendingPathComponent("media/bb/test.mp4")
    let unrelatedFile = customRoot.appendingPathComponent("keep-me.txt")
    for dir in [defaultMedia.deletingLastPathComponent(), customMedia.deletingLastPathComponent()] {
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    }
    try Data([1, 2, 3]).write(to: defaultMedia)
    try Data([4, 5, 6]).write(to: customMedia)
    try Data("keep".utf8).write(to: unrelatedFile)
    try FileManager.default.createDirectory(at: paths.cacheRoot, withIntermediateDirectories: true)
    try FileManager.default.createDirectory(at: paths.logsDir, withIntermediateDirectories: true)

    let result = FigDataCleaner.removeAllArchiveDirectories(config: config, paths: paths)
    #expect(result.errors.isEmpty)
    #expect(!FileManager.default.fileExists(atPath: defaultAccountDir.path))
    #expect(!FileManager.default.fileExists(atPath: customAccountDir.path))
    #expect(!FileManager.default.fileExists(atPath: paths.cacheRoot.path))
    #expect(!FileManager.default.fileExists(atPath: paths.logsDir.path))
    #expect(FileManager.default.fileExists(atPath: unrelatedFile.path))

    try config.clearAllData()
    #expect(config.accounts().isEmpty)
    #expect(config.cloudBackupRecords().isEmpty)
    #expect(config.pendingCloudDeletes().isEmpty)
    #expect(config.string(for: SettingsKey.lastSelectedAccount) == nil)
    #expect(!config.bool(for: SettingsKey.dataProtectionEnabled, default: false))
    // 偏好设置保留
    #expect(config.storageRoot.path == customRoot.path)
    #expect(config.bool(for: SettingsKey.syncOfficialAccounts, default: false))
    #expect(config.bool(for: SettingsKey.syncWeComUsers, default: true) == false)
    #expect(config.bool(for: SettingsKey.onboardingCompleted, default: false))
    config.db.close()
}

@Test func casRecoveryDoesNotMisattributeReferencedOrMD5ClaimedFiles() throws {
    let dir = try makeTempDir()
    defer { try? FileManager.default.removeItem(at: dir) }
    let store = try ArchiveStore(accountID: "acct", accountDirectory: dir.appendingPathComponent("acct"))
    let convID = try store.upsertConversation(username: "wxid_friend", kind: "friend", displayName: "好友")
    func md5Hex(_ data: Data) -> String {
        Insecure.MD5.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }
    // 两个缺失候选同 size+ext：A 有正确 md5，B 无 md5 -> 只应恢复 A
    let dataA = Data(repeating: 0x41, count: 1024)
    let storedA = try store.media.storeData(dataA, ext: "txt")
    // 另一个已 present 的附件引用的文件：无 md5 的缺失候选不能借用它
    let dataP = Data(repeating: 0x50, count: 4096)
    let storedP = try store.media.storeData(dataP, ext: "bin")
    let raw = RawSourceMessage(sourceDB: "message_0.db", sourceTable: "Msg_x", localID: 1, serverID: "1", sortSeq: 1000, createTime: 1000, rawType: 49, contentHash: "h1")
    let (sid, _) = try store.upsertSourceMessage(conversationID: convID, raw: raw)
    let presentAtt = Attachment(kind: "file", sha256: storedP.sha256, storedRelPath: storedP.relativePath, size: storedP.size, originalName: "present.bin", status: "present")
    let attA = Attachment(kind: "file", size: Int64(dataA.count), originalName: "a.txt", status: "missing", extraJSON: "{\"md5\":\"\(md5Hex(dataA))\"}")
    let attB = Attachment(kind: "file", size: Int64(dataA.count), originalName: "b.txt", status: "missing", extraJSON: "{}")
    let attC = Attachment(kind: "file", size: Int64(dataP.count), originalName: "c.bin", status: "missing", extraJSON: "{}")
    _ = try store.upsertMessage(conversationID: convID, sourceMessageID: sid, raw: raw, decoded: DecodedMessage(category: "file", typeBase: 49, senderUsername: "wxid_friend", direction: "incoming", payloadJSON: "{}", searchText: "", attachments: [presentAtt, attA, attB, attC]))
    let recovered = try store.recoverFileAndVideoAttachmentsFromCAS()
    #expect(recovered == 1)
    let rows = try store.attachments(messageID: 1)
    let a = try #require(rows.first(where: { $0.originalName == "a.txt" }))
    let b = try #require(rows.first(where: { $0.originalName == "b.txt" }))
    let c = try #require(rows.first(where: { $0.originalName == "c.bin" }))
    #expect(a.status == "present")
    #expect(a.storedRelPath == storedA.relativePath)
    #expect(b.status == "missing")
    #expect(c.status == "missing")
}

@Test func casRecoveryRestoresVideoWithoutMD5BySize() throws {
    let dir = try makeTempDir()
    defer { try? FileManager.default.removeItem(at: dir) }
    let store = try ArchiveStore(accountID: "acct", accountDirectory: dir.appendingPathComponent("acct"))
    let convID = try store.upsertConversation(username: "wxid_friend", kind: "friend", displayName: "好友")
    let videoData = Data(repeating: 0x56, count: 8192)
    let videoStored = try store.media.storeData(videoData, ext: "mp4")
    let raw = RawSourceMessage(sourceDB: "message_0.db", sourceTable: "Msg_x", localID: 1, serverID: "1", sortSeq: 1000, createTime: 1000, rawType: 43, contentHash: "h1")
    let (sid, _) = try store.upsertSourceMessage(conversationID: convID, raw: raw)
    // 真实微信视频消息常常没有 md5/newmd5/rawmd5
    let videoAtt = Attachment(kind: "video", size: Int64(videoData.count), status: "missing", extraJSON: "{\"attrs\":{\"length\":\"\(videoData.count)\"}}")
    _ = try store.upsertMessage(conversationID: convID, sourceMessageID: sid, raw: raw, decoded: DecodedMessage(category: "video", typeBase: 43, senderUsername: "wxid_friend", direction: "incoming", payloadJSON: "{}", searchText: "", attachments: [videoAtt]))
    #expect(try store.recoverFileAndVideoAttachmentsFromCAS() == 1)
    let recovered = try #require(try store.attachments(messageID: 1).first)
    #expect(recovered.status == "present")
    #expect(recovered.storedRelPath == videoStored.relativePath)
    #expect(recovered.mime == "video/mp4")
}

@Test func processRunnerHandlesLargeOutputAndTimeout() throws {
    let dir = try makeTempDir()
    defer { try? FileManager.default.removeItem(at: dir) }
    let big = dir.appendingPathComponent("big.sh")
    let bigBody = """
    #!/bin/sh
    i=0
    while [ $i -lt 4000 ]; do
      echo "stdout-line-$i-xxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxx"
      echo "stderr-line-$i-yyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyy" >&2
      i=$((i+1))
    done
    exit 0
    """
    try bigBody.write(to: big, atomically: true, encoding: .utf8)
    try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: big.path)
    let result = try ProcessRunner.run(executable: big, arguments: [], timeout: 30)
    #expect(result.succeeded)
    #expect(result.stdout.contains("stdout-line-3999"))
    #expect(result.stderr.contains("stderr-line-3999"))

    let slow = dir.appendingPathComponent("slow.sh")
    let slowBody = """
    #!/bin/sh
    trap '' TERM
    sleep 30
    """
    try slowBody.write(to: slow, atomically: true, encoding: .utf8)
    try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: slow.path)
    let start = Date()
    let timedOut = try ProcessRunner.run(executable: slow, arguments: [], timeout: 0.5)
    let elapsed = Date().timeIntervalSince(start)
    #expect(!timedOut.succeeded)
    #expect(elapsed < 5)
}

@Test func searchMarksImageOCRMatchesAndKeepsOCRIndexAfterReparseAndRebuild() throws {
    let dir = try makeTempDir()
    defer { try? FileManager.default.removeItem(at: dir) }
    let store = try ArchiveStore(accountID: "acct", accountDirectory: dir.appendingPathComponent("acct"))
    let convID = try store.upsertConversation(username: "wxid_friend", kind: "friend", displayName: "好友")

    let imageRaw = RawSourceMessage(sourceDB: "message_0.db", sourceTable: "Msg_x", localID: 1, serverID: "img-1", sortSeq: 1000, createTime: 1000, rawType: 3, contentHash: "h1")
    let (imageSid, _) = try store.upsertSourceMessage(conversationID: convID, raw: imageRaw)
    let stored = try store.media.storeData(Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A]), ext: "png")
    let imageAtt = Attachment(kind: "image", sha256: stored.sha256, storedRelPath: stored.relativePath, size: stored.size, mime: "image/png", status: "present")
    let imageMsgID = try store.upsertMessage(
        conversationID: convID, sourceMessageID: imageSid, raw: imageRaw,
        decoded: DecodedMessage(category: "image", typeBase: 3, senderUsername: "wxid_friend", direction: "incoming", payloadJSON: "{}", searchText: "", attachments: [imageAtt])
    )
    let attachmentID = try #require(try store.attachments(messageID: imageMsgID).first?.id)
    try store.updateAttachmentText(attachmentID: attachmentID, ocrText: "图片里的会议纪要内容")

    let textRaw = RawSourceMessage(sourceDB: "message_0.db", sourceTable: "Msg_x", localID: 2, serverID: "txt-1", sortSeq: 2000, createTime: 2000, rawType: 1, contentHash: "h2")
    let (textSid, _) = try store.upsertSourceMessage(conversationID: convID, raw: textRaw)
    let textMsgID = try store.upsertMessage(
        conversationID: convID, sourceMessageID: textSid, raw: textRaw,
        decoded: DecodedMessage(category: "text", typeBase: 1, senderUsername: "wxid_friend", direction: "incoming", payloadJSON: "{\"v\":1,\"text\":\"普通会议纪要\"}", searchText: "普通会议纪要")
    )

    let hits = try store.search(query: "会议纪要")
    #expect(hits.count == 2)
    let imageHit = try #require(hits.first { $0.messageID == imageMsgID })
    let textHit = try #require(hits.first { $0.messageID == textMsgID })
    #expect(imageHit.matchesImageOCR)
    #expect(imageHit.snippet.contains("图片里的会议纪要内容"))
    #expect(!textHit.matchesImageOCR)
    #expect(textHit.snippet.contains("普通会议纪要"))

    // 重新解析该图片消息（新解析结果附件缺失）时，保留旧 OCR 文本，搜索索引也必须继续包含 OCR 文本。
    _ = try store.upsertMessage(
        conversationID: convID, sourceMessageID: imageSid, raw: imageRaw,
        decoded: DecodedMessage(category: "image", typeBase: 3, senderUsername: "wxid_friend", direction: "incoming", payloadJSON: "{}", searchText: "", attachments: [Attachment(kind: "image", size: 0, mime: "image/png", status: "missing")])
    )
    let afterReparse = try store.search(query: "会议纪要")
    #expect(afterReparse.first { $0.messageID == imageMsgID }?.matchesImageOCR == true)

    // 重建索引同样保留附件 OCR 文本。
    try store.rebuildSearchIndex()
    let afterRebuild = try store.search(query: "会议纪要")
    #expect(afterRebuild.count == 2)
    let rebuiltImageHit = try #require(afterRebuild.first { $0.messageID == imageMsgID })
    #expect(rebuiltImageHit.matchesImageOCR)
    #expect(try store.search(query: "不存在").isEmpty)
}
