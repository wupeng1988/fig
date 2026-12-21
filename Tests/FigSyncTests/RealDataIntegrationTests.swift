import Foundation
import Testing
@testable import FigCore
@testable import FigWeChatSource
@testable import FigSync

/// 仅在显式设置 FIG_REAL_TEST=1 时运行，用真实解密数据做冒烟验证（不打印聊天内容）。
@Test(.enabled(if: ProcessInfo.processInfo.environment["FIG_REAL_TEST"] == "1"))
func realDecryptedDataSmokeSync() throws {
    let accounts = WeChatAccountLocator.locateAccounts().filter {
        FileManager.default.fileExists(atPath: $0.sourceDBRoot.appendingPathComponent("message/message_0.db").path)
    }
    let account = try #require(accounts.first, "未找到可用的已解密账号")
    let archiveDir = FileManager.default.temporaryDirectory
        .appendingPathComponent("fig-real-smoke-\(UUID().uuidString)", isDirectory: true)
    defer { try? FileManager.default.removeItem(at: archiveDir) }
    let engine = try SyncEngine(account: account, archiveDirectory: archiveDir, sourceRoot: account.sourceDBRoot, wxCli: nil)
    defer { engine.store.db.close() }
    // 首次真实数据同步（不解析媒体，控制耗时）
    let report = try engine.sync(options: SyncOptions(includeOfficialAccounts: false, rescanOverlapSeconds: 0, resolveMedia: false), log: { _ in })
    #expect(report.conversationsTotal > 0)
    #expect(report.messagesInserted > 0)
    let conversations = try engine.store.conversations()
    #expect(!conversations.isEmpty)
    let convID = try #require(conversations.first?.id)
    let messages = try engine.store.messages(conversationID: convID, limit: 20)
    #expect(!messages.isEmpty)
    let validCategories: Set<String> = ["text", "image", "voice", "video", "file", "sticker", "link", "card", "system", "revoke", "call", "unknown"]
    #expect(messages.allSatisfy { validCategories.contains($0.category) })
    // 二次同步应为增量（无新消息或仅回扫 0）
    let report2 = try engine.sync(options: SyncOptions(includeOfficialAccounts: false, rescanOverlapSeconds: 0, resolveMedia: false), log: { _ in })
    #expect(report2.messagesInserted == 0)

    // 搜索冒烟：取一条有搜索文本的消息做子串搜索
    if let sample = messages.first(where: { $0.searchText.count >= 3 }) {
        let needle = String(sample.searchText.prefix(3))
        let hits = try engine.store.search(query: needle, limit: 5)
        #expect(!hits.isEmpty)
    }
}

@Test(.enabled(if: ProcessInfo.processInfo.environment["FIG_REAL_MEDIA_TEST"] == "1"))
func realMediaResolutionSmoke() throws {
    let accounts = WeChatAccountLocator.locateAccounts().filter {
        FileManager.default.fileExists(atPath: $0.sourceDBRoot.appendingPathComponent("message/message_0.db").path)
    }
    let account = try #require(accounts.first)
    let reader = SourceReader(dbRoot: account.sourceDBRoot)
    let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("fig-real-media-\(UUID().uuidString)", isDirectory: true)
    defer { try? FileManager.default.removeItem(at: tmp) }
    let store = try ArchiveStore(accountID: account.accountID, accountDirectory: tmp)
    defer { store.db.close() }
    let resolver = MediaResolver(account: account, sourceRoot: account.sourceDBRoot, mediaStore: store.media, wxCli: WxCliTool())
    let decoder = MessageDecoder(selfUsername: WeChatAccountLocator.selfUsername(accountID: account.accountID))
    var resolvedKinds: Set<String> = []
    let sessions = try reader.readSessions()
    for session in sessions.prefix(8) {
        let rows = try reader.readMessages(for: session.username)
        for row in rows.reversed() {
            let decoded = decoder.decode(row)
            guard !decoded.attachments.isEmpty else { continue }
            let kind = decoded.attachments[0].kind
            if resolvedKinds.contains(kind) { continue }
            let resolved = resolver.resolve(attachments: decoded.attachments, message: row)
            if resolved.contains(where: { $0.status == "present" }) {
                resolvedKinds.insert(kind)
            }
            if resolvedKinds.count >= 3 { break }
        }
        if resolvedKinds.count >= 3 { break }
    }
    // 至少应能解析出一类媒体（真实数据里存在图片/文件等）
    #expect(!resolvedKinds.isEmpty)
}

@Test(.enabled(if: ProcessInfo.processInfo.environment["FIG_REAL_TEST"] == "1"))
func realSourcePreparerUsesExistingKey() async throws {
    let accounts = WeChatAccountLocator.locateAccounts().filter {
        FileManager.default.fileExists(atPath: $0.sourceDBRoot.appendingPathComponent("message/message_0.db").path)
    }
    let account = try #require(accounts.first)
    let root = try await SourcePreparer.prepareSourceRoot(for: account, wxCli: WxCliTool(), log: { _ in })
    #expect(FileManager.default.fileExists(atPath: root.appendingPathComponent("message/message_0.db").path))
}

@Test(.enabled(if: ProcessInfo.processInfo.environment["FIG_REAL_MEDIA_TEST"] == "1"))
func realEvaLastImageResolves() throws {
    let accounts = WeChatAccountLocator.locateAccounts().filter {
        FileManager.default.fileExists(atPath: $0.sourceDBRoot.appendingPathComponent("message/message_0.db").path)
    }
    for account in accounts {
        let reader = SourceReader(dbRoot: account.sourceDBRoot)
        let contacts = try reader.readContacts()
        guard let eva = contacts.first(where: { $0.nickName == "EVA" || $0.remark == "EVA" }) else { continue }
        let rows = try reader.readMessages(for: eva.username)
        let decoder = MessageDecoder(selfUsername: WeChatAccountLocator.selfUsername(accountID: account.accountID))
        guard let imageRow = rows.reversed().first(where: { $0.rawType & 0xFFFF_FFFF == 3 }) else { continue }
        let decoded = decoder.decode(imageRow)
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("fig-eva-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tmp) }
        let store = try ArchiveStore(accountID: account.accountID, accountDirectory: tmp)
        defer { store.db.close() }
        let resolver = MediaResolver(account: account, sourceRoot: account.sourceDBRoot, mediaStore: store.media, wxCli: WxCliTool())
        let resolved = resolver.resolve(attachments: decoded.attachments, message: imageRow)
        let att = try #require(resolved.first(where: { $0.kind == "image" }))
        #expect(att.status == "present")
        let rel = try #require(att.storedRelPath)
        let data = try Data(contentsOf: store.media.url(for: rel))
        let magicPNG = data.starts(with: [0x89, 0x50, 0x4E, 0x47])
        let magicJPG = data.starts(with: [0xFF, 0xD8])
        #expect(magicPNG || magicJPG, "stored image is not PNG/JPEG, head=\(Array(data.prefix(16)))")
        return
    }
}

@Test(.enabled(if: ProcessInfo.processInfo.environment["FIG_REAL_MEDIA_TEST"] == "1"))
func realEvaSeveralImagesAreValid() throws {
    let accounts = WeChatAccountLocator.locateAccounts().filter {
        FileManager.default.fileExists(atPath: $0.sourceDBRoot.appendingPathComponent("message/message_0.db").path)
    }
    for account in accounts {
        let reader = SourceReader(dbRoot: account.sourceDBRoot)
        let contacts = try reader.readContacts()
        guard let eva = contacts.first(where: { $0.nickName == "EVA" || $0.remark == "EVA" }) else { continue }
        let rows = try reader.readMessages(for: eva.username)
        let decoder = MessageDecoder(selfUsername: WeChatAccountLocator.selfUsername(accountID: account.accountID))
        let imageRows = rows.reversed().filter { $0.rawType & 0xFFFF_FFFF == 3 }.prefix(12)
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("fig-eva-multi-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tmp) }
        let store = try ArchiveStore(accountID: account.accountID, accountDirectory: tmp)
        defer { store.db.close() }
        let resolver = MediaResolver(account: account, sourceRoot: account.sourceDBRoot, mediaStore: store.media, wxCli: WxCliTool())
        var presentValid = 0
        for row in imageRows {
            let decoded = decoder.decode(row)
            let resolved = resolver.resolve(attachments: decoded.attachments, message: row)
            guard let att = resolved.first(where: { $0.kind == "image" }) else { continue }
            if att.status == "present", let rel = att.storedRelPath {
                let data = try Data(contentsOf: store.media.url(for: rel))
                let valid = data.starts(with: [0x89, 0x50, 0x4E, 0x47]) || data.starts(with: [0xFF, 0xD8])
                #expect(valid, "invalid decoded image for local \(row.localID): head=\(Array(data.prefix(8)))")
                if valid { presentValid += 1 }
            }
        }
        #expect(presentValid > 0)
        return
    }
}

@Test(.enabled(if: ProcessInfo.processInfo.environment["FIG_REAL_MEDIA_TEST"] == "1"))
func realAdamMissingImagesAndDuplicateFileResolve() throws {
    let accounts = WeChatAccountLocator.locateAccounts().filter {
        FileManager.default.fileExists(atPath: $0.sourceDBRoot.appendingPathComponent("message/message_0.db").path)
    }
    for account in accounts {
        let reader = SourceReader(dbRoot: account.sourceDBRoot)
        guard reader.hasMessageTable(for: "wxid_t2rth9ep20gj51") else { continue }
        let rows = try reader.readMessages(for: "wxid_t2rth9ep20gj51")
        let decoder = MessageDecoder(selfUsername: WeChatAccountLocator.selfUsername(accountID: account.accountID))
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("fig-adam-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tmp) }
        let store = try ArchiveStore(accountID: account.accountID, accountDirectory: tmp)
        defer { store.db.close() }
        let resolver = MediaResolver(account: account, sourceRoot: account.sourceDBRoot, mediaStore: store.media, wxCli: WxCliTool())

        // 缺失图片（hardlink 无记录、仅能按 length+31 匹配）
        var resolvedImages = 0
        for row in rows where [390, 323, 292].contains(row.localID) {
            let decoded = decoder.decode(row)
            let resolved = resolver.resolve(attachments: decoded.attachments, message: row)
            if let att = resolved.first(where: { $0.kind == "image" }), att.status == "present", let rel = att.storedRelPath {
                let data = try Data(contentsOf: store.media.url(for: rel))
                #expect(data.starts(with: [0x89, 0x50, 0x4E, 0x47]) || data.starts(with: [0xFF, 0xD8]))
                resolvedImages += 1
            }
        }
        #expect(resolvedImages == 3)

        // WordReviewPro 重名文件（(5)~(10) 后缀）按大小匹配
        let fileRow = try #require(rows.first(where: { $0.localID == 312 }))
        let fileDecoded = decoder.decode(fileRow)
        let fileResolved = resolver.resolve(attachments: fileDecoded.attachments, message: fileRow)
        let fileAtt = try #require(fileResolved.first(where: { $0.kind == "file" }))
        #expect(fileAtt.status == "present")
        #expect(fileAtt.size == 143805844)
        return
    }
}

@Test(.enabled(if: ProcessInfo.processInfo.environment["FIG_REAL_MEDIA_TEST"] == "1"))
func realReportedConversationsResolveImages() throws {
    let accounts = WeChatAccountLocator.locateAccounts().filter {
        FileManager.default.fileExists(atPath: $0.sourceDBRoot.appendingPathComponent("message/message_0.db").path)
    }
    guard let account = accounts.first else { return }
    let reader = SourceReader(dbRoot: account.sourceDBRoot)
    let decoder = MessageDecoder(selfUsername: WeChatAccountLocator.selfUsername(accountID: account.accountID))
    let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("fig-reported-\(UUID().uuidString)", isDirectory: true)
    defer { try? FileManager.default.removeItem(at: tmp) }
    let store = try ArchiveStore(accountID: account.accountID, accountDirectory: tmp)
    defer { store.db.close() }
    let resolver = MediaResolver(account: account, sourceRoot: account.sourceDBRoot, mediaStore: store.media, wxCli: WxCliTool())
    let checks: [(String, [Int64])] = [
        ("yanjunxiaee", [9, 16]), // EVA 链接下的 8 张图之一
        ("wxid_t2rth9ep20gj51", [390, 323]), // Adam 缺失图片
        ("25984983770513391@openim", [16, 31, 22]), // 伊利卡尔江（本地完整图 / 缩略图）
        ("53976140949@chatroom", [74]), // 碓臼沟煤矿
        ("47961222428@chatroom", [217]), // 长滩煤矿
    ]
    for (username, localIDs) in checks where reader.hasMessageTable(for: username) {
        let rows = try reader.readMessages(for: username)
        for lid in localIDs {
            guard let row = rows.first(where: { $0.localID == lid }) else { continue }
            let decoded = decoder.decode(row)
            let resolved = resolver.resolve(attachments: decoded.attachments, message: row)
            if let att = resolved.first(where: { $0.kind == "image" }) {
                #expect(att.status == "present" || att.status == "thumb", "\(username) local \(lid) status=\(att.status)")
                if let rel = att.storedRelPath {
                    let data = try Data(contentsOf: store.media.url(for: rel))
                    #expect(data.starts(with: [0x89, 0x50, 0x4E, 0x47]) || data.starts(with: [0xFF, 0xD8]))
                }
            } else {
                Issue.record("no image attachment decoded for \(username) local \(lid)")
            }
        }
    }
}

@Test(.enabled(if: ProcessInfo.processInfo.environment["FIG_REAL_MEDIA_TEST"] == "1"))
func realEvaVideoBeforeHandMessageResolves() throws {
    let accounts = WeChatAccountLocator.locateAccounts().filter {
        FileManager.default.fileExists(atPath: $0.sourceDBRoot.appendingPathComponent("message/message_0.db").path)
    }
    guard let account = accounts.first else { return }
    let reader = SourceReader(dbRoot: account.sourceDBRoot)
    guard reader.hasMessageTable(for: "yanjunxiaee") else { return }
    let rows = try reader.readMessages(for: "yanjunxiaee")
    let videoTypeBase: Int64 = 43
    let foundRow = rows.first { item in
        let base = item.rawType & 0xFFFF_FFFF
        return item.localID == 94 && base == videoTypeBase
    }
    let row = try #require(foundRow)
    let decoder = MessageDecoder(selfUsername: WeChatAccountLocator.selfUsername(accountID: account.accountID))
    let decoded = decoder.decode(row)
    let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("fig-eva-video-\(UUID().uuidString)", isDirectory: true)
    defer { try? FileManager.default.removeItem(at: tmp) }
    let store = try ArchiveStore(accountID: account.accountID, accountDirectory: tmp)
    defer { store.db.close() }
    let resolver = MediaResolver(account: account, sourceRoot: account.sourceDBRoot, mediaStore: store.media, wxCli: WxCliTool())
    let resolved = resolver.resolve(attachments: decoded.attachments, message: row)
    let video = try #require(resolved.first(where: { $0.kind == "video" }))
    #expect(video.status == "present")
    let rel = try #require(video.storedRelPath)
    #expect(((try? FileManager.default.attributesOfItem(atPath: store.media.url(for: rel).path)[.size]) as? NSNumber)?.int64Value == 4555235)
    let thumb = resolved.first(where: { $0.role == "thumb" && $0.kind == "image" })
    #expect(thumb?.status == "present")
}

@Test(.enabled(if: ProcessInfo.processInfo.environment["FIG_REAL_MEDIA_TEST"] == "1"))
func realAdamLastVideoResolvesViaThumbnailFallback() throws {
    let accounts = WeChatAccountLocator.locateAccounts().filter {
        FileManager.default.fileExists(atPath: $0.sourceDBRoot.appendingPathComponent("message/message_0.db").path)
    }
    guard let account = accounts.first else { return }
    let reader = SourceReader(dbRoot: account.sourceDBRoot)
    guard reader.hasMessageTable(for: "wxid_t2rth9ep20gj51") else { return }
    let rows = try reader.readMessages(for: "wxid_t2rth9ep20gj51")
    let videoBase: Int64 = 43
    let found = rows.first { row in
        let base = row.rawType & 0xFFFF_FFFF
        return row.localID == 394 && base == videoBase
    }
    let row = try #require(found)
    let decoder = MessageDecoder(selfUsername: WeChatAccountLocator.selfUsername(accountID: account.accountID))
    let decoded = decoder.decode(row)
    let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("fig-adam-video-\(UUID().uuidString)", isDirectory: true)
    defer { try? FileManager.default.removeItem(at: tmp) }
    let store = try ArchiveStore(accountID: account.accountID, accountDirectory: tmp)
    defer { store.db.close() }
    let resolver = MediaResolver(account: account, sourceRoot: account.sourceDBRoot, mediaStore: store.media, wxCli: WxCliTool())
    let resolved = resolver.resolve(attachments: decoded.attachments, message: row)
    let video = try #require(resolved.first(where: { $0.kind == "video" }))
    #expect(video.status == "present")
    #expect(video.storedRelPath != nil)
    let thumb = resolved.first(where: { $0.role == "thumb" && $0.kind == "image" })
    #expect(thumb?.status == "present")
}

@Test(.enabled(if: ProcessInfo.processInfo.environment["FIG_REAL_MEDIA_TEST"] == "1"))
func realAdamHevcMidImageResolvesToFullInsteadOfThumb() throws {
    let accounts = WeChatAccountLocator.locateAccounts().filter {
        FileManager.default.fileExists(atPath: $0.sourceDBRoot.appendingPathComponent("message/message_0.db").path)
    }
    let targetMD5 = "5d923f7051f35cebd779fa323044ee1e"
    for account in accounts {
        let reader = SourceReader(dbRoot: account.sourceDBRoot)
        guard reader.hasMessageTable(for: "wxid_t2rth9ep20gj51") else { continue }
        let rows = try reader.readMessages(for: "wxid_t2rth9ep20gj51")
        let decoder = MessageDecoder(selfUsername: WeChatAccountLocator.selfUsername(accountID: account.accountID))
        guard let row = rows.first(where: { row in
            let decoded = decoder.decode(row)
            return decoded.attachments.contains { $0.kind == "image" && $0.extraJSON.contains(targetMD5) }
        }) else { continue }
        let decoded = decoder.decode(row)
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("fig-adam-hevc-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tmp) }
        let store = try ArchiveStore(accountID: account.accountID, accountDirectory: tmp)
        defer { store.db.close() }
        let resolver = MediaResolver(account: account, sourceRoot: account.sourceDBRoot, mediaStore: store.media, wxCli: WxCliTool())
        let resolved = resolver.resolve(attachments: decoded.attachments, message: row)
        let image = try #require(resolved.first(where: { $0.kind == "image" }))
        #expect(image.status == "present")
        let rel = try #require(image.storedRelPath)
        let data = try Data(contentsOf: store.media.url(for: rel))
        #expect(image.size > 11_362)
        #expect(data.starts(with: [0x89, 0x50, 0x4E, 0x47]) || data.starts(with: [0xFF, 0xD8]))
        return
    }
}
